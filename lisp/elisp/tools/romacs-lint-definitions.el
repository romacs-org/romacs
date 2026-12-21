;;; romacs-lint-definitions.el --- What source defines, read without running it  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Record each function a source defines: its arity, `unknown', or `macro'
;; for a head whose arguments the walk must leave alone.  An alias takes
;; after its target, so a macro reached through one stays opaque.

;;; Code:

(require 'cl-lib)
(let ((file (and load-file-name (expand-file-name "romacs-lint-callback.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-callback (and file (file-exists-p file) file)))
(declare-function romacs-lint-modules-generated "romacs-lint-modules" (form))

(defun romacs-lint-definitions--alias (form)
  "The (NAME . TARGET) top-level FORM aliases, TARGET unevaluated, or nil."
  (pcase form
    (`(,(or 'defalias 'fset 'define-obsolete-function-alias)
       (,(or 'quote 'function) ,(and name (pred symbolp) (pred identity))) ,target . ,_)
     (cons name (pcase target
                  (`(,(or 'symbol-function 'indirect-function) ,cell) cell)
                  (_ target))))))

(defun romacs-lint-definitions--host (name)
  "How this machine defines NAME: `macro', an arity, or nil when unknown."
  (if (or (macrop name) (special-form-p name)) 'macro
    (let ((arity (romacs-call-arity name))) (and (consp arity) arity))))

(defun romacs-lint-definitions--resolve (name targets own)
  "Describe alias NAME through TARGETS, then OWN, then this machine.
A target that cannot be read leaves a macro of this machine opaque."
  (let ((target (gethash name targets)) (hops 16) next)
    (while (and (> hops 0)
                (setq next (pcase target
                             (`(,(or 'quote 'function) ,(and symbol (pred symbolp)))
                              (gethash symbol targets)))))
      (setq target next hops (1- hops)))
    (or (pcase target
          (`(,(or 'quote 'function) ,(and symbol (pred symbolp)))
           (or (gethash symbol own) (romacs-lint-definitions--host symbol)))
          ((or `(lambda ,args . ,_) `(,(or 'quote 'function) (lambda ,args . ,_)))
           (or (romacs-lint-callback-arglist args) 'unknown))
          ((or `(cons 'macro . ,_) `(quote (macro . ,_))) 'macro))
        (if (eq (romacs-lint-definitions--host name) 'macro) 'macro 'unknown))))

(defun romacs-lint-definitions-aliases (entries own)
  "Record in OWN each function ENTRIES, a list of (LINE . FORM), alias.
OWN must already hold what the sources define.  An alias of a macro
replaces a definition there.  Any other alias yields to it."
  (let ((targets (make-hash-table :test #'eq)))
    (pcase-dolist (`(,_ . ,form) entries)
      (when-let* ((alias (romacs-lint-definitions--alias form)))
        (puthash (car alias) (cdr alias) targets)))
    (maphash (lambda (name _)
               (let ((shape (romacs-lint-definitions--resolve name targets own)))
                 (when (or (eq shape 'macro) (not (gethash name own)))
                   (puthash name shape own))))
             targets)))

(defun romacs-lint-definitions-index (entries)
  "Index the functions ENTRIES, a list of (LINE . FORM), define."
  (let ((own (make-hash-table :test #'eq)))
    (pcase-dolist (`(,_ . ,form) entries)
      (when (and (consp form) (proper-list-p form))
        (pcase (car form)
          ((or 'defmacro 'cl-defmacro) (puthash (cadr form) 'macro own))
          ((or 'defun 'cl-defun 'defsubst 'cl-defsubst 'define-inline)
           (puthash (cadr form) (or (and (cddr form) (romacs-lint-callback-arglist (nth 2 form)))
                                    'unknown) own))
          ('cl-defgeneric (puthash (cadr form) 'unknown own))
          ('cl-defstruct
           (dolist (entry (romacs-lint-modules-generated form))
             (unless (gethash (car entry) own) (puthash (car entry) (cdr entry) own)))))))
    (romacs-lint-definitions-aliases entries own)
    own))

(provide 'romacs-lint-definitions)
;;; romacs-lint-definitions.el ends here
