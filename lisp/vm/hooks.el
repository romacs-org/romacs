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

;;; xdisp.c: `pre-redisplay-function'

(defvar romacs--pre-redisplay-said nil
  "(EVENTS FUNCTION...): the functions called before a redisplay that left a
message while `num-nonmacro-input-events' was EVENTS.")

(defvar romacs--message-hold nil
  "While a function runs whose messages are held, what held them outside it:
\(INHIBIT-MESSAGE . MESSAGE-LOG-MAX).  Lisp that a wait of the function
runs, a timer's or a filter's, speaks as if outside it.")

(defun romacs--pre-redisplay-said ()
  "The functions that left a message since the last input event."
  (and (eql (car romacs--pre-redisplay-said) num-nonmacro-input-events)
       (cdr romacs--pre-redisplay-said)))

(defun romacs--pre-redisplay-call (function argument)
  "Call FUNCTION with ARGUMENT as xdisp.c's safe_call does: an error or a
quit ends it alone, with a message.  Value: nil, for `run-hook-wrapped'.
A message is itself a change to display, so one left at every redisplay
would ask for the next without end.  Once FUNCTION has left one, its own
or its error's, later ones are neither shown nor logged until the next
input event."
  (let* ((held (memq function (romacs--pre-redisplay-said)))
         (shown (current-message))
         (romacs--message-hold
          (or romacs--message-hold (and held (cons inhibit-message message-log-max))))
         (inhibit-message (or held inhibit-message))
         (message-log-max (and (not held) message-log-max)))
    (condition-case err
        (romacs--host-lisp function argument)
      ((debug error) (message "Error during redisplay in %S: %S" function err))
      (quit (message "Quit during redisplay in %S" function)))
    (unless (or held (eq shown (current-message)))
      ;; Read again: a redisplay inside the call adds its own.
      (setq romacs--pre-redisplay-said
            (cons num-nonmacro-input-events
                  (cons function (romacs--pre-redisplay-said))))))
  nil)

(defun romacs--pre-redisplay (windows)
  "xdisp.c prepare_menu_bars's call of `pre-redisplay-function' on WINDOWS.
simple.el's own, unadvised, calls each hook function through
`romacs--pre-redisplay-call'.  Any other is one such call."
  (let ((inhibit-redisplay t)
        (inhibit-quit t))
    (if (and (eq pre-redisplay-function 'redisplay--pre-redisplay-functions)
             (not (advice--p (symbol-function pre-redisplay-function))))
        (funcall pre-redisplay-function windows)
      (romacs--pre-redisplay-call pre-redisplay-function windows))))

)
;;; hooks.el ends here
