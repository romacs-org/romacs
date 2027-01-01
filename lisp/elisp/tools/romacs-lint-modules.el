;;; romacs-lint-modules.el --- What a form of Romacs's own Lisp defines and names  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a top-level form of Romacs's own Lisp defines, requires and names,
;; which files are its own by lisp/bundled.json, and the checks of source
;; forms that expansion would erase.  romacs-lint-modules-graph.el holds a
;; file to the rest of the tree.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(let ((file (and load-file-name (expand-file-name "romacs-lint-callback.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-callback (and file (file-exists-p file) file)))
(let ((file (and load-file-name (expand-file-name "romacs-lint-complexity.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-complexity (and file (file-exists-p file) file)))
(let ((file (and load-file-name (expand-file-name "romacs-lint-guard.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-guard (and file (file-exists-p file) file)))
(let ((file (and load-file-name (expand-file-name "romacs-lint-loops.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-loops (and file (file-exists-p file) file)))
(let ((file (and load-file-name (expand-file-name "romacs-lint-read.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-read (and file (file-exists-p file) file)))

;;;; Reading

;; A trusted comparison may run a previous romacs-lint.el.
(defalias 'romacs-lint-modules-read #'romacs-lint-read)

(defun romacs-lint-modules--file-forms (file)
  "FILE's top-level forms as `romacs-lint-read' gives them, those
before a form that does not read."
  (car (romacs-lint-read (with-temp-buffer (insert-file-contents file) (buffer-string)))))

;;;; The tree's layout

(defun romacs-lint-modules--layout (root)
  "The tree at ROOT's lisp/bundled.json, as an alist, or nil."
  (let ((file (and root (expand-file-name "lisp/bundled.json" root))))
    (and file (file-readable-p file)
         (with-temp-buffer
           (insert-file-contents file)
           (json-parse-buffer :object-type 'alist :array-type 'list)))))

(defun romacs-lint-modules--relative (file root)
  "FILE's path from ROOT; for a base's copy outside ROOT, from its lisp/."
  (if (and root (file-in-directory-p file root))
      (file-relative-name file root)
    (and (string-match "/\\(lisp/.*\\)\\'" file) (match-string 1 file))))

(defun romacs-lint-modules--listed-p (relative layout)
  "Whether LAYOUT explicitly assigns RELATIVE to Romacs."
  (or (member relative (alist-get 'runtime layout))
      (member relative (alist-get 'owned layout))))

(defun romacs-lint-modules--own-p (relative layout)
  "Whether RELATIVE from the tree root belongs to Romacs under LAYOUT."
  (and layout relative (string-prefix-p "lisp/" relative)
       (not (string-prefix-p (concat "lisp/" (alist-get 'packages layout) "/")
                             relative))
       (not (member relative (alist-get 'files layout)))
       (or (string-prefix-p "romacs-" (file-name-nondirectory relative))
           (romacs-lint-modules--listed-p relative layout)
           (cl-some (lambda (dir) (string-prefix-p (concat "lisp/" dir "/") relative))
                    (alist-get 'off_path layout)))))

(defun romacs-lint-modules-own-file-p (file root)
  "Whether FILE is subject to Romacs's module checks under ROOT.
The manifest lists libraries without the romacs- prefix and VM directories.
FILE may be a base's copy outside ROOT, at its path under a lisp/."
  (romacs-lint-modules--own-p (romacs-lint-modules--relative file root)
                              (romacs-lint-modules--layout root)))

(defun romacs-lint-modules--subsystem (relative)
  "The first directory under lisp/ in RELATIVE, or lisp for loose files."
  (let ((parts (split-string relative "/")))
    (if (cddr parts) (cadr parts) "lisp")))

(defun romacs-lint-modules--namespaces (relative layout)
  "Name prefixes owned by RELATIVE under LAYOUT."
  (if (romacs-lint-modules--listed-p relative layout)
      (delete-dups (list "romacs" (car (split-string (file-name-base relative) "-"))))
    '("romacs")))

(defun romacs-lint-modules--owns-p (name namespaces)
  "Non-nil when symbol NAME is in one of NAMESPACES, name prefixes."
  (let ((text (symbol-name name)))
    (cl-some (lambda (prefix) (string-prefix-p (concat prefix "-") text)) namespaces)))

;;;; What a form defines, loads and names

(defun romacs-lint-modules--suffixed (name suffixes)
  "NAME with each of SUFFIXES appended, as symbols."
  (mapcar (lambda (suffix) (intern (concat (symbol-name name) suffix))) suffixes))

(defun romacs-lint-modules--accessors (name options slots)
  "Return slot accessor names for struct NAME with OPTIONS and SLOTS."
  (let* ((conc (assq :conc-name (cl-remove-if-not #'consp options)))
         (prefix (cond ((null (cdr conc)) (format "%s-" name)) ((cadr conc) (format "%s" (cadr conc))) (t ""))))
    (cl-loop for slot in (if (stringp (car slots)) (cdr slots) slots)
             for slot-name = (if (consp slot) (car slot) slot)
             when (and slot-name (symbolp slot-name) (not (keywordp slot-name)))
             collect (intern (concat prefix (symbol-name slot-name))))))

(defun romacs-lint-modules-struct-spec (form)
  "Return the name and normalized options of a supported cl-defstruct FORM."
  (let* ((head (cadr form))
         (name (or (car-safe head) head))
         (raw (cdr-safe head))
         (options (and (proper-list-p raw)
                       (mapcar (lambda (x) (if (keywordp x) (list x) x)) raw))))
    (when (and name (symbolp name) (proper-list-p raw)
               (cl-every (lambda (x) (and (consp x) (proper-list-p x))) options))
      (cons name options))))

(defun romacs-lint-modules-commands ()
  "Snapshot command names once per trusted lint batch."
  (let ((names (make-hash-table :test #'eq)))
    (mapatoms (lambda (name)
                (when (and (fboundp name) (ignore-errors (commandp name)))
                  (puthash name t names))))
    names))

(defun romacs-lint-modules-command-p (form)
  "Recognize mode commands and explicitly interactive functions in FORM."
  (pcase (car-safe form)
    ((or 'define-minor-mode 'define-globalized-minor-mode 'define-derived-mode)
     (let ((args (cdddr form)) (enabled t))
       (if (eq (car form) 'define-minor-mode)
           (dotimes (_ 3)
             (unless (keywordp (car args)) (pop args)))
         (pop args)
         (when (and (eq (car form) 'define-derived-mode) (not (keywordp (car args))))
           (pop args)))
       (while (keywordp (car args))
         (let ((key (pop args)) (value (pop args)))
           (when (eq key :interactive) (setq enabled value))))
       enabled))
    ((or 'defun 'cl-defun 'defsubst)
     (let ((body (nthcdr 3 form)))
       (while (or (stringp (car body)) (eq (car-safe (car body)) 'declare))
         (setq body (cdr body)))
       (eq (car-safe (car body)) 'interactive)))))

(defun romacs-lint-modules--unlabelled (code)
  "CODE with label definitions and named escapes made invalid, as long as it was.
Let the reader distinguish active syntax from comments and literal text."
  (let* ((case-fold-search nil)
         (safe (if (string-match-p "#[0-9]+=" code)
                   (replace-regexp-in-string
                    "#[0-9]+=" (lambda (label) (concat "#<" (make-string (- (length label) 2) ?=))) code t t)
                 code)))
    (if (string-search "\\N{" safe) (string-replace "\\N{" "\\u{" safe) safe)))

(defun romacs-lint-modules--unsupported-p (problem relabelled)
  "Whether PROBLEM comes from syntax drafts may not use, RELABELLED or not."
  (and problem
       (or (and relabelled
                (or (string-search "unsupported # reader syntax" problem)
                    (string-search "invalid Unicode escape" problem)))
           (string-search "undefined numbered reference" problem))))

(defun romacs-lint-modules-source (source &optional reader)
  "Read SOURCE, (PATH . CODE), by READER as (PATH LINE PROBLEM FORMS POS LEVEL).
PROBLEM is what the first form that does not read is, LINE and POS where
it starts and LEVEL what it amounts to.  The forms after it are read too."
  (unless (and (consp source) (or (null (car source)) (stringp (car source)))
               (stringp (cdr source)))
    (user-error "Expected (PATH . CODE) with string CODE and string or nil PATH"))
  (let* ((invalid (and (car source)
                       (string-match-p (format "[^%c-%c]" 0 #x10ffff) (cdr source))))
         (code (if invalid "" (cdr source)))
         (safe (romacs-lint-modules--unlabelled code))
         (line 1) (pos nil)
         (parsed (romacs-lint-read safe reader
                                   (lambda (at start said)
                                     (setq line at pos start)
                                     (not (romacs-lint-modules--unsupported-p said (not (eq safe code)))))
                                   t))
         (problem (if invalid "Expected UTF-8 Lisp source. File skipped." (cdr parsed)))
         (unsupported (romacs-lint-modules--unsupported-p problem (not (eq safe code)))))
    (when (and unsupported (null (car source)))
      (user-error "Omit reader labels and named character escapes"))
    (list (car source) line
          (if unsupported "Reader labels and named character escapes are unsupported. This form was skipped." problem)
          (romacs-lint-modules-flatten (car parsed)) pos (if unsupported "hint" "error"))))

(defvar romacs-lint-modules--catalog nil
  "Current batch's declared commands, structures, pre-load commands and features.")

(defun romacs-lint-modules-flatten (forms)
  "Expose definitions in unconditional top-level wrappers in FORMS."
  (cl-loop for entry in forms for form = (cdr entry)
           if (and (memq (car-safe form) '(progn eval-and-compile eval-when-compile))
                   (proper-list-p form))
           append (romacs-lint-modules-flatten
                   (mapcar (lambda (item) (cons (car entry) item)) (cdr form)))
           else collect entry))

(defun romacs-lint-modules-catalog (files &optional snapshot)
  "Collect commands and struct declarations across parsed FILES.
SNAPSHOT holds commands visible before a trusted load."
  (let ((commands (or snapshot (make-hash-table :test #'eq)))
        (structs (make-hash-table :test #'eq)) provided-features)
    (dolist (file files)
      (pcase-dolist (`(,_ . ,form) (nth 3 file))
        (when (and (consp form) (proper-list-p form))
          (dolist (feature (romacs-lint-modules--features 'provide form))
            (push feature provided-features))
          (cond
           ((romacs-lint-modules-command-p form) (puthash (cadr form) t commands))
           ((eq (car form) 'cl-defstruct)
            (when-let* ((spec (romacs-lint-modules-struct-spec form))
                        (name (car spec)))
              (unless (gethash name structs) (puthash name form structs))))))))
    (list commands structs snapshot provided-features)))

(defun romacs-lint-modules--slots (form)
  "Collect FORM's slots, following indexed includes at most once per type."
  (let ((seen (make-hash-table :test #'eq))
        (structs (cadr romacs-lint-modules--catalog))
        slots)
    (while (and form (not (gethash form seen)))
      (puthash form t seen)
      (let* ((body (cddr form))
             (parent (cadr (assq :include (cdr (romacs-lint-modules-struct-spec form))))))
        (setq slots (append (if (stringp (car body)) (cdr body) body) slots)
              form (and parent structs (gethash parent structs)))))
    slots))

(defun romacs-lint-modules-generated (form)
  "Return the generated (FUNCTION . ARITY) entries for struct FORM."
  (when-let* ((spec (romacs-lint-modules-struct-spec form))
              (name (car spec)))
    (let ((options (cdr spec)) entries)
      (cl-labels ((record (fn arity)
                    (when (and fn (symbolp fn)) (push (cons fn arity) entries))))
        (dolist (fn (romacs-lint-modules--accessors name options (romacs-lint-modules--slots form)))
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
          (record default 'unknown)))
      (delete-dups (nreverse entries)))))

(defun romacs-lint-modules-check-accessors (form emit)
  "Report generated functions of FORM that replace commands via EMIT."
  (when (and (eq (car-safe form) 'cl-defstruct) (proper-list-p form))
    (dolist (entry (romacs-lint-modules-generated form))
      (let ((fn (car entry)))
        (when (or (and romacs-lint-modules--catalog
                       (gethash fn (car romacs-lint-modules--catalog)))
                  (and (not (nth 2 romacs-lint-modules--catalog)) (commandp fn)))
          (funcall emit "accessor-command" "warning" fn
                   (format "Generated function `%s' shadows an editor command. Rename the slot or change the generating struct option (:conc-name, :constructor, :predicate or :copier)." fn)))))))

(defun romacs-lint-modules-dependencies (files)
  "Read direct literal requires of absolute FILES as data, once per path.
Search siblings and local Lisp directories. Never visit, load or expand."
  (let ((file-name-handler-alist nil)
        (seen (make-hash-table :test #'equal))
        (paths (cl-remove-if-not (lambda (dir) (and (stringp dir) (file-name-absolute-p dir))) load-path))
        found)
    (dolist (file files) (puthash (car file) t seen))
    (dolist (file files)
      (when (and (car file) (file-name-absolute-p (car file)))
        (let ((dirs (cons (file-name-directory (car file)) paths)))
          (dolist (entry (nth 3 file))
            (when-let* ((feature (car (romacs-lint-modules--features 'require (cdr entry))))
                        (name (symbol-name feature))
                        ((string-match-p (rx bos (+ (any alnum "_+-")) eos) name))
                        (path (locate-file (concat name ".el") dirs '("") #'file-regular-p))
                        ((not (gethash path seen))))
              (puthash path t seen)
              (when-let* ((dep (ignore-errors
                                 (let ((coding-system-for-read 'utf-8))
                                   (with-temp-buffer
                                     (insert-file-contents path)
                                     (romacs-lint-modules-source (cons path (buffer-string))))))))
                (unless (nth 2 dep) (push dep found))))))))
    (nreverse found)))

(defvar romacs-lint--unexpanded)
(declare-function romacs-lint--walk "romacs-lint" (form env known special emit))

(defun romacs-lint-modules-events (form own &optional special)
  "Collect events for FORM with SPECIAL variables, macros in OWN opaque."
  (let ((romacs-lint--unexpanded own)
        (special (or special (make-hash-table :test #'eq)))
        events)
    (romacs-lint--walk (if (eq (car-safe form) 'defun)
                           (list 'function (cons 'lambda (cddr form)))
                         form)
                       nil nil special (lambda (event) (push event events)))
    (nreverse events)))

(defun romacs-lint-modules-process-buffer (form known own emit)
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

(defun romacs-lint-modules-worker-call (form own emit)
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
    (`(isolate-spawn (,(or 'quote 'function) ,(and name (pred symbolp))) . ,args)
     (when (and (gethash name own) (not (memq :require args)) (not (memq :isolate args)))
       (funcall emit "worker-definition" "hint" name
                "The worker resolves this name in its own image. A draft definition is not sent. Use a self-contained quoted lambda or pass :require '(feature) after arguments and test cold startup.")))
    (`(isolate-await (isolate-spawn . ,_))
     (unless (gethash 'isolate-spawn own)
       (funcall emit "immediate-await" "hint" 'isolate-await
                "This caller waits for the worker. For interactive work return \
(isolate-on-done future (lambda (done) (funcall callback (thaw (isolate-await done))))). \
Before applying edits check buffer liveness and modification tick.")))))

(defun romacs-lint-modules-batch (paths)
  "Collect declarations before loading trusted PATHS."
  (let* ((files (cl-loop for path in paths
                         for file = (ignore-errors
                                      (with-temp-buffer
                                        (insert-file-contents path)
                                        (romacs-lint-modules-source (cons path (buffer-string)))))
                         when file collect file)))
    (romacs-lint-modules-catalog (append files (romacs-lint-modules-dependencies files))
                                 (romacs-lint-modules-commands))))

(defun romacs-lint-modules-guards (condition &optional negated env)
  "What CONDITION being true establishes: (function . F) for (fboundp \\='F),
(variable . V) for (boundp \\='V).  With NEGATED, what its being false does.
ENV distinguishes a local main-thread binding from the runtime flag."
  (pcase condition
    (`(,(or 'not 'null) ,inner) (romacs-lint-modules-guards inner (not negated) env))
    (`(,(or 'fboundp 'functionp) (,(or 'quote 'function) ,(and name (pred symbolp))))
     (unless negated (list (cons 'function name))))
    ;; VM2-THREAD1 keeps main-thread bound to nil for fallback branches.
    ((or (and 'main-thread (guard (not (assq 'main-thread env)))) `(featurep 'threads))
     (unless negated
       (mapcar (lambda (fn) (cons 'function fn))
               '(make-thread thread-join current-thread thread-live-p))))
    (`(boundp (quote ,(and name (pred symbolp))))
     (unless negated (list (cons 'variable name))))
    ((or `(process-buffer ,proc) `(buffer-live-p (process-buffer ,proc)))
     (and romacs-lint--unexpanded (not negated) (symbolp proc) (list (cons 'process-buffer proc))))
    ;; All of an `and' hold when it is true, none of an `or' when it is false.
    (`(,(and head (or 'and 'or)) . ,conditions)
     (and (eq (eq head 'or) (and negated t)) (proper-list-p conditions)
          (mapcan (lambda (each) (romacs-lint-modules-guards each negated env)) conditions)))))
(declare-function romacs-lint--bind "romacs-lint" (name used env special emit))

(defun romacs-lint-modules-shadow (name facts)
  "Drop FACTS about the process hidden by binding NAME."
  (if (and facts romacs-lint--unexpanded)
      (remove (cons 'process-buffer name) facts)
    facts))

(defun romacs-lint-modules-walk-conditional (form env known special emit)
  "Walk conditional bindings in FORM, keeping successful tests off the else path."
  (let ((bindings (cadr form)) (success known) (body (cddr form)))
    (when (proper-list-p bindings)
      (when (and (memq (car form) '(if-let when-let))
                 (<= (length bindings) 2) (not (listp (car bindings))))
        (setq bindings (list bindings)))
      (dolist (binding bindings)
        (let* ((pair (and (consp binding) (cdr binding)))
               (test (cond (pair (cadr binding)) ((consp binding) (car binding)) (t binding))))
          (romacs-lint--walk test env success special emit)
          (setq success (append (romacs-lint-modules-guards test nil env) success))
          (when pair
            (setq env (romacs-lint--bind (car binding) t env special emit))
            (setq known (romacs-lint-modules-shadow (car binding) known)
                  success (romacs-lint-modules-shadow (car binding) success)))))
      (if (memq (car form) '(if-let if-let*))
          (progn
            (romacs-lint--walk (car body) env success special emit)
            (dolist (term (cdr body)) (romacs-lint--walk term env known special emit)))
        (dolist (term body) (romacs-lint--walk term env success special emit))))))

(defun romacs-lint-modules-walk-macro (form env known special emit)
  "Walk recognized draft FORM without expansion.  Return non-nil if handled."
  (pcase (car form)
    ('ignore-errors
     (dolist (term (cdr form)) (romacs-lint--walk term env known special emit))
     t)
    ((or 'with-current-buffer 'with-temp-buffer 'save-current-buffer)
     (funcall emit '(state))
     (funcall emit (list 'draft-call form known))
     (dolist (term (cdr form)) (romacs-lint--walk term env known special emit))
     t)
    ((or 'when-let* 'if-let* 'and-let* 'when-let 'if-let)
     (romacs-lint-modules-walk-conditional form env known special emit)
     t)
    ((or 'cl-defstruct 'defface 'declare-function 'defcustom 'defvar-local)
     (funcall emit '(state))
     (when (and (memq (car form) '(defcustom defvar-local)) (cddr form))
       (romacs-lint--walk (nth 2 form) env known special emit))
     t)))

(defun romacs-lint-modules-comment (line lines)
  "The comment directly above LINE, a number, of LINES, a vector of strings."
  (mapconcat #'identity (cl-loop for at downfrom (- line 2) to 0
                                 while (string-match-p "\\`[ \t]*;" (aref lines at)) collect (aref lines at))
             "\n"))

(defun romacs-lint-modules-each-call (form visit)
  "Call VISIT with each list in FORM that starts with a symbol, outer ones first.
Macro bodies are walked as they are written.  Quoted data is no code."
  (when (and (consp form) (not (eq (car form) 'quote)))
    (when (and (symbolp (car form)) (proper-list-p form)) (funcall visit form))
    (while (consp form) (romacs-lint-modules-each-call (pop form) visit))))

(defun romacs-lint-modules-operations (form)
  "Return the clauses FORM declares if an operation is among them."
  (when (and (memq (car-safe form) '(defun cl-defun)) (proper-list-p form))
    (let ((clauses (cl-loop for part in (cdddr form)
                            when (and (eq (car-safe part) 'declare) (proper-list-p part))
                            append (cdr part))))
      (when (assq 'operation clauses) clauses))))

(declare-function romacs-lint--docstring "romacs-lint" (form))

(defun romacs-lint-modules-check-operations (entries &optional text emit)
  "Collect ((SUBJECT ACTION) FUNCTION LINE WAIT) claims in ENTRIES.
With TEXT and EMIT, report declaration errors as in `romacs-lint-reach-check'."
  (let (lines claims)
    (pcase-dolist (`(,line . ,form) entries)
      (when-let* ((clauses (romacs-lint-modules-operations form)) (name (cadr form)) ((symbolp name)))
        (condition-case err
            (pcase-let ((`(operation-declare ,_ (quote (,subject ,action . ,props)))
                         (operation--expand name (caddr form) clauses)))
              (unless (assq 'operation (cdr (nth 1 (byte-run--parse-body (cdddr form) t))))
                (error "%s: put the operation before the body, where defun reads it" name))
              (push (list (list subject action) name line (plist-get props :wait)) claims))
          (error (when emit (funcall emit line "operation-clause" "error" name (error-message-string err)))))
        (when emit
          (when (string-blank-p (or (romacs-lint--docstring form) ""))
            (funcall emit line "operation-docstring" "warning" name (format "%s: add a docstring for tool help" name)))
          (unless lines (setq lines (vconcat (split-string text "\n"))))
          (unless (and (> line 1) (string-match-p "^;;;###autoload[ \t]*$" (aref lines (- line 2))))
            (funcall emit line "operation-autoload" "warning" name
                     (format "%s: put ;;;###autoload directly above the defun" name))))))
    claims))

(defun romacs-lint-modules-check-claims (claims all emit known)
  "Use EMIT for duplicate CLAIMS in ALL and wait callbacks absent from KNOWN."
  (when claims
    (let ((owners (make-hash-table :test #'equal)))
      (pcase-dolist (`(,key ,name ,_ ,_) all)
        (cl-pushnew name (gethash key owners)))
      (pcase-dolist (`(,key ,name ,line ,wait) claims)
        (dolist (fn (ensure-list wait))
          (unless (or (fboundp fn) (funcall known fn))
            (funcall emit line "operation-wait" "error" fn (format "%s: unknown :wait function %s" name fn))))
        (let* ((names (gethash key owners)) (other (if (eq name (car names)) (cadr names) (car names))))
          (when other
            (funcall emit line "operation-duplicate" "error" name
                     (format "%s and %s both declare (operation %s :name %s). Give one a different name."
                             name other (car key) (cadr key)))))))))

(defun romacs-lint-modules-check-top-level (form own emit)
  "Check declarations and direct dependencies of FORM with OWN and EMIT."
  (romacs-lint-modules-check-accessors form emit)
  (romacs-lint-complexity-check form own emit)
  (romacs-lint-modules-each-call
   form (lambda (call)
          (romacs-lint-loops-check call own emit)
          (romacs-lint-modules--check-keys call own emit)))
  (when (and (member form '((require 'term) (require 'term nil) (require 'term nil nil)))
             (not (gethash 'require own))
             (not (featurep 'term))
             (not (memq 'term (nth 3 romacs-lint-modules--catalog))))
    (funcall emit "retired-term" "hint" 'term
             "Stock Romacs omits term.el (LISP-TERM). For program launch use \
(romacs-term-run-command name program args...) from romacs-term-compat. \
Prompt navigation and emulator internals need a separate fallback.")))

(defun romacs-lint-modules--user-key (key description own)
  "Return the user-reserved letter in literal KEY, without evaluating it.
DESCRIPTION distinguishes keymap descriptions from raw event sequences.
OWN records locally redefined key readers."
  (cond
   ((and (consp key) (memq (car key) '(kbd key-parse read-kbd-macro))
         (not (gethash (car key) own)) (stringp (car-safe (cdr key))))
    (romacs-lint-modules--user-key (cadr key) t own))
   (description
    (let ((case-fold-search nil))
      (when (and (stringp key)
                 (string-match "\\`C-c[ \t]+\\([a-zA-Z]\\)\\(?:[ \t]\\|\\'\\)" key))
        (aref key (match-beginning 1)))))
   ((and (or (stringp key) (vectorp key)) (> (length key) 1) (eq (aref key 0) ?\C-c))
    (let ((letter (aref key 1)))
      (and (integerp letter) (or (<= ?a letter ?z) (<= ?A letter ?Z)) letter)))))

(defun romacs-lint-modules--table-keys (key command binding own)
  "Read literal KEY arguments from a quoted dolist BINDING without evaluation.
Check direct setters only, so another scope cannot shadow the loop variable."
  (pcase-let* ((`(,var (quote ,rows) . ,_) binding)
               (reader (and (memq (car-safe key) '(kbd key-parse read-kbd-macro)) (car key)))
               (ref (if reader (car-safe (cdr key)) key))
               (pairs (equal ref (list 'car var))))
    (when (and (or (eq ref var) pairs) (proper-list-p rows)
               (not (and pairs (gethash 'car own))))
      (cl-loop for row in rows
               when (and (or (not pairs) (consp row))
                         (or (not (equal command (list 'cdr var))) (cdr-safe row)))
               collect (let ((value (if pairs (car row) row)))
                         (if reader (list reader value) value))))))

(defun romacs-lint-modules--check-keys (form own emit &optional binding)
  "Warn via EMIT if FORM binds a user key directly or via dolist BINDING.
Respect definitions in OWN."
  (when (and (not binding) (not (gethash 'dolist own)))
    (pcase form
      (`(dolist (,(and var (pred symbolp)) (quote ,_) . ,_) . ,body)
       (when var
         (dolist (call body)
           (when (and (consp call) (proper-list-p call))
             (romacs-lint-modules--check-keys call own emit (cadr form))))))))
  (let* ((head (car form))
         (pairs (memq head '(define-keymap defvar-keymap)))
         (args (pcase head
                 ((or 'define-key 'define-key-after 'keymap-set 'keymap-set-after
                      'defvar-keymap) (cddr form))
                 ((or 'global-set-key 'local-set-key 'keymap-global-set
                      'keymap-local-set 'define-keymap) (cdr form)))))
    (when (and args (not (gethash head own)))
      (let ((description (or pairs (memq head '(keymap-set keymap-set-after
                                                keymap-global-set keymap-local-set)))))
        (while args
          (when (cadr args)
            (dolist (key (if binding
                             (romacs-lint-modules--table-keys (car args) (cadr args) binding own)
                           (list (car args))))
              (when-let* ((letter (romacs-lint-modules--user-key key description own)))
                (funcall emit "reserved-key" "warning" head
                         (format "C-c %c is reserved for user configuration. In a major mode use C-c C-%c."
                                 letter (downcase letter))))))
          (setq args (and pairs (cddr args))))))))

(defun romacs-lint-modules-check-call (form known own emit &optional live)
  "Check FORM with guard facts KNOWN, definitions OWN and LIVE signatures via EMIT."
  (romacs-lint-callback-check form own emit live)
  (romacs-lint-guard-check form own emit)
  (romacs-lint-modules-process-buffer form known own emit)
  (romacs-lint-modules-worker-call form own emit)
  (pcase form
    (`(with-temp-buffer (insert (json-serialize ,_ . ,_)) . ,_)
     (unless (or (gethash 'insert own) (gethash 'json-serialize own))
       (funcall emit "json-insert" "hint" 'json-serialize
                "In a multibyte buffer, inserting serialized UTF-8 bytes can corrupt text. \
Use (json-insert value ...) with the same options.")))
    (`(json-parse-string (with-temp-buffer (insert-file-contents ,_) (buffer-string)) . ,_)
     (unless (cl-some (lambda (fn) (gethash fn own))
                      '(with-temp-buffer insert-file-contents buffer-string))
       (funcall emit "json-parse-buffer" "hint" 'json-parse-string
                "Avoid copying the file into a string. Call json-parse-buffer at point-min \
inside the temporary buffer with the same options. To preserve strict parsing, \
skip JSON whitespace and signal json-trailing-content unless at eobp.")))))

(defun romacs-lint-modules-source-findings (forms)
  "Check original FORMS before expansion erases worker and buffer idioms."
  (let ((own (make-hash-table :test #'eq)) items
        (entries (romacs-lint-modules-flatten forms)))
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
             (unless (gethash (car entry) own) (puthash (car entry) (cdr entry) own))))))
      (romacs-call-index-alias form own))
    (pcase-dolist (`(,line . ,form) entries)
      (cl-flet ((emit (rule level _name message)
                  (push (list line (intern level)
                              (format "[%s] %s%s" rule
                                      (romacs-lint-modules--naming "in %s: " (romacs-lint-modules--form-name form)) message))
                        items)))
        (romacs-lint-modules-check-top-level form own #'emit)
        (dolist (event (condition-case nil (romacs-lint-modules-events form own)
                         (wrong-type-argument nil)))
          (when (eq (car event) 'draft-call)
            (romacs-lint-modules-check-call (cadr event) (nth 2 event) own #'emit)))))
    (nreverse items)))

;; The CLI may load an older romacs-lint.el as its own comparison input.
(defalias 'romacs-lint-modules-accessor-findings #'romacs-lint-modules-source-findings)

(defun romacs-lint-modules--struct-names (head slots)
  "The names (cl-defstruct HEAD . SLOTS) defines: its type, constructors,
predicate, copier and slot accessors."
  (let ((name (if (consp head) (car head) head))
        (options (and (consp head) (cdr head))))
    (when (and name (symbolp name))
      (append (cons name (romacs-lint-modules--suffixed name '("-p")))
              (list (intern (format "make-%s" name)) (intern (format "copy-%s" name)))
              (cl-loop for option in options
                       when (and (eq (car-safe option) :constructor) (cadr option) (symbolp (cadr option)))
                       collect (cadr option))
              (romacs-lint-modules--accessors name options slots)))))

(defun romacs-lint-modules--defined (form)
  "The names top-level FORM defines, those it generates too (a mode's
hook and map, a structure's accessors).  A `defvar' with no value, a
`declare-function' and a method define nothing.  A `progn' or an
`eval-and-compile' defines what its forms do."
  (pcase form
    (`(,(or 'progn 'eval-and-compile 'eval-when-compile) . ,body)
     (and (proper-list-p body) (mapcan #'romacs-lint-modules--defined body)))
    (`(,(or 'defun 'defmacro 'defsubst 'cl-defun 'cl-defmacro 'cl-defsubst 'cl-defgeneric 'define-inline
            'defconst 'defcustom 'defface 'defgroup 'defvar-local 'defvar-keymap)
       ,(and name (pred symbolp)) . ,_)
     (and name (list name)))
    (`(defvar ,(and name (pred symbolp)) ,_ . ,_) (and name (list name)))
    (`(defalias (quote ,(and name (pred symbolp))) . ,_) (list name))
    (`(,(or 'define-minor-mode 'define-globalized-minor-mode) ,(and name (pred symbolp)) . ,_)
     (romacs-lint-modules--suffixed name '("" "-hook" "-map")))
    (`(define-derived-mode ,(and name (pred symbolp)) . ,_)
     (romacs-lint-modules--suffixed name '("" "-hook" "-map" "-syntax-table" "-abbrev-table")))
    (`(cl-defstruct ,head . ,slots) (romacs-lint-modules--struct-names head slots))))

(defun romacs-lint-modules--features (head form)
  "The features top-level FORM gives to HEAD, `require' or `provide', as
it loads: at top level, or in a `progn' or an `eval-*-compile'."
  (pcase form
    (`(,(or 'progn 'eval-and-compile 'eval-when-compile) . ,body)
     (and (proper-list-p body) (mapcan (lambda (inner) (romacs-lint-modules--features head inner)) body)))
    (`(,(pred (eq head)) (quote ,(and feature (pred symbolp))) . ,_) (list feature))))

(defconst romacs-lint-modules--feature-heads
  '(require provide featurep with-eval-after-load eval-after-load)
  "Heads whose first argument names a feature.")

(defun romacs-lint-modules--mentions (form)
  "Every symbol FORM names, quoted ones too, each once, in order.
Neither nil, t nor a keyword is a name, nor a feature a form of
`romacs-lint-modules--feature-heads' names (a feature is no definition),
nor the group after a `:group', which files a definition for Customize."
  (let ((seen (make-hash-table :test #'eq)) found)
    (cl-labels ((walk (x)
                  (when (and (consp x) (memq (car x) romacs-lint-modules--feature-heads))
                    (setq x (cons (car x) (cdr-safe (cdr x)))))
                  (while (consp x)
                    (if (eq (car x) :group)
                        (setq x (cdr-safe (cdr x)))
                      (walk (car x))
                      (setq x (cdr x))))
                  (cond ((vectorp x) (mapc #'walk x))
                        ((and x (symbolp x) (not (eq x t)) (not (keywordp x)) (not (gethash x seen)))
                         (puthash x t seen)
                         (push x found)))))
      (walk form))
    (nreverse found)))

(defun romacs-lint-modules--form-name (form)
  "What top-level FORM defines or declares first, or nil."
  (or (car (romacs-lint-modules--defined form))
      (and (memq (car-safe form) '(cl-defmethod defvar)) (symbolp (cadr form)) (cadr form))))

(defun romacs-lint-modules--naming (control name)
  "CONTROL formatted with NAME, what a top-level form defines, or nothing."
  (if name (format control name) ""))

(provide 'romacs-lint-modules)
;;; romacs-lint-modules.el ends here
