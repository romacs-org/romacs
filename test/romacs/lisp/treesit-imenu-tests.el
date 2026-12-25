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

(defun treesit-imenu-tests--folds ()
  "What hiding the bodies of this buffer hides: (START . END) in order."
  (outline-show-all)
  (outline-hide-body)
  (sort (mapcar (lambda (o) (cons (overlay-start o) (overlay-end o)))
                (seq-filter (lambda (o) (eq (overlay-get o 'invisible) 'outline))
                            (overlays-in (point-min) (point-max))))
        :key #'car))

(defun treesit-imenu-tests--index (mode source)
  "The index and the outline folds of SOURCE in MODE."
  (with-temp-buffer
    (insert source)
    (funcall mode)
    (outline-minor-mode 1)
    (list (cl-labels ((plain (x) (cond ((consp x) (cons (plain (car x)) (plain (cdr x))))
                                       ((markerp x) (marker-position x))
                                       (t x))))
            (plain (treesit-simple-imenu)))
          (treesit-imenu-tests--folds))))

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

;; A mode that names no outline predicate gets one made of its Imenu settings.
;; Asking for each heading, still there for what a listing cannot say, is the
;; reference.

(defconst treesit-imenu-tests--outlines
  '((go-ts-mode "package p\n\ntype A struct {\n\tx int\n}\n\ntype I interface {\n\tM()\n}\ntype N = int\ntype D int; type B struct {\n\tz int\n}\n\nfunc f() {\n\ttype L struct {\n\t\ty int\n\t}\n}\n\nfunc (a A) M() {\n}\nvar v = 1\n" 7)
    (lua-ts-mode "local m = require \"m\"\nprint(\"x\")\nlocal v = 1\nfunction f()\n  print(1)\n  local w = 2\nend\n" 4)
    (kotlin-ts-mode "class A {\n  val x = 1\n  fun f() {\n    g()\n  }\n}\ninterface I {\n  fun h()\n}\nobject O {\n}\n" 6)
    (toml-ts-mode "a = 1\n[t]\nb = 2\n\n[[r]]\nc = 3\n" 2)
    (bash-ts-mode "x=1\nf() {\n  g() {\n    :\n  }\n}\necho\n" 2))
  "Modes, a source for each, and the number of lines with headings.
Of Lua's calls only the one of `require' is a heading, the second on its
line.  So is Go's type B.")

(defun treesit-imenu-tests--outline (mode source)
  "Headings with levels in SOURCE in MODE, then the folds each command leaves."
  (with-temp-buffer
    (insert source)
    (funcall mode)
    (outline-minor-mode 1)
    (let (levels steps)
      (push (treesit-imenu-tests--folds) steps)
      (outline-show-all)
      (outline-map-region (lambda () (push (cons (point) (funcall outline-level)) levels))
                          (point-min) (point-max))
      (dolist (heading (cons nil levels))
        (when heading (goto-char (car heading)))
        (dotimes (_ 3)
          (if heading (outline-cycle) (outline-cycle-buffer))
          (push (mapcar (lambda (o) (cons (overlay-start o) (overlay-end o)))
                        (seq-filter (lambda (o) (eq (overlay-get o 'invisible) 'outline))
                                    (overlays-in (point-min) (point-max))))
                steps)))
      (list levels steps))))

(ert-deftest treesit-imenu-settings-outline-by-one-listing ()
  "One listing finds the headings and folds that a search for each does."
  (pcase-dolist (`(,mode ,source ,count) treesit-imenu-tests--outlines)
    (ert-info ((symbol-name mode))
      (let ((listed (treesit-imenu-tests--outline mode source)))
        (should (= count (length (car listed))))
        (cl-letf (((symbol-function 'treesit--outline-headings) (lambda () t)))
          (should (equal listed (treesit-imenu-tests--outline mode source))))
        (with-temp-buffer
          (insert source)
          (funcall mode)
          (should (equal (funcall (outline--headings-function))
                         (reverse (mapcar #'car (car listed))))))))))

(ert-deftest treesit-imenu-takes-every-kind-of-predicate ()
  "A setting's predicate may be anything `treesit-induce-sparse-tree' takes."
  (with-temp-buffer
    (insert "package p\nfunc f() {}\ntype T struct{}\n")
    (go-ts-mode)
    (setq-local treesit-thing-settings '((go (made "\\`function_declaration\\'"))))
    (let ((name (lambda (_) "it")) (kind "\\`function_declaration\\'"))
      (dolist (predicate (list kind 'made (cons kind #'treesit-node-p)
                               (lambda (node) (equal (treesit-node-type node)
                                                     "function_declaration"))
                               `(or ,kind "\\`none\\'")
                               `(and ,kind ,kind)
                               `(and ,kind (not "\\`none\\'"))))
        (setq-local treesit-simple-imenu-settings `(("F" ,predicate nil ,name)))
        (should (equal (mapcar (lambda (entry) (marker-position (cdr entry)))
                               (cdr (assoc "F" (treesit-simple-imenu))))
                       '(11)))))))

(ert-deftest treesit-imenu-outline-hears-embedded-parsers ()
  "A heading of C in a string of Python stays visible."
  (with-temp-buffer
    (insert "x = \"\"\"\nint f(void) {\n  return 1;\n}\n\"\"\"\ndef g():\n  pass\n")
    (python-ts-mode)
    (setq-local treesit-range-settings
                (treesit-range-rules :embed 'c :host 'python :local t
                                     '((string_content) @c)))
    (treesit-update-ranges)
    (outline-minor-mode 1)
    ;; Both languages know this kind.
    (setq-local treesit-outline-predicate "\\`function_definition\\'"
                outline-search-function #'treesit-outline-search)
    (should (equal (mapcar #'car (treesit-imenu-tests--folds))
                   (mapcar (lambda (heading)
                             (goto-char (point-min))
                             (search-forward heading))
                           '("(void) {" "g():"))))))

(ert-deftest treesit-imenu-keeps-an-empty-node-in-its-parent ()
  "A function without a body holds an empty block, at its own end."
  (with-temp-buffer
    (insert "def f():\n")
    (let* ((root (treesit-parser-root-node (treesit-parser-create 'python)))
           (regexp "\\`\\(?:function_definition\\|block\\)\\'")
           (tree (cdr (assoc regexp (treesit--sparse-trees root (list regexp)))))
           (function (cadr tree)))
      (should (treesit--regexp-kinds 'python regexp))
      (should (equal (treesit-node-type (car function)) "function_definition"))
      (should (equal (treesit-node-type (caadr function)) "block")))))

;;; treesit-imenu-tests.el ends here
