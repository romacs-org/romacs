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
;; longer running.  STOP withdraws that request.  Return [] for an empty
;; array in a record, nil for false and :null for JSON null.
;;
;; Use `operation-remove' to withdraw a function when editing live.
;; Loaded before loaddefs.  Both the scraper and defun expand the same
;; declaration, so the registry needs no source scan of its own.

;;; Code:

(defvar operations nil
  "Alist keyed by function.  Each entry is (FUNCTION SUBJECT NAME . PROPERTIES).")

(defvar operation-change-hook nil
  "Functions called with the subject whose operations changed.")

(defconst operation--types '(string integer boolean record strings numbers records))

(defun operation--declare (function arglist subject &rest spec)
  "Expand FUNCTION's declaration for SUBJECT, checking SPEC against ARGLIST."
  (unless (and subject (symbolp subject) (<= (length (symbol-name subject)) 128)
               (string-match-p "\\`[A-Za-z0-9_.-]+\\'" (symbol-name subject)))
    (error "%s: invalid operation subject %S" function subject))
  (let* ((args (take-while #'consp spec)) (spec (nthcdr (length args) spec))
         (required (take-while (lambda (arg) (not (eq arg '&optional))) arglist))
         (name (symbol-name function)) (wait (plist-get spec :wait)))
    (dolist (arg args)
      (unless (and (= (length arg) 2) (memq (cadr arg) operation--types)
                   (not (memq (car arg) '(action instance))))
        (error "%s: invalid operation argument %S" function arg)))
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
    `(operation-register ',subject ,name
                         '(:function ,function :args ,args :required ,required ,@spec))))

(unless (assq 'operation defun-declarations-alist)
  (push '(operation operation--declare) defun-declarations-alist))

(defun operation-remove (function &optional replacing)
  "Withdraw FUNCTION.  REPLACING is the subject about to be regenerated."
  (let ((old (assq function operations)))
    (when old
      (setq operations (delq old operations))
      (unless (eq replacing (cadr old)) (run-hook-with-args 'operation-change-hook (cadr old))))))

(defun operation-register (subject name op)
  "Install OP under NAME in SUBJECT.  The latest definition wins."
  (let ((function (plist-get op :function)))
    (operation-remove function subject)
    (dolist (entry operations)
      (when (and (eq subject (cadr entry)) (equal name (nth 2 entry)))
        (operation-remove (car entry) subject)))
    (push `(,function ,subject ,name ,@op) operations)
    (run-hook-with-args 'operation-change-hook subject)))

(defun operation-groups ()
  "Group operations by subject, in declaration order."
  (mapcar (lambda (group) (cons (car group) (mapcar #'cddr (cdr group))))
          (seq-group-by #'cadr (reverse operations))))

(provide 'operation)
;;; operation.el ends here
