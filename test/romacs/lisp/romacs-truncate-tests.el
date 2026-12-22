;;; romacs-truncate-tests.el --- Text kept within its width -*- lexical-binding: t; -*-
(require 'ert)
(require 'romacs-truncate)
(require 'romacs-attach)
(require 'romacs-layer)

(defconst romacs-truncate-tests--long "abcdefghijklmnop.txt")

(ert-deftest romacs-truncate-never-passes-its-width ()
  (let ((truncate-string-ellipsis "..."))
    (dotimes (width 12)
      (should (<= (string-width (romacs-truncate romacs-truncate-tests--long width)) width)))))

(ert-deftest romacs-truncate-keeps-the-ellipsis-only-with-room-for-text ()
  (let ((truncate-string-ellipsis "..."))
    (should (equal (romacs-truncate "abcdefgh" 2) "ab"))
    (should (equal (romacs-truncate "abcdefgh" 3) "abc"))
    (should (equal (romacs-truncate "abcdefgh" 4) "a..."))
    (should (equal (romacs-truncate "abc" 8) "abc"))
    (should (equal (romacs-truncate "abc" -1) ""))
    (should (equal (romacs-truncate "abc" 5 ?\s) "abc  "))))

(ert-deftest romacs-truncate-a-chip-s-name-fits-its-width ()
  (let ((truncate-string-ellipsis "..."))
    (dotimes (width 24)
      (should (<= (string-width (romacs-truncate-middle "abcdef.txt" width)) width))
      (should (<= (string-width (romacs-truncate-middle romacs-truncate-tests--long width)) width)))
    (should (equal (romacs-truncate-middle romacs-truncate-tests--long 14) "abcd...nop.txt"))))

(ert-deftest romacs-truncate-a-toast-stays-within-its-columns ()
  (let ((truncate-string-ellipsis "...") (romacs-layer-toast-lines 1))
    (dolist (columns '(2 4 5 8 12 30))
      (dolist (row (split-string (romacs-layer--toast-text "Wrote /long/file.txt\nsecond\nthird" columns) "\n"))
        (should (<= (string-width row) columns))))))

(ert-deftest romacs-truncate-a-toast-hangs-under-its-text ()
  (let ((romacs-layer-toast-lines 3) (line (propertize "! one two three" 'wrap-prefix "  ")))
    (should (equal "! one two three" (romacs-layer--toast-text line 15)))
    (should (equal "! one two\n  three" (romacs-layer--toast-text line 9)))
    (should (equal "! one\n  two\n  three" (romacs-layer--toast-text line 7)))
    (should (equal "! one two\nthree" (romacs-layer--toast-text (substring-no-properties line) 10)))))

(ert-deftest romacs-truncate-toast-shortens-the-first-widest-path ()
  (let ((truncate-string-ellipsis "..."))
    (dolist (pair '(("a /long/dir/a /long/dir/b" "a /.../a /long/dir/b")
                    ("a /short/a /long/dir/b" "a /short/a /.../b")
                    ("a (/long/dir/b" "a (/.../b")))
      (should (equal (romacs-layer--toast-rows (car pair) (- (length (car pair)) 3))
                     (cdr pair))))))

(provide 'romacs-truncate-tests)
;;; romacs-truncate-tests.el ends here
