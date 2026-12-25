;;; romacs-tip.el --- The tip's layer by the pointer  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; `x-show-tip' and `x-hide-tip', which tooltip.el shows and hides help
;; with: one layer (romacs-layer.el) in the `tooltip' face, beside the
;; pointer and inside the frame.  It never takes the pointer, focus or a
;; window's room: what is under it takes its clicks.

;;; Code:

(eval-when-compile (require 'cl-lib))
(declare-function romacs-layer-show "romacs-layer" (buffer &rest keys))
(declare-function romacs-layer-hide "romacs-layer" (buffer))
(declare-function romacs-layer--frame "romacs-layer" (buffer &optional root))
(declare-function romacs-layer-wrap-words "romacs-layer" (&optional buffer))
(declare-function romacs-layer-glass-parameters "romacs-layer" (glass &optional face padding radius))
(declare-function romacs-chrome-root-frame "romacs-chrome" (&optional frame))
(declare-function romacs--pointer-over "prims/animate.rs" ())
(declare-function tooltip-hide "tooltip" (&optional ignored))
(defvar romacs-layer-glass)
(defvar romacs-layer-margin)

(defconst romacs-tip--size '(60 . 20)
  "The most columns and rows of a tip while `x-max-tooltip-size' is nil.")

(defvar romacs-tip--frame nil "The tip's frame, while it shows.")
(defvar romacs-tip--timer nil "What hides the tip.")

(defun romacs-tip--buffer (text)
  "The tip's buffer, holding TEXT."
  (with-current-buffer (get-buffer-create " *tooltip*" t)
    (romacs-layer-wrap-words)
    (setq-local mode-line-format nil header-line-format nil tab-line-format nil line-spacing 0)
    (let ((inhibit-read-only t)) (erase-buffer) (insert text))
    (current-buffer)))

(defun romacs-tip--measure (buffer frame)
  "BUFFER's (COLUMNS . LINES) in FRAME, wrapped at the tip's width."
  (let* ((most (or x-max-tooltip-size romacs-tip--size))
         (cw (frame-char-width frame)) (ch (frame-char-height frame))
         (window (frame-root-window frame))
         (room (* cw (min (car most) (max 1 (- (/ (frame-native-width (frame-parent frame)) cw) 4)))))
         ;; A row as wide as the window keeps a cell for its wrap.
         (width (+ cw (car (buffer-text-pixel-size buffer window room))))
         (columns (ceiling width (float cw)))
         (height (cdr (buffer-text-pixel-size buffer window (* columns cw)))))
    (cons columns (max 1 (min (cdr most) (ceiling height (float ch)))))))

(defun romacs-tip--pointer ()
  "The pointer on the top-level frame it is over, (FRAME X . Y), or nil."
  (when-let* ((over (romacs--pointer-over)))
    (pcase-let ((`(,frame ,x . ,y) over))
      (while (frame-parent frame)
        (pcase-let ((`(,left . ,top) (frame-position frame)))
          (setq x (+ x left) y (+ y top) frame (frame-parent frame))))
      `(,frame ,x . ,y))))

(defun romacs-tip--place (at width height dx dy)
  "Where a tip of WIDTH by HEIGHT pixels goes for the pointer AT (FRAME X . Y).
It is DX right of the pointer, or less to keep its margin at the frame's
edge, and DY below it, or as far above when the frame ends there."
  (pcase-let ((`(,frame ,x . ,y) at))
    (list 'pixel
          (max 0 (min (+ x dx) (- (frame-native-width frame) width romacs-layer-margin)))
          (if (<= (+ y dy height romacs-layer-margin) (frame-native-height frame)) (+ y dy)
            (max 0 (- y (abs dy) height))))))

(defun x-show-tip (string &optional frame parameters timeout dx dy)
  "Show STRING in a tip by the pointer, over FRAME when the pointer is over none.
PARAMETERS may give its `left' and `top' in pixels; its look is the
`tooltip' face's and the layers'.  It hides after TIMEOUT seconds
\(default 5).  DX and DY are its distance from the pointer, 5 right and
10 up by default."
  (require 'romacs-layer)
  (let* ((at (or (romacs-tip--pointer) `(,(romacs-chrome-root-frame frame) 0 . 0)))
         (root (car at)) (buffer (romacs-tip--buffer string))
         (tip (romacs-layer--frame buffer root))
         (left (alist-get 'left parameters)) (top (alist-get 'top parameters)))
    (modify-frame-parameters tip `((tooltip . t) (romacs-layer-pointer-passthrough . t)
                                   ,@(romacs-layer-glass-parameters romacs-layer-glass 'tooltip 6 6)))
    (pcase-let* ((`(,columns . ,lines) (romacs-tip--measure buffer tip))
                 (border (* 2 (frame-parameter tip 'child-frame-border-width)))
                 (`(,_ ,x ,y) (romacs-tip--place at (+ (* columns (frame-char-width tip)) border)
                                                 (+ (* lines (frame-char-height tip)) border) (or dx 5) (or dy -10))))
      (setq romacs-tip--frame
            (romacs-layer-show buffer :root root :columns columns :lines lines :max-lines lines
                               :position (list 'pixel (if (integerp left) left x) (if (integerp top) top y)))))
    (raise-frame romacs-tip--frame)
    (romacs-tip--expire (or timeout 5))
    nil))

(defun romacs-tip--expire (seconds)
  "Hide the tip in SECONDS, or never when they are `most-positive-fixnum'."
  (when romacs-tip--timer (cancel-timer romacs-tip--timer))
  (setq romacs-tip--timer (and (< seconds most-positive-fixnum) (run-at-time seconds nil #'tooltip-hide))))

(defun x-hide-tip ()
  "Hide the tip, if one shows: t when it did."
  (when romacs-tip--timer
    (cancel-timer romacs-tip--timer)
    (setq romacs-tip--timer nil))
  (when (and (frame-live-p romacs-tip--frame) (frame-visible-p romacs-tip--frame))
    (romacs-layer-hide (window-buffer (frame-root-window romacs-tip--frame)))
    (setq romacs-tip--frame nil)
    t))

(provide 'romacs-tip)

;;; romacs-tip.el ends here
