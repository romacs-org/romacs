;;; romacs-complete-mouse.el --- The mouse on the completion panel's rows  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A row of the panel (`romacs-complete-panel') is a button: a press
;; selects it, a release on it does what RET does.  Released anywhere
;; else, after a drag, or once the rows changed, it chooses nothing.  No
;; row moves while the button is down.  The wheel scrolls the rows.  Any
;; other mouse event there does nothing: the global map's commands would
;; take the focus from the prompt.

;;; Code:

(require 'romacs-complete-state)

(declare-function romacs-complete--rows "romacs-complete-panel" ())
(declare-function romacs-complete--exhibit "romacs-complete" ())

(defvar-local romacs-complete--shown nil
  "In a candidate buffer, the vector its rows show candidates of.")

(defvar-local romacs-complete--pressed nil
  "In a minibuffer, the row a mouse button is down on, (INDEX . CANDIDATES),
or nil.")

(defun romacs-complete-mouse--row (event)
  "The row EVENT is on, (INDEX . CANDIDATES), as shown, or nil."
  (let* ((position (event-start event)) (window (posn-window position)) (at (posn-point position)))
    (and (windowp window) at
         (with-current-buffer (window-buffer window)
           (when-let* ((index (get-text-property at 'romacs-complete-index)))
             (cons index romacs-complete--shown))))))

(defun romacs-complete-mouse-press (event)
  "Select the row EVENT presses, if it still is the prompt's."
  (declare (completion ignore))
  (interactive "e")
  (when-let* ((prompt (active-minibuffer-window)) (row (romacs-complete-mouse--row event)))
    (select-window prompt)
    (when (eq (cdr row) romacs-complete--candidates)
      (romacs-complete--goto (car row))
      (setq romacs-complete--pressed row))))

(defun romacs-complete-mouse-choose (event)
  "Do what RET does when EVENT releases the button on the row it pressed."
  (declare (completion ignore))
  (interactive "e")
  (when-let* ((prompt (active-minibuffer-window)) (row (romacs-complete-mouse--row event)))
    (with-current-buffer (window-buffer prompt)
      (when-let* ((pressed romacs-complete--pressed)
                  ((eq (cdr pressed) (cdr row))) ((eql (car row) romacs-complete--index)))
        (select-window prompt)
        (setq romacs-complete--pressed nil this-command (key-binding (kbd "RET")))
        (call-interactively this-command)))))

(defun romacs-complete-mouse-wheel (event)
  "Scroll the rows as the wheel EVENT says.
The selection stays on its candidate while that is shown."
  (declare (completion ignore))
  (interactive "e")
  (when-let* ((prompt (active-minibuffer-window)) (from (selected-window)))
    (with-selected-window prompt
      (let* ((romacs-complete-count (romacs-complete--rows))
             (step (car mouse-wheel-scroll-amount))
             (lines (* (if (integerp step) step 1) (event-line-count event)
                       (if mouse-wheel-progressive-speed (event-click-count event) 1)))
             (last (- romacs-complete--total romacs-complete-count))
             (top (max 0 (min last (+ romacs-complete--scroll (if (eq (event-basic-type event) 'wheel-up) (- lines) lines)))))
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

(provide 'romacs-complete-mouse)
;;; romacs-complete-mouse.el ends here
