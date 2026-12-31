;;; romacs-agent-preparation.el --- Checks before starting an agent harness -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Run launch checks in order.  A subprocess hands control back to
;; the editor until its sentinel can resume the same attempt.

;;; Code:

(defvar romacs-agent-before-launch-functions nil
  "Functions to check a session before starting its harness.
Each receives the session.  They run in hook order for new sessions,
delegated tasks, resumes and restarts, including every launch of a
per-turn harness.  Signalling an error stops the launch.

For a slow check return a dedicated subprocess from `make-process'.
Romacs replaces its sentinel and continues on exit status zero.
Other exits fail the launch.  Stop or expiry of
`romacs-agent-start-deadline' kills the subprocess.
Other return values are ignored.  See the manual for an example.")

(defun romacs-agent--launch-checks ()
  "Collect the applicable before-launch functions in hook order."
  (let (checks)
    (run-hook-wrapped 'romacs-agent-before-launch-functions
                      (lambda (function) (push function checks) nil))
    (nreverse checks)))

(defun romacs-agent--cancel-check (token)
  "Retire TOKEN's checks before terminating any pending subprocess."
  (let ((process (cdr token)))
    (setcdr token nil)
    (when (and (processp process) (process-live-p process))
      (delete-process process))))

(defun romacs-agent--check-exit (process)
  "Signal a launch failure unless PROCESS exited successfully."
  (unless (and (eq (process-status process) 'exit) (zerop (process-exit-status process)))
    (error "Before launch, %s failed (%s %s)"
           (process-name process) (process-status process) (process-exit-status process))))

(defun romacs-agent--wait-for-check (token process resume)
  "Give TOKEN ownership of PROCESS.  Call RESUME once when it ends."
  (unless (eq (process-type process) 'real)
    (error "A before-launch check must return a subprocess"))
  (cond ((not (cdr token))
         (when (process-live-p process) (delete-process process)))
        ((not (process-live-p process)) (romacs-agent--check-exit process))
        (t
         (setcdr token process)
         (let ((sentinel (lambda (done _event)
                           (when (and (eq (cdr token) done) (not (process-live-p done)))
                             (setcdr token 'checking)
                             (funcall resume done)))))
           (set-process-sentinel process sentinel)
           (funcall sentinel process nil))
         t)))

(defun romacs-agent--run-launch-checks (session token checks launch resume)
  "Run CHECKS on SESSION before LAUNCH, while TOKEN owns preparation.
TOKEN's tail is `checking', a pending subprocess or nil once retired.
RESUME runs a continuation under the attempt's error handler."
  (let ((next (lambda (done)
                (funcall resume
                         (lambda ()
                           (romacs-agent--check-exit done)
                           (romacs-agent--run-launch-checks session token checks launch resume)))))
        waiting)
    (while (and (not waiting) (eq (cdr token) 'checking) checks)
      (let ((result (funcall (pop checks) session)))
        (when (processp result)
          (setq waiting (romacs-agent--wait-for-check token result next)))))
    (when (and (not waiting) (eq (cdr token) 'checking))
      (setcdr token nil)
      (funcall launch))))

(provide 'romacs-agent-preparation)
;;; romacs-agent-preparation.el ends here
