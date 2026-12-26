;;; romacs-complete-mouse.el --- The mouse on the completion panel's rows  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A row of the panel (`romacs-complete-panel') is a button: a press
;; selects it, a release on it does what RET does
;; (`romacs-gesture-choose-p').  No row moves while the button is down.  The wheel scrolls the rows.  Any
;; other mouse event there does nothing: the global map's commands would
;; take the focus from the prompt.

;;; Code:

(require 'romacs-complete-state)
(require 'romacs-floater)

(declare-function romacs-complete--rows "romacs-complete-panel" ())
(declare-function romacs-complete--exhibit "romacs-complete" ())

(defvar-local romacs-complete--shown nil
  "In a candidate buffer, the vector its rows show candidates of.")

(defun romacs-complete-mouse--row (event)
  "The row EVENT is on, its candidate's index, or nil: also when it shows
one of candidates that are no longer the current buffer's, a prompt's."
  (let* ((position (event-start event)) (window (posn-window position)) (at (posn-point position)))
    (and (windowp window) at
         (eq romacs-complete--candidates (buffer-local-value 'romacs-complete--shown (window-buffer window)))
         (get-text-property at 'romacs-complete-index (window-buffer window)))))

(defun romacs-complete-mouse-press (event)
  "Select the row EVENT presses, if it still is the prompt's."
  (declare (completion ignore))
  (interactive "e")
  (when-let* ((prompt (active-minibuffer-window)))
    (select-window prompt)
    (when-let* ((row (romacs-complete-mouse--row event)))
      (romacs-complete--goto row)
      (romacs-gesture-hold event row (list romacs-complete--candidates)))))

(defun romacs-complete-mouse-choose (event)
  "Do what RET does when EVENT releases the button on the row it pressed."
  (declare (completion ignore))
  (interactive "e")
  (when-let* ((prompt (active-minibuffer-window)))
    (with-current-buffer (window-buffer prompt)
      (when (romacs-gesture-choose-p event (romacs-complete-mouse--row event) romacs-complete--index
                                     (list romacs-complete--candidates))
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
      (let* ((romacs-complete-count (romacs-complete--rows))
             (last (- romacs-complete--total romacs-complete-count))
             (top (max 0 (min last (+ romacs-complete--scroll (romacs-floater-wheel-lines event)))))
             (margin (max 0 (min romacs-complete-scroll-margin (/ (1- romacs-complete-count) 2))))
             (index romacs-complete--index))
        (when (> last 0)
          (setq romacs-complete--scroll top)
          (when (< top last) (setq index (min index (- (+ top romacs-complete-count) 1 margin))))
          (when (> top 0) (setq index (max index (+ top margin))))
          (romacs-complete--goto index)
          ;; From a window beside the prompt its own hook shows nothing.
          (unless (eq from prompt) (romacs-complete--exhibit)))))))

(defvar romacs-complete-mouse-map
  (let ((map (make-sparse-keymap)))
    (define-key map [t] #'ignore)
    (dolist (times '("" "double-" "triple-") map)
      (define-key map (vector (intern (concat times "down-mouse-1"))) #'romacs-complete-mouse-press)
      (define-key map (vector (intern (concat times "mouse-1"))) #'romacs-complete-mouse-choose)
      (define-key map (vector (intern (concat times "wheel-up"))) #'romacs-complete-mouse-wheel)
      (define-key map (vector (intern (concat times "wheel-down"))) #'romacs-complete-mouse-wheel)))
  "What the mouse does on the panel's rows.  The window that shows them is
never selected, so no key is looked up here.")

;; The prompt's own text is on the panel too.
(map-keymap (lambda (event command) (define-key minibuffer-local-map (vector event) command))
            romacs-floater-text-mouse-map)

(provide 'romacs-complete-mouse)
;;; romacs-complete-mouse.el ends here
