;;; romacs-lint-snippet.el --- Check draft calls against the running machine -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The file linter loads libraries and expands macros.  A draft for
;; romacs_eval must do neither.  Share the reader, lexical walk, arity
;; checks, owner properties and worker heuristic, skipping opaque forms.

;;; Code:
(require 'cl-lib)
(require 'romacs-lint)
(require 'romacs-call)

(defun romacs-lint-snippet--definition (form)
  "Return (NAME . ARITY) for a plain defun FORM."
  (when (eq (car-safe form) 'defun)
    (unless (and (proper-list-p form) (cadr form) (symbolp (cadr form)) (cddr form)
                 (proper-list-p (nth 2 form)) (cl-every #'symbolp (nth 2 form)))
      (user-error "Expected (defun NAME (ARGS...) BODY...)"))
    (cons (cadr form) (romacs-call-arglist-arity (nth 2 form)))))

(defun romacs-lint-snippet--arity-message (name argc arity local)
  "Explain ARGC against ARITY, showing NAME's loaded parameters unless LOCAL."
  (let ((args (unless local (romacs-call-parameters (indirect-function name))))
        (print-length nil) (print-level nil))
    (format "Got %d arguments, expected %s%s." argc (romacs-call-range arity)
            (if args (format " for %S" (cons name args)) ""))))

(defun romacs-lint-snippet--guidance (name)
  "Return specific guidance for unresolved NAME, if available."
  (or (romacs-lint--call-hint name)
      (and (string-match-p "\\`\\(?:romacs-\\)?\\(?:async\\|worker\\|isolate\\)\\(?:-\\|\\'\\)"
                           (symbol-name name))
           (get 'make-thread 'romacs-lint-hint))
      (and (string-match-p (rx bos "romacs-" (optional "agent-" (optional "-")
                                                     (zero-or-more (+ alpha) "-"))
                               "session" (or "-" eos))
                           (symbol-name name))
           (get 'romacs-agent-list 'romacs-lint-discovery))))

(defun romacs-lint-snippet--missing (name)
  "Suggest a public API for unresolved NAME after exact guidance."
  (or (romacs-lint-snippet--guidance name)
      "Unknown to the lint worker. Check the name or library. With full access, include the name in image to check the live session."))

(defun romacs-lint-snippet--call (event own targets live emit)
  "Check a call EVENT against OWN, LIVE and the machine via EMIT."
  (pcase-let* ((`(,kind ,name ,argc ,known) event)
               (local (or (gethash name own) (and live (gethash name live)))))
    (when (eq kind 'function) (setq known argc argc nil))
    (cond
     ((and (not local) (not (fboundp name)))
      (unless (member (cons 'function name) known)
        (if (and argc (boundp name))
            (funcall emit "variable-as-function" "error" name
                     "Bound as a variable. Read its value without call parentheses.")
          (funcall emit "undefined" "warning" name
                   (romacs-lint-snippet--missing name)))))
     (t
      (when-let* ((argc)
                  (arity (or local (romacs-call-arity name)))
                  ((consp arity))
                  ((not (romacs-call-takes-p arity argc))))
        (funcall emit "arity" "error" name
                 (romacs-lint-snippet--arity-message name argc arity local)))
      (unless (gethash name targets)
        (when-let* ((text (romacs-lint--obsolete name))) (funcall emit "obsolete" "warning" name text))
        (when-let* ((text (romacs-lint--call-hint name local))) (funcall emit "owner-hint" "hint" name text)))))))

(defun romacs-lint-snippet--form (form own targets live declared emit)
  "Check FORM with OWN, TARGETS and LIVE signatures, passing findings to EMIT.
DECLARED is what the form's source declares dynamic, as returned by
`romacs-lint-snippet--declared'."
  (romacs-lint-modules-check-top-level form own emit)
  (let ((events (condition-case nil
                    (romacs-lint-modules-events form own (and (hash-table-p declared) declared))
                  (wrong-type-argument
                   (funcall emit "malformed" "error" (if (symbolp (car-safe form)) (car-safe form) 'read)
                            "Check binding and assignment syntax. Variable names must be symbols.")
                   nil)))
        (name (and (eq (car-safe form) 'defun) (cadr form)))
        opaque)
    (dolist (event events)
      (pcase (car event)
        ((or 'call 'function) (romacs-lint-snippet--call event own targets live emit))
        ('accumulator
         (unless (eq declared t)
           (funcall emit "special-accumulator" "hint" (cadr event) romacs-lint-binding-message)))
        ('draft-call
         (romacs-lint-modules-check-call (cadr event) (nth 2 event) own emit live))
        ('unexpanded
         (romacs-lint-modules-process-buffer (nth 2 event) (nth 3 event) own emit)
         (setq opaque t)
         (funcall emit "unexpanded" "hint" (cadr event) "Macro body unchecked. Keep the idiom. Use tools/romacs-lint for trusted files."))))
    (when (and name (not opaque) (not (eq declared t)))
      (when-let* ((calls (romacs-lint--inner-callees events))
                  ((not (cl-some (lambda (fn) (gethash fn own)) calls)))
                  (hint (romacs-lint--worker-hint form (romacs-lint--call-index (list (cons name calls))))))
        (funcall emit "worker-candidate" "hint" name hint)))))

(defun romacs-lint-snippet--extra (form own)
  "Recognize source functions even when the worker lacks their library."
  (when (and (consp form) (proper-list-p form))
    (cond
     ((and (memq (car form) '(define-derived-mode define-minor-mode define-globalized-minor-mode))
           (cadr form) (symbolp (cadr form)) (not (gethash (cadr form) own)))
      (puthash (cadr form) 'unknown own))
     ((eq (car form) 'cl-defstruct)
      (dolist (entry (romacs-lint-modules-generated form))
        (unless (gethash (car entry) own) (puthash (car entry) (cdr entry) own))))
     ((and (memq (car form) '(cl-defun defsubst cl-defsubst cl-defgeneric define-inline))
           (cadr form) (symbolp (cadr form)) (cddr form)
           (proper-list-p (nth 2 form)) (not (gethash (cadr form) own)))
      (let ((args (nth 2 form)))
        (puthash (cadr form)
                 (if (and (not (eq (car form) 'cl-defgeneric))
                          (cl-every #'symbolp args)
                          (not (cl-intersection args '(&key &allow-other-keys &aux))))
                     (romacs-call-arglist-arity args)
                   'unknown)
                 own))))))

(defun romacs-lint-snippet--group (items)
  "Group repeated file hints and warnings in ITEMS, retaining every line."
  (let ((seen (make-hash-table :test #'equal)) result)
    (dolist (item items)
      (let* ((key (and (plist-get item :file) (not (equal (plist-get item :level) "error"))
                       (mapcar (lambda (field) (plist-get item field)) '(:file :rule :symbol :message))))
             (first (and key (gethash key seen))))
        (if first
            (push (plist-get item :line) (cdr first))
          (when key (puthash key (list item (plist-get item :line)) seen))
          (push item result))))
    (maphash (lambda (_ group)
               (when (cddr group)
                 (nconc (car group) (list :lines (vconcat (nreverse (cdr group)))))))
             seen)
    (vconcat (nreverse result))))

(defun romacs-lint-snippet--index (files own)
  "Index FILES in OWN, recording arities, unknown signatures and macros."
  (dolist (file files)
    (dolist (entry (nth 3 file))
      (let* ((form (cdr entry))
             (definition (romacs-lint-snippet--definition form)))
        (romacs-call-index-alias form own)
        (cond
         (definition
          (unless (gethash (car definition) own)
            (puthash (car definition) (cdr definition) own)))
         ((and (memq (car-safe form) '(defmacro cl-defmacro))
               (consp (cdr form)) (cadr form) (symbolp (cadr form)))
          (unless (gethash (cadr form) own) (puthash (cadr form) 'macro own)))
         (t (romacs-lint-snippet--extra form own))))))
  own)

(defun romacs-lint-snippet--shape (arity)
  "Describe ARITY without printing any function or argument values."
  (cond ((symbolp arity) (symbol-name arity))
        ((equal (car arity) (cdr arity)) (number-to-string (car arity)))
        (t (format "%s..%s" (car arity) (cdr arity)))))

(defun romacs-lint-snippet--compare (observations own signatures)
  "Compare OBSERVATIONS with indexed OWN signatures before checking calls.
Record live SIGNATURES separately so draft macros retain their walk rules."
  (cl-loop for (name live worker) in observations
           for symbol = (intern-soft name)
           for source = (and symbol (gethash symbol own))
           for mismatch = (and source (not (memq 'unknown (list source live))) (not (equal source live)))
           for drift = (or mismatch (and (not (memq 'unknown (list live worker))) (not (equal live worker))))
           do (when (and symbol (not source) (not (eq live 'missing)))
                (when (and (not (equal live worker))
                           (or (eq live 'macro) (and (consp live) (eq worker 'macro))))
                  (puthash symbol live own))
                (when (or (consp live) (not (equal live worker)))
                  (puthash symbol live signatures)))
           collect
           (list :rule (if drift "image-drift" "image") :level "hint"
                 :symbol name :source (if source (romacs-lint-snippet--shape source) "unindexed")
                 :live (romacs-lint-snippet--shape live)
                 :worker (romacs-lint-snippet--shape worker)
                 :message
                 (cond (mismatch
                        "Indexed source takes precedence here. Check the live definition before calling and verify worker availability separately.")
                       ((eq live 'missing)
                        "Absent from the session. Load the defining library before calling it.")
                       ((eq worker 'missing)
                        "Absent from the lint worker. Pass :require '(feature) or self-contained quoted code to isolate-spawn. Test cold startup.")
                       (drift "Signatures differ. Check the source before reloading and verify the worker separately.")
                       ((memq 'unknown (list source live worker))
                        "Signature information is incomplete. Check the defining library.")
                       (t "Matching signatures do not establish matching implementations.")))))

(defun romacs-lint-snippet--declared (source file)
  "What SOURCE, parsed as FILE, declares dynamic: a table of the variables
its definitions declare, as the file lint keeps, or t when its cookie
asks for dynamic binding and every `let' binds dynamically."
  (if (equal (romacs-lint--cookie (cdr source)) "nil")
      t
    (let ((declared (make-hash-table :test #'eq)))
      (pcase-dolist (`(,_ . ,form) (nth 3 file)) (romacs-lint--declared-variables form declared))
      declared)))

(defun romacs-lint-snippet--declare (entries own live)
  "Index in OWN the functions ENTRIES declare that nothing else defines.
LIVE maps the session's signatures, or is nil."
  (pcase-dolist (`(,_ . ,form) entries)
    (when (and (eq (car-safe form) 'declare-function) (consp (cdr form))
               (symbolp (cadr form)) (not (fboundp (cadr form))) (not (gethash (cadr form) own))
               (not (and live (gethash (cadr form) live))))
      (puthash (cadr form) 'unknown own))))

(defun romacs-lint-sources (sources &optional context observations)
  "Check direct calls across SOURCES without evaluating or expanding them.
OBSERVATIONS lists (NAME LIVE WORKER) function signatures for comparison.
Each entry is (PATH . CODE), with string CODE and string PATH or nil
for inline code.  Index CONTEXT after SOURCES without checking its bodies.
Repeated file hints and warnings carry all occurrence lines in :lines.
Return a plist with :findings (a vector) and :truncated (:false).  File findings
include :file.  Line numbers refer to top-level forms."
  (unless (and (proper-list-p sources) (proper-list-p context)) (user-error "Expected a list of sources"))
  (save-match-data
    (let* ((files (mapcar #'romacs-lint-modules-source sources))
           (explicit (mapcar #'romacs-lint-modules-source context))
           (auto (romacs-lint-modules-dependencies (append files explicit)))
           (romacs-lint-modules--catalog (romacs-lint-modules-catalog (append files explicit auto)))
           (targets (romacs-lint-snippet--index files (make-hash-table :test #'eq)))
           (declared (cl-mapcar #'romacs-lint-snippet--declared sources files))
           (own (if (or explicit auto observations) (copy-hash-table targets) targets))
           (live (and observations (make-hash-table :test #'eq)))
           comparisons items)
      (dolist (dep explicit)
        (when (nth 2 dep) (user-error "Cannot index %s: %s" (car dep) (nth 2 dep)))
        (romacs-lint-snippet--index (list dep) own))
      (dolist (dep auto)
        (condition-case nil (romacs-lint-snippet--index (list dep) own) (user-error nil)))
      (setq comparisons (romacs-lint-snippet--compare observations own live))
      (dolist (file files) (romacs-lint-snippet--declare (nth 3 file) own live))
      (pcase-dolist (`(,path ,line ,problem ,forms) files)
        (cl-labels ((emit (rule level name message)
                      (when (and path (equal rule "variable-as-function"))
                        (setq level "warning"
                              message "Variable bound in worker. Check for a separate function in dependencies."))
                      (push (append (list :rule rule :level level :line line
                                          :symbol (symbol-name name) :message message)
                                    (and path (list :file path)))
                            items)))
          (when problem (emit "read" "error" 'read problem))
          (dolist (entry forms)
            (setq line (car entry))
            (romacs-lint-snippet--form (cdr entry) own targets live (car declared) #'emit))
          (romacs-lint-reach-check forms (lambda (at rule level name message)
                                           (setq line at)
                                           (emit rule level name message)))
          (pop declared)))
      (list :findings (vconcat comparisons (romacs-lint-snippet--group (nreverse items))) :truncated :false))))

(defun romacs-lint-code (code)
  "Check direct calls in Lisp CODE without running it.
Return findings as in `romacs-lint-sources'.  Skip macro bodies.
A worker candidate is a heuristic, not a proof."
  (romacs-lint-sources (list (cons nil code))))

(provide 'romacs-lint-snippet)
;;; romacs-lint-snippet.el ends here
