;;; operation.el --- One call for Lisp, commands and tools  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Put an autoload cookie on an ordinary defun.  Its interactive form
;; asks a person, its body takes values and returns a record or records.
;;   (declare (operation document (note record) (text string)))
;; Arguments match the function in order, including optional ones.
;; :name overrides the name after the first dash.  :reads means no edits,
;; :runs executes user code.  With :wait ASK or (ASK STOP), pass the
;; initial result to ASK until it returns a record whose :state is no
;; longer running.  STOP withdraws that request.
;;
;; Loaded before loaddefs.  Both the scraper and defun expand the same
;; declaration, so the registry needs no source scan of its own.

;;; Code:

(defvar operations nil
  "Alist of subjects to alists of operation names and their properties.")

(defvar operation-change-hook nil
  "Functions called with the subject whose operations changed.")

(defconst operation--types '(string integer boolean record strings numbers records))

(defun operation--declare (function arglist subject &rest spec)
  "Expand FUNCTION's declaration for SUBJECT, checking SPEC against ARGLIST."
  (let ((required nil) (optional nil) args
        (name (symbol-name function)))
    (while (consp (car spec))
      (let ((arg (pop spec)))
        (unless (and (= (length arg) 2) (memq (cadr arg) operation--types)
                     (not (memq (car arg) '(action instance))))
          (error "%s: invalid operation argument %S" function arg))
        (push arg args)))
    (setq args (nreverse args))
    (unless (equal (mapcar #'car args) (remq '&optional arglist))
      (error "%s: operation arguments %S must match %S" function args arglist))
    (dolist (arg arglist)
      (if (eq arg '&optional) (setq optional t)
        (unless optional (push arg required))))
    (let ((wait (plist-get spec :wait)))
      (unless (or (symbolp wait) (and (proper-list-p wait) (= (length wait) 2)
                                     (symbolp (car wait)) (symbolp (cadr wait))))
        (error "%s: expected :wait ASK or (ASK STOP)" function)))
    (let ((tail spec))
      (while tail
        (unless (and (cdr tail) (memq (car tail) '(:name :reads :runs :wait)))
          (error "%s: invalid operation option %S" function tail))
        (setq tail (cddr tail))))
    (setq name (if (plist-get spec :name) (format "%s" (plist-get spec :name))
                 (substring name (1+ (or (string-match "-" name) -1)))))
    `(operation-register ',subject ,name
                         '(:function ,function :args ,args :required ,(nreverse required) ,@spec))))

(unless (assq 'operation defun-declarations-alist)
  (push '(operation operation--declare) defun-declarations-alist))

(defun operation-register (subject name op)
  "Install OP under NAME in SUBJECT, once across autoload and load."
  (let* ((group (assq subject operations))
         (entry (assoc name (cdr group))))
    (when (and entry (not (eq (plist-get op :function) (plist-get (cdr entry) :function))))
      (error "%s %s already names %s" subject name (plist-get (cdr entry) :function)))
    (unless (equal op (cdr entry))
      (dolist (other (cdr group))
        (unless (eq other entry)
          (dolist (arg (plist-get op :args))
            (let ((had (assq (car arg) (plist-get (cdr other) :args))))
              (when (and had (not (equal had arg)))
                (error "%s: %s already takes %S" subject (car other) had))))))
      (unless group (push (setq group (list subject)) operations))
      (if entry (setcdr entry op) (setcdr group (cons (cons name op) (cdr group))))
      (run-hook-with-args 'operation-change-hook subject))))

(defun operation-usage (name op)
  "Return NAME's arguments and the first line of OP's documentation."
  (format "%s(%s): %s" name
          (mapconcat (lambda (arg)
                       (format (if (memq (car arg) (plist-get op :required)) "%s" "%s?") (car arg)))
                     (plist-get op :args) ", ")
          (car (split-string (or (documentation (plist-get op :function) t) "") "\n"))))

(defun operation--record-p (value)
  "Whether VALUE is a keyword plist."
  (and (proper-list-p value)
       (progn
         (while (and (keywordp (car value)) (cdr value)) (setq value (cddr value)))
         (not value))))

(defun operation--accepts-p (type value)
  "Whether VALUE has TYPE, including every element of a list."
  (cond ((eq type 'string) (stringp value))
        ((eq type 'integer) (integerp value))
        ((eq type 'boolean) (booleanp value))
        ((eq type 'record) (operation--record-p value))
        ((equal value []) t)
        ((proper-list-p value)
         (let ((test (cdr (assq type '((strings . stringp) (numbers . numberp)
                                       (records . operation--record-p))))))
           (while (and value (funcall test (car value))) (setq value (cdr value)))
           (not value)))))

(defun operation-call (subject name arguments)
  "Call SUBJECT's operation NAME with ARGUMENTS, a keyword plist."
  (let* ((group (cdr (assq subject operations)))
         (op (cdr (assoc name group)))
         (args (plist-get op :args))
         (tail arguments) values)
    (unless op
      (user-error "Choose a %s action: %s" subject (mapconcat #'car group ", ")))
    (condition-case err
        (progn
          (unless (operation--record-p arguments) (user-error "Expected keyword arguments"))
          (while tail
            (let* ((key (pop tail)) (value (pop tail))
                   (arg (substring (symbol-name key) 1))
                   (type (cadr (assq (intern-soft arg) args))))
              (unless type (user-error "%s takes no %s" name arg))
              (when (plist-member tail key) (user-error "Repeated %s" arg))
              (unless (operation--accepts-p type value) (user-error "%s must be %s" arg type))))
          (dolist (arg args)
            (let ((key (intern (format ":%s" (car arg)))))
              (when (and (memq (car arg) (plist-get op :required)) (not (plist-member arguments key)))
                (user-error "%s needs %s" name (car arg)))
              (push (plist-get arguments key) values)))
          (apply (plist-get op :function) (nreverse values)))
      (user-error (user-error "%s. %s" (error-message-string err) (operation-usage name op))))))

(provide 'operation)
;;; operation.el ends here
