;;; operation.el --- One call for Lisp, commands and tools  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Put ;;;###autoload above a defun.  Its docstring's first paragraph is help.
;; Anything that depends on the person's buffer, directory or selection belongs in `interactive'.
;;   (declare (operation document (note record) (text string)))
;; List all arguments in order.  Types are string, symbol, integer, boolean,
;; record (a plist), strings, numbers and records (lists, nil when empty).
;; Inside records, arrays stay vectors and :false and :null stay keywords.
;; Return [] for an empty array, nil for JSON null and :false for false.
;;
;; :name overrides the name after the first dash.  :runs executes user code.
;; :reads t means no edits.  Only reads with an argument named limit retry
;; oversized replies, halving :count, the length of :items or the supplied
;; limit.  Return :count or :items when the caller can omit limit.
;; :wait ASK or (ASK STOP) uses bare function names.  ASK takes the initial
;; result until :state is no longer running.  STOP withdraws that request.
;; Return :progress t with :state running for another slice in 5 ms. Idle waits back off to 50 ms.
;; The tool binds `inhibit-interaction' during the call, ASK and STOP.
;; For agent-only work, record the result in the callback and act in ASK.
;; If a person's command shares the callback, carry the guard in its request
;; and rebind it when acting, as `library-open' does.
;;
;; Redefining without the clause keeps the action.  Withdraw it with (operation-declare 'FN nil).
;; Loading the defining library declares a withdrawn action again.
;; Loaded before loaddefs.  Both the scraper and defun expand the same
;; declaration without a separate source scan.

;;; Code:

(defvar operations nil
  "Functions declared as operations, the newest claim first.
Each function's `operation' property describes its action.  Of two that claim
one action the newer claim is called, the older if that is withdrawn.")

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
      (error "%s: invalid operation argument %S, expected (ARG TYPE) with TYPE in %S" function arg operation--types))))

(defun operation--declare (function arglist clauses)
  "Reject a bad operation in CLAUSES without losing FUNCTION or other autoloads."
  (condition-case err
      (operation--expand function arglist clauses)
    (error (macroexp-warn-and-return (error-message-string err) `(operation-declare ',function nil)))))

(defun operation--expand (function arglist clauses)
  "Expand FUNCTION's one operation among CLAUSES, checking it against ARGLIST."
  (let* ((clause (assq 'operation clauses)) (subject (cadr clause)) (spec (cddr clause))
         (args (take-while #'consp spec)) (spec (nthcdr (length args) spec))
         (required (take-while (lambda (arg) (not (eq arg '&optional))) arglist))
         (name (symbol-name function)) (wait (plist-get spec :wait)))
    (when (assq 'operation (cdr (memq clause clauses))) (error "%s: declare only one operation" function))
    (operation--check function subject args)
    (unless (equal (mapcar #'car args) (remq '&optional arglist))
      (error "%s: operation arguments %S must match %S" function args arglist))
    (when (and (plist-get spec :reads) (plist-get spec :runs))
      (error "%s: an operation cannot be both :reads and :runs" function))
    (when (plist-member spec :wait)
      (unless (and (or (symbolp wait) (and (eql (proper-list-p wait) 2)
                                           (not (memq (car wait) '(quote function)))))
                   (seq-every-p (lambda (fn) (and (symbolp fn) fn (not (eq fn t)) (not (keywordp fn))))
                                (if (consp wait) wait (list wait))))
        (error "%s: expected :wait ASK or (ASK STOP) with unquoted names" function)))
    (let ((tail spec))
      (while tail
        (unless (and (cdr tail) (memq (car tail) '(:name :reads :runs :wait)))
          (error "%s: invalid operation option %S" function tail))
        (when (plist-member (cddr tail) (car tail))
          (error "%s: repeated operation option %s" function (car tail)))
        (setq tail (cddr tail))))
    (setq name (if (plist-get spec :name) (format "%s" (plist-get spec :name))
                 (substring name (1+ (or (string-match "-" name) -1)))))
    (unless (string-match-p "[^[:space:]]" name) (error "%s: blank operation :name" function))
    `(operation-declare ',function '(,subject ,name :function ,function :args ,args :required ,required ,@spec))))

(unless (assq 'operation defun-declarations-alist)
  (push '(operation operation--declare :all) defun-declarations-alist))

(defun operation-declare (function operation)
  "Make FUNCTION the OPERATION, (SUBJECT NAME . PROPERTIES), or none if nil.
Saying the same again, as loading its file does, changes nothing."
  (let ((old (and (memq function operations) (function-get function 'operation))))
    (unless (equal operation old)
      (function-put function 'operation operation)
      ;; A new name is a new claim.  Changed arguments keep their turn.
      (unless (equal (take 2 operation) (take 2 old))
        (when old (setq operations (remq function operations)))
        (when operation (push function operations)))
      (run-hooks 'operation-change-hook))))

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
