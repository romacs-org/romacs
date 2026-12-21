;;; romacs-lint-callback-tests.el --- Mapping callbacks -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'romacs-lint-snippet)

(defun romacs-lint-callback-tests--findings (code)
  "Return only callback advisories in CODE."
  (cl-loop for item across (plist-get (romacs-lint-code code) :findings)
           when (equal (plist-get item :rule) "callback-arity") collect item))

(ert-deftest romacs-lint-callback-mapping ()
  (dolist (code '("(mapcar #'cons '(1 2))"
                  "(mapc 'cons xs)"
                  "(mapcan (lambda () nil) xs)"
                  "(mapconcat #'(lambda (x y) x) xs sep)"
                  "(maphash #'identity table)"
                  "(mapatoms #'cons)"
                  "(seq-filter #'cons xs)"
                  "(seq-map-indexed #'identity xs)"
                  "(seq-reduce #'identity xs nil)"
                  "(seq-mapn #'identity xs ys)"
                  "(cl-mapcar #'identity xs ys)"))
    (ert-info (code)
      (should (= 1 (length (romacs-lint-callback-tests--findings code)))))))

(ert-deftest romacs-lint-callback-source ()
  (let* ((code "(defun pkg-pair (x y) (cons x y))\n(defun pkg-map (xs) (mapcar #'pkg-pair xs))")
         (item (car (romacs-lint-callback-tests--findings code)))
         (file (romacs-lint-modules-source-findings (car (romacs-lint-modules-read code)))))
    (should (equal "hint" (plist-get item :level)))
    (should (equal "pkg-pair" (plist-get item :symbol)))
    (should (= 2 (plist-get item :line)))
    (should (string-match-p "mapcar.*1.*pkg-pair.*2" (plist-get item :message)))
    (should (equal file (list (list 2 'hint (concat "[callback-arity] " (plist-get item :message))))))))

(ert-deftest romacs-lint-callback-context ()
  (let* ((report (romacs-lint-sources
                  '(("use.el" . "(mapcar #'pkg-pair xs)\n(mapcar #'pkg-pair ys)"))
                  '(("api.el" . "(cl-defun pkg-pair (x y &optional z) (list x y z))"))))
         (items (plist-get report :findings)))
    (should (= (length items) 1))
    (should (equal "callback-arity" (plist-get (aref items 0) :rule)))
    (should (equal [1 2] (plist-get (aref items 0) :lines)))
    (should (string-match-p "2 to 3" (plist-get (aref items 0) :message)))))

(ert-deftest romacs-lint-callback-partial ()
  (let* ((code "(mapcar (apply-partially #'identity 7) xs)")
         (item (car (romacs-lint-callback-tests--findings code))))
    (should (equal "identity" (plist-get item :symbol)))
    (should (string-match-p "mapcar.*1.*1.*identity.*1" (plist-get item :message))))
  (should (romacs-lint-callback-tests--findings
           "(mapcar (apply-partially (apply-partially #'cons a) b) xs)")))

(ert-deftest romacs-lint-callback-compatible ()
  (dolist (code '("(mapcar #'car xs)"
                  "(mapcar #'list xs)"
                  "(mapcar (lambda (&optional x) x) xs)"
                  "(maphash (lambda (k &rest values) k) table)"
                  "(mapcar (apply-partially #'cons key) xs)"
                  "(mapcar (apply-partially #'nth 2) actions)"
                  "(mapcar (apply-partially #'substring 1) xs)"
                  "(maphash #'cons table)"
                  "(cl-mapcar #'cons xs ys)"
                  "(seq-mapn #'cons xs ys)"
                  "(defun cons (x) x) (mapcar #'cons xs)"))
    (ert-info (code)
      (should-not (romacs-lint-callback-tests--findings code)))))

(ert-deftest romacs-lint-callback-uncertain ()
  (dolist (code '("'(mapcar #'cons xs)"
                  "(mapcar cons xs)"
                  "(mapcar (if flag #'cons #'car) xs)"
                  "(mapcar #'when xs)"
                  "(when (fboundp 'pkg-unknown) (mapcar #'pkg-unknown xs))"
                  "(defmacro pkg-body (x) nil) (pkg-body (mapcar #'cons xs))"
                  "(defmacro pkg-macro (a b) nil) (mapcar #'pkg-macro xs)"
                  "(defun mapcar (fn xs) nil) (mapcar #'cons xs)"
                  "(defun apply-partially (&rest args) #'car) (mapcar (apply-partially #'car x) xs)"
                  "(cl-defun cons (&key x) x) (mapcar #'cons xs)"
                  "(mapcar #'cons xs ys)"
                  "(mapcar (apply-partially fn x y) xs)"
                  "(mapcar '(apply-partially #'identity 7) xs)"
                  "(mapcar (apply-partially #'identity . args) xs)"
                  "(cl-mapcar #'identity xs [])"
                  "(mapcar #'cons nil)"))
    (ert-info (code)
      (should-not (romacs-lint-callback-tests--findings code)))))

(provide 'romacs-lint-callback-tests)
;;; romacs-lint-callback-tests.el ends here
