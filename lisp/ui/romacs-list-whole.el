;;; romacs-list-whole.el --- Scroll a list by whole rows  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A list whose rows take several lines, scrolled by lines, starts in the
;; middle of a row.  A mode of such a list calls `romacs-list-show-whole'
;; once it moved point: its window then starts at a row, and shows the one
;; at point whole, under its heading and with what comes next.

;;; Code:
(require 'romacs-list)

(defun romacs-list-whole--top (position)
  "Where the row at POSITION starts, or the heading right before it: a row
that motion does not stop on."
  (save-excursion
    (goto-char (car (romacs-list-row-bounds position)))
    (let ((top (point)))
      (when (and (not (bobp)) (progn (forward-line -1) (romacs-list-row)) (not (romacs-list--stop-p)))
        (setq top (car (romacs-list-row-bounds))))
      top)))

(defun romacs-list-whole--end (position ahead)
  "The end of the last of the AHEAD rows after the one at POSITION."
  (let ((end (cdr (romacs-list-row-bounds position))))
    (dotimes (_ ahead end)
      (when-let* ((next (and (< end (point-max)) (romacs-list-row-bounds end)))) (setq end (cdr next))))))

(defun romacs-list-show-whole (&optional ahead)
  "Scroll the selected window by whole rows until the row at point shows
with AHEAD more after it, one by default."
  (when (and (eq (window-buffer) (current-buffer)) (romacs-list-row))
    (let* ((top (romacs-list-whole--top (point))) (end (romacs-list-whole--end (point) (or ahead 1)))
           (was (window-start)) (bounds (romacs-list-row-bounds was))
           (start (min top (if bounds (car bounds) was))))
      (unless (= start was) (set-window-start nil start t))
      (while (and (< start top) (not (pos-visible-in-window-p (1- end))))
        (setq start (min top (cdr (or (romacs-list-row-bounds start)
                                      (cons nil (save-excursion (goto-char start) (forward-line 1) (point)))))))
        (set-window-start nil start t)))))

(provide 'romacs-list-whole)
;;; romacs-list-whole.el ends here
