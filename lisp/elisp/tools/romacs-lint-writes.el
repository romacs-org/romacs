;;; romacs-lint-writes.el --- Which variables a form writes  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Read from a form as it is written, without expanding it, the variables it
;; assigns and those whose value it changes in place: a list, a table, a
;; record.  Two rules use it.  A private variable is written only by the file
;; that owns it (romacs-lint-modules-graph.el), and a predicate writes none
;; (romacs-lint-own.el).

;;; Code:
(require 'cl-lib)

(defun romacs-lint-writes--named (form)
  "The variable FORM names as `set' takes one, or nil when it computes it."
  (pcase form
    (`(quote ,(and name (pred symbolp))) name)
    (`(,(or 'make-local-variable 'make-variable-buffer-local) ,inner) (romacs-lint-writes--named inner))))

(defun romacs-lint-writes--places (form)
  "The places FORM writes itself, its parts apart.
A change of a value in place gives a place in that value."
  (pcase form
    (`(,(or 'setq 'setq-local 'setq-default 'setf 'cl-psetq 'cl-psetf) . ,pairs)
     (cl-loop for (place) on pairs by #'cddr collect place))
    (`(,(or 'push 'cl-pushnew 'cl-callf) ,_ ,place . ,_) (list place))
    (`(cl-callf2 ,_ ,_ ,place . ,_) (list place))
    (`(,(or 'pop 'cl-incf 'cl-decf 'incf 'decf 'cl-remf) ,place . ,_) (list place))
    (`(puthash ,_ ,_ ,table) (list `(gethash nil ,table)))
    (`(remhash ,_ ,table) (list `(gethash nil ,table)))
    (`(clrhash ,table) (list `(gethash nil ,table)))
    (`(,(or 'aset 'setcar 'setcdr) ,value . ,_) (list `(car ,value)))
    (`(,(or 'set 'set-default 'set-default-toplevel-value 'set-local 'add-to-list 'makunbound 'kill-local-variable)
       ,variable . ,_)
     (when-let* ((name (romacs-lint-writes--named variable))) (list name)))))

(defun romacs-lint-writes--root (place)
  "The variable that holds PLACE, or nil."
  (while (consp place)
    (setq place (pcase place
                  (`(,(or 'symbol-value 'default-value 'default-toplevel-value 'buffer-local-value) ,name . ,_)
                   (romacs-lint-writes--named name))
                  (`(,(or 'gethash 'alist-get 'nth 'nthcdr 'assq 'assoc 'assoc-string 'memq 'member) ,_ ,value . ,_) value)
                  (`(,_ ,value . ,_) value))))
  (and place (symbolp place) (not (keywordp place)) (not (eq place t)) place))

(defun romacs-lint-writes-each (form visit &optional bound)
  "Call VISIT with each write in FORM: the VARIABLE, the CALL that writes it
and whether it is only CHANGED in place, not assigned.
A name in BOUND, or that a `let' around the write binds, is the binding's."
  (pcase form
    ((or (pred atom) `(quote . ,_)) nil)
    (`(,(and head (or 'let 'let* 'dlet)) ,(and bindings (pred proper-list-p)) . ,body)
     (dolist (binding bindings)
       (when (consp binding)
         (romacs-lint-writes-each (cdr binding) visit bound)
         (when (eq head 'let*) (push (car binding) bound))))
     (romacs-lint-writes-each
      body visit (append (mapcar (lambda (binding) (or (car-safe binding) binding)) bindings) bound)))
    (_
     (when (proper-list-p form)
       (dolist (place (romacs-lint-writes--places form))
         (when-let* ((variable (romacs-lint-writes--root place)) ((not (memq variable bound))))
           (funcall visit variable form (consp place)))))
     (while (consp form) (romacs-lint-writes-each (pop form) visit bound)))))

;;;; Names handed to `set'

(defun romacs-lint-writes-computed-p (call)
  "Does CALL write a variable whose name it computes?"
  (pcase call
    (`(,(or 'set 'set-default 'set-default-toplevel-value 'set-local 'makunbound 'kill-local-variable) ,variable . ,_)
     (not (romacs-lint-writes--named variable)))
    (`(clrhash (symbol-value ,variable)) (not (romacs-lint-writes--named variable)))))

(defun romacs-lint-writes-listed (form)
  "Every symbol in the quoted lists of FORM, whose code may take names from them."
  (let (names)
    (cl-labels ((walk (form listed)
                  (cond ((atom form) (when (and listed form (symbolp form)) (cl-pushnew form names)))
                        ((eq (car form) 'quote)
                         (let ((datum (car-safe (cdr form)))) (when (consp datum) (walk datum t))))
                        (t (while (consp form) (walk (pop form) listed))
                           (walk form listed)))))
      (walk form nil))
    (nreverse names)))

(provide 'romacs-lint-writes)
;;; romacs-lint-writes.el ends here
