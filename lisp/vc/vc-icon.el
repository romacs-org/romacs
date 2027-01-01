;;; vc-icon.el --- The icons of the version control views  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Every view here takes its icons from `vc-icon', so that all show them,
;; and as what, by the same options: a glyph, the role's Unicode symbol
;; where the font is missing or unwanted, or its ASCII character; none
;; with `romacs-icons-mode' off or without `vc' in `romacs-icons-surfaces'.
;; A view that keeps its text says with `vc-icon-watch' how to draw it again
;; when those options change.

;;; Code:

(require 'romacs-icons-roles)

(defun vc-icon (role &optional face)
  "The icon of ROLE, or nil, in FACE; nil while the vc views show none.
Beside bold words it is not bold: the font has one weight, and a worktree's
two folders would run together.  The weight is apart from FACE, as a header
line draws a list in its first named face alone: there, FACE must not be bold."
  (when-let* (((and role (romacs-icons-show-p 'vc))) (icon (romacs-icon role face)))
    (if face (propertize icon 'face `((:weight normal) ,face romacs-icon)) icon)))

(defun vc-icon-space (role &optional face)
  "The icon of ROLE in FACE as a column of the vc views (`romacs-icons-cell'),
or the empty string for no ROLE."
  (if role (romacs-icons-cell (vc-icon role face) 'vc) ""))

(defun vc-icon-mark (role mark face)
  "ROLE's icon, or the text MARK where it has none, in FACE.
An icon among glyphs, wider than its column, takes a space after it."
  (if-let* ((icon (vc-icon role face))) (concat icon (and (romacs-icons-p 'vc) " "))
    (propertize mark 'face face)))

;;;; Views open while the options change

(defvar-local vc-icon--redraw nil "The function drawing this view again as icons show now, or nil.")
(defvar-local vc-icon--stale nil "Whether icons changed since this view, in no window, was drawn.")

(defun vc-icon-watch (redraw)
  "Have REDRAW, called without arguments, draw this view again once icons change.
It draws from what the view has read, and keeps folds, point and a narrowing.
A view in no window is drawn when one shows it."
  (setq vc-icon--redraw redraw)
  (add-hook 'window-buffer-change-functions #'vc-icon--shown nil t))

(defun vc-icon--shown (window)
  "WINDOW shows another buffer: draw it again if icons changed meanwhile."
  (with-current-buffer (window-buffer window)
    (when vc-icon--stale
      (setq vc-icon--stale nil)
      (funcall vc-icon--redraw))))

(defun vc-icon--changed ()
  "Have every view that follows icons drawn again, those in a window now."
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'vc-icon--redraw buffer)
      (with-current-buffer buffer
        (setq vc-icon--stale t)
        (when-let* ((window (get-buffer-window buffer t))) (vc-icon--shown window))))))

(add-hook 'romacs-icons-refresh-hook #'vc-icon--changed)

(provide 'vc-icon)
;;; vc-icon.el ends here
