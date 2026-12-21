;;; romacs-call.el --- Inspect loaded function signatures and caller guidance -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Shared queries for the linter and debugger. Autoloads stay dormant.

;;; Code:

(defun romacs-call-cost (function)
  "Describe known costs of the primitive behind FUNCTION, or nil.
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
           "Copies all but the last sequence and shares the last argument. Check growth, order and shared tails before changing list construction."))
        ("nconc"
         '(:work splice :guidance
           "Walks and can mutate nonfinal lists. Only splice lists you own. Repeated tail insertion can be quadratic."))
        ("concat"
         '(:work string-build :guidance
           "Repeatedly concatenating a growing string can copy a quadratic amount of text. Collect pieces and join once."))))))

(declare-function romacs--load-source-stamp "prims/load_progress.rs" (file))

(defun romacs-call-binding (symbol)
  "Return (CHAIN . DEFINITION) following up to 16 cells from SYMBOL.
CHAIN ends with the target.  DEFINITION is the live cell, nil if
missing.  Return nil for a cycle or longer chain.  Never autoload."
  (let ((cell symbol) (remaining 16) chain)
    (while (and cell (symbolp cell) (> remaining 0))
      (push cell chain)
      (setq cell (symbol-function cell)
            remaining (1- remaining)))
    (and chain (or (null cell) (not (symbolp cell)))
         (cons (nreverse chain) cell))))

(defun romacs-call--signature (symbol definition)
  "Classify SYMBOL's terminal DEFINITION without invoking it."
  (cond ((null definition) 'missing)
        ((autoloadp definition) 'autoload)
        ((macrop definition) 'macro)
        ((special-form-p symbol) 'special)
        (t (func-arity definition))))

(defun romacs-call-signature (symbol)
  "Return SYMBOL's arity or missing, autoload, macro, special or unknown.
Resolve aliases without loading a library.  Accept nil for a missing name."
  (condition-case nil
      (romacs-call--signature symbol (and symbol (indirect-function symbol)))
    (error 'unknown)))

(defun romacs-call--source (file)
  "Identify the VM's selected source for autoload FILE, up to 1 MiB."
  (let ((stamp (romacs--load-source-stamp file)))
    (list :library (substring-no-properties file) :path (car stamp) :sha256 (cdr stamp))))

(defun romacs-call--observe (symbol source)
  "Capture SYMBOL's binding and optional SOURCE evidence."
  (save-match-data
    (condition-case err
        (let ((binding (romacs-call-binding symbol)))
          (if (null binding)
              (list nil :unknown 'alias-limit)
            (let* ((cell (cdr binding))
                   (signature (if (eq (car-safe cell) 'keymap) 'keymap
                                (romacs-call--signature symbol cell))))
              (cons cell
                    (append (list :chain (car binding) :signature signature)
                            (when (eq signature 'autoload)
                              (if source (romacs-call--source (cadr cell))
                                (list :library (substring-no-properties (cadr cell))))))))))
      (error (list nil :unknown (car err))))))

(defun romacs-call--report (before now)
  "Compare private observations BEFORE and NOW and return detached data."
  (let* ((old (cdr before)) (new (cdr now))
         (reason (cond ((or (plist-get old :unknown) (plist-get new :unknown)) 'unknown)
                       ((not (equal (plist-get old :chain) (plist-get new :chain))) 'alias)
                       ((not (equal (plist-get old :signature) (plist-get new :signature))) 'signature)
                       ((not (eq (car before) (car now))) 'binding)
                       ((not (equal old new)) 'autoload))))
    (list :status (cond ((eq reason 'unknown) 'unknown) (reason 'expired) (t 'same-now))
          :reason reason
          :before (romacs-call--copy old) :now (romacs-call--copy new))))

(defun romacs-call--copy (facts)
  "Copy FACTS including mutable strings for the caller."
  (mapcar (lambda (item) (if (stringp item) (copy-sequence item) item))
          (copy-tree facts)))

;;;###autoload
(defun romacs-call-watch (symbol &optional source)
  "Return a zero-argument check of SYMBOL's current function binding.
Call it before relying on an observation, in this VM.  The report
compares :before and :now with :status same-now, expired or unknown.
Check alias symbols, terminal identity, signature and autoload name.
With SOURCE, also resolve dormant autoloads through the VM and hash
up to 1 MiB of local source.  Lookup failures give unknown.
No code is loaded from the target.  This holds the original binding
until discarded.  It cannot detect intervening changes since undone,
in-place edits to function bodies, keymaps or captured state."
  (unless (and symbol (symbolp symbol)) (signal 'wrong-type-argument (list 'symbolp symbol)))
  (let ((before (romacs-call--observe symbol source)))
    (lambda () (romacs-call--report before (romacs-call--observe symbol source)))))

(defun romacs-call-source-alias (form)
  "Return the literal name of a function replaced by FORM, if any."
  (pcase form
    (`(,(or 'defalias 'fset 'autoload 'define-obsolete-function-alias)
       (,(or 'quote 'function) ,(and name (pred symbolp))) . ,_)
     name)))

(defun romacs-call-index-alias (form own)
  "Keep source replacements in FORM from inheriting host signatures in OWN."
  ;; The draft is indexed first and takes precedence over its dependencies.
  (when-let* ((name (romacs-call-source-alias form))
              ((not (gethash name own))))
    (cond
     ((memq name '(dolist dotimes)) (puthash name 'macro own))
     ;; An autoload leaves an existing definition intact in either load order.
     ((eq (car form) 'autoload) nil)
     (t (puthash name (if (ignore-errors (macrop name)) 'macro 'unknown) own)))))

(defun romacs-call-arglist-arity (arglist)
  "The (MIN . MAX) ARGLIST declares."
  (let ((min 0) (max 0) (state 'required))
    (dolist (name arglist)
      (pcase name
        ('&optional (setq state 'optional))
        ((or '&rest '&key '&body) (setq state 'rest max 'many))
        (_ (pcase state
             ('required (setq min (1+ min) max (1+ max)))
             ('optional (setq max (1+ max)))))))
    (cons min max)))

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
