;;; romacs-lint-walk.el --- Lexical and guard facts for lint callers  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Walk expanded code and unexpanded drafts with the same lexical scope.
;; Callers judge the events emitted by `romacs-lint--walk'.

;;; Code:

(let ((sibling (and load-file-name (expand-file-name "romacs-lint-binding.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-binding (and sibling (file-exists-p sibling) sibling)))
(require 'cl-lib)
(require 'subr-x)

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

(provide 'romacs-lint-walk)
;;; romacs-lint-walk.el ends here
