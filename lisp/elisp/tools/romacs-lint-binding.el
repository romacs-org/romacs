;;; romacs-lint-binding.el --- Global specials bound as lexical locals  -*- lexical-binding: t -*-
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
