;;; romacs-call.el --- Inspect loaded function signatures and caller guidance -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Shared queries for the linter and debugger. Autoloads stay dormant.

;;; Code:

(defun romacs-call-cost (function)
  "Describe work done by the current primitive behind FUNCTION, or nil.
Return a plist with a :work category and :guidance for callers.
These are algorithmic properties of specific inputs, not timings.
Resolve aliases on every query and leave autoloads dormant."
  (let ((definition (indirect-function function)))
    (when (subrp definition)
      (pcase (subr-name definition)
        ((or "nth" "nthcdr" "elt")
         '(:work list-index :guidance
           "Indexing a list walks from its head. Use dolist for one pass or a vector with aref for repeated indexing."))
        ("length"
         '(:work list-length :guidance
           "Counting a list walks its spine. Cache an invariant length or test the remaining tail."))
        ((or "member" "memq" "memql" "assoc" "assq")
         '(:work list-search :guidance
           "A miss scans the list. For repeated searches consider a hash table with matching equality and duplicate handling."))
        ("append"
         '(:work copy-prefix :guidance
           "Copies all but the last sequence and shares the last argument. For repeated tail insertion use push and reverse once."))
        ("nconc"
         '(:work splice :guidance
           "Walks and can mutate nonfinal lists. Only splice lists you own. Repeated tail insertion can be quadratic."))
        ("concat"
         '(:work string-build :guidance
           "Repeatedly concatenating a growing string can copy a quadratic amount of text. Collect pieces and join once."))))))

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

(defconst romacs-call--thread-hint
  "Romacs lacks GNU Lisp threads (VM2-THREAD1). For pure work on snapshot data \
(VM2-ISOLATE), bind future to (isolate-spawn '(lambda (xs) (apply #'+ xs)) xs). \
Pass data separately, never a closure. Keep live buffers and UI on the main VM. \
Register (isolate-on-done future (lambda (done) (funcall callback (isolate-await done)))) \
and return. Use thaw before modifying the result.")

(dolist (name '(make-thread thread-join))
  (put name 'romacs-lint-hint romacs-call--thread-hint))

(defun romacs-call-hint (function &optional resolved)
  "Return the caller guidance declared on FUNCTION, if any.
RESOLVED means a source or live definition supplies FUNCTION."
  (let ((declared (get function 'romacs-lint-hint)))
    (and (stringp declared)
         (not (and (eq declared romacs-call--thread-hint) (or resolved (fboundp function))))
         declared)))

(provide 'romacs-call)
;;; romacs-call.el ends here
