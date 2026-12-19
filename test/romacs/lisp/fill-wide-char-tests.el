;;; fill-wide-char-tests.el --- Wide-character paragraph filling -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)

(defun fill-wide-char-tests--fill-default (text column &optional justify)
  "Return TEXT filled by `fill-region-as-paragraph-default' at COLUMN."
  (with-temp-buffer
    (insert text)
    (setq-local fill-column column)
    (fill-region-as-paragraph-default (point-min) (point-max) justify)
    (buffer-substring-no-properties (point-min) (point-max))))

(ert-deftest fill-wide-char-tests-overshoot-mid-paragraph ()
  "A wide character overshooting `fill-column' mid-paragraph wraps (bug#3234)."
  (should (equal (fill-wide-char-tests--fill-default "あいxうえおかきくけこ" 10)
                 "あいxうえ\nおかきくけ\nこ")))

(ert-deftest fill-wide-char-tests-overshoot-at-paragraph-end ()
  "A wide character overshooting `fill-column' at paragraph end wraps (bug#82393)."
  (should (equal (fill-wide-char-tests--fill-default "ABCD我" 5)
                 "ABCD\n我"))
  (should (equal (fill-wide-char-tests--fill-default "ABCD我\n" 5)
                 "ABCD\n我\n"))
  (should (equal (fill-wide-char-tests--fill-default "ABC 我" 5)
                 "ABC\n我"))
  (should (equal (fill-wide-char-tests--fill-default "AB C 我" 6 'full)
                 "AB   C\n我")))

(ert-deftest fill-wide-char-tests-exact-fit-and-unbreakable ()
  "Exact-width and single-character lines do not break or loop."
  (should (equal (fill-wide-char-tests--fill-default "ABCD我" 6)
                 "ABCD我"))
  (should (equal (fill-wide-char-tests--fill-default "我" 1)
                 "我")))

(ert-deftest fill-wide-char-tests-fill-paragraph-and-region ()
  "Shipped callers `fill-paragraph' and `fill-region' break wide paragraph ends."
  (with-temp-buffer
    (insert "ABCD我\n")
    (goto-char (point-min))
    (setq-local fill-column 5)
    (fill-paragraph)
    (should (equal (buffer-string) "ABCD\n我\n")))
  (with-temp-buffer
    (insert "ABCD我\n\nWXYZ你\n")
    (setq-local fill-column 5)
    (fill-region (point-min) (point-max))
    (should (equal (buffer-string) "ABCD\n我\n\nWXYZ\n你\n"))))

(ert-deftest fill-wide-char-tests-subline-region-boundary ()
  "Sub-line fills break when the wide char ends at TO, not when it follows TO."
  (with-temp-buffer
    (insert "ABCD我XYZ")
    (setq-local fill-column 5)
    (fill-region-as-paragraph-default 1 6)
    (should (equal (buffer-string) "ABCD\n我XYZ")))
  (with-temp-buffer
    (insert "AB CD😀")
    (setq-local fill-column 6)
    (fill-region-as-paragraph-default 1 6)
    (should (equal (buffer-string) "AB CD😀"))))

(provide 'fill-wide-char-tests)
;;; fill-wide-char-tests.el ends here
