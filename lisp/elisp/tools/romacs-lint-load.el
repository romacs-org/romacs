;;; romacs-lint-load.el --- Load what is linted, the linter's own files too  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A linted file is loaded first, for its calls are held to what it defines.
;; One may be a copy of a file the linter itself runs on, as a base's always
;; is.  Its definitions would then do the linting: a function of the copy given
;; what the others pass now, or a struct made with its slots.  So the linter's
;; files are loaded again after such a copy, whose functions are kept aside:
;; its own calls are held to them.

;;; Code:

(require 'cl-lib)
(let ((sibling (and load-file-name (expand-file-name "romacs-call.el" (file-name-directory load-file-name)))))
  (require 'romacs-call (and sibling (file-exists-p sibling) sibling)))

(defvar romacs-lint-load--directory
  (file-name-directory (or load-file-name (locate-library "romacs-lint-load") default-directory))
  "Where the linter at work is, even while a copy of this file is loaded.")

(defvar romacs-lint-load-replaced nil
  "Each function of the linter that the linted files define too, with their
definition of it.  `romacs-lint-files' binds it for a run.")

(defun romacs-lint-load--own ()
  "The `load-history' entries of the linter's files, what they need first."
  (let ((own (concat "\\`" (regexp-quote romacs-lint-load--directory) "romacs-\\(?:lint\\|call\\)[^/]*\\.el\\'")))
    (reverse (cl-remove-if-not (lambda (entry) (and (car entry) (string-match-p own (car entry)))) load-history))))

(defun romacs-lint-load--definitions (entries)
  "Each function `load-history' ENTRIES define, with its definition now."
  (cl-loop for (_ . items) in entries
           nconc (cl-loop for (kind . name) in (cl-remove-if-not #'consp items)
                          when (eq kind 'defun) collect (cons name (symbol-function name)))))

(defun romacs-lint-load--each (files)
  "Load Lisp FILES, the ones that fail once more after the rest.
Return (FILE . ERROR) for each that still does not load."
  (let ((try (lambda (file) (condition-case err (progn (load file nil t t) nil)
                              (error (cons file (error-message-string err)))))))
    (delq nil (mapcar (lambda (failure) (funcall try (car failure)))
                      (delq nil (mapcar try files))))))

(defun romacs-lint-load-files (files)
  "Load Lisp FILES and leave the linter as it was.
Return (FILE . ERROR) for each that does not load."
  (let* ((own (romacs-lint-load--own))
         (before (romacs-lint-load--definitions own))
         (unloaded (romacs-lint-load--each files)))
    (setq romacs-lint-load-replaced
          (cl-loop for (name . definition) in before
                   for now = (symbol-function name)
                   unless (eq definition now) collect (cons name now)))
    (when romacs-lint-load-replaced
      (dolist (entry own) (load (car entry) nil t t)))
    unloaded))

(defun romacs-lint-load-arity (function)
  "FUNCTION's `romacs-call-arity' as the linted files have it.
An alias they leave alone may name a function they define."
  (let ((definition function))
    (while (and definition (symbolp definition))
      (setq definition (alist-get definition romacs-lint-load-replaced (symbol-function definition))))
    (romacs-call-arity definition)))

(provide 'romacs-lint-load)
;;; romacs-lint-load.el ends here
