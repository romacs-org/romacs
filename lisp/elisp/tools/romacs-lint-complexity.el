;;; romacs-lint-complexity.el --- Repeated work in loops -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Inspect original loop syntax without expanding or executing user macros.
;; Join updates and uses in the nearest loop regardless of their order.
;; Sequence types and buffer ranges can depend on runtime values, so these
;; findings are hints for review.

;;; Code:
(require 'cl-lib)

(defun romacs-lint-complexity--update (var value record)
  "Record facts about a loop-carried VAR assigned VALUE through RECORD."
  (when (and var (symbolp var) (consp value) (proper-list-p value))
    (let ((op (car value)) (args (cdr value)))
      (cond
       ((and (memq op '(append nconc concat)) (cdr args)
             (memq var (if (eq op 'concat) args (butlast args))))
        (unless (and (eq op 'nconc) (eq var (car args))) (funcall record 'build var op))
        (funcall record 'grow var op))
       ((and (memq op '(cons append nconc)) (eq var (car (last args))))
        (funcall record 'grow var op))
       ((and (memq op '(1+ 1- + -)) (memq var args))
        (funcall record 'index var op))))))

(defun romacs-lint-complexity--observe (form test record)
  "Record operations in FORM, with TEST true for a repeated condition."
  (let ((op (car form)) (args (cdr form)))
    (pcase op
      ((or 'setq 'setq-default 'setf)
       (while args
         (romacs-lint-complexity--update (pop args) (pop args) record)))
      ('nconc
       (when (and (cdr args) (car args) (symbolp (car args)))
         (funcall record 'build (car args) op)
         (funcall record 'grow (car args) op)))
      ((or 'push 'cl-pushnew 'add-to-list)
       (funcall record 'grow (if (eq op 'add-to-list) (car-safe (cdr-safe (car args))) (cadr args)) op))
      ((or 'cl-incf 'cl-decf) (funcall record 'index (car args) op))
      ((or 'nth 'elt)
       (unless (or (vectorp (if (eq op 'elt) (car args) (cadr args)))
                   (stringp (car args)))
         (funcall record 'lookup (if (eq op 'nth) (car args) (cadr args)) op)))
      ((or 'member 'assoc 'memq 'assq) (funcall record 'search (cadr args) op))
      ('length (when test (funcall record 'length (car args) op)))
      ('looking-back
       (when (or (null (cadr args)) (equal (cadr args) '(point-min)) (nth 2 args))
         (funcall record 'scan nil op)))
      ((or 'buffer-substring 'buffer-substring-no-properties)
       (when (or (member '(point-min) args) (member '(point-max) args)
                 (equal (car args) 1) (and (symbolp (car args))
                                            (or (symbolp (cadr args)) (equal (cadr args) '(point)))))
         (funcall record 'scan (car args) op))))))

(defun romacs-lint-complexity--advice (kind var op indices growing)
  "Explain KIND of work by OP on VAR given loop INDICES and GROWING lists."
  (pcase kind
    ('build (if (eq op 'concat)
                "copies the accumulated string; fix: collect pieces and join once"
              "walks the accumulated list; fix: push and reverse once or keep a tail pointer"))
    ('lookup (and (memq var indices)
                  "walks from the head for each index on lists; fix: traverse tails or use a vector"))
    ('search (and (memq var growing)
                  "searches a growing list; fix: consider a hash table with the same equality test"))
    ('length "may recount a list each iteration; fix: cache invariant lengths or test the remaining tail")
    ('scan (if (eq op 'looking-back)
               "may rescan the buffer; fix: bound the search or match forward"
             "may copy overlapping ranges; fix: advance the start or extract once"))))

(defun romacs-lint-complexity--advance-p (form next)
  "Does NEXT move the tail to the chunk just linked by FORM?"
  (and (eq (car form) 'nconc) (symbolp (cadr form))
       (nth 2 form) (symbolp (nth 2 form)) (null (nthcdr 3 form))
       (equal next (list 'setq (cadr form) (nth 2 form)))))

(defun romacs-lint-complexity--walk (form own emit &optional visit test locals next)
  "Walk executable FORM with OWN definitions and EMIT.
VISIT sees the nearest loop's operations, TEST context and LOCALS.
NEXT follows FORM."
  (when (and (consp form) (proper-list-p form))
    (let ((op (car form)))
      (cond
       ((memq op '(quote \`)) nil)
       ((eq op 'lambda)
        (dolist (child (cddr form)) (romacs-lint-complexity--walk child own emit)))
       ((and (memq op '(while dolist dotimes cl-loop)) (not (gethash op own)))
        (romacs-lint-complexity--loop form own emit))
       ((memq op '(let let*))
        (let ((bindings (cadr form)))
          (when (proper-list-p bindings)
            (dolist (binding bindings)
              (romacs-lint-complexity--walk (car-safe (cdr-safe binding)) own emit visit test locals))
            (dolist (binding bindings)
              (push (if (consp binding) (car binding) binding) locals)))
          (cl-loop for (child after) on (cddr form)
                   do (romacs-lint-complexity--walk child own emit visit test locals after))))
       (t
        (when (and visit (not (gethash op own)) (not (romacs-lint-complexity--advance-p form next)))
          (funcall visit form test locals))
        (when (consp op) (romacs-lint-complexity--walk op own emit visit test locals))
        (cl-loop for (child after) on (cdr form)
                 do (romacs-lint-complexity--walk child own emit visit test locals after)))))))

(defun romacs-lint-complexity--body (form own emit visit record)
  "Walk repeated portions of FORM with OWN, EMIT, VISIT and RECORD."
  (let ((op (car form)) (body (cdr form)) test)
    (pcase op
      ((or 'dotimes 'dolist)
       (let ((spec (pop body)))
         (when (eq op 'dotimes) (funcall record 'index (car-safe spec) op))
         (romacs-lint-complexity--walk (car-safe (cdr-safe spec)) own emit)))
      ('while (setq test t)))
    (while body
      (let ((child (pop body)))
        (when (and (eq op 'cl-loop) (memq child '(for as and))
                   (memq (cadr body) '(from upfrom downfrom below to downto upto)))
          (funcall record 'index (car body) op))
        (romacs-lint-complexity--walk child own emit visit test nil (car body))
        (setq test (and (eq op 'cl-loop) (memq child '(while until))))))))

(defun romacs-lint-complexity--loop (form own emit)
  "Join uses with updates anywhere in one iteration of FORM."
  (let (indices growing uses)
    (cl-labels
        ((record (kind var op)
           (pcase kind
             ('index (when (and var (symbolp var)) (push var indices)))
             ('grow (when (and var (symbolp var)) (push var growing)))
             (_ (push (list kind var op) uses))))
         (visit (call test locals)
           (romacs-lint-complexity--observe
            call test (lambda (kind var op)
                        (unless (and (memq var locals) var (not (eq kind 'length)))
                          (record kind var op))))))
      (romacs-lint-complexity--body form own emit #'visit #'record))
    (pcase-dolist (`(,kind ,var ,op) (nreverse uses))
      (when-let* ((advice (romacs-lint-complexity--advice kind var op indices growing)))
        (funcall emit "complexity" "hint" op
                 (format "`%s' in `%s'%s %s" op (car form)
                         (if (and var (symbolp var)) (format " on `%s'" var) "") advice))))))

(defun romacs-lint-complexity-check (form own emit)
  "Report potential quadratic loops in source FORM with OWN definitions via EMIT."
  (romacs-lint-complexity--walk form own emit))

(provide 'romacs-lint-complexity)
;;; romacs-lint-complexity.el ends here
