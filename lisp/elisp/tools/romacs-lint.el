;;; romacs-lint.el --- Check Lisp against the machine that runs it  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Trusted file checks load libraries and expand forms on the target VM.
;; Draft and package checks share the reader and walker without doing either.
;;
;; Errors identify read and load failures, invalid calls and declarations,
;; and dependency cycles.  Warnings cover variable use, obsolete calls,
;; documentation, line pins, subsystem boundaries, and what keeps a file from
;; being the pure core it declares (`romacs-lint-pure').  Hints suggest native
;; APIs, struct repairs, match groups read after a helper matched again and
;; flags an early exit leaves set.
;; They also name work a loop or a mapping call repeats (complexity), and tests
;; of which Emacs runs the code, whose answer is settled (settled-guard).
;;
;; The owner of a faster path declares it beside its definition:
;;
;;   (put 'syntax-ppss 'romacs-lint-hint "...")
;;
;; and every caller of `syntax-ppss' is told.  No list is kept here.
;;
;; One finding is one line, with its fix:
;;
;;   FILE:LINE: LEVEL: in DEFINITION: WHAT; fix: HOW
;;
;; `tools/romacs-lint' runs `romacs-lint-batch' in a batch machine.

;;; Code:

;; First: it notes what a machine has before the linter loads its own needs.
(let ((sibling (and load-file-name (expand-file-name "romacs-lint-binding.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-binding (and sibling (file-exists-p sibling) sibling)))
(require 'cl-lib)
(require 'subr-x)
(require 'vc-git-environment)
;; What the restore hint reads of primitives (their `side-effect-free'),
;; loaded before any file the lint loads: a file can leave the machine
;; unable to load a library after it, as the loadup bootstrap does.
(require 'byte-opt nil t)
;; Beside this file, not on `load-path': an installed host's is its own.
(let ((sibling (and load-file-name (expand-file-name "romacs-call.el" (file-name-directory load-file-name)))))
  (require 'romacs-call (and sibling (file-exists-p sibling) sibling)))
(let ((sibling (and load-file-name (expand-file-name "romacs-lint-load.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-load (and sibling (file-exists-p sibling) sibling)))
(let ((sibling (and load-file-name (expand-file-name "romacs-lint-modules-graph.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-modules-graph (and sibling (file-exists-p sibling) sibling)))
(let ((sibling (and load-file-name (expand-file-name "romacs-lint-pure.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-pure (and sibling (file-exists-p sibling) sibling)))
(let ((sibling (and load-file-name (expand-file-name "romacs-lint-reach.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-reach (and sibling (file-exists-p sibling) sibling)))
(let ((sibling (and load-file-name (expand-file-name "romacs-lint-match.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-match (and sibling (file-exists-p sibling) sibling)))
(let ((sibling (and load-file-name (expand-file-name "romacs-lint-restore.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-restore (and sibling (file-exists-p sibling) sibling)))
(let ((sibling (and load-file-name (expand-file-name "romacs-lint-own.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-own (and sibling (file-exists-p sibling) sibling)))

(defconst romacs-lint--function-binders
  '(defun defmacro defsubst defalias cl-defun cl-defmacro cl-defgeneric
     cl-defmethod define-minor-mode define-globalized-minor-mode define-derived-mode define-inline)
  "Heads whose second element names the function a top-level form defines.")

(defconst romacs-lint--binders
  (append romacs-lint--function-binders '(defvar defconst defcustom defface cl-defstruct ert-deftest))
  "Heads whose second element names what a top-level form defines.")

;;;; Reading

(defun romacs-lint--file-text (file)
  "FILE's text."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(defun romacs-lint--cookie (text)
  "The `lexical-binding' TEXT's first line sets, as a string, or nil."
  (let ((line (car (split-string text "\n"))))
    (and (string-match "-\\*-.*lexical-binding:[ \t]*\\([^; \t]+\\)" line) (match-string 1 line))))

(defun romacs-lint--name (form &optional binders)
  "What top-level FORM defines, or nil.  BINDERS are the heads that count,
default `romacs-lint--binders'."
  (and (consp form) (memq (car form) (or binders romacs-lint--binders)) (consp (cdr form))
       (let ((name (cadr form)))
         (cond ((symbolp name) name)
               ((and (consp name) (eq (car name) 'quote)) (cadr name))
               ((consp name) (car name))))))

;;;; Walking expanded code
(defvar romacs-lint--direct-site nil
  "Optional application visitor with the arguments of `romacs-lint--walk'.")

(defvar romacs-lint--unexpanded nil
  "Draft definition table, or nil when walking expanded code.")

(defvar romacs-lint--within nil
  "Unknown functions around the draft form walked, which may be macros.")

(defun romacs-lint--special-p (name special)
  "Non-nil for a dynamic NAME, global or in the file's SPECIAL declarations."
  (or (special-variable-p name) (gethash name special)))

(defun romacs-lint--bind (name used env special emit)
  "Extend ENV with NAME and its initial USED flag.
Report SPECIAL bindings to EMIT. Retain main-thread for guard checks."
  (if (romacs-lint--special-p name special)
      (progn (funcall emit '(state))
             (if (eq name 'main-thread) (cons (list name t) env) env))
    (cons (list name used) env)))

(defun romacs-lint--variable (name env known special emit)
  "Mark a read or assignment of NAME in ENV, or report its use to EMIT.
A global may be declared SPECIAL or KNOWN from a guard."
  (if-let* ((cell (assq name env)))
      (setcar (cdr cell) t)
    (funcall emit '(state))
    (unless (or (boundp name) (romacs-lint--special-p name special) (member (cons 'variable name) known))
      (funcall emit (list 'free name)))))

(defun romacs-lint--walk-lambda (arglist body env known special emit)
  "Walk BODY with the parameters of ARGLIST bound in ENV."
  (when romacs-lint--unexpanded
    (setq known (cl-remove 'process-buffer known :key #'car)))
  (dolist (name (and (proper-list-p arglist) arglist))
    (unless (memq name '(&optional &rest))
      (setq env (romacs-lint--bind name t env special emit))))
  (dolist (form body)
    ;; `(:documentation VALUE)' gives the docstring and is no call.
    (romacs-lint--walk (pcase form (`(:documentation ,value) value) (_ form)) env known special emit)))

(defun romacs-lint--walk-let (form env known special emit)
  "Walk FORM's initializers and body, then report unused bindings above ENV."
  (pcase-let* ((`(,head ,bindings . ,body) form)
               (inner env) (facts known))
    (unless (proper-list-p bindings)
      (funcall emit '(omitted bindings))
      (setq bindings nil))
    (dolist (binding bindings)
      (let ((name (if (consp binding) (car binding) binding)))
        (when (romacs-lint-binding-accumulator-p name (car-safe (cdr-safe binding)) body special)
          (funcall emit (list 'accumulator name)))
        (when-let* ((library (romacs-lint-binding-unseen name form special)))
          (funcall emit (list 'unseen name library)))
        (when (consp binding)
          (if (eq head 'let*)
              (romacs-lint--walk (cadr binding) inner facts special emit)
            (romacs-lint--walk (cadr binding) env known special emit)))
        (setq facts (romacs-lint-modules-shadow name facts))
        (setq inner (romacs-lint--bind name nil inner special emit))))
    (dolist (term body) (romacs-lint--walk term inner facts special emit))
    (while (not (eq inner env))
      (pcase-let ((`(,name ,used) (pop inner)))
        (unless (or used (string-prefix-p "_" (symbol-name name)))
          (funcall emit (list 'unused name)))))))

(defun romacs-lint--walk-call (form env known special emit)
  "Walk FORM's arguments, extending KNOWN where a test controls evaluation."
  (cl-flet ((guards (test &optional negated)
              (append (romacs-lint-modules-guards test negated env) known)))
    (pcase form
      (`(cond . ,clauses)
       (dolist (clause clauses)
         (when (proper-list-p clause)
           (romacs-lint--walk (car clause) env known special emit)
           (let ((known (guards (car clause))))
             (dolist (term (cdr clause)) (romacs-lint--walk term env known special emit)))
           (setq known (guards (car clause) t)))))
      (`(if ,test ,then . ,else)
       (romacs-lint--walk test env known special emit)
       (romacs-lint--walk then env (guards test) special emit)
       (let ((known (guards test t)))
         (dolist (term else) (romacs-lint--walk term env known special emit))))
      (`(while ,test . ,body)
       (romacs-lint--walk test env known special emit)
       (let ((known (guards test)))
         (dolist (term body) (romacs-lint--walk term env known special emit))))
      (`(,(and head (or 'and 'or)) . ,forms)
       (dolist (term forms)
         (romacs-lint--walk term env known special emit)
         (setq known (guards term (eq head 'or)))))
      (`(,head . ,arguments)
       (cond ((not (special-form-p head)) (funcall emit (list 'call head (length arguments) known)))
             ((memq head '(save-excursion save-restriction save-current-buffer)) (funcall emit '(state))))
       (dolist (term arguments) (romacs-lint--walk term env known special emit))))))

(defun romacs-lint--walk-definition (head tail env known special emit)
  "Check the bodies in TAIL after a draft HEAD and name, without expansion."
  (when (eq head 'cl-defmethod)
    (while (not (listp (car tail))) (pop tail)))
  (let ((args (pop tail)))
    (when (eq head 'cl-defgeneric)
      (while (or (stringp (car tail)) (keywordp (car-safe (car tail))) (eq (car-safe (car tail)) 'declare))
        (let ((option (pop tail)))
          (when (and (eq (car-safe option) :method) (proper-list-p option))
            (romacs-lint--walk-definition 'cl-defmethod (cdr option) env known special emit)))))
    (romacs-lint--walk-lambda
     (cl-loop for arg in (and (proper-list-p args) args)
              for name = (if (consp arg) (car arg) arg)
              when (symbolp name) collect name)
     tail env known special emit)))

(defun romacs-lint--walk-handlers (var handlers env known special emit)
  "Check the bodies of a `condition-case' form's HANDLERS, where VAR is bound."
  (when var (setq env (romacs-lint--bind var t env special emit)))
  (dolist (handler handlers)
    (dolist (term (cdr-safe handler)) (romacs-lint--walk term env known special emit))))

(defun romacs-lint--walk (form env known special emit)
  "Walk expanded or draft FORM, reporting events to EMIT.
ENV maps lexical names to usage cells.  KNOWN holds guard facts and
SPECIAL the file's special variables.  Report calls, references, free
and unused names, and state access.  Draft events also carry original
calls, unexpanded macro sites and, as `site', the form a call or function
name is in with the unknown functions around it."
  (pcase form
    ((or (pred keywordp) 'nil 't) nil)
    ((pred symbolp) (romacs-lint--variable form env known special emit))
    ((or (pred atom) (guard (not (proper-list-p form)))) nil)
    (`(,(or 'quote 'romacs-lint--quiet) . ,_) nil)
    (`(interactive . ,arguments)
     (cond ((and romacs-lint--direct-site (car arguments) (not (stringp (car arguments))))
            (funcall emit '(omitted interactive)))
           ((consp (car arguments)) (romacs-lint--walk (car arguments) env known special emit))))
    ((and (guard romacs-lint--unexpanded) `(declare . ,_)) nil)
    ((and (guard romacs-lint--unexpanded) `(lambda ,arglist . ,body))
     (if romacs-lint--direct-site (funcall emit '(omitted lambda))
       (romacs-lint--walk-lambda arglist body env known special emit)))
    (`(function (lambda ,arglist . ,body))
     (if romacs-lint--direct-site (funcall emit '(omitted function))
       (romacs-lint--walk-lambda arglist body env known special emit)))
    (`(function ,(and name (pred symbolp)))
     (when romacs-lint--unexpanded (funcall emit (list 'site form romacs-lint--within)))
     (funcall emit (list 'function name known)))
    (`(function . ,_) nil)
    (`(,(or 'let 'let*) ,_ . ,_) (romacs-lint--walk-let form env known special emit))
    (`(setq . ,pairs)
     (cl-loop for (name value) on pairs by #'cddr
              do (romacs-lint--walk value env known special emit)
              (romacs-lint--variable name env known special emit)))
    (`(condition-case ,var ,body . ,handlers)
     (romacs-lint--walk body env known special emit)
     (romacs-lint--walk-handlers var handlers env known special emit))
    (`(,(or 'defvar 'defconst) ,_ . ,rest)
     (funcall emit '(state))
     (when rest (romacs-lint--walk (car rest) env known special emit)))
    (`((lambda ,arglist . ,body) . ,arguments)
     (dolist (term arguments) (romacs-lint--walk term env known special emit))
     (if romacs-lint--direct-site (funcall emit '(omitted immediate-lambda))
       (romacs-lint--walk-lambda arglist body env known special emit)))
    (`(,(and head (pred symbolp)) . ,_)
     (romacs-lint--walk-application head form env known special emit))))

(defun romacs-lint--loop-let (form)
  "Return a `let' scoped like standard `dolist' or `dotimes' FORM, or nil.
A `dotimes' result has a binding of its own, a `dolist' result none.
The caller checks that the head is not redefined.  A malformed FORM
gives nil."
  (pcase form
    (`(,(and head (or 'dolist 'dotimes)) (,(and var (pred symbolp)) ,input . ,result) . ,body)
     (when (and (proper-list-p body) (proper-list-p result) (null (cdr result))
                var (not (eq var t)) (not (keywordp var)))
       (let ((loop `(let ((,var ,input)) ,@body)))
         (cond ((null result) loop)
               ((eq head 'dotimes) `(let () ,loop (let ((,var 0)) ,@result)))
               (t `(let () ,loop ,@result))))))))

(defun romacs-lint--walk-application (head form env known special emit)
  "Walk FORM as a call or a recognized draft definition with HEAD."
  (let ((local (and romacs-lint--unexpanded (gethash head romacs-lint--unexpanded)))
        loop)
    (cond
     (romacs-lint--direct-site (funcall romacs-lint--direct-site form env known special emit))
     ((eq local 'macro) (funcall emit (list 'unexpanded head)))
     ((or local (not romacs-lint--unexpanded))
      (when local (funcall emit (list 'site form romacs-lint--within)))
      (romacs-lint--walk-call form env known special emit))
     ((and (cdr form) (memq head '(when unless)))
      (let ((test (if (eq head 'when) (cadr form) (list 'not (cadr form)))))
        (romacs-lint--walk-call (list 'cond (cons test (cddr form))) env known special emit)))
     ((setq loop (romacs-lint--loop-let form))
      (romacs-lint--walk-let loop env known special emit))
     ((and (cddr form) (memq head '(cl-defgeneric cl-defmethod cl-defun defsubst)))
      (romacs-lint--walk-definition head (cddr form) env known special emit))
     ((romacs-lint-modules-walk-macro form env known special emit))
     ((macrop head) (funcall emit (list 'unexpanded head form known)))
     (t (funcall emit (list 'site form romacs-lint--within))
        (funcall emit (list 'draft-call form known))
        (let ((romacs-lint--within (if (fboundp head) romacs-lint--within (cons head romacs-lint--within))))
          (romacs-lint--walk-call form env known special emit))))))

(defun romacs-lint--declared-variables (form into)
  "Put each variable FORM declares dynamic in table INTO.
A draft FORM still has the macros that expand to `defvar'."
  (when (and (consp form) (proper-list-p form))
    (if (and (memq (car form) '(defvar defconst defcustom defvar-local)) (symbolp (cadr form)))
        (puthash (cadr form) t into)
      (unless (eq (car form) 'quote)
        (dolist (part form) (romacs-lint--declared-variables part into))))))

(defun romacs-lint--expand (form)
  "FORM fully macroexpanded, a `with-no-warnings' body left unjudged."
  (macroexpand-all form '((with-no-warnings . (lambda (&rest body) (cons 'romacs-lint--quiet body)))
                          (with-suppressed-warnings . (lambda (_warnings &rest body) (cons 'romacs-lint--quiet body))))))

;;;; What the machine says of a function

(defun romacs-lint--similar (name)
  "The defined function whose name is nearest unknown NAME's, or nil."
  (let* ((text (symbol-name name)) (limit (max 2 (/ (length text) 5))) best)
    (mapatoms (lambda (symbol)
                (when (and (fboundp symbol) (< (abs (- (length (symbol-name symbol)) (length text))) limit))
                  (let ((distance (string-distance text (symbol-name symbol))))
                    (when (and (<= distance limit) (or (null best) (< distance (cdr best))))
                      (setq best (cons symbol distance)))))))
    (car best)))

(defun romacs-lint--effect (function)
  "The effect class of primitive FUNCTION (`pure', `reads', ...), or nil."
  (let ((definition (indirect-function function)))
    (and (subrp definition) (romacs--subr-effect definition))))

(defun romacs-lint--rust-file (function)
  "The Rust file that defines primitive FUNCTION, or nil."
  (let ((definition (indirect-function function)))
    (and (subrp definition) (car (romacs--rust-definition definition nil)))))

;;;; declare-function

(defun romacs-lint--occurrences (head form)
  "Every list in unexpanded FORM whose car is HEAD, quoted data apart."
  (cond ((not (and (consp form) (proper-list-p form))) nil)
        ((eq (car form) 'quote) nil)
        ((eq (car form) head) (list form))
        (t (mapcan (lambda (part) (romacs-lint--occurrences head part)) form))))

(defun romacs-lint--declarations (form line)
  "Every `declare-function' in unexpanded FORM, as (LINE FN FILE ARGLIST)."
  (mapcar (lambda (declaration)
            (list line (nth 1 declaration) (nth 2 declaration)
                  (if (nthcdr 3 declaration) (nth 3 declaration) t)))
          (romacs-lint--occurrences 'declare-function form)))

(defun romacs-lint--require-all (forms)
  "Load each feature FORMS require anywhere, as running them would:
a function that requires its library as it starts may call into it."
  (dolist (form forms)
    (pcase-dolist (`(,_ ,feature . ,_) (romacs-lint--occurrences 'require (cdr form)))
      (pcase feature
        (`(quote ,(and name (pred symbolp))) (ignore-errors (require name nil t)))))))

(defun romacs-lint--rust-declares-p (file function root)
  "Non-nil when a Rust file of the tree at ROOT whose path ends in FILE
registers primitive FUNCTION."
  (let ((process-environment (append vc-git-redirecting-variables process-environment))
        (registration (format "\\(?:name = \\|(\\)\"%s\"" (regexp-quote (symbol-name function)))))
    (cl-some (lambda (path)
               (let ((path (expand-file-name path root)))
                 (and (file-readable-p path) (string-match-p registration (romacs-lint--file-text path)))))
             (ignore-errors
               (process-lines "git" "-C" root "ls-files" "--cached" "--others" "--exclude-standard"
                              "--" (concat "*/" file) file)))))

(defun romacs-lint--declaration (function file arglist root)
  "What is untrue in (declare-function FUNCTION FILE ARGLIST), or nil.
ROOT is the source tree a Rust FILE is relative to."
  (let ((rust (romacs-lint--rust-file function)))
    (or (cond
         ((not (stringp file)) nil)
         ((string-suffix-p ".rs" file)
          (cond ((and rust (or (equal rust file) (string-suffix-p (concat "/" file) rust))) nil)
                ((not root) nil)
                ((romacs-lint--rust-declares-p file function root) nil)
                (t (format "declare-function `%s' names %s, which registers no such primitive; fix: %s"
                           function file (if rust (format "name %s" rust) "name the file of its defsubr")))))
         ((string-suffix-p ".c" file)
          (unless (subrp (indirect-function function))
            (format "declare-function `%s' names C file %s, and this machine has no such primitive; fix: guard the call with `fboundp' and drop the declaration, or implement it" function file)))
         (rust (format "declare-function `%s' names \"%s\", but it is a primitive; fix: name %s" function file rust))
         ;; GNU's word for a library outside the tree: nothing to hold it to.
         ((string-prefix-p "ext:" file) nil)
         ;; A function the world was built with has no file on record, and its
         ;; library need not be on the load path: there is nothing to hold it to.
         ((fboundp function)
          (let ((home (symbol-file function 'defun)))
            (when (and home (not (equal (file-name-base home) (file-name-base file))))
              (format "declare-function `%s' names \"%s\", but %s defines it; fix: name that library" function file (file-name-base home)))))
         ((not (locate-library file))
          (format "declare-function `%s' names \"%s\", which is not on the load path; fix: name the library that defines it" function file))
         ((progn (ignore-errors (load file nil t)) (fboundp function)) nil)
         (t (format "declare-function `%s': loading \"%s\" does not define it; fix: name the library that does, or correct the name" function file)))
        (let ((real (and (listp arglist) (romacs-lint-load-arity function))))
          ;; (0 . many) is what a generic function or an advised one answers.
          (when (and real (not (equal real '(0 . many)))
                     (not (equal (romacs-call-arglist-arity arglist)
                                      (cons (car real) (if (integerp (cdr real)) (cdr real) 'many)))))
            (format "declare-function `%s' gives arguments %S, but it takes %S; fix: copy the definition's argument list" function arglist real))))))

;;;; Hints the machine holds

(defun romacs-lint--call-hint (function &optional resolved)
  "Format guidance for FUNCTION, passing RESOLVED to `romacs-call-hint'."
  ;; Trusted checks can load the base revision of romacs-call itself.
  (when-let* ((hint (if resolved (romacs-call-hint function t) (romacs-call-hint function))))
    (format "`%s': %s" function hint)))

(defun romacs-lint--obsolete (function)
  "What to say of a call to obsolete FUNCTION, or nil."
  (pcase (get function 'byte-obsolete-info)
    (`(,new ,_ ,when)
     (format "`%s' is obsolete%s; fix: %s" function (if when (format " since %s" when) "")
             (cond ((stringp new) new) (new (format "use `%s'" new)) (t "see its docstring"))))))

;;;; Struct layouts

(defun romacs-lint--layouts (forms)
  "The `cl-defstruct' layouts among FORMS, as (NAME OPTIONS . SLOTS):
what decides where an instance keeps each slot."
  (cl-loop for (_line . form) in forms
           when (eq (car-safe form) 'cl-defstruct)
           collect (let* ((head (cadr form)) (name (if (consp head) (car head) head))
                          (options (cl-remove-if-not
                                    (lambda (option) (memq (or (car-safe option) option) '(:include :type :named :initial-offset)))
                                    (and (consp head) (cdr head))))
                          (slots (cddr form)))
                     (cons name (cons options (mapcar (lambda (slot) (if (consp slot) (car slot) slot))
                                                      (if (stringp (car slots)) (cdr slots) slots)))))))

(defun romacs-lint--layout-changes (base candidate)
  "Hints for each struct of CANDIDATE forms laid out other than in BASE forms."
  (let ((before (romacs-lint--layouts base)))
    (cl-loop for (line . form) in candidate
             for layout = (car (romacs-lint--layouts (list (cons line form))))
             for old = (and layout (assq (car layout) before))
             when (and old (not (equal old layout)))
             collect (list line 'hint
                           (format "cl-defstruct `%s' changes layout (was %S, now %S): instances made before a live load keep the old one and their accessors break; fix: let it reach sessions by install and restart, or migrate live instances at load"
                                   (car layout) (cddr old) (cddr layout))))))

;;;; Docstrings

(defconst romacs-lint--documented
  '(defun defmacro defsubst cl-defun cl-defmacro define-inline cl-defgeneric
    defvar defvar-local defconst defcustom defface defgroup defvar-keymap
    define-minor-mode define-derived-mode cl-defstruct)
  "Heads of the top-level definitions that carry a docstring.")

(defun romacs-lint--docstring (form)
  "Top-level FORM's docstring, or nil.  A lone defun string is its result."
  (let ((doc (pcase (car-safe form)
               ((or 'defun 'defmacro 'defsubst 'cl-defun 'cl-defmacro)
                (and (nthcdr 4 form) (nth 3 form)))
               ;; A leading string is always its docstring, its body then nil.
               ('define-inline (nth 3 form))
               ('cl-defgeneric
                (if (stringp (nth 3 form)) (nth 3 form) (cadr (assq :documentation (nthcdr 3 form)))))
               ((or 'defvar 'defconst 'defcustom 'defface 'defvar-local 'defgroup) (nth 3 form))
               ((or 'define-minor-mode 'cl-defstruct) (nth 2 form))
               ('define-derived-mode (nth 4 form))
               ('defvar-keymap (plist-get (cddr form) :doc)))))
    (and (stringp doc) doc)))

(defun romacs-lint--operation-p (form)
  "Whether FORM declares an operation."
  (and (memq (car-safe form) '(defun cl-defun)) (proper-list-p form)
       (assq 'operation (cdr (assq 'declare (cdddr form))))))

(defun romacs-lint--undocumented (form)
  "What public definition top-level FORM makes with no docstring, or nil.
Public is a name with no `--', or a command, which M-x offers whatever
its name.  A `defvar' with no value declares, and defines nothing; one
of a variable the machine has documented (given a value before its
file loads) needs no second docstring."
  (let ((name (romacs-lint--name form romacs-lint--documented))
        (variable (memq (car-safe form) '(defvar defvar-local defconst defcustom))))
    (and (symbolp name) name
         (not (and (memq (car form) '(defvar defvar-local)) (null (cddr form))))
         (or (not (string-search "--" (symbol-name name))) (romacs-lint-modules-command-p form))
         (not (or (romacs-lint--docstring form) (romacs-lint--operation-p form)))
         (not (and variable (get name 'variable-documentation)))
         name)))

(defun romacs-lint--definitions (forms text)
  "FORMS, TEXT's top-level forms as (LINE . FORM), with each file-level
`progn' opened into the forms it holds, each at the line its definition
starts on."
  (with-temp-buffer
    (insert text)
    (cl-labels ((walk (line form)
                  (if (eq (car-safe form) 'progn)
                      (mapcan (lambda (inner) (walk (romacs-lint--line-of inner line) inner)) (cdr form))
                    (list (cons line form)))))
      (mapcan (lambda (entry) (walk (car entry) (cdr entry))) forms))))

(defun romacs-lint--line-of (form line)
  "The line, at or after LINE of the current buffer, that definition FORM
starts on; LINE when it is no definition or is not found."
  (let ((name (romacs-lint--name form romacs-lint--documented)))
    (save-excursion
      (goto-char (point-min))
      (forward-line (1- line))
      (if (and name (re-search-forward (format "(%s[ \t\n]+(?%s\\_>" (regexp-quote (symbol-name (car form)))
                                               (regexp-quote (symbol-name name)))
                                       nil t))
          (line-number-at-pos (match-beginning 0))
        line))))

(defun romacs-lint--undocumented-findings (forms text)
  "Warnings for each public definition of FORMS, TEXT's top-level forms
as (LINE . FORM), that has no docstring."
  (cl-loop for (line . form) in (romacs-lint--definitions forms text)
           for name = (romacs-lint--undocumented form)
           when name
           collect (list line 'warning
                         (format "in %s: public definition has no docstring; fix: say what it does, as its body does it" name))))

(defun romacs-lint--wide-docstring-p (doc)
  "Non-nil when a line of DOC that could be wrapped is over 80 columns.
The (fn ...) line and a line that is one long word are as they must be."
  (cl-some (lambda (line)
             (and (> (string-width line) 80)
                  (not (string-prefix-p "(fn " line))
                  (string-match-p "[^ ] +[^ ]" line)))
           (split-string doc "\n")))

;;;; Text checks

(defun romacs-lint--line-pins (text root)
  "Warnings for each string in TEXT that pins a line of a file under ROOT."
  (and root
       (with-temp-buffer
         (insert text)
         (goto-char (point-min))
         (cl-loop while (re-search-forward "\"\\([A-Za-z0-9_./-]+/[A-Za-z0-9_.-]+\\.\\(?:rs\\|el\\|py\\)\\):[0-9]+" nil t)
                  when (file-exists-p (expand-file-name (match-string 1) root))
                  collect (list (line-number-at-pos) 'warning
                                (format "pins a line of %s, which moves when anything above it changes; fix: name the declaration by its file and its text"
                                        (match-string 1)))))))

(defconst romacs-lint--hint-key
  "\\(?:[CMs]-[^ \"\\\n]\\|RET\\|TAB\\|SPC\\|DEL\\|ESC\\|[^[:digit:][:space:]\"\\]\\)"
  "A key as a hand-written hint spells it: a chord, a named key or one character.")

(defconst romacs-lint--hint-directories
  '("lisp/ui/" "lisp/search/" "lisp/mail/" "lisp/agents/" "lisp/completion/")
  "Where UI Lisp lives, whose strings must not spell keys.")

(defun romacs-lint--key-hints (text file root)
  "Warnings for each string in TEXT, of FILE's own UI Lisp under ROOT,
that spells keys as a hint line does: `KEY word · KEY word'."
  (let ((relative (and root (file-in-directory-p file root) (file-relative-name file root)))
        (hint (concat "\\(?:^\\|[\" (]\\)" romacs-lint--hint-key " [[:alpha:]][[:alpha:] -]* · "
                      romacs-lint--hint-key " [[:alpha:]]")))
    (and relative
         (seq-some (lambda (directory) (string-prefix-p directory relative)) romacs-lint--hint-directories)
         (romacs-lint-modules-own-file-p file root)
         (with-temp-buffer
           (insert text)
           (with-syntax-table emacs-lisp-mode-syntax-table
             (goto-char (point-min))
             (cl-loop while (re-search-forward hint nil t)
                      when (nth 3 (save-excursion (syntax-ppss (match-end 0))))
                      collect (list (line-number-at-pos (match-beginning 0)) 'warning
                                    "spells keys in UI text, which go stale when a binding or a buffer's map changes; fix: name the commands with `romacs-key-hints'")))))))

(defvar romacs-lint-root nil
  "The source tree files are judged in, when not the one they are in.
A base's text, kept outside the tree, is linted with this set.")

(defun romacs-lint--root (file)
  "The source tree FILE is judged in: `romacs-lint-root', else the
directory above it that holds a Cargo.lock."
  (or romacs-lint-root
      (let ((root (locate-dominating-file file "Cargo.lock")))
        (and root (expand-file-name root)))))

(defun romacs-lint--git (root &rest arguments)
  "What git prints for ARGUMENTS in the tree at ROOT, or nil when it fails."
  (with-temp-buffer
    (let ((process-environment (append vc-git-redirecting-variables process-environment)))
      (and (eql 0 (ignore-errors (apply #'call-process "git" nil '(t nil) nil "-C" root arguments)))
           (buffer-string)))))

(defun romacs-lint--renamed-from (name root revision)
  "The path that NAME, one of the tree at ROOT, had at git REVISION, or nil.
Git tells a rename by the likeness of the two texts, once NAME is added."
  (cl-loop for (_ old new) on (split-string (or (romacs-lint--git root "diff" "-z" "-M" "--diff-filter=R" "--name-status" revision) "") "\0")
           by #'cdddr
           when (equal new name) return old))

(defun romacs-lint--base-text (file root revision)
  "FILE's text at git REVISION of the tree at ROOT, or nil.
A file renamed since then has the text of its old path."
  (when (and root revision)
    (let ((name (file-relative-name file root)))
      (cl-flet ((text (path) (romacs-lint--git root "show" (format "%s:%s" revision path))))
        (or (text name)
            (when-let* ((old (romacs-lint--renamed-from name root revision))) (text old)))))))

;;;; One file

(defun romacs-lint--judge-calls (events declared own)
  "Findings for the call and function EVENTS of one top-level form.
DECLARED are the functions the file declares, OWN the ones it defines."
  (let (findings (seen (make-hash-table :test #'equal)))
    (pcase-dolist (`(,kind ,name ,argc ,known) events)
      (when (eq kind 'function) (setq known argc argc nil))
      ;; A guard excuses the occurrence it is around, not the next one.
      (unless (or (and (not (fboundp name)) (member (cons 'function name) known))
                  (gethash (cons name argc) seen))
        (puthash (cons name argc) t seen)
        (cond
         ((not (fboundp name))
          (unless (or (memq name declared) (memq name own))
            (let* ((hint (romacs-call-hint name))
                   (near (unless hint (romacs-lint--similar name))))
              (push (list 'error (format "`%s' is not defined: not by this machine, this file, or what it requires; fix: %s"
                                         name (or hint (and near (format "did you mean `%s'? else require its library" near))
                                                  "require its library, or correct the name")))
                    findings))))
         (t
          (let ((arity (and argc (romacs-lint-load-arity name))))
            (when (and arity (not (romacs-call-takes-p arity argc)))
              (push (list 'error (format "`%s' called with %d argument%s, takes %S; fix: match its argument list%s"
                                         name argc (if (= argc 1) "" "s") arity
                                         (let ((doc (ignore-errors (documentation name t))))
                                           (if (and doc (string-match "(fn[^)]*)" doc)) (concat " " (match-string 0 doc)) ""))))
                    findings)))
          (unless (memq name own)
            (when-let* ((text (romacs-lint--obsolete name))) (push (list 'warning text) findings))
            (when-let* ((text (romacs-lint--call-hint name))) (push (list 'hint text) findings)))))))
    (nreverse findings)))

(defun romacs-lint--form-findings (line form special declared own)
  "What is wrong in top-level FORM at LINE, each (LINE LEVEL TEXT).
SPECIAL, DECLARED and OWN are the file's declared variables, declared
functions and own definitions."
  (let* ((name (romacs-lint--name form))
         (where (if name (format "in %s: " name) ""))
         events findings)
    (condition-case err
        (let ((romacs-lint-binding-form (romacs-lint--expand form)))
          (romacs-lint--walk romacs-lint-binding-form nil nil special (lambda (event) (push event events))))
      (error (push (list 'error (format "does not expand: %s; fix: load what defines its macros first" (error-message-string err))) findings)))
    (setq events (nreverse events))
    (when-let* ((doc (romacs-lint--docstring form)))
      (when (romacs-lint--wide-docstring-p doc)
        (push (list 'warning "docstring has a line wider than 80 columns; fix: wrap it") findings)))
    (pcase-dolist (`(,kind ,variable ,library) events)
      (pcase kind
        ('free (push (list 'warning (format "`%s' is a free variable; fix: `defvar' it, or bind it" variable)) findings))
        ('accumulator (push (list 'hint (format "`%s': %s" variable romacs-lint-binding-message)) findings))
        ('unseen (push (list 'warning (format "this `let' of `%s' binds nothing while %s, which declares it, is not loaded: a callee that loads it does not see the binding; fix: add (defvar %s) before the function, or require %s before the `let'" variable library variable library)) findings))
        ('unused (push (list 'warning (format "lexical variable `%s' is never used; fix: drop it or name it `_%s'; if a callee reads it, it is dynamic: add (defvar %s)" variable variable variable)) findings))))
    (let ((calls (cl-remove-if-not (lambda (event) (memq (car event) '(call function))) events)))
      (mapcar (lambda (finding) (list line (car finding) (concat where (cadr finding))))
              (delete-dups (append (nreverse findings) (romacs-lint--judge-calls calls declared own)))))))

(defun romacs-lint--header-findings (unread load-error cookie)
  "Report UNREAD in preference to LOAD-ERROR and check the binding COOKIE."
  (delq nil
        (list
         (cond (unread (list 1 'error (format "does not read: %s; fix: balance the form" unread)))
               (load-error (list 1 'error (format "does not load: %s; fix: load it in a batch machine and follow the error" load-error))))
         (cond ((null cookie)
                (list 1 'warning "no lexical-binding cookie: this machine loads the file lexically; fix: add -*- lexical-binding: t -*- to the first line"))
               ((equal cookie "nil")
                (list 1 'warning "lexical-binding: nil asks for dynamic binding, which nothing else here uses; fix: set it to t and `defvar' the variables callees read"))))))

(defun romacs-lint--operations (entries text)
  "Check ENTRIES in TEXT for operation autoload cookies and help."
  (let (lines issues)
    (pcase-dolist (`(,line . ,form) entries)
      (when (romacs-lint--operation-p form)
        (when (string-blank-p (or (romacs-lint--docstring form) ""))
          (push (list line 'warning (format "[operation-docstring] %s: add a docstring for tool help" (cadr form))) issues))
        (unless lines (setq lines (vconcat (split-string text "\n"))))
        (unless (and (> line 1) (string-match-p "^;;;###autoload[ \t]*$" (aref lines (- line 2))))
          (push (list line 'warning (format "[operation-autoload] %s: put ;;;###autoload directly above the defun" (cadr form))) issues))))
    issues))

(defun romacs-lint--source-findings (forms text root file special)
  "Check FILE's unexpanded FORMS and TEXT under ROOT with SPECIAL variables."
  (let ((flat (romacs-lint-modules-flatten forms)))
    (append (romacs-lint-modules-source-findings forms)
            (romacs-lint--operations flat text)
            (romacs-lint-own-stubs flat text root file)
            (romacs-lint-reach-findings flat)
            (romacs-lint-match-findings flat)
            (romacs-lint-restore-findings flat special))))

(defun romacs-lint-file (file &optional base-revision load-error)
  "The findings for FILE, each (LINE LEVEL TEXT), in line order.
A Lisp FILE is taken as loaded: `romacs-lint-files' loads it first, and
gives the LOAD-ERROR of one that did not.  BASE-REVISION is the git
revision its struct layouts are held to."
  (let* ((text (romacs-lint--file-text file))
         (root (romacs-lint--root file))
         (pins (append (romacs-lint--line-pins text root) (romacs-lint--key-hints text file root))))
    (if (not (string-suffix-p ".el" file))
        pins
      (pcase-let* ((`(,forms . ,unread) (romacs-lint-read text))
                   (cookie (romacs-lint--cookie text))
                   (special (make-hash-table :test #'eq))
                   (declarations (cl-loop for (line . form) in forms
                                          nconc (romacs-lint--declarations form line)))
                   (declared (mapcar #'cadr declarations))
                   (own (cl-loop for (_ . form) in forms
                                 for name = (romacs-lint--name form romacs-lint--function-binders)
                                 when name collect name))
                   (romacs-lint-binding-seen (romacs-lint-binding-seen-from file (mapcar #'cdr forms)))
                   (base (romacs-lint--base-text file root base-revision)))
        (romacs-lint--require-all forms)
        (pcase-dolist (`(,_ . ,form) forms)
          (romacs-lint--declared-variables (ignore-errors (romacs-lint--expand form)) special))
        (sort
         (append
          pins
          (romacs-lint--source-findings forms text root file special)
          (romacs-lint-pure-findings text base forms special root)
          (romacs-lint--header-findings unread load-error cookie)
          (cl-loop for (line function library arglist) in declarations
                   for untrue = (romacs-lint--declaration function library arglist root)
                   when untrue collect (list line 'error untrue))
          (and base (romacs-lint--layout-changes (car (romacs-lint-read base)) forms))
          (and (romacs-lint-modules-own-file-p file root)
               (append (romacs-lint--undocumented-findings forms text) (romacs-lint-modules-findings file forms root)
                       (romacs-lint-own-findings forms text root file)))
          (unless (equal cookie "nil")
            (cl-loop for (line . form) in forms
                     append (romacs-lint--form-findings line form special declared own))))
         (lambda (a b) (< (car a) (car b))))))))

;;;; Several files, and the command line

(defun romacs-lint-files (files &optional base-revision)
  "Lint FILES together: ((FILE . FINDINGS)...), FINDINGS as `romacs-lint-file'.
Snapshot commands, then load with FILES' directories first on `load-path'."
  (defvar romacs-lint-modules--catalog)
  (let* ((files (mapcar #'expand-file-name files))
         (lisp (cl-remove-if-not (lambda (file) (string-suffix-p ".el" file)) files))
         (root (and files (romacs-lint--root (car files))))
         (load-path (append (delete-dups (mapcar #'file-name-directory lisp))
                            (and root (romacs-lint--source-directories root)) load-path))
         (romacs-lint-modules--catalog (and lisp (romacs-lint-modules-batch lisp)))
         (needs (romacs-lint-binding-needs))
         romacs-lint-load-replaced
         (unloaded (romacs-lint-load-files lisp))
         (romacs-lint-binding-loaded (cl-set-difference (mapcar #'car load-history) needs :test #'equal)))
    (mapcar (lambda (file)
              (cons file (romacs-lint-file file base-revision (cdr (assoc file unloaded)))))
            files)))

(defun romacs-lint--source-directories (root)
  "The Lisp directories of the tree at ROOT that stand for `load-path''s:
each directory this machine loads from under a lisp/, plus the subsystem
directories declared by ROOT's `lisp/bundled.json', where ROOT has them."
  (let* ((lisp (expand-file-name "lisp" root))
         (layout (romacs-lint-modules--layout root))
         (mapped (cl-loop for directory in load-path
                          for clean = (directory-file-name directory)
                          for mine = (cond ((string-suffix-p "/lisp" clean) lisp)
                                           ((string-match "/lisp/\\(.*\\)\\'" clean)
                                            (expand-file-name (match-string 1 clean) lisp)))
                          when (and mine (file-directory-p mine)) collect mine))
         (bundled (cl-loop for dir in (alist-get 'directories layout)
                           for full = (expand-file-name dir lisp)
                           when (file-directory-p full) collect full)))
    (delete-dups (append mapped bundled))))

(defun romacs-lint--print (results)
  "Print RESULTS, one finding a line and a count; return the count that fails."
  (let ((counts (list (cons 'error 0) (cons 'warning 0) (cons 'hint 0))))
    (pcase-dolist (`(,file . ,findings) results)
      (pcase-dolist (`(,line ,level ,text) findings)
        (cl-incf (alist-get level counts))
        (princ (format "%s:%d: %s: %s\n" (file-relative-name file) line level text))))
    (princ (format "romacs-lint: %d file%s, %d error%s, %d warning%s, %d hint%s\n"
                   (length results) (if (= (length results) 1) "" "s")
                   (alist-get 'error counts) (if (= (alist-get 'error counts) 1) "" "s")
                   (alist-get 'warning counts) (if (= (alist-get 'warning counts) 1) "" "s")
                   (alist-get 'hint counts) (if (= (alist-get 'hint counts) 1) "" "s")))
    (+ (alist-get 'error counts) (alist-get 'warning counts))))

(defun romacs-lint-batch ()
  "Lint the files named on the command line and exit: 1 when any finding
is an error or a warning.  Before the files, `--base REVISION' names the
git revision struct layouts are held to, `--root DIRECTORY' the source tree
of files kept outside it, and `--nodes FILE' what the tree's files own."
  (let (base)
    (while (member (car command-line-args-left) '("--base" "--root" "--nodes"))
      (pcase (pop command-line-args-left)
        ("--base" (setq base (pop command-line-args-left)))
        ("--nodes" (setq romacs-lint-modules-nodes-file (pop command-line-args-left)))
        ("--root" (setq romacs-lint-root (file-name-as-directory (expand-file-name (pop command-line-args-left)))))))
    (let ((files command-line-args-left))
      (setq command-line-args-left nil)
      (kill-emacs (if (> (romacs-lint--print (romacs-lint-files files base)) 0) 1 0)))))

(provide 'romacs-lint)
;;; romacs-lint.el ends here
