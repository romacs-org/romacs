;;; romacs-complete-mouse.el --- The mouse on the completion panel's rows  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A row of the panel (`romacs-complete-panel') is a button: a press
;; selects it, a release on it does what RET does
;; (`romacs-gesture-choose-p').  No row moves while the button is down.  The wheel scrolls the rows.  Any
;; other mouse event there does nothing: the global map's commands would
;; take the focus from the prompt.

;;; Code:

(require 'romacs-complete-rows)
(require 'romacs-floater)

(declare-function romacs-complete--rows "romacs-complete-panel" ())
(declare-function romacs-complete--exhibit "romacs-complete" ())

(defvar-local romacs-complete--shown nil
  "In a candidate buffer, the vector its rows show candidates of.")

(defun romacs-complete-mouse--show ()
  "Remember which candidates the current buffer shows."
  (setq romacs-complete--shown romacs-complete--candidates))

(defun romacs-complete-mouse--row (event)
  "The row EVENT is on, its candidate's index, or nil: also when it shows
one of candidates that are no longer the current buffer's, a prompt's."
  (let* ((position (event-start event)) (window (posn-window position)) (at (posn-point position)))
    (and (windowp window) at
         (eq romacs-complete--candidates (buffer-local-value 'romacs-complete--shown (window-buffer window)))
         (get-text-property at 'romacs-complete-index (window-buffer window)))))

(defun romacs-complete-mouse--hold (event)
  "Select and hold the row of EVENT if it is still shown."
  (when-let* ((row (romacs-complete-mouse--row event)))
    (romacs-complete--goto row)
    (romacs-gesture-hold event row (list romacs-complete--candidates))))

(defun romacs-complete-mouse--choose-p (event)
  "Whether EVENT completes a click on the row originally pressed."
  (romacs-gesture-choose-p event (romacs-complete-mouse--row event) romacs-complete--index
                           (list romacs-complete--candidates)))

(defun romacs-complete-mouse-press (event)
  "Select the row EVENT presses, if it still is the prompt's."
  (declare (completion ignore))
  (interactive "e")
  (when-let* ((prompt (active-minibuffer-window)))
    (select-window prompt)
    (romacs-complete-mouse--hold event)))

(defun romacs-complete-mouse-choose (event)
  "Do what RET does when EVENT releases the button on the row it pressed."
  (declare (completion ignore))
  (interactive "e")
  (when-let* ((prompt (active-minibuffer-window)))
    (with-current-buffer (window-buffer prompt)
      (when (romacs-complete-mouse--choose-p event)
        (select-window prompt)
        (setq this-command (key-binding (kbd "RET")))
        (call-interactively this-command)))))

(defun romacs-complete-mouse-wheel (event)
  "Scroll the rows as the wheel EVENT says.
The selection stays on its candidate while that is shown."
  (declare (completion ignore))
  (interactive "e")
  (when-let* ((prompt (active-minibuffer-window)) (from (selected-window)))
    (with-selected-window prompt
      (when (romacs-complete--scroll-by (romacs-floater-wheel-lines event) (romacs-complete--rows))
        ;; From a window beside the prompt its own hook shows nothing.
        (unless (eq from prompt) (romacs-complete--exhibit))))))

(defun romacs-complete-mouse--install (map)
  "Use MAP for row clicks and wheel events, even in precision scroll mode."
  (use-local-map map)
  (setq-local minor-mode-overriding-map-alist (list (cons 'pixel-scroll-precision-mode map))))

(defun romacs-complete-mouse--map (press choose wheel)
  (let ((map (make-sparse-keymap)))
    (define-key map [t] #'ignore)
    (dolist (times '("" "double-" "triple-") map)
      (define-key map (vector (intern (concat times "down-mouse-1"))) press)
      (define-key map (vector (intern (concat times "mouse-1"))) choose)
      (define-key map (vector (intern (concat times "wheel-up"))) wheel)
      (define-key map (vector (intern (concat times "wheel-down"))) wheel))))

(defvar romacs-complete-mouse-map
  (romacs-complete-mouse--map #'romacs-complete-mouse-press #'romacs-complete-mouse-choose
                              #'romacs-complete-mouse-wheel)
  "What the mouse does on the panel's rows.  The window that shows them is
never selected, so no key is looked up here.")

;; The prompt's own text is on the panel too.
(map-keymap (lambda (event command) (define-key minibuffer-local-map (vector event) command))
            romacs-floater-text-mouse-map)

(provide 'romacs-complete-mouse)
;;; romacs-complete-mouse.el ends here
