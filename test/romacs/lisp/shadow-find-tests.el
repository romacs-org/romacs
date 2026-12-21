;;; shadow-find-tests.el --- load-path-shadows-find answers as GNU's list walk -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; `load-path-shadows-find' indexes directories and names in hash tables.
;; These cases pin what GNU's list walk answers: pair order, first-seen
;; spelling, same-directory suffixes, redundant directories, and
;; case-insensitive lookups that find the most recent case-folded match.

(require 'ert)
(require 'cl-lib)
(require 'shadow)

(defun shadow-find-tests--tree (spec)
  "Make directories from SPEC, a list of (DIR FILE...); return the root.
Each FILE is created empty under DIR."
  (let ((root (file-name-as-directory (file-truename (make-temp-file "shadow-find" t)))))
    (pcase-dolist (`(,dir . ,files) spec)
      (make-directory (expand-file-name dir root) t)
      (dolist (file files)
        (let ((file-name-handler-alist nil))
          (write-region "" nil (expand-file-name file (expand-file-name dir root)) nil 'silent))))
    root))

(defmacro shadow-find-tests--with-tree (root spec &rest body)
  "Bind ROOT to a tree made from SPEC around BODY, then delete it."
  (declare (indent 2))
  `(let ((,root (shadow-find-tests--tree ,spec)))
     (unwind-protect (progn ,@body)
       (delete-directory ,root t))))

(defun shadow-find-tests--find (root dirs &optional insensitive)
  "Shadows of DIRS under ROOT; dirs named in INSENSITIVE fold case."
  (cl-letf (((symbol-function 'file-name-case-insensitive-p)
             (lambda (f) (and (member (file-name-nondirectory (directory-file-name f))
                                      insensitive)
                              t))))
    (load-path-shadows-find (mapcar (lambda (d) (expand-file-name d root)) dirs))))

(defun shadow-find-tests--paths (root names)
  "NAMES, each DIR/FILE, under ROOT."
  (mapcar (lambda (n) (expand-file-name n root)) names))

(ert-deftest shadow-find-pairs-in-order ()
  "Each later copy pairs with the first one, in directory order.
Names within one directory come unsorted, so each later one holds one copy."
  (shadow-find-tests--with-tree root '(("d1" "a.el" "b.elc") ("d2" "a.el") ("d3" "b.el" "c.el")
                                       ("d4" "a.el"))
    (should (equal (shadow-find-tests--find root '("d1" "d2" "d3" "d4"))
                   (shadow-find-tests--paths root '("d1/a" "d2/a" "d1/b" "d3/b" "d1/a" "d4/a"))))))

(ert-deftest shadow-find-same-dir-suffixes ()
  "Suffix variants in one directory and the ignored names never shadow."
  (shadow-find-tests--with-tree root '(("d1" "x.el" "x.elc" "x.el.gz" "subdirs.el" "leim-list.el")
                                       ("d2" "subdirs.el" "leim-list.el" "y.el"))
    (should-not (shadow-find-tests--find root '("d1" "d2")))))

(ert-deftest shadow-find-redundant-dirs ()
  "A repeated or linked directory is scanned once, and said so interactively."
  (shadow-find-tests--with-tree root '(("d1" "a.el") ("d2" "a.el"))
    (make-symbolic-link (expand-file-name "d1" root) (expand-file-name "l1" root))
    (let ((noninteractive nil) said)
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) said))))
        (should (equal (shadow-find-tests--find root '("d1" "l1" "d2" "d1"))
                       (shadow-find-tests--paths root '("d1/a" "d2/a")))))
      (should (equal (seq-filter (lambda (s) (string-prefix-p "Ignoring" s)) (nreverse said))
                     (list (concat "Ignoring redundant directory " (expand-file-name "l1" root))
                           (concat "Ignoring redundant directory " (expand-file-name "d1" root))))))))

(ert-deftest shadow-find-case-folds-to-latest ()
  "A case-insensitive directory matches the most recent folded spelling.
A case-sensitive one matches only its exact spelling."
  (shadow-find-tests--with-tree root '(("s1" "foo.el") ("s2" "FOO.el") ("i3" "Foo.el") ("s4" "Foo.el"))
    (should (equal (shadow-find-tests--find root '("s1" "s2" "i3" "s4") '("i3"))
                   (shadow-find-tests--paths root '("s2/FOO" "i3/Foo"))))
    (should (equal (shadow-find-tests--find root '("s1" "s2" "i3" "s4"))
                   (shadow-find-tests--paths root '("i3/Foo" "s4/Foo"))))))

(ert-deftest shadow-find-case-insensitive-dir-both-spellings ()
  "Both spellings in one case-insensitive directory shadow the first copy."
  (shadow-find-tests--with-tree root '(("s1" "foo.el") ("i2" "foo.el" "FOO.el"))
    (skip-unless (= 2 (length (directory-files (expand-file-name "i2" root) nil "\\.el\\'"))))
    (let ((found (shadow-find-tests--find root '("s1" "i2") '("i2"))))
      (should (member (shadow-find-tests--paths root '("s1/foo" "i2/FOO" "s1/foo" "i2/foo"))
                      (list found (append (last found 2) (butlast found 2))))))))

(ert-deftest shadow-find-case-fold-non-ascii ()
  "Non-ASCII names fold exactly as `string-equal-ignore-case' compares."
  (pcase-dolist (`(,a ,b) '(("é" "É") ("straße" "STRASSE") ("ı" "I") ("ſ" "S") ("µ" "Μ")))
    (shadow-find-tests--with-tree root `(("s1" ,(concat a ".el")) ("i2" ,(concat b ".el")))
      (should (equal (shadow-find-tests--find root '("s1" "i2") '("i2"))
                     (and (string-equal-ignore-case a b)
                          (shadow-find-tests--paths root (list (concat "s1/" a) (concat "i2/" b)))))))))

(ert-deftest shadow-find-fold-key-agrees ()
  "Two names share a fold key exactly when `string-equal-ignore-case' holds."
  (pcase-dolist (`(,a ,b) '(("abc" "ABC") ("abc" "abd") ("é" "É") ("ß" "SS") ("ı" "I")
                            ("ſ" "s") ("µ" "μ") ("ǅ" "Ǆ") ("ǅ" "ǆ") ("ab" "abc")))
    (should (eq (equal (load-path-shadows--fold a) (load-path-shadows--fold b))
                (string-equal-ignore-case a b)))))

;;; shadow-find-tests.el ends here
