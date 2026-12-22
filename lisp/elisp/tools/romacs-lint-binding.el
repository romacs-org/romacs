;;; romacs-lint-binding.el --- Bindings that are dynamic, or not, by accident  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; In lexical code a `let' of a global special such as `features' binds it
;; dynamically.  Named by accident and used as an accumulator, it hides the
;; global from every callee for the extent of the `let': a `require' inside
;; then sees a wrong `features'.  The rule asks for the accumulator shape:
;; a fresh value, grown from itself and read by the body.  Deliberate
;; bindings stay quiet: a value derived from the global (`(let ((load-path
;; load-path)) (push ...))'), one grown only for callees to read, a plain
;; setting, or a variable the file itself declares.
;;
;; Both the trusted file walk (expanded code) and the draft walk
;; (unexpanded) ask `romacs-lint-binding-accumulator-p'.
;;
;; The other way round, a `let' of another library's variable binds nothing a
;; callee sees when that library is loaded only inside it, as by the call of an
;; autoload: a variable not yet declared is bound lexically.  It works from the
;; second call on, and always in a machine that has the library, as the one that
;; lints may.  So ask what is there once the file is loaded.  What the linter
;; loaded for itself says nothing, and counts only when the file requires it.
;; A function may also load the library before its `let', or guard for it.  A
;; draft is often one function without its file's header, so only files are asked.

;;; Code:

(require 'cl-lib)

(defconst romacs-lint-binding-message
  "Global special variable bound as a local: this `let' binds it dynamically \
while the body accumulates into it, so every callee sees the accumulator in \
place of the global; fix: give the local a name of its own"
  "What the lint says of a global special used as an accumulator.")

(defun romacs-lint-binding--operands (form)
  "FORM's subforms to search: all of a list, the arguments of a call."
  (if (symbolp (car form)) (cdr form) form))

(defun romacs-lint-binding--mentions-p (name form)
  "Non-nil when FORM evaluates the variable NAME."
  (if (and (consp form) (proper-list-p form))
      (and (not (eq (car form) 'quote))
           (cl-some (lambda (part) (romacs-lint-binding--mentions-p name part))
                    (romacs-lint-binding--operands form)))
    (eq form name)))

(defun romacs-lint-binding--grows-p (name form)
  "Non-nil when FORM sets NAME to a value computed from NAME: accumulation.
Recognize the expanded `setq' and the draft place macros."
  (pcase form
    (`(,(or 'setq 'setf) . ,pairs)
     (cl-loop for (target value) on pairs by #'cddr
              thereis (and (eq target name) (romacs-lint-binding--mentions-p name value))))
    (`(,(or 'push 'cl-pushnew) ,_ ,place . ,_) (eq place name))
    (`(,(or 'cl-incf 'cl-decf) ,place . ,_) (eq place name))
    (`(add-to-list (quote ,place) . ,_) (eq place name))))

(defun romacs-lint-binding--accumulates-p (name form)
  "Non-nil when FORM, quoted and backquoted data aside, grows NAME."
  (and (consp form) (proper-list-p form) (not (memq (car form) '(quote \`)))
       (or (romacs-lint-binding--grows-p name form)
           (cl-some (lambda (part) (romacs-lint-binding--accumulates-p name part))
                    (romacs-lint-binding--operands form)))))

(defun romacs-lint-binding--pushnew-p (name form)
  "Recognize the membership check and update of an expanded `cl-pushnew'."
  (pcase form
    (`(if (,(or 'memq 'memql 'member) ,_ ,place) ,kept (setq ,target (cons ,_ ,tail)))
     (and (eq name place) (eq name target) (eq name tail)
          (or (eq kept name) (equal kept (list 'romacs-lint--quiet name)))))))

(defun romacs-lint-binding--let-reads-p (name form)
  "Search initializers and body of FORM until a binding shadows NAME."
  (let ((bindings (cadr form)) shadow read)
    (when (proper-list-p bindings)
      (while (and bindings (not read) (not (and shadow (eq (car form) 'let*))))
        (let ((binding (pop bindings)))
          (setq read (romacs-lint-binding--reads-p name (car-safe (cdr-safe binding))))
          (when (eq name (if (consp binding) (car binding) binding))
            (setq shadow t))))
      (or read (and (not shadow)
                    (cl-some (lambda (term) (romacs-lint-binding--reads-p name term))
                             (cddr form)))))))

(defun romacs-lint-binding--reads-p (name form)
  "Non-nil when FORM reads NAME itself, apart from growing or setting it."
  (cond ((eq form name) t)
        ((or (atom form) (not (proper-list-p form)) (memq (car form) '(quote \`))
             (romacs-lint-binding--pushnew-p name form)
             (romacs-lint-binding--grows-p name form))
         nil)
        ((memq (car form) '(let let*)) (romacs-lint-binding--let-reads-p name form))
        ((memq (car form) '(setq setf))
         (cl-loop for (target value) on (cdr form) by #'cddr
                  thereis (or (and (not (eq target name)) (romacs-lint-binding--reads-p name target))
                              (romacs-lint-binding--reads-p name value))))
        (t (cl-some (lambda (part) (romacs-lint-binding--reads-p name part))
                    (romacs-lint-binding--operands form)))))

(defvar romacs-lint-binding-seen nil
  "The variables the linted file sees declared, a table, or nil to not ask.")

(defvar romacs-lint-binding--at-start (mapcar #'car load-history)
  "The files loaded before this one: what a machine has when it starts.")

(defun romacs-lint-binding-needs ()
  "The files loaded since the start: before any linted file, the linter's own."
  (cl-set-difference (mapcar #'car load-history) romacs-lint-binding--at-start :test #'equal))

(defvar romacs-lint-binding-loaded nil
  "The files a machine has once the linted ones are loaded, the linter's left out.")

(defun romacs-lint-binding--providers ()
  "What `load-history' holds of the file that last provided each feature."
  (let ((providers (make-hash-table :test #'eq)))
    (dolist (entry load-history providers)
      (dolist (item (cdr entry))
        (when (and (eq (car-safe item) 'provide) (not (gethash (cdr item) providers)))
          (puthash (cdr item) entry providers))))))

(defun romacs-lint-binding--declared (entries providers)
  "The variables declared by ENTRIES of `load-history' and all they require.
PROVIDERS is as `romacs-lint-binding--providers' gives it.  Return a table."
  (let ((declared (make-hash-table :test #'eq)) (visited (make-hash-table :test #'eq)))
    (while entries
      (let ((entry (pop entries)))
        (unless (gethash entry visited)
          (puthash entry t visited)
          (dolist (item (cdr entry))
            (cond ((symbolp item) (puthash item t declared))
                  ((eq (car-safe item) 'require)
                   (when-let* ((next (gethash (cdr item) providers))) (push next entries))))))))
    declared))

(defun romacs-lint-binding--required (form &optional except)
  "The features FORM loads or asks for by name, but for those inside EXCEPT.
EXCEPT is a list of forms."
  (pcase form
    ((or (pred atom) (guard (memq form except)) (guard (not (proper-list-p form))) `(quote . ,_)) nil)
    (`(,(or 'require 'featurep 'eval-after-load) (quote ,(and feature (pred symbolp))) . ,rest)
     (cons feature (mapcan (lambda (part) (romacs-lint-binding--required part except)) rest)))
    (`(,(or 'load 'load-library) ,(and file (pred stringp)) . ,_) (list (intern (file-name-base file))))
    (_ (mapcan (lambda (part) (romacs-lint-binding--required part except)) form))))

(defun romacs-lint-binding-seen-from (file forms)
  "The variables a machine has once FILE of FORMS is loaded, as a table.
Nil when FILE is not loaded."
  (when-let* ((entry (assoc file load-history)))
    (let ((providers (romacs-lint-binding--providers)))
      (romacs-lint-binding--declared
       (append (list entry)
               ;; No history has what a macro requires as it is expanded.
               (delq nil (mapcar (lambda (feature) (gethash feature providers))
                                 (mapcan #'romacs-lint-binding--required
                                         (cl-remove-if-not (lambda (form) (memq (car-safe form) '(eval-when-compile eval-and-compile)))
                                                           forms))))
               (cl-remove-if-not (lambda (each) (member (car each) romacs-lint-binding-loaded)) load-history))
       providers))))

(defvar romacs-lint-binding-form nil
  "The expanded top-level form that is walked.")

(defun romacs-lint-binding--calls-p (test form except)
  "Does FORM, the forms EXCEPT left out, have a call that TEST holds for?"
  (and (consp form) (not (memq form except)) (proper-list-p form) (not (eq (car form) 'quote))
       (or (funcall test form)
           (cl-some (lambda (part) (romacs-lint-binding--calls-p test part except)) form))))

(defun romacs-lint-binding--ready-p (name library body)
  "Has the walked form LIBRARY, which declares NAME, when it comes to BODY?
It requires it, calls a function of it, or asks whether NAME is there.  Any
place outside BODY counts, for the walk does not follow the order."
  (let ((providers (romacs-lint-binding--providers)))
    (or (romacs-lint-binding--calls-p
         (lambda (call)
           (or (equal call `(boundp ',name))
               (and (symbolp (car call)) (equal library (symbol-file (car call) 'defun)))))
         romacs-lint-binding-form body)
        (gethash name (romacs-lint-binding--declared
                       (delq nil (mapcar (lambda (feature) (gethash feature providers))
                                         (romacs-lint-binding--required romacs-lint-binding-form body)))
                       providers)))))

(defun romacs-lint-binding-unseen (name binder special)
  "The library whose variable NAME the `let' BINDER may bind for nobody, or nil.
The file declares NAME neither in table SPECIAL nor by what it loads, the
function does not have the library before, and BINDER does not read NAME."
  (when-let* (((and romacs-lint-binding-seen name (symbolp name) (special-variable-p name)))
              ((not (or (gethash name special) (gethash name romacs-lint-binding-seen))))
              (library (symbol-file name 'defvar))
              ((not (cl-some (lambda (term) (romacs-lint-binding--reads-p name term))
                             (if (eq (car binder) 'let*) (cdr binder) (cddr binder)))))
              ((not (romacs-lint-binding--ready-p name library (cddr binder)))))
    (file-name-base library)))

(defun romacs-lint-binding-accumulator-p (name init body special)
  "Non-nil when a `let' of NAME to INIT around BODY is a misnamed local.
NAME is a global special the file does not declare in table SPECIAL and
INIT a fresh value not derived from NAME.  BODY grows NAME from its own
value, as `push' does, and reads the result itself.  A binding grown
only for callees to read, such as `process-environment', stays quiet."
  (cl-flet ((any (test) (cl-some (lambda (term) (funcall test name term)) body)))
    (and (symbolp name) (special-variable-p name) (not (gethash name special))
         (not (romacs-lint-binding--mentions-p name init))
         (any #'romacs-lint-binding--accumulates-p)
         (any #'romacs-lint-binding--reads-p))))

(provide 'romacs-lint-binding)
;;; romacs-lint-binding.el ends here
