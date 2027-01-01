;;; operation.el --- One call for Lisp, commands and tools  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Put an autoload cookie on an ordinary defun.  Its interactive form
;; asks a person, its body takes values and returns a record or records.
;; Anything that depends on the person's buffer, directory or selection belongs in `interactive'.
;;   (declare (operation document (note record) (text string)))
;; Arguments match the function in order, including optional ones.
;; :name overrides the name after the first dash.  :reads means no edits,
;; :runs executes user code.  With :wait ASK or (ASK STOP), pass the
;; initial result to ASK until it returns a record whose :state is no
;; longer running.  STOP withdraws that request.  Return [] for an empty
;; array, nil for JSON null and :false for false.
;;
;; Redefining without the clause keeps the action.  Withdraw it with (operation-declare 'FN nil).
;; Loaded before loaddefs.  Both the scraper and defun expand the same
;; declaration without a separate source scan.

;;; Code:

(defvar operations nil
  "Functions declared as operations, the newest first.
Each function's `operation' property describes its action.  Newer names win.")

(defvar operation-change-hook nil "Run when a declaration is new or differs.")

(defconst operation--types '(string symbol integer boolean record strings numbers records))

(defun operation--check (function subject args)
  "Check FUNCTION's SUBJECT and ARGS, including properties edited live."
  (unless (and subject (symbolp subject) (<= (length (symbol-name subject)) 128)
               (string-match-p "\\`[A-Za-z0-9_.-]+\\'" (symbol-name subject)))
    (error "%s: invalid operation subject %S" function subject))
  (unless (proper-list-p args) (error "%s: malformed operation arguments" function))
  (dolist (arg args)
    (unless (and (symbolp (car arg)) (eql (proper-list-p arg) 2) (memq (cadr arg) operation--types)
                 (not (memq (car arg) '(action instance))))
      (error "%s: invalid operation argument %S" function arg))))

(defun operation--declare (function arglist subject &rest spec)
  "Expand FUNCTION's declaration for SUBJECT, checking SPEC against ARGLIST."
  (let* ((args (take-while #'consp spec)) (spec (nthcdr (length args) spec))
         (required (take-while (lambda (arg) (not (eq arg '&optional))) arglist))
         (name (symbol-name function)) (wait (plist-get spec :wait)))
    (operation--check function subject args)
    (unless (equal (mapcar #'car args) (remq '&optional arglist))
      (error "%s: operation arguments %S must match %S" function args arglist))
    (unless (or (symbolp wait) (and (proper-list-p wait) (= (length wait) 2)
                                   (symbolp (car wait)) (symbolp (cadr wait))))
      (error "%s: expected :wait ASK or (ASK STOP)" function))
    (let ((tail spec))
      (while tail
        (unless (and (cdr tail) (memq (car tail) '(:name :reads :runs :wait)))
          (error "%s: invalid operation option %S" function tail))
        (setq tail (cddr tail))))
    (setq name (if (plist-get spec :name) (format "%s" (plist-get spec :name))
                 (substring name (1+ (or (string-match "-" name) -1)))))
    `(operation-declare ',function '(,subject ,name :function ,function :args ,args :required ,required ,@spec))))

(unless (assq 'operation defun-declarations-alist)
  (push '(operation operation--declare) defun-declarations-alist))

(defun operation-declare (function operation)
  "Make FUNCTION the OPERATION, (SUBJECT NAME . PROPERTIES), or none if nil.
Saying the same again, as loading its file does, changes nothing."
  (unless (and (memq function operations) (equal operation (function-get function 'operation)))
    (function-put function 'operation operation)
    (if operation (unless (memq function operations) (push function operations))
      (setq operations (delq function operations)))
    (run-hooks 'operation-change-hook)))

(defun operation-groups ()
  "The operations that can be called now, as (SUBJECT (NAME . PROPERTIES)...)."
  (let ((seen (make-hash-table :test #'equal)) found)
    (dolist (fn operations)
      (condition-case err
          (when-let* (((fboundp fn)) (op (function-get fn 'operation))
                      (key (cons (car op) (cadr op))) ((not (gethash key seen))))
            (let ((props (cddr op)))
              (unless (and (stringp (cdr key)) (eq fn (plist-get props :function))
                           (proper-list-p (plist-get props :required)))
                (error "Malformed operation on %s" fn))
              (operation--check fn (car key) (plist-get props :args)))
            (puthash key t seen)
            (push op found))
        (error (message "Skipping operation %s: %s" fn (error-message-string err)))))
    (mapcar (lambda (group) (cons (car group) (mapcar #'cdr (cdr group)))) (seq-group-by #'car found))))

(provide 'operation)
;;; operation.el ends here
