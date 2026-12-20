;;; romacs-call.el --- Inspect loaded function signatures and caller guidance -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Shared queries for the linter and debugger. Autoloads stay dormant.

;;; Code:

(defun romacs-call-arity (function)
  "Return FUNCTION's (MIN . MAX), or nil for macros, autoloads and unknowns."
  (let ((definition (indirect-function function)))
    (and definition (not (autoloadp definition)) (not (macrop definition))
         (ignore-errors (func-arity definition)))))

(defun romacs-call-takes-p (arity argc)
  "Return non-nil when a function of ARITY takes ARGC arguments."
  (and (>= argc (car arity)) (or (not (integerp (cdr arity))) (<= argc (cdr arity)))))

(defun romacs-call-range (arity)
  "Describe the expected argument count for ARITY."
  (cond ((equal (car arity) (cdr arity)) (number-to-string (car arity)))
        ((eq (cdr arity) 'many) (format "at least %d" (car arity)))
        (t (format "%d to %s" (car arity) (cdr arity)))))

(defun romacs-call-parameters (definition &optional limit)
  "Return DEFINITION's recorded parameter symbols, or nil if unknown.
If LIMIT is given, omit longer signatures.  Never read documentation."
  (let ((args (and (closurep definition) (aref definition 0))))
    (and (consp args) (or (null limit) (null (nthcdr limit args)))
         (proper-list-p args) (not (memq nil (mapcar #'symbolp args))) args)))

(defun romacs-call-hint (function)
  "Return the caller guidance declared on FUNCTION, if any."
  (let ((declared (get function 'romacs-lint-hint)))
    (and (stringp declared) declared)))

(provide 'romacs-call)
;;; romacs-call.el ends here
