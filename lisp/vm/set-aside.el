;;; set-aside.el --- What the user's C-g ended in a redisplay  -*- lexical-binding: t -*-
(progn

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; A function that runs away at every redisplay would freeze the session
;; again at the frame after the C-g that ended it.  So the call that C-g ends
;; when it is stuck (`romacs--host-lisp', host_lisp.rs) sets its function
;; aside: the display does without it in that buffer, until it is gone from
;; the hook or the mode line format it was in, as it is once its mode is
;; turned off.
;;
;; Some Lisp is only ended, by a second C-g each time it runs: a function
;; that handles the quit itself, `window-scroll-functions', which is called
;; as a whole, `window-state-change-hook', the tab bar's row, a mode line's
;; %@, which asks `file-remote-p', and an (:eval FORM) that another one's
;; value holds.

;;; Code:

(defvar romacs-set-aside nil
  "What this buffer's display does without, since the user's C-g ended it.
Each is a function, or an (:eval FORM) of its mode line, header line, tab
line or title.  Turning its mode off and on brings it back.")
(make-variable-buffer-local 'romacs-set-aside)

(defvar romacs--set-aside-buffers nil
  "The buffers whose `romacs-set-aside' is not nil.")

(defvar romacs--set-aside-after 1
  "How many seconds a call must have run for the C-g that ends it to say it
is stuck.  A C-g typed for something else can end a healthy call, which
then only runs again at the next frame.")

(defconst romacs--display-hooks
  '(fontification-functions pre-redisplay-function pre-redisplay-functions
    window-size-change-functions
    window-buffer-change-functions window-selection-change-functions
    window-state-change-functions window-configuration-change-hook
    romacs-echo-area-functions)
  "The hooks and function variables a redisplay calls functions of.")

(defvar romacs--display-formats
  '(mode-line-format header-line-format tab-line-format frame-title-format)
  "The variables whose mode line constructs a redisplay expands.")

(defun romacs-display-shows (variables shown)
  "Take VARIABLES as mode line constructs a redisplay expands if SHOWN, else
no longer.  A stuck form of one can then be set aside."
  (dolist (variable variables)
    (setq romacs--display-formats (remq variable romacs--display-formats))
    (when shown (push variable romacs--display-formats))))

(defun romacs--hook-has-p (hook function)
  "Whether HOOK calls FUNCTION in the current buffer."
  (and (boundp hook)
       (let ((value (symbol-value hook)))
         (or (eq value function)
             (and (listp value) (memq function value))
             (and (consp value) (memq t value) (listp (default-value hook))
                  (memq function (default-value hook)))))))

(defun romacs--format-has-p (format element depth)
  "Whether FORMAT, a mode line construct, expands ELEMENT, an (:eval FORM).
At most DEPTH variables stand between them."
  (cond ((symbolp format)
         (and format (not (eq format t)) (boundp format) (> depth 0)
              (romacs--format-has-p (symbol-value format) element (1- depth))))
        ((not (consp format)) nil)
        ((eq (car format) :eval) (equal (cadr format) (cadr element)))
        ((eq (car format) :propertize) (romacs--format-has-p (cadr format) element depth))
        ((integerp (car format)) (romacs--format-has-p (cdr format) element depth))
        ((symbolp (car format))
         (romacs--format-has-p
          (if (and (boundp (car format)) (symbol-value (car format))) (cadr format)
            (car (cddr format)))
          element depth))
        (t (let ((found nil))
             (while (and (consp format) (not found))
               (setq found (romacs--format-has-p (car format) element depth)
                     format (cdr format)))
             found))))

(defun romacs--displayed-by-p (function)
  "The variable by which a redisplay of the current buffer calls FUNCTION."
  (let ((form (eq (car-safe function) :eval))
        (found nil))
    (dolist (variable (if form romacs--display-formats romacs--display-hooks) found)
      (when (and (not found)
                 (if form (and (boundp variable)
                               (romacs--format-has-p (symbol-value variable) function 8))
                   (romacs--hook-has-p variable function)))
        (setq found variable)))))

(defun romacs--set-aside (function)
  "Do without FUNCTION in the current buffer's display, and say so.
One the display would not call again is left as it is."
  (when (and (romacs--displayed-by-p function) (not (member function romacs-set-aside)))
    (setq romacs-set-aside (cons function romacs-set-aside))
    (unless (memq (current-buffer) romacs--set-aside-buffers)
      (setq romacs--set-aside-buffers (cons (current-buffer) romacs--set-aside-buffers)))
    ;; The C-g that waits as a key says "Quit" first.
    (run-with-timer 0 nil #'message
                    "C-g ended %S in %s; turn its mode off and on to bring it back"
                    function (buffer-name))))

(defun romacs--set-aside-recall ()
  "Forget what is no longer in the hook or format it was set aside from."
  (dolist (buffer (prog1 romacs--set-aside-buffers (setq romacs--set-aside-buffers nil)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((kept nil))
          (dolist (function romacs-set-aside)
            (when (romacs--displayed-by-p function) (setq kept (cons function kept))))
          (unless (= (length kept) (length romacs-set-aside))
            (setq romacs-set-aside (nreverse kept))
            (force-window-update buffer))
          (when romacs-set-aside
            (setq romacs--set-aside-buffers (cons buffer romacs--set-aside-buffers))))))))

)
;;; set-aside.el ends here
