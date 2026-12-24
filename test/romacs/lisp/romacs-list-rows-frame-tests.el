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

(provide 'romacs-list-rows-frame-tests)
;;; romacs-list-rows-frame-tests.el ends here
