;;; romacs-list-rows-frame-tests.el --- A list of rows' selection, head and foot  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a list of a source's rows shows beside the rows: the box behind the
;; selected one, and the text before the first and after the last.

;;; Code:

(require 'ert)
(require 'romacs-list-rows-tests)

(ert-deftest romacs-list-rows-a-selected-row-is-one-line ()
  "In a multi-line list too, where a row was itself and the one after."
  (romacs-list-rows-tests--with (romacs-rows-sequence (romacs-list-rows-tests--rows 9))
    (setq-local romacs-list-multiline t)
    (dolist (id '(0 4 8))
      (let ((at (romacs-list-goto id)))
        (romacs-list-highlight)
        (dolist (bounds (list (romacs-list-row-bounds)
                              (cons (overlay-start romacs-list--selection-ov) (overlay-end romacs-list--selection-ov))))
          (should (equal bounds (cons at (pos-bol 2)))))))))

;;; A box inside a row, drawn on the selected row's

(defun romacs-list-rows-frame-tests--drawn (window id)
  "The `romacs-block' WINDOW shows at the word \"kind\" of the row ID, as the
overlays there have it, or nil."
  (let ((at (save-excursion (goto-char (romacs-list--find id)) (search-forward "kind") (match-beginning 0))))
    (cdar (sort (cl-loop for ov in (overlays-at at)
                         when (and (eq (overlay-get ov 'window) window) (overlay-get ov 'romacs-block))
                         collect (cons (overlay-get ov 'priority) (overlay-get ov 'romacs-block)))
                (lambda (a b) (> (car a) (car b)))))))

(ert-deftest romacs-list-rows-a-box-in-the-selected-row-stays-in-each-window ()
  "The row's box would hide it; only the windows on the row draw it anew."
  (let ((rows (romacs-list-rows-tests--rows 9)) (row '(romacs-block :id row)) (own '(romacs-block :id own)))
    (cl-loop for at from 0 below 9
             do (aset (aref rows at) 2 (propertize "kind" 'romacs-block '(romacs-block :id plain) 'romacs-list-selected own)))
    (romacs-list-rows-tests--with (romacs-rows-sequence rows)
      (setq-local romacs-list-multiline t romacs-list-selection-box (lambda (_) row))
      (let ((one (selected-window)) (two (split-window-below)))
        (romacs-list-goto 3)
        (set-window-point one (point))
        (set-window-point two (romacs-list--find 6))
        (romacs-list-highlight)
        (dolist (case `((,one 3 6) (,two 6 3)))
          (should (equal (romacs-list-rows-frame-tests--drawn (car case) (cadr case)) (list row own)))
          (should-not (romacs-list-rows-frame-tests--drawn (car case) (caddr case))))
        ;; Moved, and with one window left, none is left behind.
        (romacs-list-goto 4)
        (delete-window two)
        (romacs-list-highlight)
        (should (equal (romacs-list-rows-frame-tests--drawn one 4) (list row own)))
        (should (= 2 (length (seq-filter (lambda (ov) (overlay-get ov 'romacs-block)) (overlays-in (point-min) (point-max))))))))))

(provide 'romacs-list-rows-frame-tests)
;;; romacs-list-rows-frame-tests.el ends here
