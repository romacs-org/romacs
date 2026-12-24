;;; romacs-list-rows-spot.el --- Places in a list's text  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Where a row is in the text of a list of a source's rows
;; (romacs-list-rows.el), and point and windows put there.  What of the rows
;; is text, and what is still to come, is that file's.

;;; Code:

(require 'cl-lib)
(require 'romacs-list)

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
