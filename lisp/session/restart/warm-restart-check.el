;;; warm-restart-check.el --- Check a build before restarting into it  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A session about to end asks the build that follows it whether it
;; starts and has a world to start from, in a process of its own.  A
;; missing world is built and asked about again.  Reading the world also
;; brings the program and its image into memory before they are needed.
;;
;; Ending a check ends the builder of its world too, except an older
;; build's: that builder has a process group of its own and ends by itself.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'warm-restart-launch)

(cl-defstruct (warm-restart-check (:constructor warm-restart-check--make) (:copier nil))
  "The check of a build before a restart into it.
IDENTITY is what the restart runs and the program file that names
\(`romacs-restart--identity').  STATE is checking, building, rechecking,
ready, failed or cancelled.  PROCESS runs meanwhile, and stays here until
it ended.  OUTPUT is the end of what it said.  FAILURE, once failed, is a
plist: the state that failed as :step, the program's exit status or signal
as :exit, nil when it did not start, and :output."
  identity (state 'checking) process (output "") failure)

(defconst warm-restart-check--output-kept 2000
  "The characters kept of a check's output, its last.")

(defun warm-restart-check--side (check)
  "What CHECK is of (`romacs-restart--side')."
  (car (warm-restart-check-identity check)))

(defun warm-restart-check--world-p (side)
  "Whether SIDE starts from a world: the last mode it names is `--loadup'."
  (and (equal "--loadup" (cl-find-if (lambda (flag) (member flag romacs-restart--modes))
                                     (plist-get side :flags) :from-end t))
       (not (equal "off" (getenv-internal "ROMACS_WORLD" (romacs-restart--side-environment side))))))

(defun warm-restart-check--command (side state)
  "The program and arguments that answer STATE for SIDE."
  (when (cl-some (lambda (flag) (string-match-p "\\`--server\\(?:=\\|\\'\\)" flag)) (plist-get side :flags))
    (error "A restart command starts a build, and `--server' asks a running one"))
  (append (list (plist-get side :exe)) (plist-get side :flags)
          (list (cond ((not (warm-restart-check--world-p side)) "--version")
                      ((eq state 'building) "--world-build")
                      (t "--world-census")))))

(defun warm-restart-check--old-p (check)
  "Whether CHECK's build said it knows no such check."
  (string-search "unknown option --world-census" (warm-restart-check-output check)))

(defun warm-restart-check--next (state ok buildable)
  "The state after STATE's command ended, OK when it succeeded.
BUILDABLE is non-nil when a world is what may be missing."
  (cond ((not ok) (if (and buildable (eq state 'checking)) 'building 'failed))
        ((eq state 'building) 'rechecking)
        (t 'ready)))

(defun warm-restart-check--fail (check exit output)
  "Say that CHECK's step failed, with EXIT, nil when it did not start, and OUTPUT."
  (setf (warm-restart-check-failure check)
        (list :step (warm-restart-check-state check) :exit exit :output (string-trim output))
        (warm-restart-check-state check) 'failed))

(defun warm-restart-check--run (check)
  "Start the command CHECK's state asks for."
  (setf (warm-restart-check-output check) "")
  (condition-case err
      (let* ((side (warm-restart-check--side check))
             (default-directory (romacs-restart--start-directory))
             (process-environment (romacs-restart--side-environment side)))
        (setf (warm-restart-check-process check)
              (make-process :name "romacs-restart-check" :noquery t :connection-type 'pipe
                            ;; Its errors are the output.  A census is long and read by nobody.
                            :command (append '("/bin/sh" "-c" "exec \"$@\" 2>&1 >/dev/null </dev/null" "sh")
                                             (warm-restart-check--command side (warm-restart-check-state check)))
                            :filter (lambda (_ text) (warm-restart-check--keep check text))
                            :sentinel (lambda (process _) (warm-restart-check--ended check process)))))
    (error (warm-restart-check--fail check nil (error-message-string err)))))

(defun warm-restart-check--keep (check text)
  "Add TEXT to CHECK's output, keeping its end."
  (let ((output (concat (warm-restart-check-output check) text)))
    (setf (warm-restart-check-output check)
          (substring output (max 0 (- (length output) warm-restart-check--output-kept))))))

(defun warm-restart-check--ended (check process)
  "Take CHECK to its next state once PROCESS, its command, ended.
In whatever buffer is current then."
  (warm-restart--locally (warm-restart-check--step check process)))

(defun warm-restart-check--step (check process)
  "`warm-restart-check--ended' of CHECK and PROCESS, from a local directory."
  (when (and (eq process (warm-restart-check-process check)) (not (process-live-p process)))
    (setf (warm-restart-check-process check) nil)
    (unless (eq 'cancelled (warm-restart-check-state check))
      (let* ((exit (process-exit-status process))
             (ok (and (eq 'exit (process-status process)) (eql 0 exit)))
             (buildable (and (warm-restart-check--world-p (warm-restart-check--side check))
                             (not (warm-restart-check--old-p check))))
             (next (warm-restart-check--next (warm-restart-check-state check) ok buildable)))
        (if (eq next 'failed) (warm-restart-check--fail check exit (warm-restart-check-output check))
          (setf (warm-restart-check-state check) next)
          (unless (eq next 'ready) (warm-restart-check--run check)))))))

(defun warm-restart-check-start (side)
  "Check in the background that SIDE can start; return the check.
The build this session runs is ready at once."
  (let ((check (warm-restart-check--make :identity (romacs-restart--identity side))))
    (if (romacs-restart--own-side-p side) (setf (warm-restart-check-state check) 'ready)
      (warm-restart-check--run check))
    check))

(defun warm-restart-check-cancel (check)
  "End CHECK and what it runs, a world's builder with its process group."
  (when-let* ((process (warm-restart-check-process check)))
    (setf (warm-restart-check-state check) 'cancelled)
    (delete-process process)))

(defun warm-restart-check--describe-failure (check)
  "Why CHECK failed, in words."
  (let* ((side (warm-restart-check--side check)) (exe (plist-get side :exe))
         (server (bound-and-true-p romacs-server-name))
         (failure (warm-restart-check-failure check)) (exit (plist-get failure :exit)))
    (if (warm-restart-check--old-p check)
        (format "%s is older than the check a restart needs.  To use it, end this session and run: %s" exe
                (combine-and-quote-strings
                 (append (list exe) (and server (list "--server" server)) (plist-get side :flags))))
      (format "%s cannot start: %s %s: %s" exe
              (if (eq 'building (plist-get failure :step)) "its world's build" "its check")
              (if exit (format "ended with %s" exit) "did not start") (plist-get failure :output)))))

(defun warm-restart-check-describe (check)
  "What CHECK is doing or found, in words."
  (let ((exe (plist-get (warm-restart-check--side check) :exe)))
    (pcase (warm-restart-check-state check)
      ('building (format "%s has no world yet, it is being built" exe))
      ('failed (warm-restart-check--describe-failure check))
      (_ (format "%s is being checked" exe)))))

(provide 'warm-restart-check)
;;; warm-restart-check.el ends here
