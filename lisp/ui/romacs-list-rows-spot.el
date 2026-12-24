;;; romacs-list-rows-spot.el --- Places in a list's text  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Where a row is in the text of a list of a source's rows
;; (romacs-list-rows.el), and point and windows put there.  What of the rows
;; is text, and what is still to come, is that file's.  Before and after the
;; rows a list may show lines of its own, its head and foot
;; (`romacs-list-rows-frame'): they are no rows, and nothing counts, pages or
;; selects them.

;;; Code:

(require 'cl-lib)
(require 'romacs-list)

;;; The head and the foot

(defun romacs-list-rows--from ()
  "Where the rows start: the buffer's start, or its head's end."
  (if (eq (get-text-property (point-min) 'romacs-list-rows-side) 'head)
      (next-single-property-change (point-min) 'romacs-list-rows-side nil (point-max))
    (point-min)))

(defun romacs-list-rows--to ()
  "Where the rows end: the buffer's end, or its foot's start."
  (if (and (> (point-max) (point-min)) (eq (get-text-property (1- (point-max)) 'romacs-list-rows-side) 'foot))
      (previous-single-property-change (point-max) 'romacs-list-rows-side nil (point-min))
    (point-max)))

(defun romacs-list-rows-frame (side text)
  "Show TEXT, whole lines, before the list's rows, SIDE being `head', or
after them, SIDE being `foot'; nil, nothing there.  The rows, and the
windows on them, stay as they are, and so does what shows TEXT already."
  (let* ((head (eq side 'head)) (from (romacs-list-rows--from))
         (beg (if head (point-min) (romacs-list-rows--to))) (end (if head from (point-max)))
         (text (propertize (or text "") 'romacs-list-rows-side side))
         ;; A window that starts within the head goes on doing so.
         (starts (and head (cl-loop for window in (romacs-list-windows (current-buffer)) for start = (window-start window)
                                    when (< beg start from) collect (cons window (count-lines beg start))))))
    (unless (equal-including-properties text (buffer-substring beg end))
      (save-excursion
        (goto-char beg)
        (let ((inhibit-read-only t))
          (with-silent-modifications (insert text) (delete-region (point) (+ (point) (- end beg)))))
        (pcase-dolist (`(,window . ,lines) starts)
          (goto-char beg)
          (forward-line lines)
          (set-window-start window (min (point) (romacs-list-rows--from)) t))))))

(defun romacs-list-rows--to-last ()
  "Move to the last row there is text of that row motion stops on."
  (goto-char (romacs-list-rows--to))
  (while (and (not (bobp)) (or (eobp) (not (romacs-list--stop-p)))) (forward-line -1)))

(defun romacs-list-rows--off-sides ()
  "Move point off the head or the foot, where a click or a scroll may leave
it, to the row next to it; over the first row show the head."
  (let ((from (romacs-list-rows--from)))
    (when (and (or (> from (point-min)) (< (romacs-list-rows--to) (point-max))) (get-text-property from 'romacs-list-row))
      (cond ((< (point) from) (goto-char from) (romacs-list--to-stop))
            ((>= (point) (romacs-list-rows--to)) (romacs-list-rows--to-last)))
      (when (and (= (pos-bol) from) (eq (window-buffer) (current-buffer)) (> (window-start) from))
        (set-window-start nil (point-min) t)))))

;;; Places

(defun romacs-list-rows--top ()
  "Point, and the list's windows, at the first row, its head over it."
  (romacs-list-rows--place (romacs-list-rows--from))
  (when (> (romacs-list-rows--from) (point-min))
    (dolist (window (romacs-list-windows (current-buffer))) (set-window-start window (point-min) t))))

(defun romacs-list-rows--place (position)
  "Point, and the list's windows, at POSITION, or the stop nearest it."
  (goto-char position)
  (romacs-list--to-stop)
  (dolist (window (romacs-list-windows (current-buffer))) (set-window-point window (point))))

(defun romacs-list-rows--windows-to-stops ()
  "Move each window showing the list off a row that is no stop."
  (dolist (window (romacs-list-windows (current-buffer)))
    (set-window-point window (save-excursion (goto-char (window-point window)) (romacs-list--to-stop) (point)))))

(defun romacs-list-rows--here-p (where)
  "Whether WHERE is as it was left: a window that shows the list, a marker
the mark is still at."
  (if (markerp where) (and (eq (marker-buffer where) (current-buffer)) (equal (mark t) (marker-position where)))
    (and (window-live-p where) (eq (window-buffer where) (current-buffer)))))

(defun romacs-list-rows--find (id from to)
  "Where in FROM..TO the row named ID starts, or nil."
  (or (text-property-any from to 'romacs-list-id id)
      ;; One read anew is `equal' at most.
      (unless (or (symbolp id) (fixnump id))
        (cl-loop for at = from then (next-single-property-change at 'romacs-list-id nil to)
                 while (< at to)
                 when (equal (get-text-property at 'romacs-list-id) id) return at))))

(defun romacs-list-rows--put (window spot position)
  "Put WINDOW, if it still shows the list, at SPOT, whose row is at
POSITION; return where."
  (pcase-let* ((`(,_ ,_ ,line ,column) spot)
               (`(,position . ,start)
                (save-excursion
                  (goto-char position)
                  (move-to-column (or column 0))
                  (cons (point) (progn (forward-line (- line)) (point))))))
    (when (romacs-list-rows--here-p window)
      (set-window-start window start t)
      (set-window-point window position))
    position))

(defun romacs-list-rows--bol (window)
  "Beginning of WINDOW's current row in this buffer."
  (save-excursion (goto-char (window-point window)) (pos-bol)))

(provide 'romacs-list-rows-spot)
;;; romacs-list-rows-spot.el ends here
