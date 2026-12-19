;;; bookmark-import-tests.el --- Bookmark merge behavior  -*- lexical-binding: t -*-

(require 'ert)
(require 'bookmark)

(ert-deftest bookmark-import-preserves-order-and-fills-suffix-gaps ()
  (let* ((bookmark-watch-bookmark-file nil)
         (bookmark-alist (list (list (propertize "x" 'face 'bold)) (list "x<3>")))
         (records (mapcar #'list '("x" "x" "x<2>" "X" "x<5>" "x")))
         (original (copy-sequence records)))
    (should-not (bookmark-import-new-list records))
    (should (equal (bookmark-all-names)
                   '("x" "x<3>" "x<2>" "x<4>" "x<2><2>" "X" "x<5>" "x<6>")))
    (should (equal records original))
    (should (eq (nth 2 bookmark-alist) (car records)))
    (should-not (eq (nthcdr 2 bookmark-alist) records))))

(ert-deftest bookmark-import-into-empty-list ()
  (let ((bookmark-watch-bookmark-file nil)
        (bookmark-bookmarks-timestamp '("unused"))
        (bookmark-alist nil))
    (bookmark-import-new-list (list (list "a") (list "a")))
    (should (equal bookmark-alist '(("a") ("a<2>"))))
    (let ((record (list "a")))
      (bookmark-maybe-rename record '("a" "a<2>"))
      (should (equal record '("a<3>"))))))

;;; bookmark-import-tests.el ends here
