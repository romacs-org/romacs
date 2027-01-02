;;; romacs-lint-modules-tests.el --- The lint holds a file to its tree  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Each test writes a tree of files and lints there: which files are Romacs's
;; own, what those document, and what one may take from another.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-lint)
(require 'romacs-lint-snippet)

(defconst romacs-lint-modules-tests--cookie ";;; x.el --- x  -*- lexical-binding: t -*-")

(defconst romacs-lint-modules-tests--layout
  (concat "{\"directories\": [\"agents\", \"agents/chat\", \"languages\", \"languages/lean\", \"org\","
          " \"text\", \"ui\", \"ui/themes\"], \"packages\": \"packages\", \"off_path\": [\"vm\"],"
          " \"runtime\": [\"lisp/agents/agent-native.el\", \"lisp/languages/lean/lean-mode.el\"],"
          " \"owned\": [\"lisp/org/org-ours.el\"], \"files\": [\"lisp/text/romacs-borrowed.el\"]}")
  "The lisp/bundled.json of a test's tree.  Its domains hold Romacs's own
files beside inherited ones; `runtime' and `owned' name the own files no
`romacs-' prefix names.")

(defun romacs-lint-modules-tests--write-tree (root files)
  "Write FILES, ((PATH . LINES)...), under ROOT, laid out as
`romacs-lint-modules-tests--layout'."
  (with-temp-file (expand-file-name "Cargo.lock" root))
  (make-directory (expand-file-name "lisp" root))
  (with-temp-file (expand-file-name "lisp/bundled.json" root)
    (insert romacs-lint-modules-tests--layout))
  (pcase-dolist (`(,path . ,lines) files)
    (let ((file (expand-file-name path root)))
      (make-directory (file-name-directory file) t)
      (with-temp-file file (insert (string-join lines "\n") "\n")))))

(defun romacs-lint-modules-tests--tree-lint (files)
  "Lint FILES, ((PATH . LINES)...), written into a tree of their own;
return ((PATH . FINDINGS)...), each finding \"LINE LEVEL: TEXT\"."
  (let ((root (make-temp-file "romacs-lint-tree-" t)))
    (unwind-protect
        (let ((romacs-lint-root nil))
          (romacs-lint-modules-tests--write-tree root files)
          (mapcar (lambda (result)
                    (cons (file-relative-name (car result) root)
                          (mapcar (lambda (finding) (format "%d %s: %s" (nth 0 finding) (nth 1 finding) (nth 2 finding)))
                                  (cdr result))))
                  (romacs-lint-files (mapcar (lambda (entry) (expand-file-name (car entry) root)) files))))
      (delete-directory root t))))

(ert-deftest romacs-lint-modules-tests-action-already-owned-by-another-file ()
  (let* ((root (make-temp-file "romacs-actions-" t)) (romacs-lint-root nil)
         (first (list "lisp/agents/romacs-a.el" romacs-lint-modules-tests--cookie
                      "(defvar romacs-shelf--state nil \"Shelf state.\")"
                      ";;;###autoload"
                      "(defun one-show () \"Show.\" (declare (operation shelf)) t)"
                      "(defun romacs-shelf-poll (item) \"Read ITEM.\" item)"))
         (other (list "lisp/org/outline.el" romacs-lint-modules-tests--cookie
                      "(defvar romacs-shelf--state)"
                      "(setq romacs-shelf--state 1)"
                      ";;;###autoload"
                      "(cl-defun two-view () \"View.\""
                      "  (declare (operation shelf :name show :wait (romacs-shelf-poll romacs-shelf-stpo))) t)")))
    (unwind-protect
        (progn
          (romacs-lint-modules-tests--write-tree root (list first other))
          (let ((romacs-lint-modules-nodes-file (expand-file-name "nodes.eld" root)))
            (romacs-lint-modules-write-nodes root romacs-lint-modules-nodes-file)
            (should (seq-some (lambda (hit) (string-search "operation-duplicate" (caddr hit)))
                              (romacs-lint-file (expand-file-name (car first) root)))))
          (let ((issues (romacs-lint-file (expand-file-name (car other) root))))
            (should (= (length issues) 2))
            (should (seq-some (lambda (issue) (string-search "romacs-shelf-stpo" (caddr issue))) issues))
            (should-not (seq-some (lambda (issue) (string-search "romacs-shelf-poll" (caddr issue))) issues))
            (should (seq-some (lambda (issue)
                                (and (eq (cadr issue) 'error)
                                     (cl-every (lambda (part) (string-search part (caddr issue)))
                                               '("one-show" "two-view" "shelf" "show"))))
                              issues)))
          (cl-flet ((source (entry) (list (cons (car entry) (string-join (cdr entry) "\n")))))
            (let ((draft (romacs-lint-sources (source other) (source first))))
              (should (equal (mapcar (lambda (hit) (plist-get hit :symbol))
                                     (seq-filter (lambda (hit) (equal (plist-get hit :rule) "operation-wait"))
                                                 (plist-get draft :findings)))
                             '("romacs-shelf-stpo")))
              (should (seq-some (lambda (hit) (equal (plist-get hit :rule) "operation-duplicate"))
                                (plist-get draft :findings))))))
      (delete-directory root t))))

(ert-deftest romacs-lint-modules-tests-own-docstrings ()
  "Romacs's own Lisp documents each public definition and each command:
a `romacs-' file, one the layout names in `runtime' or `owned', and the
VM's.  An inherited file beside them in the same domain, a bundled
package's and one the layout names from outside (`files') need not.  A
private helper, a declaration, a documented definition and a value for a
variable GNU documents pass."
  (let* ((own (list romacs-lint-modules-tests--cookie
                    "(defun romacs-lint-modules-tests-bare (x) x)"
                    "(defun romacs-lint-modules-tests-told (x) \"Return X.\" x)"
                    "(defun romacs-lint-modules-tests--helper (x) x)"
                    "(defun romacs-lint-modules-tests--command () (interactive) nil)"
                    "(defun romacs-lint-modules-tests--told-command () \"Do nothing.\" (interactive) nil)"
                    "(defvar romacs-lint-modules-tests-declared)"
                    "(defvar romacs-lint-modules-tests-valued nil)"
                    "(defvar kill-ring nil)"
                    "(defface romacs-lint-modules-tests-face '((t)) \"A face.\")"
                    "(defvar-keymap romacs-lint-modules-tests-map :doc \"Keys.\" \"a\" #'ignore)"
                    "(define-minor-mode romacs-lint-modules-tests-mode nil)"
                    "(defvar-local romacs-lint-modules-tests-local 1)"
                    "(defgroup romacs-lint-modules-tests-group nil nil)"
                    "(defvar-keymap romacs-lint-modules-tests-bare-map \"b\" #'ignore)"
                    "(cl-defstruct romacs-lint-modules-tests-struct a)"
                    "(cl-defstruct (romacs-lint-modules-tests-told-struct (:copier nil)) \"A record.\" a)"
                    "(progn"
                    "  (defvar romacs-lint-modules-tests-wrapped 1))"
                    "(defun romacs-lint-modules-tests-lone () \"value\")"
                    "(cl-defgeneric romacs-lint-modules-tests-generic (x) (:documentation \"Told.\"))"))
         (results (romacs-lint-modules-tests--tree-lint
                   `(("lisp/agents/romacs-lint-modules-tests-a.el" ,@own)
                     ("lisp/agents/agent-native.el" ,@own)
                     ("lisp/agents/agent-inherited.el" ,@own)
                     ("lisp/org/romacs-lint-modules-tests-b.el" ,@own)
                     ("lisp/org/org-ours.el" ,@own)
                     ("lisp/org/org-inherited.el" ,@own)
                     ("lisp/vm/lint-tests-c.el" ,@own)
                     ("lisp/packages/p/romacs-lint-modules-tests-d.el" ,@own)
                     ("lisp/text/romacs-borrowed.el" ,@own))))
         (expected '("2 warning: in romacs-lint-modules-tests-bare: public definition has no docstring; fix: say what it does, as its body does it"
                     "5 warning: in romacs-lint-modules-tests--command: public definition has no docstring; fix: say what it does, as its body does it"
                     "8 warning: in romacs-lint-modules-tests-valued: public definition has no docstring; fix: say what it does, as its body does it"
                     "12 warning: in romacs-lint-modules-tests-mode: public definition has no docstring; fix: say what it does, as its body does it"
                     "13 warning: in romacs-lint-modules-tests-local: public definition has no docstring; fix: say what it does, as its body does it"
                     "14 warning: in romacs-lint-modules-tests-group: public definition has no docstring; fix: say what it does, as its body does it"
                     "15 warning: in romacs-lint-modules-tests-bare-map: public definition has no docstring; fix: say what it does, as its body does it"
                     "16 warning: in romacs-lint-modules-tests-struct: public definition has no docstring; fix: say what it does, as its body does it"
                     "19 warning: in romacs-lint-modules-tests-wrapped: public definition has no docstring; fix: say what it does, as its body does it"
                     "20 warning: in romacs-lint-modules-tests-lone: public definition has no docstring; fix: say what it does, as its body does it")))
    (dolist (path '("lisp/agents/romacs-lint-modules-tests-a.el" "lisp/agents/agent-native.el" "lisp/org/romacs-lint-modules-tests-b.el"
                    "lisp/org/org-ours.el" "lisp/vm/lint-tests-c.el"))
      (should (equal (cons path (cdr (assoc path results))) (cons path expected))))
    (dolist (path '("lisp/agents/agent-inherited.el" "lisp/org/org-inherited.el"
                    "lisp/packages/p/romacs-lint-modules-tests-d.el" "lisp/text/romacs-borrowed.el"))
      (should (equal (assoc path results) (list path))))))

(ert-deftest romacs-lint-modules-tests-finding-order ()
  "An unread form wins over a load error.  Earlier forms still get checked.
Dynamic binding disables the lexical walk but leaves the file checks intact."
  (let* ((body "(defun romacs-lint-modules-tests-order () (let (unused) (car lint-free nil)))")
         (results (romacs-lint-modules-tests--tree-lint
                   `(("lisp/agents/romacs-order.el" ,body "(")
                     ("lisp/agents/romacs-dynamic.el" ";;; -*- lexical-binding: nil -*-" ,body)))))
    (should (equal (cl-loop for (file . lines) in results
                            collect (cons file (mapcar (lambda (line) (car (split-string line "; fix: "))) lines)))
                   '(("lisp/agents/romacs-order.el"
                      "1 error: does not read: the form at line 2: the file ends inside it"
                      "1 warning: no lexical-binding cookie: this machine loads the file lexically"
                      "1 warning: in romacs-lint-modules-tests-order: public definition has no docstring"
                      "1 warning: in romacs-lint-modules-tests-order: `lint-free' is a free variable"
                      "1 warning: in romacs-lint-modules-tests-order: lexical variable `unused' is never used"
                      "1 error: in romacs-lint-modules-tests-order: `car' called with 2 arguments, takes (1 . 1)")
                     ("lisp/agents/romacs-dynamic.el"
                      "1 warning: lexical-binding: nil asks for dynamic binding, which nothing else here uses"
                      "2 warning: in romacs-lint-modules-tests-order: public definition has no docstring"))))))

;;;; Module boundaries

(defconst romacs-lint-modules-tests--core
  '("lisp/agents/romacs-agent-core.el"
    ";;; romacs-agent-core.el --- x  -*- lexical-binding: t -*-"
    "(defun romacs-agent--secret () \"Secret.\" 1)"
    "(defvar romacs-agent--state nil \"State.\")"
    "(defun romacs-agent-open () \"Open.\" (romacs-agent--secret))"
    "(provide 'romacs-agent-core)")
  "An agents file with internals, `--' names, and a public entry point.")

(defconst romacs-lint-modules-tests--panel
  '("lisp/ui/romacs-panel.el"
    ";;; romacs-panel.el --- x  -*- lexical-binding: t -*-"
    "(require 'romacs-agent-core)"
    "(defun romacs-panel-show () \"Show.\" (romacs-agent--secret) (romacs-agent-open))"
    "(defun romacs-panel-state () \"State.\" romacs-agent--state)"
    "(provide 'romacs-panel)")
  "A ui file that reaches into the agents' internals twice.")

(defun romacs-lint-modules-tests--what (finding)
  "FINDING, (LINE LEVEL TEXT), as \"LINE LEVEL: WHAT\", its fix dropped.
A finding with no fix fails the test."
  (let ((parts (split-string (nth 2 finding) "; fix: ")))
    (should (and (cadr parts) (not (string-empty-p (cadr parts)))))
    (format "%d %s: %s" (nth 0 finding) (nth 1 finding) (car parts))))

(defun romacs-lint-modules-tests--modules (files &rest paths)
  "The module findings of each of PATHS in a tree of FILES, ((PATH . LINES)...),
as ((PATH \"LINE LEVEL: WHAT\"...)...)."
  (let ((root (file-name-as-directory (make-temp-file "romacs-lint-modules-" t))))
    (unwind-protect
        (progn
          (romacs-lint-modules-tests--write-tree root files)
          (mapcar (lambda (path)
                    (let ((file (expand-file-name path root)))
                      (cons path (mapcar #'romacs-lint-modules-tests--what
                                         (romacs-lint-modules-findings
                                          file (car (romacs-lint-read (romacs-lint--file-text file))) root)))))
                  paths))
      (delete-directory root t))))

(ert-deftest romacs-lint-modules-tests-handed-nodes ()
  "Nodes written once stand for the tree, and follow what changes in it."
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "romacs-lint-nodes-" t))))
         (core (expand-file-name (car romacs-lint-modules-tests--core) root))
         (panel (expand-file-name (car romacs-lint-modules-tests--panel) root))
         (one (expand-file-name "one.eld" root)) (two (expand-file-name "two.eld" root)))
    (cl-flet ((judge (nodes &optional text)
                (let ((romacs-lint-modules-nodes-file nodes))
                  (mapcar #'romacs-lint-modules-tests--what
                          (romacs-lint-modules-findings
                           panel (car (romacs-lint-read (or text (romacs-lint--file-text panel)))) root)))))
      (unwind-protect
          (progn
            (romacs-lint-modules-tests--write-tree root (list romacs-lint-modules-tests--core romacs-lint-modules-tests--panel))
            (romacs-lint-modules-write-nodes root one)
            (let ((read (judge nil)))
              (should (= 2 (length read)))
              (should (equal read (judge one)))
              ;; A base's text of the file stands for the node of it.
              (should-not (judge one "(defun romacs-panel-show () 1)"))
              ;; The core now owns one internal fewer, and requires the panel.
              (with-temp-file core
                (insert "(require 'romacs-panel)\n(defvar romacs-agent--state nil)\n(provide 'romacs-agent-core)\n"))
              (should (equal read (judge one)))
              (romacs-lint-modules-write-nodes root two one)
              (should (equal (judge nil) (judge two)))
              (should-not (equal read (judge two)))
              ;; Another tree's nodes, or another version's, are no use.
              (dolist (part '(0 1))
                (with-temp-file two
                  (insert-file-contents one)
                  (let ((all (read (current-buffer))))
                    (setf (nth part all) "other")
                    (erase-buffer)
                    (prin1 all (current-buffer))))
                (should (equal (judge nil) (judge two))))
              ;; Nor what another host read.
              (let ((invocation-directory root) (invocation-name "one.eld"))
                (should (equal (judge nil) (judge one))))
              ;; What is no list of nodes is written again.
              (dolist (nodes '("text" (1 2) (1 . 2)))
                (with-temp-file two
                  (prin1 `(,(romacs-lint-modules--nodes-key root) ,root . ,nodes) (current-buffer)))
                (should (equal (judge nil) (judge two)))
                (romacs-lint-modules-write-nodes (directory-file-name root) one two)
                (should (equal (judge nil) (judge one)))
                (should (romacs-lint-modules--read-nodes one (romacs-lint-modules--nodes-key root) root)))))
        (delete-directory root t)))))

(ert-deftest romacs-lint-modules-tests-explicit-owner ()
  "An owned file in a shared directory owns its private namespace."
  (let ((result (romacs-lint-modules-tests--modules
                 '(("lisp/org/org-ours.el" "(defun org-ours--private () nil)")
                   ("lisp/ui/romacs-panel.el" "(defun romacs-panel () (org-ours--private))"))
                 "lisp/ui/romacs-panel.el")))
    (should (equal (cdar result)
                   '("1 warning: in romacs-panel: reaches `org-ours--private', internal to lisp/org/org-ours.el of subsystem org")))))

(ert-deftest romacs-lint-modules-tests-foreign-internals ()
  "A `--' function or variable another subsystem owns is reached across
its boundary; a public entry point is not, nor a sibling's internals
reached down the require DAG of one subsystem."
  (let ((results (romacs-lint-modules-tests--modules
                  (list romacs-lint-modules-tests--core romacs-lint-modules-tests--panel
                        '("lisp/agents/romacs-agent-view.el"
                          ";;; romacs-agent-view.el --- x  -*- lexical-binding: t -*-"
                          "(require 'romacs-agent-core)"
                          "(defun romacs-agent-view () \"View.\" (list (romacs-agent--secret) romacs-agent--state))"
                          "(provide 'romacs-agent-view)"))
                  "lisp/ui/romacs-panel.el" "lisp/agents/romacs-agent-view.el" "lisp/agents/romacs-agent-core.el")))
    (should (equal (cdr (assoc "lisp/ui/romacs-panel.el" results))
                   '("3 warning: in romacs-panel-show: reaches `romacs-agent--secret', internal to lisp/agents/romacs-agent-core.el of subsystem agents"
                     "4 warning: in romacs-panel-state: reaches `romacs-agent--state', internal to lisp/agents/romacs-agent-core.el of subsystem agents")))
    (should-not (cdr (assoc "lisp/agents/romacs-agent-view.el" results)))
    (should-not (cdr (assoc "lisp/agents/romacs-agent-core.el" results)))))

(ert-deftest romacs-lint-modules-tests-cycles ()
  "A `require' that closes a cycle is an error in each file of it, naming
the cycle from that file; a compile-time require is an edge, a require
in a function is not."
  (let ((file (lambda (path &rest lines)
                `(,path ,(format ";;; %s --- x  -*- lexical-binding: t -*-" (file-name-nondirectory path))
                        ,@lines ,(format "(provide '%s)" (file-name-base path))))))
    (should (equal (romacs-lint-modules-tests--modules
                    (list (funcall file "lisp/agents/romacs-agent-a.el" "(require 'romacs-agent-b)")
                          (funcall file "lisp/agents/romacs-agent-b.el" "(require 'romacs-agent-a)")
                          (funcall file "lisp/ui/romacs-c.el" "(require 'romacs-d)"
                                   "(defun romacs-c-late () \"Late.\" (require 'romacs-f))")
                          (funcall file "lisp/ui/romacs-d.el" "(eval-when-compile (require 'romacs-e))")
                          (funcall file "lisp/ui/romacs-e.el" "(require 'romacs-c)")
                          (funcall file "lisp/ui/romacs-f.el" "(require 'romacs-c)"))
                    "lisp/agents/romacs-agent-a.el" "lisp/agents/romacs-agent-b.el"
                    "lisp/ui/romacs-c.el" "lisp/ui/romacs-d.el" "lisp/ui/romacs-e.el" "lisp/ui/romacs-f.el")
                   '(("lisp/agents/romacs-agent-a.el" "2 error: requires lisp/agents/romacs-agent-b.el, which closes a require cycle: lisp/agents/romacs-agent-a.el -> lisp/agents/romacs-agent-b.el -> lisp/agents/romacs-agent-a.el")
                     ("lisp/agents/romacs-agent-b.el" "2 error: requires lisp/agents/romacs-agent-a.el, which closes a require cycle: lisp/agents/romacs-agent-b.el -> lisp/agents/romacs-agent-a.el -> lisp/agents/romacs-agent-b.el")
                     ("lisp/ui/romacs-c.el" "2 error: requires lisp/ui/romacs-d.el, which closes a require cycle: lisp/ui/romacs-c.el -> lisp/ui/romacs-d.el -> lisp/ui/romacs-e.el -> lisp/ui/romacs-c.el")
                     ("lisp/ui/romacs-d.el" "2 error: requires lisp/ui/romacs-e.el, which closes a require cycle: lisp/ui/romacs-d.el -> lisp/ui/romacs-e.el -> lisp/ui/romacs-c.el -> lisp/ui/romacs-d.el")
                     ("lisp/ui/romacs-e.el" "2 error: requires lisp/ui/romacs-c.el, which closes a require cycle: lisp/ui/romacs-e.el -> lisp/ui/romacs-c.el -> lisp/ui/romacs-d.el -> lisp/ui/romacs-e.el")
                     ("lisp/ui/romacs-f.el"))))))

(ert-deftest romacs-lint-modules-tests-wrapped-requires ()
  "Only the second direct import closes a cycle.  Keep lexical scopes intact."
  (let* ((root (file-name-as-directory (make-temp-file "romacs-wrap-" t)))
         (path "lisp/ui/romacs-a.el")
         (file (expand-file-name path root))
         (body "(let ((x (require 'romacs-hidden)))
                  (require 'romacs-first)
                  (let* ((y x))
                    (require 'romacs-b)
                    '(require 'romacs-hidden)
                    (defun later () (require 'romacs-hidden))
                    (lambda () (require 'romacs-hidden))
                    (when y (require 'romacs-hidden))))")
         (source (romacs-lint-modules-source (cons file body))))
    (unwind-protect
        (progn
          (romacs-lint-modules-tests--write-tree
           root `((,path ,body "(provide 'romacs-a)")
                  ("lisp/ui/romacs-first.el" "(provide 'romacs-first)")
                  ("lisp/ui/romacs-b.el" "(require 'romacs-a)" "(provide 'romacs-b)")
                  ("lisp/ui/romacs-hidden.el" "(require 'romacs-a)" "(provide 'romacs-hidden)")))
          (should (equal (mapcar #'cadr (nth 3 source)) '(let)))
          (should (equal (mapcar #'romacs-lint-modules-tests--what
                                 (romacs-lint-modules-findings
                                  file (car (romacs-lint-read (romacs-lint--file-text file))) root))
                         '("1 error: requires lisp/ui/romacs-b.el, which closes a require cycle: lisp/ui/romacs-a.el -> lisp/ui/romacs-b.el -> lisp/ui/romacs-a.el")))
          (should (equal (mapcar (lambda (dep) (file-name-base (car dep)))
                                 (romacs-lint-modules-dependencies (list source)))
                         '("romacs-first" "romacs-b"))))
      (delete-directory root t))))

(ert-deftest romacs-lint-modules-tests-self-require ()
  "A file that requires the feature it provides is a cycle of one, and
naming its own definitions is no reach upward."
  (should (equal (romacs-lint-modules-tests--modules
                  '(("lisp/ui/romacs-self.el"
                     ";;; romacs-self.el --- x  -*- lexical-binding: t -*-"
                     "(require 'romacs-self)"
                     "(defun romacs-self-run () \"Run.\" (romacs-self--step))"
                     "(defun romacs-self--step () \"Step.\" 1)"
                     "(provide 'romacs-self)"))
                  "lisp/ui/romacs-self.el")
                 '(("lisp/ui/romacs-self.el" "2 error: requires lisp/ui/romacs-self.el, which closes a require cycle: lisp/ui/romacs-self.el -> lisp/ui/romacs-self.el")))))

(ert-deftest romacs-lint-modules-tests-upward ()
  "A lower file that names a function, a variable, a keymap or a mode a
higher one defines, the higher requiring it through a middle one, reaches
upward: a `declare-function' and a valueless `defvar' too.  The lower file
is told, and the higher one at the `require' the way down starts with."
  (let* ((top "lisp/agents/romacs-agent-top.el")
         (results
          (romacs-lint-modules-tests--modules
           `(("lisp/agents/romacs-agent-base.el"
              ";;; romacs-agent-base.el --- x  -*- lexical-binding: t -*-"
              "(declare-function romacs-agent-top-run \"romacs-agent-top\" ())"
              "(defvar romacs-agent-top-map)"
              "(defun romacs-agent-base-go () \"Go.\" (romacs-agent-top-run) (keymapp romacs-agent-top-map))"
              "(defun romacs-agent-base-mode-p () \"Mode.\" (derived-mode-p 'romacs-agent-top-mode) romacs-agent-top-mode-map)"
              "(provide 'romacs-agent-base)")
             ("lisp/agents/romacs-agent-mid.el"
              ";;; romacs-agent-mid.el --- x  -*- lexical-binding: t -*-"
              "(require 'romacs-agent-base)"
              "(defun romacs-agent-mid-go () \"Go.\" (romacs-agent-base-go))"
              "(provide 'romacs-agent-mid)")
             (,top
              ";;; romacs-agent-top.el --- x  -*- lexical-binding: t -*-"
              "(require 'romacs-agent-mid)"
              "(defun romacs-agent-top-run () \"Run.\" (romacs-agent-mid-go))"
              "(defvar-keymap romacs-agent-top-map :doc \"Keys.\" \"r\" #'romacs-agent-top-run)"
              "(define-derived-mode romacs-agent-top-mode special-mode \"Top\" \"Top.\")"
              "(provide 'romacs-agent-top)"))
           "lisp/agents/romacs-agent-base.el" "lisp/agents/romacs-agent-mid.el" top))
         (of (concat " of " top ", a higher layer that requires this file"))
         (below "2 warning: lisp/agents/romacs-agent-base.el, which this file requires, names its "))
    (should (equal (cdr (assoc "lisp/agents/romacs-agent-base.el" results))
                   (list (concat "2 warning: names `romacs-agent-top-run'" of)
                         (concat "3 warning: in romacs-agent-top-map: names `romacs-agent-top-map'" of)
                         (concat "4 warning: in romacs-agent-base-go: names `romacs-agent-top-run'" of)
                         (concat "4 warning: in romacs-agent-base-go: names `romacs-agent-top-map'" of)
                         (concat "5 warning: in romacs-agent-base-mode-p: names `romacs-agent-top-mode'" of)
                         (concat "5 warning: in romacs-agent-base-mode-p: names `romacs-agent-top-mode-map'" of))))
    (should-not (cdr (assoc "lisp/agents/romacs-agent-mid.el" results)))
    (should (equal (cdr (assoc top results))
                   (list (concat below "`romacs-agent-top-run'")
                         (concat below "`romacs-agent-top-map' (in romacs-agent-top-map)")
                         (concat below "`romacs-agent-top-run' (in romacs-agent-base-go)")
                         (concat below "`romacs-agent-top-map' (in romacs-agent-base-go)")
                         (concat below "`romacs-agent-top-mode' (in romacs-agent-base-mode-p)")
                         (concat below "`romacs-agent-top-mode-map' (in romacs-agent-base-mode-p)"))))))

(ert-deftest romacs-lint-modules-tests-tests-exempt ()
  "A test file is no subsystem: it may reach any internal.  Through the
lint, a ui file's reach into the agents' internals is reported."
  (let* ((test-file '("test/romacs/lisp/romacs-agent-core-tests.el"
                      ";;; romacs-agent-core-tests.el --- x  -*- lexical-binding: t -*-"
                      "(require 'romacs-agent-core)"
                      "(defun romacs-agent-core-tests--x () (romacs-agent--secret) romacs-agent--state)"))
         (results (romacs-lint-modules-tests--modules (list romacs-lint-modules-tests--core romacs-lint-modules-tests--panel test-file)
                                                      (car test-file))))
    (should (equal results (list (list (car test-file)))))
    (let ((linted (romacs-lint-modules-tests--tree-lint (list romacs-lint-modules-tests--core romacs-lint-modules-tests--panel test-file))))
      (should (cl-some (lambda (finding) (string-match-p "^3 warning: in romacs-panel-show: reaches `romacs-agent--secret'" finding))
                       (cdr (assoc "lisp/ui/romacs-panel.el" linted))))
      (should-not (cl-some (lambda (finding) (string-match-p "reaches `" finding))
                       (cdr (assoc (car test-file) linted)))))))

(ert-deftest romacs-lint-modules-tests-ratchet ()
  "A module finding the base also gives is the same finding, wherever its
line moved: the base's copy, linted outside the tree with
`romacs-lint-root' as tools/romacs-lint lints it, gives the old reach with
the same text, so only the new one counts."
  (let ((root (file-name-as-directory (make-temp-file "romacs-lint-modules-" t)))
        (copy (file-name-as-directory (make-temp-file "romacs-lint-base-" t)))
        (key (lambda (finding) (car (split-string (nth 2 finding) "; fix: ")))))
    (unwind-protect
        (let* ((path "lisp/ui/romacs-panel.el")
               (base `(,path ,(nth 1 romacs-lint-modules-tests--panel) ";; Older." ,@(nthcdr 2 (butlast romacs-lint-modules-tests--panel 2))
                             "(provide 'romacs-panel)"))
               (head (progn (romacs-lint-modules-tests--write-tree root (list romacs-lint-modules-tests--core romacs-lint-modules-tests--panel))
                            (make-directory (expand-file-name "lisp/ui" copy) t)
                            (with-temp-file (expand-file-name path copy) (insert (string-join (cdr base) "\n") "\n"))
                            (cl-remove-if-not (lambda (f) (string-search "reaches `" (nth 2 f)))
                                              (romacs-lint-file (expand-file-name path root)))))
               (old (let ((romacs-lint-root root))
                      (cl-remove-if-not (lambda (f) (string-search "reaches `" (nth 2 f)))
                                        (romacs-lint-file (expand-file-name path copy))))))
          (should (equal (mapcar #'car old) '(4)))
          (should (equal (mapcar #'car head) '(3 4)))
          (should (equal (cl-set-difference (mapcar key head) (mapcar key old) :test #'equal)
                         '("in romacs-panel-state: reaches `romacs-agent--state', internal to lisp/agents/romacs-agent-core.el of subsystem agents"))))
      (delete-directory root t)
      (delete-directory copy t))))

(ert-deftest romacs-lint-modules-tests-domains ()
  "A subsystem is the domain, the first directory under lisp/: its
subdirectories share it.  A native file `runtime' names owns its namespace
beside the domain's inherited files, which own nothing; a listed
directory makes no file of it own."
  (let ((root (file-name-as-directory (make-temp-file "romacs-lint-domains-" t)))
        (files
         '(("lisp/agents/chat/romacs-agent-core.el"
            ";;; romacs-agent-core.el --- x  -*- lexical-binding: t -*-"
            "(defun romacs-agent--secret () \"Secret.\" 1)"
            "(provide 'romacs-agent-core)")
           ("lisp/languages/lean/lean-mode.el"
            ";;; lean-mode.el --- x  -*- lexical-binding: t -*-"
            "(defun lean--internal () \"Internal.\" 1)"
            "(provide 'lean-mode)")
           ("lisp/languages/python.el"
            ";;; python.el --- x  -*- lexical-binding: t -*-"
            "(defun python--internal () \"Internal.\" 1)"
            "(provide 'python)")
           ("lisp/ui/themes/romacs-theme.el"
            ";;; romacs-theme.el --- x  -*- lexical-binding: t -*-"
            "(defun romacs-theme--stock () \"Stock.\" 1)"
            "(provide 'romacs-theme)")
           ("lisp/ui/romacs-panel.el"
            ";;; romacs-panel.el --- x  -*- lexical-binding: t -*-"
            "(require 'romacs-theme)"
            "(defun romacs-panel-show () \"Show.\" (romacs-theme--stock) (romacs-agent--secret) (lean--internal) (python--internal))"
            "(provide 'romacs-panel)"))))
    (unwind-protect
        (let ((own (lambda (path) (romacs-lint-modules-own-file-p (expand-file-name path root) root)))
              (panel (expand-file-name "lisp/ui/romacs-panel.el" root)))
          (romacs-lint-modules-tests--write-tree root files)
          (should (funcall own "lisp/languages/lean/lean-mode.el"))
          (should (funcall own "lisp/ui/themes/romacs-theme.el"))
          (should-not (funcall own "lisp/languages/python.el"))
          (should-not (funcall own "lisp/ui/themes/unlisted.el"))
          (should (equal (mapcar #'romacs-lint-modules-tests--what
                                 (romacs-lint-modules-findings
                                  panel (car (romacs-lint-read (romacs-lint--file-text panel))) root))
                         '("3 warning: in romacs-panel-show: reaches `romacs-agent--secret', internal to lisp/agents/chat/romacs-agent-core.el of subsystem agents"
                           "3 warning: in romacs-panel-show: reaches `lean--internal', internal to lisp/languages/lean/lean-mode.el of subsystem languages"))))
      (delete-directory root t))))

(provide 'romacs-lint-modules-tests)
;;; romacs-lint-modules-tests.el ends here
