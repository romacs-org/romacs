;;; romacs-lint-own-tests.el --- The lint holds Romacs's own Lisp to its rules  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Each test lints files as the command does, each beside the good code its
;; rule could be mistaken about.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-lint)

(defun romacs-lint-own-tests--said (regexp &rest files)
  "What the lint says matching REGEXP of FILES, ((PATH . LINES)...), up to its fix.
They are the Lisp of a tree of their own, each below a first line."
  (let ((root (file-name-as-directory (make-temp-file "romacs-lint-own-" t))) romacs-lint-root)
    (unwind-protect
        (cl-flet ((write (path text)
                    (let ((file (expand-file-name path root)))
                      (make-directory (file-name-directory file) t)
                      (with-temp-file file (insert text))
                      file)))
          (write "Cargo.lock" "")
          (write "lisp/bundled.json" "{\"directories\": [\"ui\"], \"packages\": \"packages\"}")
          (cl-loop for (file . findings)
                   in (romacs-lint-files
                       (cl-loop for (path . lines) in files
                                collect (write path (string-join (cons ";;; x.el  -*- lexical-binding: t -*-" lines) "\n"))))
                   nconc (cl-loop for (line level text) in findings
                                  when (string-match-p regexp text)
                                  collect (list (file-name-base file)
                                                (format "%d %s: %s" line level (car (split-string text "; fix: ")))))))
      (delete-directory root t))))

(ert-deftest romacs-lint-own-tests-declared-library ()
  "A library the file loads needs no declaration, one that may be missing does."
  (should (equal (romacs-lint-own-tests--said
                  "says nothing"
                  '("lisp/ui/romacs-owntest-lib.el"
                    "(defun romacs-owntest-lib-one () \"One.\" 1)" "(defun romacs-owntest-lib-two () \"Two.\" 2)"
                    "(provide 'romacs-owntest-lib)")
                  '("lisp/ui/romacs-owntest-user.el"
                    "(require 'romacs-owntest-lib)" "(require 'ring nil t)" "(eval-when-compile (require 'avl-tree))"
                    "(declare-function romacs-owntest-lib-one \"romacs-owntest-lib\" ())"
                    "(declare-function ring-empty-p \"ring\" (ring))"
                    "(declare-function avl-tree-empty \"avl-tree\" (tree))"
                    "(declare-function sqlite-open \"crates/romacs-vm/src/prims/sqlite.rs\" (&optional file))"
                    "(declare-function range-remove \"range\" (range1 range2))"))
                 '(("romacs-owntest-user" "5 warning: `declare-function' of `romacs-owntest-lib-one' says nothing: the file requires `romacs-owntest-lib' as it loads")))))

(ert-deftest romacs-lint-own-tests-environment ()
  "Only xdg.el reads a base directory; the bootstrap has no xdg.el yet."
  (should (equal (romacs-lint-own-tests--said
                  "reads \\$"
                  '("lisp/ui/romacs-owntest-xdg.el"
                    "(defun romacs-owntest-state () \"State.\" (or (getenv \"XDG_STATE_HOME\") \"~/.local/state\"))"
                    "(defun romacs-owntest-early () \"Early.\" (getenv-internal \"XDG_CONFIG_HOME\"))"
                    "(defun romacs-owntest-desktop () \"Desktop.\" (getenv \"XDG_CURRENT_DESKTOP\"))"))
                 '(("romacs-owntest-xdg" "2 warning: in romacs-owntest-state: reads $XDG_STATE_HOME itself, and an empty or relative value counts as unset")))))

(ert-deftest romacs-lint-own-tests-private-write ()
  "A private variable is written by its own file only, however it is written.
Reading one, binding one around a call and setting a hook are not writes.
Nor does a `set' of a computed name write what a list beside it names."
  (should (equal (romacs-lint-own-tests--said
                  "writes `"
                  '("lisp/ui/romacs-owntest-state.el"
                    "(defvar romacs-owntest--one nil)" "(defvar romacs-owntest--table (make-hash-table))"
                    "(defvar romacs-owntest--two nil)" "(defvar romacs-owntest--three nil)"
                    "(defvar romacs-owntest--done-functions nil)"
                    "(defun romacs-owntest-reset () \"Reset.\" (setq romacs-owntest--one nil))"
                    "(provide 'romacs-owntest-state)")
                  '("lisp/ui/romacs-owntest-state-view.el"
                    "(require 'romacs-owntest-state)"
                    "(defvar romacs-owntest--one)"
                    "(defun romacs-owntest-view-a () \"A.\" (dolist (x '(1)) (push x (cdr romacs-owntest--one))))"
                    "(defun romacs-owntest-view-b (k) \"B.\" (puthash k t romacs-owntest--table))"
                    "(defun romacs-owntest-view-c () \"C.\" (set 'romacs-owntest--two nil) (makunbound 'romacs-owntest--three))"
                    "(defun romacs-owntest-view-d () \"D.\""
                    "  (let ((romacs-owntest--one 1)) (setq romacs-owntest--one 2) (romacs-owntest-reset))"
                    "  (setq romacs-owntest--done-functions nil)"
                    "  (set (intern \"romacs-owntest-other\") nil)"
                    "  (list romacs-owntest--two '(romacs-owntest--three) (gethash 1 romacs-owntest--table)))"))
                 (cl-loop for (line function name) in '((4 a one) (5 b table) (6 c two) (6 c three))
                          collect (list "romacs-owntest-state-view"
                                        (format "%d warning: in romacs-owntest-view-%s: writes `romacs-owntest--%s', private to lisp/ui/romacs-owntest-state.el"
                                                line function name))))))

(ert-deftest romacs-lint-own-tests-predicate ()
  "A predicate writes nothing but a memo, and a declaration covers one."
  (should (equal (romacs-lint-own-tests--said
                  "a predicate writes"
                  '("lisp/ui/romacs-owntest-asks.el"
                    "(defvar romacs-owntest--seen nil)"
                    "(defvar romacs-owntest--memo nil)"
                    "(defvar romacs-owntest--table (make-hash-table))"
                    "(defun romacs-owntest-seen-p (x) \"Seen X.\" (prog1 (memq x romacs-owntest--seen) (push x romacs-owntest--seen)))"
                    ";; Asks."
                    ";; SMELL(impure-predicate): romacs-owntest--memo, the last answer"
                    "(defun romacs-owntest-both-p (x) \"Both X.\" (setq romacs-owntest--memo x romacs-owntest--seen x))"
                    "(defun romacs-owntest-argument-p (x) \"Argument X.\" (setcar x nil))"
                    "(defun romacs-owntest-copied-p (x) \"Copied X.\" (setq x (copy-sequence x)) (setcar x nil))"
                    "(defun romacs-owntest-pure-p (xs) \"Pure XS.\""
                    "  (let ((n 0) (table (make-hash-table)))"
                    "    (dolist (x xs) (setq n (1+ n)) (puthash x n table))"
                    "    (setq xs (cdr xs))"
                    "    (with-memoization (gethash xs romacs-owntest--table) n)))"))
                 '(("romacs-owntest-asks" "5 warning: in romacs-owntest-seen-p: a predicate writes `romacs-owntest--seen'")
                   ("romacs-owntest-asks" "8 warning: in romacs-owntest-both-p: a predicate writes `romacs-owntest--seen'")
                   ("romacs-owntest-asks" "9 warning: in romacs-owntest-argument-p: a predicate writes `x'")))))

(ert-deftest romacs-lint-own-tests-guard-of-host ()
  "A guard is settled once the generation of hosts began with its primitive.
A younger one may be missing from a host that runs this Lisp."
  (let* ((above (file-name-as-directory (make-temp-file "romacs-lint-host-" t))) (root (concat above "tree/")))
    (unwind-protect
        (cl-flet ((commit (path text)
                    (let ((file (expand-file-name path root)))
                      (make-directory (file-name-directory file) t)
                      (with-temp-file file (insert text)))
                    (dolist (arguments '(("add" "-A") ("-c" "user.name=t" "-c" "user.email=t@t" "-c" "commit.gpgsign=false"
                                                       "commit" "-q" "-m" "x")))
                      (should (zerop (apply #'call-process "git" nil nil nil "-C" root arguments)))))
                  (hints (root)
                    (mapcar #'car (romacs-lint-own-findings
                                   '((1 . (defun a () (when (fboundp 'romacs--subr-effect) (pcase 1 (_ (fboundp 'romacs--rust-definition))))))
                                     (2 . (fboundp 'romacs-lint-own-findings))
                                     (3 . (fboundp 'romacs-owntest-none)))
                                   "" root)))
                  (site (name) (nth 2 (romacs--rust-definition (symbol-function name) nil))))
          (make-directory root)
          (should-not (hints root))
          (should (zerop (call-process "git" nil nil nil "init" "-q" root)))
          (commit "crates/romacs-vm/src/prims/subr.rs" (site 'romacs--subr-effect))
          (should-not (hints root))
          (commit "etc/romacs-runtime-epoch.d/2026-01-01-a" "x")
          (commit "crates/romacs-vm/src/prims/subr.rs" (concat (site 'romacs--subr-effect) "\n" (site 'romacs--rust-definition)))
          (should (equal (hints root) '(1)))
          (commit "etc/romacs-runtime-epoch.d/2026-01-02-b" "x")
          (should (equal (hints root) '(1 1)))
          ;; There the one commit has both, however young they are.
          (should (zerop (call-process "git" nil nil nil "clone" "-q" "--depth" "1"
                                       (concat "file://" root) (concat above "shallow"))))
          (should-not (hints (concat above "shallow/"))))
      (delete-directory above t))))

(provide 'romacs-lint-own-tests)
;;; romacs-lint-own-tests.el ends here
