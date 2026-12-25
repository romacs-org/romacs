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

(ert-deftest romacs-lint-own-tests-private-write ()
  "A private variable is written by its own file only, however it is written.
Reading one, binding one around a call and setting a hook are not writes."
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
                    "(defun romacs-owntest-view-c () \"C.\" (dolist (v '(romacs-owntest--two romacs-owntest--three)) (set v nil)))"
                    "(defun romacs-owntest-view-d () \"D.\""
                    "  (let ((romacs-owntest--one 1)) (setq romacs-owntest--one 2) (romacs-owntest-reset))"
                    "  (setq romacs-owntest--done-functions nil)"
                    "  (list romacs-owntest--two '(romacs-owntest--three) (gethash 1 romacs-owntest--table)))"))
                 (cl-loop for (line function name) in '((4 a one) (5 b table) (6 c two) (6 c three))
                          collect (list "romacs-owntest-state-view"
                                        (format "%d warning: in romacs-owntest-view-%s: writes `romacs-owntest--%s', private to lisp/ui/romacs-owntest-state.el"
                                                line function name))))))

(provide 'romacs-lint-own-tests)
;;; romacs-lint-own-tests.el ends here
