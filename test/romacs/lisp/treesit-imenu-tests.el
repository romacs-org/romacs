;;; treesit-imenu-tests.el --- Multi-parser Imenu indexes  -*- lexical-binding: t -*-

(require 'cl-lib)
(require 'ert)
(require 'outline)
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

;; One query stands in for a walk of the tree for each category.  The walk,
;; still there for what a query cannot say, is the reference.

(defconst treesit-imenu-tests--sources
  '((go-ts-mode . "package p\n\ntype A struct{ x int }\ntype I interface{ M() }\nfunc f() {\n\tg := func() { type L struct{} }\n}\nfunc (a A) M() {}\nvar v = 1\n")
    (typescript-ts-mode . "class A { m() { const f = () => 1; } }\ninterface I { x: number }\nenum E { a }\nfunction o() {\n  function i() { class Z {} }\n}\nconst c = 1;\n")
    (rust-ts-mode . "mod m {\n  struct S;\n  impl S {\n    fn a() {\n      fn b() {}\n    }\n  }\n}\nenum E { A }\nfn z() {}\n// c\n\nfn y() {\n}\n")
    (rust-ts-mode . "fn z() {\n}\nfn y() {} fn x() {}\n"))
  "Sources with definitions in one another and side by side.")

(defun treesit-imenu-tests--index (mode source)
  "The index and the outline folds of SOURCE in MODE."
  (with-temp-buffer
    (insert source)
    (funcall mode)
    (outline-minor-mode 1)
    (outline-hide-body)
    (list (cl-labels ((plain (x) (cond ((consp x) (cons (plain (car x)) (plain (cdr x))))
                                       ((markerp x) (marker-position x))
                                       (t x))))
            (plain (treesit-simple-imenu)))
          (sort (mapcar (lambda (o) (cons (overlay-start o) (overlay-end o)))
                        (seq-filter (lambda (o) (eq (overlay-get o 'invisible) 'outline))
                                    (overlays-in (point-min) (point-max))))
                :key #'car))))

(ert-deftest treesit-imenu-query-finds-what-the-walk-finds ()
  "Both give the same entries, nesting and folds."
  (pcase-dolist (`(,mode . ,source) treesit-imenu-tests--sources)
    (let ((query (treesit-imenu-tests--index mode source)))
      (should (car query))
      (should (cadr query))
      (cl-letf (((symbol-function 'treesit--regexp-kinds) #'ignore))
        (should (equal query (treesit-imenu-tests--index mode source)))))))

(ert-deftest treesit-imenu-regexps-a-query-cannot-stand-in-for ()
  "A regexp counts as words only when it matches nothing else."
  (should (equal (treesit--regexp-words (rx bos (or "ab" "cd") "_e" eos))
                 '("ab_e" "cd_e")))
  (should (equal (treesit--regexp-words "\\`\\(?:f\\(?:oo\\|un\\)\\|nil\\)\\'")
                 '("foo" "fun" "nil")))
  (dolist (regexp '("foo" "\\`foo" "\\`a.\\'" "\\`a\\|b\\'"
                    "\\`\\(?:a\\)\\|\\(?:b\\)\\'" "\\`\\(?:a\\)?\\'"))
    (should-not (treesit--regexp-words regexp)))
  ;; "type" is a node of Python and a token too, which a regexp finds and a
  ;; node pattern does not.
  (should (equal (treesit--regexp-kinds 'go "^type_spec$") '(type_spec)))
  (should-not (treesit--regexp-kinds 'python "^type$")))

(ert-deftest treesit-imenu-makes-no-walk-where-a-query-does ()
  "Go's index and Rust's folds come from the query."
  (cl-letf (((symbol-function 'treesit-induce-sparse-tree)
             (lambda (&rest _) (error "Walked")))
            ((symbol-function 'treesit-navigate-thing)
             (lambda (&rest _) (error "Searched"))))
    (with-temp-buffer
      (insert (alist-get 'go-ts-mode treesit-imenu-tests--sources))
      (go-ts-mode)
      (should (treesit-simple-imenu)))
    (with-temp-buffer
      (insert (alist-get 'rust-ts-mode treesit-imenu-tests--sources))
      (rust-ts-mode)
      (should (equal (seq-take (funcall (outline--headings-function)) 3)
                     '(1 9 21))))))

;;; treesit-imenu-tests.el ends here
