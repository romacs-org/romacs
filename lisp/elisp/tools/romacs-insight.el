;;; romacs-insight.el --- Recheck direct source calls in one VM -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keep source sites separate from current function cells.  A caller owns
;; the recheck closure and can drop it to release the source and cell values.

;;; Code:
(require 'romacs-lint-snippet)

(defun romacs-insight--wrapped (form)
  "Return possible load-time forms inside a recognized wrapper FORM."
  (when (and (consp form) (proper-list-p form))
    (pcase (car form)
      ((or 'progn 'eval-and-compile 'eval-when-compile 'when 'unless 'if 'and 'or
           'static-if 'ignore-errors 'with-no-warnings)
       (cdr form))
      ((or 'let 'let* 'with-eval-after-load 'with-suppressed-warnings) (cddr form))
      ((or 'condition-case 'condition-case-unless-debug)
       (cons (nth 2 form) (mapcan (lambda (handler)
                                    (when (proper-list-p handler) (copy-sequence (cdr handler))))
                                  (nthcdr 3 form))))
      ('cond (apply #'append (cl-remove-if-not #'proper-list-p (cdr form)))))))

(defun romacs-insight--bindings (form own special &optional wrapped)
  "Record extra bindings in OWN and SPECIAL and return function names.
Treat definitions in WRAPPED code as possible replacements only."
  (pcase form
    (`(,(or 'defvar 'defvar-local 'defcustom 'defconst) ,(and name (pred symbolp)) . ,_)
     (puthash name t special) nil)
    ((and `(cl-defstruct . ,_) (guard wrapped))
     (let ((names (mapcar #'car (romacs-lint-modules-generated form))))
       (dolist (name names) (puthash name 'opaque-binding own))
       names))
    ((app romacs-call-source-alias (and name (pred identity)))
     (puthash name 'opaque-alias own) (list name))
    (_ (if-let* ((name (romacs-lint--name form (cons 'cl-defsubst romacs-lint--function-binders))))
           (progn
             (when (or wrapped (eq (car form) 'cl-defmethod))
               (puthash name 'opaque-binding own))
             (list name))
         (mapcan (lambda (item) (romacs-insight--bindings item own special t))
                 (romacs-insight--wrapped form))))))

(defun romacs-insight--read (text name)
  "Select one direct top-level defun NAME and index bindings in TEXT."
  ;; The snippet source reader flattens wrappers before returning forms.
  ;; Keep original boundaries and conservatively reject even literal uses.
  (when (or (string-match-p "#[0-9]+=" text) (string-search "\\N{" text))
    (user-error "Omit reader labels and named character escapes"))
  (pcase-let* ((`(,entries . ,problem) (romacs-lint-modules-read text))
               (own (make-hash-table :test #'eq))
               (special (make-hash-table :test #'eq))
               (matches nil))
    (when problem (user-error "%s" problem))
    (let ((forms (romacs-lint-modules-flatten entries)))
      (romacs-lint-snippet--index (list (list nil nil nil forms)) own)
      (dolist (entry forms)
        (when (memq name (romacs-insight--bindings (cdr entry) own special))
          (push entry matches))))
    (unless (and name (= 1 (length matches)) (eq (cadar matches) 'defun)
                 (memq (car matches) entries))
      (user-error "Expected one direct defun of %s" name))
    (list (caar matches) (cdar matches) own special)))

(defun romacs-insight--resolve (name watches)
  "Read NAME's binding and install one check per head in WATCHES if given."
  (let ((binding (romacs-call-binding name)))
    (unless binding (user-error "Cyclic or long alias from %s" name))
    (when (and watches (not (gethash name watches)))
      (puthash name (romacs-call-watch name) watches))
    binding))

(defun romacs-insight--call (path argc fn local)
  "Describe an ARGC call through PATH to FN, respecting LOCAL bindings."
  (let* ((prim (and (not local) (subrp fn) (subr-name fn)))
         (effect (and prim (romacs-lint--effect fn)))
         (work (and prim (plist-get (romacs-call-cost fn) :work)))
         (why (cond (local 'source-binding)
                    ((null fn) 'unbound)
                    ((autoloadp fn) 'autoload)
                    ((member prim '("funcall" "apply" "eval")) 'dynamic-target)
                    ((not prim) 'opaque-nonprimitive)
                    ((not effect) 'unclassified-primitive))))
    (list :name (car path) :argc argc :path path :primitive prim
          :effect (or effect 'unknown) :work (or work 'unknown) :unknown why)))

(defun romacs-insight--site (form own watches emit)
  "Report FORM via EMIT and choose how to walk it.
OWN holds source bindings.  WATCHES tracks the separate image path."
  (pcase-let* ((head (car form)) (argc (length (cdr form)))
               (`(,path . ,fn) (romacs-insight--resolve head watches))
               (local (cl-some (lambda (sym) (gethash sym own)) path))
               (loop (and (not local) (macrop fn) (romacs-lint--loop-let form))))
    (cond
     ((memq local '(opaque-alias opaque-binding))
      (funcall emit (list (if (eq local 'opaque-alias) 'source-alias 'source-binding)
                          head :image-path path)) nil)
     (loop (funcall emit (list 'surface-macro path)) loop)
     ((or (eq local 'macro) (and (not local) (macrop fn)))
      (let ((surface (and (not local) (memq head '(when unless)))))
        (funcall emit (list (if surface 'surface-macro 'unexpanded) path))
        (and surface 'arguments)))
     ((and (not local) (special-form-p head)) 'special)
     (t (funcall emit (list 'call (romacs-insight--call path argc fn local)))
        (if (or local fn (zerop argc)) 'arguments
          ;; An unresolved head may turn out to be a macro.
          (funcall emit (list 'omitted 'unresolved-arguments path)) nil)))))

(defun romacs-insight--hints (form own calls)
  "Mark loop findings for FORM without matching primitive CALLS as unverified.
Exclude operators shadowed by OWN even through an alias."
  (let ((seen (make-hash-table :test #'eq)) hints)
    (dolist (call calls)
      (let ((op (plist-get call :name)))
        (unless (eq (plist-get call :unknown) 'source-binding)
          (puthash op (if (equal (symbol-name op) (plist-get call :primitive))
                          'verified 'unverified) seen))))
    (romacs-lint-complexity-check
     form own
     (lambda (_rule _level op advice)
       (when-let* ((status (gethash op seen)))
         (push (list op (if (eq status 'verified) advice status)) hints))))
    (nreverse hints)))

(defun romacs-insight--observe (text name watches)
  "Observe direct calls in NAME's source TEXT and record image WATCHES."
  (pcase-let* ((`(,line ,form ,own ,special) (romacs-insight--read text name))
               (root (car (romacs-insight--resolve name watches)))
               (calls nil) (gaps nil) (state nil) (skip nil))
    (cl-labels ((visit (site env known special emit)
                  (pcase (romacs-insight--site site own watches emit)
                    ((and loop (pred consp)) (romacs-lint--walk-let loop env known special emit))
                    ('arguments
                     (dolist (term (cdr site)) (romacs-lint--walk term env known special emit)))
                    ('special (romacs-lint--walk-call site env known special emit))))
                (emit (event)
                  (pcase (car event)
                    ('call (push (cadr event) calls))
                    ('state (unless state (push '(state-access) gaps) (setq state t)))
                    ('surface-macro (push event gaps))
                    ((or 'source-alias 'source-binding 'unexpanded 'omitted)
                     (push event gaps) (setq skip t)))))
      (let ((romacs-lint--unexpanded own)
            (romacs-lint--direct-site #'visit))
        (when (equal (romacs-lint--cookie text) "nil") (emit '(state)))
        (romacs-lint--walk-lambda (nth 2 form) (cdddr form) nil nil special #'emit)))
    (setq calls (nreverse calls))
    (list :scope 'direct-source :name name :line line :image-path root
          :source-image-link 'unverified :calls calls :gaps (nreverse gaps)
          :coverage (if skip 'partial 'direct-sites)
          :loop-hints (if skip 'unchecked (romacs-insight--hints form own calls))
          :callbacks 'unknown :total-cost 'unknown :function-effect 'unknown)))

(defun romacs-insight--changed-cell (change)
  "Identify the first changed link or terminal cell in watch result CHANGE."
  (let ((old (plist-get (plist-get change :before) :chain))
        (new (plist-get (plist-get change :now) :chain)))
    (while (and (cdr old) (eq (cadr old) (cadr new)))
      (setq old (cdr old) new (cdr new)))
    (car old)))

(defun romacs-insight--check (source name report watches now)
  "Compare fresh NOW with SOURCE, WATCHES and NAME's previous REPORT."
  (let ((edited (not (equal source now))) changed unknown)
    (maphash (lambda (head check)
               (let ((result (funcall check)))
                 (pcase (plist-get result :status)
                   ('expired (push (romacs-insight--changed-cell result) changed))
                   ('unknown (push head unknown)))))
             watches)
    (cond
     ((or edited changed) (list :status 'stale :source-changed edited :cells (delete-dups changed)))
     (unknown (list :status 'unknown :reason 'binding :cells unknown))
     ((not (equal report (romacs-insight--observe now name nil)))
      '(:status stale :reason observations-changed))
     (t (list :status 'current-in-scope :coverage (plist-get report :coverage))))))

(defun romacs-insight--copy (value)
  "Copy lists and strings in a public report VALUE."
  (cond ((consp value) (mapcar #'romacs-insight--copy value))
        ((stringp value) (copy-sequence value))
        (t value)))

(defun romacs-insight-inspect (text name)
  "Inspect one top-level defun named NAME in TEXT.  Return (REPORT . RECHECK).
NAME is a symbol.  Use ordinary source without reader labels or named
character escapes or symbol shorthands.  No source forms are executed
or macros expanded.  Arbitrary macro-generated definitions are outside
the source index.
REPORT lists syntactic :calls, conditional primitive :work, declared
primitive :effect and :gaps.  Loop hints apply by operator.  An entry
(OP unverified) lacks a matching primitive for the advice.  Callbacks
and arguments of unresolved heads are outside the walk.  Total cost,
function effect and the link between source and image remain unverified.

Call RECHECK with fresh text from the same origin in this VM.  Its :status
is `current-in-scope' for equal text, identical observed function cells
and matching observations, `stale' for a change or `unknown' on error.
When :coverage is `partial', omitted bodies in :gaps remain unchecked.
It cannot detect intervening changes since restored, hidden bindings or
transitive callees.  Alias paths follow `romacs-call-binding' (16 cells)."
  (let* ((source (substring-no-properties text))
         (watches (make-hash-table :test #'eq))
         (report (save-match-data (romacs-insight--observe source name watches))))
    (cons (romacs-insight--copy report)
          (lambda (now)
            (save-match-data
              (condition-case err
                  (romacs-insight--check source name report watches now)
                (error (list :status 'unknown :reason (car err)))))))))

(provide 'romacs-insight)
;;; romacs-insight.el ends here
