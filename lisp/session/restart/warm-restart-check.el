;;; warm-restart-check.el --- Check a build before restarting into it  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A session about to end asks the build that follows it whether it
;; starts and has a world to start from, in a process of its own.  A
;; missing world is built and asked about again.  Reading the world also
;; brings the program and its image into memory before they are needed.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'warm-restart-launch)

(defcustom warm-restart-check-target t
  "Whether a restart into another build first checks that it can start.
The check runs the build in the background: it must start and have a
world (a missing one is built).  When it fails the restart is refused and
the session goes on.  nil restarts without asking, as a build too old to
answer needs."
  :group 'warm-restart
  :type 'boolean)

(cl-defstruct (warm-restart-check (:constructor warm-restart-check--make) (:copier nil))
  "The check of a build before a restart into it.
SIDE is what the restart runs (`romacs-restart--side') and IDENTITY that
with the program file it names.  STATE is checking, building, rechecking,
ready, failed or cancelled.  PROCESS runs meanwhile and OUTPUT is the end
of what it said.  FAILURE, once failed, is a plist: the state that failed
as :step, the program's exit status or signal as :exit, and :output."
  side identity (state 'checking) process (output "") failure)

(defconst warm-restart-check--output-kept 2000
  "The characters kept of a check's output, its last.")

(defun warm-restart-check--identity (side)
  "SIDE with the file its program is now: another once it is replaced."
  (let ((file (file-attributes (file-truename (plist-get side :exe)))))
    (list side (file-attribute-file-identifier file) (file-attribute-modification-time file))))

(defun warm-restart-check--mode (flags)
  "The launch mode FLAGS name, their last, or nil."
  (cl-find-if (lambda (flag) (member flag '("--loadup" "--gnu-lisp" "--no-gnu-lisp"))) flags :from-end t))

(defun warm-restart-check--flags (side)
  "The launch flags SIDE's program gets.
The client that starts a server adds `--loadup' to a launch that names no
mode (client.rs, `server_launch')."
  (let ((flags (plist-get side :flags)))
    (if (and (bound-and-true-p romacs-server-name) (not (warm-restart-check--mode flags)))
        (cons "--loadup" flags)
      flags)))

(defun warm-restart-check--world-p (side)
  "Whether SIDE starts from a world."
  (and (equal "--loadup" (warm-restart-check--mode (warm-restart-check--flags side)))
       (not (equal "off" (getenv-internal "ROMACS_WORLD" (romacs-restart--side-environment side))))))

(defun warm-restart-check--command (side state)
  "The program and arguments that answer STATE for SIDE."
  (cons (plist-get side :exe)
        (append (warm-restart-check--flags side)
                (list (cond ((not (warm-restart-check--world-p side)) "--version")
                            ((eq state 'building) "--world-build")
                            (t "--world-census"))))))

(defun warm-restart-check--next (state ok world)
  "The state after STATE's command ended, OK when it succeeded.
WORLD is non-nil when the build starts from a world, which can be built."
  (cond ((not ok) (if (and world (eq state 'checking)) 'building 'failed))
        ((eq state 'building) 'rechecking)
        (t 'ready)))

(defun warm-restart-check--run (check)
  "Start the command CHECK's state asks for."
  (let ((side (warm-restart-check-side check))
        (default-directory (romacs-restart--start-directory)))
    (setf (warm-restart-check-output check) "")
    (let ((process-environment (romacs-restart--side-environment side)))
      (setf (warm-restart-check-process check)
            (make-process :name "romacs-restart-check" :noquery t :connection-type 'pipe
                          ;; Its errors are the output.  A census is long and read by nobody.
                          :command (append '("/bin/sh" "-c" "exec \"$@\" 2>&1 >/dev/null </dev/null" "sh")
                                           (warm-restart-check--command side (warm-restart-check-state check)))
                          :filter (lambda (_ text) (warm-restart-check--keep check text))
                          :sentinel (lambda (process _) (warm-restart-check--ended check process)))))))

(defun warm-restart-check--keep (check text)
  "Add TEXT to CHECK's output, keeping its end."
  (let ((output (concat (warm-restart-check-output check) text)))
    (setf (warm-restart-check-output check)
          (substring output (max 0 (- (length output) warm-restart-check--output-kept))))))

(defun warm-restart-check--ended (check process)
  "Take CHECK to its next state once PROCESS, its command, ended."
  (when (and (eq process (warm-restart-check-process check)) (not (process-live-p process)))
    (let* ((state (warm-restart-check-state check)) (exit (process-exit-status process))
           (next (warm-restart-check--next state (and (eq 'exit (process-status process)) (eql 0 exit))
                                           (warm-restart-check--world-p (warm-restart-check-side check)))))
      (setf (warm-restart-check-state check) next (warm-restart-check-process check) nil)
      (pcase next
        ('failed (setf (warm-restart-check-failure check)
                       (list :step state :exit exit :output (string-trim (warm-restart-check-output check)))))
        ((or 'building 'rechecking) (warm-restart-check--run check))))))

(defun warm-restart-check-needed-p (side)
  "Whether a restart into SIDE is checked first.
The build this session runs is not, nor any while
`warm-restart-check-target' is nil."
  (and warm-restart-check-target (not (romacs-restart--own-side-p side))))

(defun warm-restart-check-start (side)
  "Check in the background that SIDE can start; return the check.
It is ready at once when none is needed."
  (let ((check (warm-restart-check--make :side side :identity (warm-restart-check--identity side))))
    (if (warm-restart-check-needed-p side)
        (warm-restart-check--run check)
      (setf (warm-restart-check-state check) 'ready))
    check))

(defun warm-restart-check-current-p (check side)
  "Whether CHECK is of SIDE and of the program it names now."
  (equal (warm-restart-check-identity check) (warm-restart-check--identity side)))

(defun warm-restart-check-cancel (check)
  "End CHECK and every process it started."
  (when-let* ((process (warm-restart-check-process check)))
    (setf (warm-restart-check-process check) nil (warm-restart-check-state check) 'cancelled)
    (when (process-live-p process)
      ;; A world's builder is a child in a process group of its own, which
      ;; neither `delete-process' nor this session's end reaches.  Its
      ;; parent is stopped first, so it starts no other.
      (call-process "/bin/sh" nil 0 nil "-c" "kill -STOP $0; pkill -KILL -P $0; kill -KILL $0"
                    (number-to-string (process-id process))))))

(defun warm-restart-check-describe (check)
  "What CHECK is doing or found, in words."
  (let ((exe (plist-get (warm-restart-check-side check) :exe))
        (failure (warm-restart-check-failure check)))
    (pcase (warm-restart-check-state check)
      ('building (format "%s has no world yet, it is being built" exe))
      ('failed (format "%s cannot start: %s ended with %s: %s" exe
                       (car (last (warm-restart-check--command (warm-restart-check-side check) (plist-get failure :step))))
                       (plist-get failure :exit) (plist-get failure :output)))
      ('ready (format "%s can start" exe))
      ('cancelled (format "the check of %s was cancelled" exe))
      (_ (format "%s is being checked" exe)))))

(provide 'warm-restart-check)
;;; warm-restart-check.el ends here
