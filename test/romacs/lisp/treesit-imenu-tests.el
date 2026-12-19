;;; treesit-imenu-tests.el --- Multi-parser Imenu indexes  -*- lexical-binding: t -*-

(require 'ert)
(require 'treesit)

(ert-deftest treesit-imenu-stable-interleaved-groups-and-leaves ()
  (with-temp-buffer
    (let* ((marker (point-marker))
           (leaf (cons "main" marker))
           (functions (list "Function" (cons "a" marker)))
           (entries (list functions leaf (list "Class" 'c1)
                          (list (propertize "Function" 'face 'bold)
                                (cons "b" marker) (cons "c" marker))
                          (list "Class" 'c2) (list "Function" (cons "d" marker))))
           (result (treesit--imenu-merge-entries entries)))
      (should (eq functions (car result)))
      (should (eq leaf (cadr result)))
      (should (equal (mapcar #'car result) '("Function" "main" "Class")))
      (should (equal (mapcar #'car (cdar result)) '("a" "b" "c" "d")))
      (should (equal (nth 2 result) '("Class" c1 c2))))))

(ert-deftest treesit-imenu-empty-submenus ()
  (should-not (treesit--imenu-merge-entries nil))
  (should (equal (treesit--imenu-merge-entries
                  (copy-tree '(("A") ("A" a) ("A") ("A" b))))
                 '(("A") ("A" a b)))))

;;; treesit-imenu-tests.el ends here
