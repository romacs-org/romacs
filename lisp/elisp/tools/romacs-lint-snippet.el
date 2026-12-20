;;; romacs-lint-snippet.el --- Check draft calls against the running machine -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The file linter loads libraries and expands macros.  A draft for
;; romacs_eval must do neither.  Share the reader, lexical walk, arity
;; checks, owner properties and worker heuristic, skipping opaque forms.

;;; Code:
(require 'cl-lib)
(require 'romacs-lint)

(defun romacs-lint-snippet--read (source)
  "Read SOURCE with label definitions and named escapes made invalid.
Let the reader distinguish active syntax from comments and literal text."
  (unless (and (consp source) (or (null (car source)) (stringp (car source)))
               (stringp (cdr source)))
    (user-error "Expected (PATH . CODE) with string CODE and string or nil PATH"))
  (let* ((code (cdr source))
         (invalid (and (car source)
                       (string-match-p (format "[^%c-%c]" 0 #x10ffff) code)))
         (code (if invalid "" code))
         (case-fold-search nil)
         (safe (if (string-match-p "#[0-9]+=" code)
                   (replace-regexp-in-string "#[0-9]+=" "#<=" code t t)
                 code))
         (safe (if (string-search "\\N{" safe) (string-replace "\\N{" "\\u{" safe) safe))
         (line 1)
         (parsed (romacs-lint-modules-read safe (lambda (n) (setq line n))))
         (problem (if invalid "Expected UTF-8 Lisp source. File skipped." (cdr parsed))))
    (when (and problem
               (or (and (not (eq safe code))
                        (or (string-search "unsupported # reader syntax" problem)
                            (string-search "invalid Unicode escape" problem)))
                   (string-search "undefined numbered reference" problem)))
      (if (car source)
          (setq problem "Reader labels and named character escapes are unsupported. Analysis stopped here.")
        (user-error "Omit reader labels and named character escapes")))
    (list (car source) line problem (car parsed))))

(defun romacs-lint-snippet--definition (form)
  "Return (NAME . ARITY) for a plain defun FORM."
  (when (eq (car-safe form) 'defun)
    (unless (and (proper-list-p form) (cadr form) (symbolp (cadr form)) (cddr form)
                 (proper-list-p (nth 2 form)) (cl-every #'symbolp (nth 2 form)))
      (user-error "Expected (defun NAME (ARGS...) BODY...)"))
    (cons (cadr form) (romacs-lint--arglist-arity (nth 2 form)))))

(defun romacs-lint-snippet--events (form own)
  "Collect events for FORM, leaving macros in OWN opaque."
  (let ((romacs-lint--unexpanded own)
        (special (make-hash-table :test #'eq))
        events)
    (romacs-lint--walk (if (eq (car-safe form) 'defun)
                           (list 'function (cons 'lambda (cddr form)))
                         form)
                       nil nil special (lambda (event) (push event events)))
    (nreverse events)))

(defun romacs-lint-snippet--arity-message (name argc arity local)
  "Explain ARGC against ARITY, showing NAME's loaded parameters unless LOCAL."
  (let* ((definition (unless local (indirect-function name)))
         (args (and (closurep definition) (help-function-arglist definition t)))
         (print-length nil) (print-level nil))
    (format "Got %d arguments, expected %s%s." argc
            (if (equal (car arity) (cdr arity)) (car arity)
              (format "%s to %s" (car arity) (cdr arity)))
            (if (and (consp args) (proper-list-p args) (cl-every #'symbolp args))
                (format " for %S" (cons name args)) ""))))

(defun romacs-lint-snippet--missing (name)
  "Suggest a public API for unresolved NAME after exact guidance."
  (or (romacs-lint--call-hint name)
      (and (string-match-p "\\`\\(?:romacs-\\)?\\(?:async\\|worker\\|isolate\\)\\(?:-\\|\\'\\)"
                           (symbol-name name))
           (get 'make-thread 'romacs-lint-hint))
      (and (string-match-p (rx bos "romacs-" (optional "agent-" (optional "-")
                                                     (zero-or-more (+ alpha) "-"))
                               "session" (or "-" eos))
                           (symbol-name name))
           (get 'romacs-agent-list 'romacs-lint-discovery))
      "No function here. Check the name or load its defining library."))

(defun romacs-lint-snippet--call (event own targets emit)
  "Check a call EVENT against OWN definitions and the machine via EMIT."
  (pcase-let* ((`(,kind ,name ,argc ,known) event)
               (local (gethash name own)))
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
                  (arity (or local (romacs-lint--arity name)))
                  ((consp arity))
                  ((not (romacs-lint--takes-p arity argc))))
        (funcall emit "arity" "error" name
                 (romacs-lint-snippet--arity-message name argc arity local)))
      (unless (gethash name targets)
        (when-let* ((text (romacs-lint--obsolete name))) (funcall emit "obsolete" "warning" name text))
        (when-let* ((text (romacs-lint--call-hint name))) (funcall emit "owner-hint" "hint" name text)))))))

(defun romacs-lint-snippet--process-buffer (form known own emit)
  "Report unsafe process buffer uses in FORM to EMIT, respecting KNOWN and OWN."
  (pcase form
    (`(,(and head (or 'buffer-name 'kill-buffer 'set-buffer 'with-current-buffer))
       (process-buffer ,proc) . ,_)
     (unless (or (gethash 'process-buffer own) (member (cons 'process-buffer proc) known))
       (funcall emit "process-buffer" "warning" head
                (concat "A process can have no buffer. "
                        (if (memq head '(kill-buffer buffer-name))
                            "Here nil selects the current buffer. "
                          "Switching to nil can fail. ")
                        "Capture (process-buffer proc) once and check (buffer-live-p buf) "
                        "before using it. Keep independent cleanup outside the guard."))))))

(defun romacs-lint-snippet--worker-call (form own emit)
  "Report worker boundary mistakes in external call FORM via EMIT, respecting OWN."
  (pcase form
    (`(make-process . ,options)
     (pcase (plist-get options :command)
       (`(list ,program . ,args)
        (when (and (proper-list-p args) (member "--batch" args) (member "--eval" args)
                   (or (eq program 'invocation-name)
                       (equal program '(expand-file-name invocation-name invocation-directory))
                       (and (symbolp program) (member "-Q" args))))
          (when-let* ((hint (get 'make-thread 'romacs-lint-hint)))
            (funcall emit "batch-worker" "hint" 'make-process
                     (concat "If launching Lisp, keep a subprocess for a separate startup or process boundary. "
                             hint)))))))
    ((or `(isolate-spawn (lambda . ,_) . ,_)
         `(isolate-spawn (function (lambda . ,_)) . ,_))
     (funcall emit "worker-closure" "warning" 'isolate-spawn
              "A lexical lambda here creates a closure a worker cannot receive. \
Pass code and data separately, e.g. (isolate-spawn '(lambda (xs) (apply #'+ xs)) xs). \
Pass free values as arguments or :bindings. Keep live buffers in the main VM."))
    (`(isolate-await (isolate-spawn . ,_))
     (unless (gethash 'isolate-spawn own)
       (funcall emit "immediate-await" "hint" 'isolate-await
                "This caller waits for the worker. For interactive work return \
(isolate-on-done future (lambda (done) (funcall callback (thaw (isolate-await done))))). \
Before applying edits check buffer liveness and modification tick.")))))

(defun romacs-lint-snippet--form (form own targets emit)
  "Check FORM with local definitions OWN and TARGETS, passing findings to EMIT."
  (when (and (eq (car-safe form) 'cl-defstruct) (proper-list-p form))
    (when-let* ((spec (romacs-lint-snippet--struct-spec form)))
      (dolist (fn (romacs-lint-modules--accessors (car spec) (cdr spec) (cddr form)))
        (when (commandp fn)
          (funcall emit "accessor-command" "warning" fn
                   "Generated accessor shadows an editor command. Rename the slot or set :conc-name.")))))
  (let ((events (condition-case nil
                    (romacs-lint-snippet--events form own)
                  (wrong-type-argument
                   (funcall emit "malformed" "error" (if (symbolp (car-safe form)) (car-safe form) 'read)
                            "Check binding and assignment syntax. Variable names must be symbols.")
                   nil)))
        (name (and (eq (car-safe form) 'defun) (cadr form)))
        opaque)
    (dolist (event events)
      (pcase (car event)
        ((or 'call 'function) (romacs-lint-snippet--call event own targets emit))
        ('draft-call
         (romacs-lint-snippet--process-buffer (cadr event) (nth 2 event) own emit)
         (romacs-lint-snippet--worker-call (cadr event) own emit))
        ('unexpanded
         (romacs-lint-snippet--process-buffer (nth 2 event) (nth 3 event) own emit)
         (setq opaque t)
         (funcall emit "unexpanded" "hint" (cadr event) "Macro body unchecked. Keep the idiom. Use tools/romacs-lint for trusted files."))))
    (when (and name (not opaque))
      (when-let* ((calls (romacs-lint--inner-callees events))
                  ((not (cl-some (lambda (fn) (gethash fn own)) calls)))
                  (hint (romacs-lint--worker-hint name (list (cons name calls)))))
        (funcall emit "worker-candidate" "hint" name hint)))))

(defun romacs-lint-snippet--struct-spec (form)
  "Return the name and normalized options of a supported cl-defstruct FORM."
  (let* ((head (cadr form))
         (name (or (car-safe head) head))
         (raw (cdr-safe head))
         (options (and (proper-list-p raw)
                       (mapcar (lambda (x) (if (keywordp x) (list x) x)) raw))))
    (when (and name (symbolp name) (proper-list-p raw)
               (cl-every (lambda (x) (and (consp x) (proper-list-p x))) options))
      (cons name options))))

(defun romacs-lint-snippet--struct (form own)
  "Index ordinary cl-defstruct FORM in OWN without expanding it."
  (when-let* ((spec (romacs-lint-snippet--struct-spec form))
              (name (car spec)))
    (let ((options (cdr spec)))
      (cl-labels ((record (fn arity)
                    (when (and fn (symbolp fn) (not (gethash fn own)))
                      (puthash fn arity own))))
        (dolist (fn (romacs-lint-modules--accessors name options (cddr form)))
          (record fn '(1 . 1)))
        (when (or (not (assq :type options)) (assq :named options))
          (record (car (or (cdr (assq :predicate options))
                           (list (intern (format "%s-p" name))))) '(1 . 1)))
        (record (car (or (cdr (assq :copier options))
                         (list (intern (format "copy-%s" name))))) '(1 . 1))
        (let ((default (intern (format "make-%s" name))))
          (dolist (option options)
            (when (and (eq (car option) :constructor) (cdr option))
              (if (cddr option) (record (cadr option) 'unknown)
                (setq default (cadr option)))))
          (record default 'unknown))))))

(defun romacs-lint-snippet--extra (form own)
  "Recognize source functions even when the worker lacks their library."
  (when (and (consp form) (proper-list-p form))
    (cond
     ((eq (car form) 'cl-defstruct) (romacs-lint-snippet--struct form own))
     ((and (memq (car form) '(cl-defun defsubst cl-defsubst cl-defgeneric define-inline))
           (cadr form) (symbolp (cadr form)) (cddr form)
           (proper-list-p (nth 2 form)) (not (gethash (cadr form) own)))
      (let ((args (nth 2 form)))
        (puthash (cadr form)
                 (if (and (not (eq (car form) 'cl-defgeneric))
                          (cl-every #'symbolp args)
                          (not (cl-intersection args '(&key &allow-other-keys &aux))))
                     (romacs-lint--arglist-arity args)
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
        (cond
         (definition
          (unless (gethash (car definition) own)
            (puthash (car definition) (cdr definition) own)))
         ((and (memq (car-safe form) '(defmacro cl-defmacro))
               (consp (cdr form)) (cadr form) (symbolp (cadr form)))
          (unless (gethash (cadr form) own) (puthash (cadr form) 'macro own)))
         (t (romacs-lint-snippet--extra form own))))))
  own)

(defun romacs-lint-sources (sources &optional context)
  "Check direct calls across SOURCES without evaluating or expanding them.
Each entry is (PATH . CODE), with string CODE and string PATH or nil
for inline code.  Index CONTEXT after SOURCES without checking its bodies.
Repeated file hints and warnings carry all occurrence lines in :lines.
Return a plist with :findings (a vector) and :truncated (:false).  File findings
include :file.  Line numbers refer to top-level forms."
  (unless (and (proper-list-p sources) (proper-list-p context)) (user-error "Expected a list of sources"))
  (save-match-data
    (let* ((files (mapcar #'romacs-lint-snippet--read sources))
           (own (make-hash-table :test #'eq))
           (targets (romacs-lint-snippet--index files own))
           items)
      (when context (setq own (copy-hash-table own)))
      (dolist (source context)
        (let ((dep (romacs-lint-snippet--read source)))
          (when (nth 2 dep) (user-error "Cannot index %s: %s" (car dep) (nth 2 dep)))
          (romacs-lint-snippet--index (list dep) own)))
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
            (romacs-lint-snippet--form (cdr entry) own targets #'emit))))
      (list :findings (romacs-lint-snippet--group (nreverse items)) :truncated :false))))

(defun romacs-lint-code (code)
  "Check direct calls in Lisp CODE without running it.
Return findings as in `romacs-lint-sources'.  Skip macro bodies.
A worker candidate is a heuristic, not a proof."
  (romacs-lint-sources (list (cons nil code))))

(provide 'romacs-lint-snippet)
;;; romacs-lint-snippet.el ends here
