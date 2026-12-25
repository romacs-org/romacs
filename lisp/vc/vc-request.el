;;; vc-request.el --- A backend call a view waits for  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A view keeps each question it asks a backend in a buffer-local variable
;; of its own, non-nil while the answer is awaited.  `vc-request' asks it,
;; `vc-request-drop' forgets it.  An answer is given only to the view that
;; still waits for it: not once another call took its place, the buffer
;; was killed or its mode changed.
;;
;; A call is always forgotten before it is stopped: a git killed answers
;; at once, from inside its stopper.

;;; Code:

(require 'cl-lib)
(require 'vc)
(require 'vc-change-root)

(defvar-local vc-request--variables nil "The variables that held a request in this buffer.")

(defun vc-request-drop (variable)
  "Forget the call VARIABLE holds here, if any, then stop it."
  (let ((request (symbol-value variable)))
    (set variable nil)
    (vc-change-cancel (cdr request))))

(defun vc-request--drop-all ()
  "Drop every call this buffer waits for: it is killed or changes its mode."
  (mapc #'vc-request-drop vc-request--variables))

(defun vc-request--callback (request function end)
  "A callback applying FUNCTION in this buffer while it waits for REQUEST,
which is over with it when END is non-nil."
  (let ((buffer (current-buffer)) (variable (car request)))
    (lambda (&rest answer)
      (when (and (buffer-live-p buffer) (eq (buffer-local-value variable buffer) request))
        (with-current-buffer buffer
          (when end (set variable nil))
          (apply function answer))))))

(defun vc-request--start (request answers backend function args)
  "Start REQUEST's call of BACKEND's FUNCTION; see `vc-request'."
  (let ((stop (apply #'vc-call-backend backend function
                     (append args
                             (mapcar (lambda (part) (vc-request--callback request part nil)) (butlast answers))
                             (list (vc-request--callback request (car (last answers)) t))))))
    (if (eq (symbol-value (car request)) request)
        (setcdr request stop)
      ;; Dropped as it started, when there was nothing to stop yet.
      (vc-change-cancel stop))))

(defun vc-request (variable answers backend function &rest args)
  "Ask BACKEND's FUNCTION with ARGS; VARIABLE is non-nil until it answers.
VARIABLE is a symbol, buffer-local here; the call it held before is
dropped.  ANSWERS is the function getting the answer, or for a call with
several callbacks a list of functions, the last of which ends the call.
They run in this buffer, and no more once the call is dropped.  A call
that cannot start signals, and nothing waits for it."
  (vc-request-drop variable)
  (cl-pushnew variable vc-request--variables)
  (add-hook 'kill-buffer-hook #'vc-request--drop-all nil t)
  (add-hook 'change-major-mode-hook #'vc-request--drop-all nil t)
  (let ((request (list variable)) (started nil))
    (set variable request)
    (unwind-protect
        (progn (vc-request--start request (if (functionp answers) (list answers) answers) backend function args)
               (setq started t))
      (when (and (not started) (eq (symbol-value variable) request)) (set variable nil)))))

(provide 'vc-request)
;;; vc-request.el ends here
