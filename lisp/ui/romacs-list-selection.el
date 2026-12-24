;;; romacs-list-selection.el --- How a list shows its row at point  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Each window showing a list shows its row at point: in the selected window
;; as focused, in each other one as not.  romacs-list.el autoloads what it
;; calls and hooks up from here.

;;; Code:

(declare-function hl-line-highlight "hl-line" ())
(declare-function romacs-list-pending-p "romacs-list" (&optional window))
(declare-function romacs-list-row-bounds "romacs-list" (&optional position))
(defvar hl-line-face)
(defvar hl-line-overlay)
(defvar romacs-list-multiline)
(defvar romacs-list-selection-box)

(defvar-local romacs-list--selection-ov nil "Whole-row selection overlay for multi-line lists.")
(defvar-local romacs-list--inactive-ovs nil
  "The row at point of each unfocused window showing the list, shown in
that window alone: ((WINDOW . OVERLAY) ...).")

(defun romacs-list--drop-selected (overlay)
  "Delete OVERLAY, a selected row's, and those of the boxes in it."
  (dolist (each (cons overlay (overlay-get overlay 'romacs-list-parts))) (delete-overlay each)))

(defun romacs-list--clear-selection ()
  "Remove the whole-row selection overlay in the current buffer."
  (when romacs-list--selection-ov (setq romacs-list--selection-ov (romacs-list--drop-selected romacs-list--selection-ov))))

(defun romacs-list--parts (overlay box)
  "Overlays drawing again, on BOX, OVERLAY's, the boxes its row's text has:
where that has the property `romacs-list-selected', its box when selected,
and `romacs-list-selected-face', if it has that, the face of its text."
  (cl-loop with at = (overlay-start overlay) with end = (overlay-end overlay)
           while (setq at (text-property-not-all at end 'romacs-list-selected nil))
           for own = (get-text-property at 'romacs-list-selected)
           for face = (get-text-property at 'romacs-list-selected-face)
           for part = (make-overlay at (setq at (next-single-property-change at 'romacs-list-selected nil end)))
           do (overlay-put part 'priority -40) (overlay-put part 'romacs-block (list box own)) (overlay-put part 'face face)
           collect part))

(defun romacs-list--selected-in (overlay window)
  "Show OVERLAY, a selected row's, and the boxes in it in WINDOW alone."
  (dolist (each (cons overlay (overlay-get overlay 'romacs-list-parts))) (overlay-put each 'window window)))

(defun romacs-list--show-selected (overlay window face)
  "Give OVERLAY, in WINDOW alone, the look of the row at point: the list's
`romacs-list-selection-box', none off a row, or FACE in a list without."
  (let* ((row (and (not (romacs-list-pending-p window)) (get-text-property (overlay-start overlay) 'romacs-list-row)))
         (box (and row romacs-list-selection-box (funcall romacs-list-selection-box row))))
    (mapc #'delete-overlay (overlay-get overlay 'romacs-list-parts))
    (cl-loop for (property value) on `( priority -50 romacs-block ,box face ,(and row (not romacs-list-selection-box) face)
                                        romacs-list-parts ,(and box (romacs-list--parts overlay box)))
             by #'cddr do (overlay-put overlay property value))
    (romacs-list--selected-in overlay window)))

(defun romacs-list--sync-selection ()
  "Update the multi-line row selection overlay at point, the only one its
window shows: a command may run in a window selected for it alone, as a
drawer's, and no window change function then says that it is."
  (pcase (romacs-list-row-bounds)
    ('nil (romacs-list--clear-selection))
    (`(,start . ,end)
     (if (overlayp romacs-list--selection-ov) (move-overlay romacs-list--selection-ov start end)
       (setq romacs-list--selection-ov (make-overlay start end nil t nil)))
     (romacs-list--show-selected romacs-list--selection-ov (selected-window) hl-line-face)))
  (when romacs-list--inactive-ovs (romacs-list--unfocus (romacs-list--other-windows)))
  (force-mode-line-update))

(defun romacs-list--window-row (window)
  "Where the row at WINDOW's point is, (START . END): its line, or its
lines in a multi-line list."
  (or (and romacs-list-multiline (romacs-list-row-bounds (window-point window)))
      (save-excursion (goto-char (window-point window)) (cons (pos-bol) (min (point-max) (1+ (pos-eol)))))))

(defun romacs-list--inactive-overlay (window)
  "The overlay of the row at point of WINDOW, unfocused, moved onto it."
  (let ((overlay (or (cdr (assq window romacs-list--inactive-ovs)) (make-overlay 1 1)))
        (row (romacs-list--window-row window)))
    (move-overlay overlay (car row) (cdr row) (current-buffer))
    (romacs-list--show-selected overlay window (if (eq hl-line-face 'romacs-list-row) 'romacs-list-row-inactive hl-line-face))
    overlay))

(defun romacs-list--highlights-p ()
  "Whether the list highlights its rows at point: a list that turns
`hl-line-mode' off draws its own (as mail's do), and gets none of ours."
  (or (bound-and-true-p hl-line-mode) romacs-list-multiline))

(defun romacs-list--other-windows ()
  "The windows showing the list but the selected one."
  (delq (selected-window) (get-buffer-window-list (current-buffer) nil t)))

(defun romacs-list--unfocus (windows)
  "Show the row at point of each of WINDOWS in `romacs-list-row-inactive',
each in its own window, and of no other window; of none, when the list
does not highlight (`romacs-list--highlights-p')."
  (let* ((windows (and (romacs-list--highlights-p) windows))
         (kept (mapcar (lambda (window) (cons window (romacs-list--inactive-overlay window))) windows)))
    (dolist (pair romacs-list--inactive-ovs)
      (unless (memq (car pair) windows) (romacs-list--drop-selected (cdr pair))))
    (setq romacs-list--inactive-ovs kept)))

(defun romacs-list--sync-cursor-face ()
  "Use `romacs-list-row-marked-active' on the focused cursor overlay on a
row marked with a `romacs-list-marked' overlay, else `romacs-list-row'."
  (when (and (eq hl-line-face 'romacs-list-row)
             (overlayp (bound-and-true-p hl-line-overlay)))
    (let ((marked (seq-some (lambda (ov) (overlay-get ov 'romacs-list-marked)) (overlays-at (pos-bol)))))
      (overlay-put hl-line-overlay 'face (cond ((romacs-list-pending-p) nil) (marked 'romacs-list-row-marked-active) ('romacs-list-row))))))

(defun romacs-list--focus (&rest _)
  "Show the row at point of the selected window in `hl-line-face', in it
alone, highlighted anew when it shows the list, as no command may have
moved it there, and the row at point of each other window showing the
list in `romacs-list-row-inactive' (`romacs-list--unfocus').  A window
change function, which runs in the list's buffer."
  (dolist (overlay (list (bound-and-true-p hl-line-overlay) romacs-list--selection-ov))
    (when (overlayp overlay) (romacs-list--selected-in overlay (selected-window))))
  (when (eq (window-buffer (selected-window)) (current-buffer))
    (cond (romacs-list-multiline (romacs-list--sync-selection))
          ((bound-and-true-p hl-line-mode)
           (hl-line-highlight)
           (romacs-list--sync-cursor-face))))
  (romacs-list--unfocus (romacs-list--other-windows)))

(defun romacs-list--scrolled (window _start)
  "Move the row at point of WINDOW, unfocused, with its point: scrolling
another window (`scroll-other-window') moves it, and changes neither the
selection nor a window's buffer.  A `window-scroll-functions' hook,
which runs in WINDOW's buffer."
  (unless (eq window (selected-window))
    (with-current-buffer (window-buffer window)
      (romacs-list--unfocus (romacs-list--other-windows)))))

(provide 'romacs-list-selection)
;;; romacs-list-selection.el ends here
