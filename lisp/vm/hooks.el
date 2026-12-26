(progn
;;; hooks.el --- keyboard.c safe_run_hooks  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Loaded by both the prelude and the keyboard half (prims/keyboard.rs), which
;; a bare VM installs without the prelude.  One form, as each half is.

;;; Code:

(defvar romacs--hook-query-tag nil
  "Catch tag for a hook confirmation interrupted by fatal display loss.")

(defvar romacs--shutdown-signal nil
  "The signal whose shutdown runs `kill-emacs-hook', or nil.")

(defun romacs--exit-hook-call (function)
  "Call FUNCTION of `kill-emacs-hook'.  Its quit cancels the exit the user
asked for, but ends only FUNCTION when a signal shuts the session down."
  (if romacs--shutdown-signal
      (condition-case nil (romacs--host-lisp function)
        (quit (message "Quit in %S on kill-emacs-hook" function)))
    (romacs--host-lisp function)))

(defun romacs--safe-run-hooks (hook)
  "keyboard.c safe_run_hooks: run HOOK, each function under a handler that
reports an error and removes that function from HOOK."
  (when (and (boundp hook) (symbol-value hook))
    (let ((inhibit-quit t))
      (run-hook-wrapped hook #'romacs--safe-run-hook-function hook))))

(defun romacs--safe-run-hook-function (function hook)
  "keyboard.c safe_run_hook_funcall and safe_run_hooks_error."
  (condition-case err
      (romacs--host-lisp function)
    (t (message "Error in %s (%S): %S" hook function err)
       (let ((without (lambda (list)
                        (let ((kept nil))
                          (while (consp list)
                            (unless (eq (car list) function) (push (car list) kept))
                            (setq list (cdr list)))
                          (nreverse kept)))))
         (cond ((and (consp (symbol-value hook)) (memq function (symbol-value hook)))
                (set hook (funcall without (symbol-value hook))))
               ((and (default-boundp hook) (consp (default-value hook))
                     (memq function (default-value hook)))
                (set-default hook (funcall without (default-value hook))))))))
  nil)

)
;;; hooks.el ends here
