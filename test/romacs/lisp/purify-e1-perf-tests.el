;;; purify-e1-perf-tests.el --- Regression tests for purify/e1 optimizations -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'package)
(require 'proced)
(require 'apropos)
(require 'info)
(require 'romacs-help)
(require 'romacs-completion-candidates)
(require 'romacs-fzf)
(require 'romacs-help-completion)

;;;; S10-1: package--dependencies

(ert-deftest purify-e1-package-precedence-and-lazy-archive ()
  "Installed > builtin > archive precedence; archive stays unloaded when unused."
  (let* ((inst-a (package-desc-create :name 'pe1-a :version '(1 0) :reqs '((pe1-b (1 0)))))
         (buil-a (package-desc-create :name 'pe1-a :version '(2 0) :reqs '((pe1-wrong (1 0)))))
         (buil-b (package-desc-create :name 'pe1-b :version '(1 0) :reqs nil))
         (arch-b (package-desc-create :name 'pe1-b :version '(2 0) :reqs '((pe1-wrong2 (1 0)))))
         (package-alist (list (list 'pe1-a inst-a)))
         (package--builtin-alist (list (list 'pe1-a buil-a) (list 'pe1-b buil-b)))
         (package-archive-contents nil)
         (archive-loaded 0))
    (cl-letf (((symbol-function 'package-read-all-archive-contents)
               (lambda ()
                 (setq archive-loaded (1+ archive-loaded))
                 (setq package-archive-contents (list (list 'pe1-b arch-b))))))
      (should (equal (package--dependencies 'pe1-a) '((pe1-b (1 0)))))
      (should (= archive-loaded 0)))))

(ert-deftest purify-e1-package-distinct-descriptors-by-version-pred ()
  "Different version requirements selecting distinct descriptors keep both subgraphs."
  (let* ((root (package-desc-create :name 'pe1-root :version '(1 0)
                                    :reqs '((pe1-left (1 0)) (pe1-right (1 0)))))
         (left (package-desc-create :name 'pe1-left :version '(1 0)
                                    :reqs '((pe1-shared (1 0)))))
         (right (package-desc-create :name 'pe1-right :version '(1 0)
                                     :reqs '((pe1-shared (2 0)))))
         (shared-1 (package-desc-create :name 'pe1-shared :version '(1 0)
                                        :reqs '((pe1-only-v1 (1 0)))))
         (shared-2 (package-desc-create :name 'pe1-shared :version '(2 0)
                                        :reqs '((pe1-only-v2 (1 0)))))
         (only-v1 (package-desc-create :name 'pe1-only-v1 :version '(1 0)))
         (only-v2 (package-desc-create :name 'pe1-only-v2 :version '(1 0)))
         (package-alist (list (list 'pe1-root root)
                              (list 'pe1-left left)
                              (list 'pe1-right right)
                              (list 'pe1-shared shared-1)))
         (package--builtin-alist nil)
         (package-archive-contents (list (list 'pe1-shared shared-2)
                                         (list 'pe1-only-v1 only-v1)
                                         (list 'pe1-only-v2 only-v2)))
         (deps (package--dependencies 'pe1-root)))
    (should (equal (assoc 'pe1-shared deps) '(pe1-shared (2 0))))
    (should (assoc 'pe1-only-v1 deps))
    (should (assoc 'pe1-only-v2 deps))))

(ert-deftest purify-e1-package-diamond-order-multi-root-and-missing ()
  "Diamond preserves exact output order, max versions, multiple roots and missing deps."
  (let* ((a (package-desc-create :name 'pe1-a :version '(1 0)
                                 :reqs '((pe1-b (1 0)) (pe1-c (1 0)))))
         (b (package-desc-create :name 'pe1-b :version '(1 0)
                                 :reqs '((pe1-d (1 0)) (pe1-e (1 0)))))
         (c (package-desc-create :name 'pe1-c :version '(1 0)
                                 :reqs '((pe1-d (2 0)) (pe1-f (1 0)))))
         (d (package-desc-create :name 'pe1-d :version '(2 0)
                                 :reqs '((pe1-g (1 0)) (emacs (29 1)) (pe1-missing (1 2)))))
         (e (package-desc-create :name 'pe1-e :version '(1 0)))
         (f (package-desc-create :name 'pe1-f :version '(1 0)))
         (g (package-desc-create :name 'pe1-g :version '(1 0)))
         (r2 (package-desc-create :name 'pe1-r2 :version '(1 0)
                                  :reqs '((pe1-d (3 0)) (pe1-missing (1 5)))))
         (package-alist (list (list 'pe1-a a) (list 'pe1-b b) (list 'pe1-c c)
                              (list 'pe1-d d) (list 'pe1-e e) (list 'pe1-f f)
                              (list 'pe1-g g) (list 'pe1-r2 r2)))
         (package--builtin-alist nil)
         (package-archive-contents nil))
    ;; Base `delete-dups' + `seq-group-by' orders names by last unique
    ;; `(name vlist)' occurrence, so `pe1-d' (seen with (2 0) then (1 0)) is last.
    (should (equal (package--dependencies 'pe1-a)
                   '((pe1-c (1 0))
                     (pe1-f (1 0))
                     (pe1-missing (1 2))
                     (emacs (29 1))
                     (pe1-g (1 0))
                     (pe1-b (1 0))
                     (pe1-e (1 0))
                     (pe1-d (2 0)))))
    ;; Multiple roots preserve second root and merge versions across roots.
    (let ((multi (package--dependencies '(pe1-a pe1-r2))))
      (should (equal multi
                     '((pe1-c (1 0))
                       (pe1-f (1 0))
                       (emacs (29 1))
                       (pe1-g (1 0))
                       (pe1-b (1 0))
                       (pe1-e (1 0))
                       (pe1-r2 ())
                       (pe1-missing (1 5))
                       (pe1-d (3 0))))))))

(ert-deftest purify-e1-package-order-matches-base-nov-and-large-hash-merge ()
  "Both small and hash (>16) merge paths match base `delete-dups'+`seq-group-by' order."
  ;; Reproduces the `nov' -> (esxml, emacs 25.1) / esxml -> (emacs 24.4, cl-lib) order.
  (let* ((nov (package-desc-create :name 'pe1-nov :version '(1 0)
                                   :reqs '((pe1-esxml (0 3 6)) (emacs (25 1)))))
         (esxml (package-desc-create :name 'pe1-esxml :version '(0 3 6)
                                     :reqs '((emacs (24 4)) (pe1-cl-lib (0 5)))))
         (cl-lib (package-desc-create :name 'pe1-cl-lib :version '(0 5)))
         (package-alist (list (list 'pe1-nov nov)
                              (list 'pe1-esxml esxml)
                              (list 'pe1-cl-lib cl-lib)))
         (package--builtin-alist nil)
         (package-archive-contents nil))
    (should (equal (package--dependencies 'pe1-nov)
                   '((pe1-esxml (0 3 6))
                     (pe1-cl-lib (0 5))
                     (emacs (25 1))))))
  ;; Over 16 entries exercises `package--merge-dependencies-hash' and matches base exactly.
  (let* ((entries (append
                   (cl-loop for i from 1 to 20
                            collect (list (intern (format "pe1-dep-%d" i)) (list 1 i)))
                   '((pe1-dep-3 (1 3))
                     (pe1-dep-5 (2 0))
                     (pe1-dep-2 (0 5))
                     (pe1-dep-1 (1 1 0)))))
         (expected
          (mapcar (lambda (ent)
                    (list (car ent)
                          (seq-reduce (lambda (acc vlist)
                                        (if (version-list-< acc vlist) vlist acc))
                                      (mapcar #'cadr (cdr ent)) '())))
                  (seq-group-by #'car (delete-dups (copy-sequence entries))))))
    (should (equal (package--merge-dependencies (copy-sequence entries)) expected))))

(ert-deftest purify-e1-package-refresh-reuses-index-and-shallow-avoids-hash ()
  "Refresh builds each source hash at most once; shallow standalone avoids hashing."
  (let* ((leaf (package-desc-create :name 'pe1-leaf :version '(1 0) :summary "leaf"))
         (pkgs (cons (list 'pe1-leaf leaf)
                     (cl-loop for i from 1 to 90
                              for sym = (intern (format "pe1-ref-%d" i))
                              collect (list sym (package-desc-create
                                                 :name sym :version '(1 0)
                                                 :reqs '((pe1-leaf (1 0)))
                                                 :summary "pkg")))))
         (package-alist nil)
         (package--builtins nil)
         (package--builtin-alist nil)
         (package-archive-contents pkgs)
         (package--old-archive-priorities package-archive-priorities)
         (package--compatibility-table nil)
         (package-menu--hide-packages t)
         (package-hidden-regexps nil)
         (package-load-list '(all))
         (index-builds 0))
    (package--build-compatibility-table)
    (let ((orig-index (symbol-function 'package--index-alist)))
      (cl-letf (((symbol-function 'package--index-alist)
                 (lambda (alist)
                   (setq index-builds (1+ index-builds))
                   (funcall orig-index alist))))
        ;; Shallow standalone walk does not eagerly hash the archive.
        (should (equal (package--dependencies 'pe1-ref-1) '((pe1-leaf (1 0)))))
        (should (= index-builds 0))
        ;; Full refresh over 91 packages builds the archive hash exactly once.
        (with-temp-buffer
          (package-menu-mode)
          (package-menu--refresh)
          (should (= (length tabulated-list-entries) 91))
          (should (= index-builds 1)))
        ;; Reloading `package-archive-contents' invalidates the cached archive slot.
        (let* ((package--descriptor-index (vector nil nil nil))
               (v2 (package-desc-create :name 'pe1-leaf :version '(2 0) :summary "v2")))
          (should (eq (package-get-descriptor 'pe1-leaf 'archive) leaf))
          (setq package-archive-contents (list (list 'pe1-leaf v2)))
          (should (eq (package-get-descriptor 'pe1-leaf 'archive) v2)))))))

(ert-deftest purify-e1-package-cycles-preserve-higher-version-edges ()
  "Cycles terminate and do not drop version requirements via visited caching."
  (let* ((r (package-desc-create :name 'pe1-r :version '(1 0)
                                 :reqs '((pe1-y (1 0)) (pe1-x (1 0)))))
         (x (package-desc-create :name 'pe1-x :version '(1 0)
                                 :reqs '((pe1-y (3 0)))))
         (y (package-desc-create :name 'pe1-y :version '(3 0)
                                 :reqs '((pe1-z (1 0)))))
         (z (package-desc-create :name 'pe1-z :version '(1 0)
                                 :reqs '((pe1-x (1 0)))))
         (package-alist (list (list 'pe1-r r) (list 'pe1-x x)
                              (list 'pe1-y y) (list 'pe1-z z)))
         (package--builtin-alist nil)
         (package-archive-contents nil)
         (deps (package--dependencies 'pe1-r)))
    (should (equal (assoc 'pe1-y deps) '(pe1-y (3 0))))
    (should (equal (assoc 'pe1-x deps) '(pe1-x (1 0))))
    (should (equal (assoc 'pe1-z deps) '(pe1-z (1 0))))))

;;;; S10-2: proced indexing & cycle safety

(ert-deftest purify-e1-proced-order-child-before-parent-and-omit-ppid ()
  "Proced tree and child filtering preserve order, missing/self parents and omit-ppid."
  (let* ((procs '((20 (ppid . 10) (comm . "c1"))
                  (30 (ppid . 999) (comm . "root-missing"))
                  (21 (ppid . 10) (comm . "c2"))
                  (40 (ppid . 40) (comm . "root-self"))
                  (10 (ppid . 0) (comm . "root-10"))
                  (50 (ppid . 20) (comm . "gc1"))))
         (proced-tree-flag t))
    (should (equal (proced-children-alist procs)
                   '((20 50) (30) (21) (40) (10 20 21) (50))))
    (should (equal (proced-process-tree procs)
                   '((30) (40) (10 (20 (50)) (21)))))
    (let ((tree (proced-tree procs)))
      (should (equal (mapcar #'car tree) '(30 40 10 20 50 21)))
      (should (equal (mapcar (lambda (p) (cdr (assq 'tree (cdr p)))) tree)
                     '(0 0 0 1 2 1))))
    (let ((proced-tree-flag nil)
          (with-tree (proced-tree procs)))
      (let ((stripped (proced-tree (mapcar #'copy-alist with-tree))))
        (should-not (seq-some (lambda (p) (assq 'tree (cdr p))) stripped))))
    ;; proced-filter-children preserves reverse pre-order and omit-ppid
    (should (equal (mapcar #'car (proced-filter-children procs 10))
                   '(21 50 20 10)))
    (should (equal (mapcar #'car (proced-filter-children procs 10 t))
                   '(21 50 20)))
    ;; Missing ppid keeps original nil entry shape
    (should (equal (proced-filter-children procs 777) '(nil)))
    (should (equal (proced-filter-children procs 777 t) '(nil)))))

(ert-deftest purify-e1-proced-malformed-cycles-and-deep-chain ()
  "Malformed parent cycles terminate cleanly and deep chains do not overflow."
  (let* ((cyclic '((10 (ppid . 20) (comm . "a"))
                   (20 (ppid . 10) (comm . "b"))
                   (30 (ppid . 20) (comm . "c"))))
         (proced-tree-flag t))
    (should (equal (proced-process-tree cyclic) '((10 (20 (30))))))
    (let ((tree (proced-tree cyclic)))
      (should (equal (mapcar #'car tree) '(10 20 30)))
      (should (equal (mapcar (lambda (p) (cdr (assq 'tree (cdr p)))) tree) '(0 1 2))))
    (should (equal (mapcar #'car (proced-filter-children cyclic 10)) '(30 20 10)))
    (let ((proced-temp-alist (proced-children-alist cyclic)))
      (should (equal (proced-children-pids 10) '(10 20 30)))))
  ;; Deep chain of 800 processes (beyond default recursion risk)
  (let* ((chain (cl-loop for i from 1 to 800
                         collect (list i (cons 'ppid (1- i)) (cons 'comm "x"))))
         (proced-tree-flag t)
         (tree (proced-tree chain))
         (kids (proced-filter-children chain 1 t)))
    (should (= (length tree) 800))
    (should (= (cdr (assq 'tree (cdr (car (last tree))))) 799))
    (should (= (length kids) 799))))

;;;; S10-4: apropos

(ert-deftest purify-e1-apropos-command-filter-preserves-order ()
  "Single-pass filter in `apropos-command' drops inhibited and false hits in order."
  (let* ((s1 (make-symbol "pe1-alpha-beta"))
         (s2 (make-symbol "pe1-alpha-inhibit-beta"))
         (s3 (make-symbol "pe1-alpha-only"))
         (s4 (make-symbol "pe1-beta-alpha")))
    (put s2 'apropos-inhibit t)
    (cl-letf (((symbol-function 'apropos-internal)
               (lambda (&rest _) (list s1 s2 s3 s4)))
              ((symbol-function 'apropos-print)
               (lambda (&rest _) nil)))
      (apropos-command '("alpha" "beta") t)
      (should (equal (mapcar #'car apropos-accumulator) (list s1 s4))))))

(ert-deftest purify-e1-apropos-doc-index-scoring-and-fallback ()
  "`apropos--doc-index' matches `assq' order, scoring, DOC vs loaded, and .elc."
  (let* ((s-both (intern "purify-e1-apropos-doc-both"))
         (s-elc (make-symbol "pe1-doc-elc"))
         (s-only (make-symbol "pe1-doc-only"))
         (elc-file (make-temp-file "pe1-apropos" nil ".elc"))
         (doc-file (make-temp-file "pe1-doc")))
    (unwind-protect
        (progn
          (with-temp-file elc-file
            (insert "header #@26 pe1magic delayed elc doc\037"))
          (let* ((elc-pos (with-temp-buffer
                            (insert-file-contents elc-file)
                            (goto-char (point-min))
                            (search-forward "pe1magic")
                            (- (match-beginning 0) (point-min))))
                 (doc-directory (file-name-directory doc-file))
                 (internal-doc-file-name (file-name-nondirectory doc-file)))
            (with-temp-file doc-file
              (insert "\^_F" (symbol-name s-both) "\npe1magic docfile fn\n"
                      "\^_V" (symbol-name s-both) "\npe1magic docfile var\n"
                      "\^_Sfooter\n"))
            (fset s-both #'ignore)
            (set s-both t)
            ;; Verify fallback when `apropos--doc-index' is nil vs indexed
            (apropos-parse-pattern "pe1magic" t)
            (let ((apropos-match-face 'match))
              (let ((apropos-accumulator nil)
                    (apropos--doc-index nil))
                (apropos--documentation-add s-only "pe1magic first" 1)
                (apropos--documentation-add s-only "pe1magic second" 2)
                (let ((unindexed apropos-accumulator))
                  (let ((apropos-accumulator nil)
                        (apropos--doc-index (make-hash-table :test #'eq)))
                    (apropos--documentation-add s-only "pe1magic first" 1)
                    (apropos--documentation-add s-only "pe1magic second" 2)
                    (should (equal-including-properties apropos-accumulator unindexed)))))
              ;; Verify DOC-file scoring matches `assq' when indexed vs unindexed
              (let ((unindexed-doc
                     (with-temp-buffer
                       (let ((standard-input (current-buffer))
                             (apropos-accumulator nil)
                             (apropos--doc-index nil))
                         (apropos-documentation-check-doc-file)
                         apropos-accumulator)))
                    (indexed-doc
                     (with-temp-buffer
                       (let ((standard-input (current-buffer))
                             (apropos-accumulator nil)
                             (apropos--doc-index (make-hash-table :test #'eq)))
                         (apropos-documentation-check-doc-file)
                         apropos-accumulator))))
                (should (equal-including-properties indexed-doc unindexed-doc))
                (should (nth 2 (assq s-both indexed-doc)))
                (should (nth 3 (assq s-both indexed-doc)))))
            ;; Verify delayed .elc addition through `apropos-documentation'
            (put s-elc 'variable-documentation (cons elc-file elc-pos))
            (let (captured)
              (cl-letf (((symbol-function 'apropos-documentation-check-doc-file) #'ignore)
                        ((symbol-function 'apropos-print)
                         (lambda (&rest _) (setq captured apropos-accumulator)))
                        ((symbol-function 'apropos-safe-documentation)
                         (lambda (sym) (and (eq sym s-both) "pe1magic loaded fn")))
                        ((symbol-function 'mapatoms)
                         (lambda (fn) (dolist (s (list s-both s-elc)) (funcall fn s)))))
                (apropos-documentation "pe1magic" t)
                (should (equal (mapcar #'car captured) (list s-elc s-both)))
                (should (string-search "delayed elc doc" (nth 3 (assq s-elc captured))))
                (should (eq (get-text-property 0 'face (nth 3 (assq s-elc captured)))
                            'romacs-complete-match))))))
      (fmakunbound s-both)
      (makunbound s-both)
      (delete-file elc-file)
      (delete-file doc-file))))

(ert-deftest purify-e1-apropos-format-plist-nil-properties-and-match-data ()
  "`apropos-format-plist' returns nil on no match, preserves faces and match data."
  (let ((empty (make-symbol "pe1-empty"))
        (sym (make-symbol "pe1-pl"))
        (apropos-regexp "needle")
        (apropos-match-face 'match))
    (put sym 'p1 "miss")
    (put sym 'p2 "has needle here")
    (put sym 'p3 "another needle")
    (should-not (apropos-format-plist empty "\n" nil))
    (let ((apropos-regexp "nonexistent-xyz"))
      (should-not (apropos-format-plist sym "\n" t)))
    (let ((out (apropos-format-plist sym " | " t)))
      (should (equal out "p2 \"has needle here\" | p3 \"another needle\""))
      (should (eq (get-text-property 0 'face out) 'apropos-property))
      (let ((pos (string-search "needle" out)))
        (should (eq (get-text-property pos 'face out) 'match)))
      ;; Match data from last matching property is preserved
      (should (equal (match-beginning 0) 12))
      (should (equal (match-end 0) 18)))))

;;;; S10-5: Info-fontify-node

(ert-deftest purify-e1-info-fontify-visited-internal-external-and-non-string ()
  "`Info-fontify-node' preserves internal full paths, external basenames, empty->Top, non-strings."
  (with-temp-buffer
    (insert "File: manual.info,  Node: Top,  Up: (dir)\n\n"
            "*Note IntHit: NodeA.\n"
            "*Note IntMiss: NodeB.\n"
            "*Note ExtHit: (other)SubNode.\n"
            "*Note ExtTop: (other).\n"
            "*Note ExtMiss: (other)Unseen.\n\n"
            "* Menu:\n\n"
            "* MenuIntHit: NodeA.\n"
            "* MenuExtTop: (other).\n"
            "* MenuMiss: NodeB.\n")
    (let ((Info-current-file "/dir-a/manual.info")
          (Info-current-node "Top")
          (Info-history-list '(("/dir-a/manual.info" "NodeA" 1)
                               ("/dir-b/manual.info" "NodeB" 1)
                               ("/somewhere/other" "SubNode" 1)
                               ("/elsewhere/other" "Top" 1)
                               (dir "Top" 1)))
          (Info-fontify-visited-nodes t)
          (Info-fontify-maximum-menu-size t)
          (Info-hide-note-references nil)
          (Info-use-header-line nil))
      (Info-fontify-node)
      (cl-flet ((face-of (label)
                  (goto-char (point-min))
                  (search-forward label)
                  (get-text-property (match-beginning 0) 'font-lock-face)))
        (should (eq (face-of "IntHit") 'info-xref-visited))
        ;; Different directory with same basename must NOT match internal link!
        (should (eq (face-of "IntMiss") 'info-xref))
        (should (eq (face-of "ExtHit") 'info-xref-visited))
        ;; Empty external node resolves to "Top"
        (should (eq (face-of "ExtTop") 'info-xref-visited))
        (should (eq (face-of "ExtMiss") 'info-xref))
        (should (eq (face-of "MenuIntHit") 'info-xref-visited))
        (should (eq (face-of "MenuExtTop") 'info-xref-visited))
        (should (eq (face-of "MenuMiss") 'info-xref))))))

(ert-deftest purify-e1-info-fontify-non-string-history-and-disabled ()
  "Non-string history entries work cleanly and disabled flag skips visited face."
  ;; Direct non-string `Info-current-file' match via `Info--visited-node-sets'
  (let* ((Info-current-file 'dir)
         (Info-history-list '((dir "Target" 1) (nil "Other" 1)))
         (Info-fontify-visited-nodes t)
         (sets (Info--visited-node-sets)))
    (should (Info--node-visited-p "Target" sets))
    (should-not (Info--node-visited-p "(dir)Target" sets)))
  ;; Disabled `Info-fontify-visited-nodes' leaves xref in default face
  (with-temp-buffer
    (insert "File: manual.info,  Node: Top\n\n*Note Hit: Target.\n")
    (let ((Info-current-file "/dir/manual.info")
          (Info-current-node "Top")
          (Info-history-list '(("/dir/manual.info" "Target" 1)))
          (Info-fontify-visited-nodes nil)
          (Info-fontify-maximum-menu-size t)
          (Info-hide-note-references nil)
          (Info-use-header-line nil))
      (Info-fontify-node)
      (goto-char (point-min))
      (search-forward "Hit")
      (should (eq (get-text-property (match-beginning 0) 'font-lock-face) 'info-xref)))))

;;;; S10-6: romacs-help static boundary stepping

(defun purify-e1--describe-ct (ct shadow mention-shadow &optional force-linear)
  "Describe char-table CT with SHADOW, optionally forcing the linear fallback."
  (with-temp-buffer
    (if force-linear
        (cl-letf (((symbol-function 'romacs-help--shadow-boundaries)
                   (lambda (_) nil)))
          (help--describe-vector ct nil
                                 (lambda (d) (insert (format "\t%S\n" d)))
                                 nil shadow nil mention-shadow))
      (help--describe-vector ct nil
                             (lambda (d) (insert (format "\t%S\n" d)))
                             nil shadow nil mention-shadow))
    (buffer-string)))

(ert-deftest purify-e1-romacs-help-matches-linear-oracle-across-edge-cases ()
  "Static boundary stepping matches linear walk across inheritance, defaults, edges, raw bytes."
  (let* ((ct (make-char-table 'keymap))
         (parent-map (make-sparse-keymap))
         (child-map (make-sparse-keymap))
         (default-map (make-sparse-keymap))
         (ct-shadow-parent (make-char-table 'keymap))
         (ct-shadow (make-char-table 'keymap))
         (ct-shadow-map (list 'keymap ct-shadow)))
    ;; Main char-table: ASCII range + raw-byte boundary range
    (set-char-table-range ct (cons ?a ?z) 'undefined)
    (set-char-table-range ct (cons (- romacs-help--8-bit-start 4)
                                   (+ romacs-help--8-bit-start 4))
                          'undefined)
    ;; Shadow parent + child inheritance, singleton overrides, both range ends, raw-byte overrides
    (define-key parent-map "a" 'cmd-start)
    (define-key parent-map "z" 'cmd-end)
    (define-key parent-map (vector (- romacs-help--8-bit-start 1)) 'cmd-before-raw)
    (define-key child-map "m" 'cmd-mid)
    (define-key child-map (vector romacs-help--8-bit-start) 'cmd-at-raw)
    (define-key child-map (vector (+ romacs-help--8-bit-start 2)) 'cmd-in-raw)
    (set-keymap-parent child-map parent-map)
    ;; Default binding map
    (define-key default-map [t] 'cmd-default)
    (define-key default-map "e" 'cmd-over-default)
    ;; Inherited char-table shadow
    (set-char-table-range ct-shadow-parent (cons ?c ?g) 'cmd-ct-parent)
    (set-char-table-range ct-shadow ?e 'cmd-ct-child)
    (set-char-table-parent ct-shadow ct-shadow-parent)
    (let ((describe-bindings-check-shadowing-in-ranges t))
      ;; Test both mention-shadow = t and mention-shadow = nil against linear oracle!
      (dolist (mention '(t nil))
        (dolist (shadow (list nil
                              (list child-map)
                              (list default-map)
                              (list ct-shadow-map)
                              (list child-map ct-shadow-map default-map)))
          (should (equal (purify-e1--describe-ct ct shadow mention nil)
                         (purify-e1--describe-ct ct shadow mention t))))))))

(ert-deftest purify-e1-romacs-help-ignore-self-insert-and-empty-shadow-shortcut ()
  "`ignore-self-insert' keeps self-insert ranges unsplit; nil shadow returns []."
  (should (equal (romacs-help--shadow-boundaries nil) []))
  (let* ((ct (make-char-table 'keymap))
         (sh (make-sparse-keymap)))
    (set-char-table-range ct (cons ?a ?e) 'self-insert-command)
    (set-char-table-range ct (cons ?f ?j) 'undefined)
    (define-key sh "c" 'forward-char)
    (define-key sh "h" 'backward-char)
    (let ((describe-bindings-check-shadowing-in-ranges 'ignore-self-insert))
      (let ((out (purify-e1--describe-ct ct (list sh) t nil)))
        (should (equal out (purify-e1--describe-ct ct (list sh) t t)))
        ;; a .. e was NOT split at c, while f .. j WAS split at h
        (should (string-search "a .. e" out))
        (should (string-search "f .. g" out))
        (should (string-search (format-message "h\tundefined  (currently shadowed by `%s')" 'backward-char) out))))))

(ert-deftest purify-e1-romacs-help-dynamic-menu-filter-falls-back ()
  "Dynamic menu `:filter' disables static stepping and preserves per-key walk."
  (let* ((calls 0)
         (ct (make-char-table 'keymap))
         (sh (make-sparse-keymap)))
    (set-char-table-range ct (cons ?a ?d) 'undefined)
    (define-key sh [t] `(menu-item "Dyn" forward-char
                                   :filter ,(lambda (cmd)
                                              (setq calls (1+ calls))
                                              (if (<= calls 2) cmd nil))))
    (should-not (romacs-help--shadow-boundaries (list sh)))
    (let ((describe-bindings-check-shadowing-in-ranges t))
      (let ((out (purify-e1--describe-ct ct (list sh) t nil)))
        ;; Filter ran dynamically during per-key walk and split the range
        (should (> calls 2))
        (should (string-search (format-message "currently shadowed by `%s'" 'forward-char) out))
        (should (string-search "c .. d" out))))))

;;;; S10-7: romacs-help-completion snapshot + FZF

(ert-deftest purify-e1-help-completion-snapshot-fzf-and-invalidation ()
  "Help table registers ordered snapshot for FZF and invalidates properly."
  (with-temp-buffer
    (cl-letf (((symbol-function 'minibufferp) (lambda (&rest _) t)))
      (let* ((calls 0)
             (pred (lambda (s)
                     (setq calls (1+ calls))
                     (or (fboundp s) (get s 'pe1-load-hist-marker))))
             (romacs-help-index nil))
        ;; First FZF call populates cache and matches exact `all-completions' order
        (let* ((snap1 (romacs-completion--snapshot-candidates
                       "" #'help--symbol-completion-table pred))
               (backing1 (car snap1))
               (all1 (all-completions "" #'help--symbol-completion-table pred)))
          (should (consp snap1))
          (should (romacs-completion-snapshot-p "" #'help--symbol-completion-table pred backing1))
          (should (equal backing1 all1))
          (should (hash-table-p (romacs-help--list pred)))
          (should (> calls 1000))
          ;; Second FZF call reuses exact `eq' backing list and matches FZF order
          (setq calls 0)
          (let ((matches (romacs-fzf-all-completions "goto-" #'help--symbol-completion-table pred 5))
                (baseline (romacs-fzf-all-completions "goto-" all1 nil 5))
                (snap2 (romacs-completion--snapshot-candidates
                        "" #'help--symbol-completion-table pred)))
            (should (= calls 0))
            (should (eq (car snap2) backing1))
            (should (equal (mapcar #'substring-no-properties matches)
                           (mapcar #'substring-no-properties baseline))))
          ;; Ineligible requests: non-nil `completion-regexp-list' falls back & filters
          (let ((completion-regexp-list '("\\`car\\'")))
            (should-not (romacs-completion--snapshot-candidates
                         "" #'help--symbol-completion-table pred))
            (should (equal (all-completions "" #'help--symbol-completion-table pred) '("car"))))
          ;; Invalid non-function predicate returns nil from snapshot resolver
          (should-not (romacs-help--snapshot 'not-a-function))
          ;; Invalidation 1: new function definition (`romacs-command-epoch')
          (let ((late (intern "purify-e1-help-late-fn")))
            (defalias late #'ignore)
            (unwind-protect
                (let ((matches (romacs-fzf-all-completions
                                "purify-e1-help-late-fn" #'help--symbol-completion-table pred 22)))
                  (should (member "purify-e1-help-late-fn"
                                  (mapcar #'substring-no-properties matches))))
              (fmakunbound late)))
          ;; Invalidation 2: warm cache before index arrival, then verify indexed names appear
          (let ((pre-idx (car (romacs-completion--snapshot-candidates
                               "" #'help--symbol-completion-table pred))))
            (should-not (member "purify-e1-indexed-tie-a" pre-idx))
            (should-not (member "purify-e1-indexed-tie-b" pre-idx))
            (let ((idx (make-hash-table :test 'equal)))
              (puthash "purify-e1-indexed-tie-a" '((function . "pe1-fake-lib")) idx)
              (puthash "purify-e1-indexed-tie-b" '((function . "pe1-fake-lib")) idx)
              (let ((romacs-help-index idx))
                (let* ((snap-idx (car (romacs-completion--snapshot-candidates
                                       "" #'help--symbol-completion-table pred)))
                       (all-idx (all-completions "" #'help--symbol-completion-table pred))
                       (matches (romacs-fzf-all-completions
                                 "purify-e1-indexed-tie-" #'help--symbol-completion-table pred 22))
                       (baseline (romacs-fzf-all-completions
                                  "purify-e1-indexed-tie-" all-idx nil 22)))
                  (should (member "purify-e1-indexed-tie-a" snap-idx))
                  (should (member "purify-e1-indexed-tie-b" snap-idx))
                  (should (equal snap-idx all-idx))
                  (should (equal (mapcar #'substring-no-properties matches)
                                 (mapcar #'substring-no-properties baseline)))))))
          ;; Invalidation 3: warm cache with index restored, then mutate ONLY `load-history'
          (let* ((warm (romacs-completion--snapshot-candidates
                        "" #'help--symbol-completion-table pred))
                 (backing-warm (car warm))
                 (hist-sym (intern "purify-e1-help-load-history-sym")))
            (unwind-protect
                (progn
                  (put hist-sym 'pe1-load-hist-marker t)
                  ;; Without changing `load-history', cache stays warm (no epoch bump).
                  (setq calls 0)
                  (let ((still-warm (romacs-completion--snapshot-candidates
                                     "" #'help--symbol-completion-table pred)))
                    (should (= calls 0))
                    (should (eq (car still-warm) backing-warm))
                    (should-not (member "purify-e1-help-load-history-sym" (car still-warm))))
                  ;; Now mutate ONLY `load-history': cache must invalidate and include `hist-sym'.
                  (let ((load-history (cons '("/tmp/pe1-fake.el") load-history)))
                    (setq calls 0)
                    (let ((snap3 (romacs-completion--snapshot-candidates
                                  "" #'help--symbol-completion-table pred)))
                      (should (> calls 1000))
                      (should-not (eq (car snap3) backing-warm))
                      (should (member "purify-e1-help-load-history-sym" (car snap3))))))
              (put hist-sym 'pe1-load-hist-marker nil))))))))

(ert-deftest purify-e1-help-completion-metadata-folded-and-chosen-load ()
  "Help completion preserves affixation metadata, folded exact match and chosen loading."
  (with-temp-buffer
    (cl-letf (((symbol-function 'minibufferp) (lambda (&rest _) t)))
      ;; Affixation metadata when `completions-detailed' is non-nil
      (let ((completions-detailed t))
        (should (eq (completion-metadata-get
                     (completion-metadata "" #'help--symbol-completion-table #'fboundp)
                     'affixation-function)
                    'help--symbol-completion-table-affixation)))
      ;; Folded exact match
      (let ((completion-ignore-case t))
        (should (test-completion "CAR" #'help--symbol-completion-table #'fboundp)))
      ;; Chosen-library loading via `romacs-help--load-chosen'
      (let ((idx (make-hash-table :test 'equal))
            (loaded nil))
        (puthash "purify-e1-autoloaded-sym" '((function . "pe1-target-lib")) idx)
        (let ((romacs-help-index idx))
          (cl-letf (((symbol-function 'load)
                     (lambda (lib &rest _) (setq loaded lib) t)))
            (romacs-help--load-chosen "purify-e1-autoloaded-sym" #'fboundp)
            (should (equal loaded "pe1-target-lib"))))))))

(ert-deftest purify-e1-help-completion-advised-table-bypasses-snapshot ()
  "Advising `help--symbol-completion-table' disables the FZF snapshot fast path."
  (let ((advisor (lambda (orig str pred action)
                   (let ((items (funcall orig str pred action)))
                     (if (eq action t)
                         (seq-remove (lambda (s) (string-search "--" s)) items)
                       items)))))
    (advice-add 'help--symbol-completion-table :around advisor)
    (unwind-protect
        (let ((romacs-help-index nil)
              (completion-styles '(fzf))
              (completion-category-defaults nil)
              (completion-category-overrides nil))
          (should-not (romacs-help--snapshot #'fboundp))
          (should-not (completion-all-completions
                       "help--symbol-completion-table"
                       #'help--symbol-completion-table #'fboundp 29)))
      (advice-remove 'help--symbol-completion-table advisor))))

(ert-deftest purify-e1-romacs-help-described-filter-mutates-shadow ()
  "Dynamic menu filter in the described map invalidates cached shadow boundaries."
  (let* ((ct (make-char-table 'keymap))
         (km (list 'keymap ct))
         (sh (make-sparse-keymap))
         (describe-bindings-check-shadowing-in-ranges t)
         (filter (lambda (cmd) (define-key sh "c" 'forward-char) cmd)))
    (set-char-table-range ct '(97 . 102) (list 'menu-item "Test" 'backward-char :filter filter))
    (with-temp-buffer
      (help--describe-vector ct nil (lambda (d) (insert (format "%S\n" d))) nil (list sh) km t)
      (let ((out (buffer-substring-no-properties (point-min) (point-max))))
        (should (string-match-p "a \\.\\. b" out))
        (should (string-match-p "c.*currently shadowed by .forward-char." out))
        (should (string-match-p "d \\.\\. f" out))))))

(provide 'purify-e1-perf-tests)
;;; purify-e1-perf-tests.el ends here
