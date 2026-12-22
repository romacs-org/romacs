;;; romacs-lint-complexity.el --- Repeated work in loops -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Inspect original loop syntax without expanding or executing user macros.
;; Join updates and uses in the nearest loop regardless of their order.
;; A lookup can depend on an enclosing loop's index.  Only forward the
;; unresolved index, so other evidence stays with the loop that supplied it.
;; Copied text overlaps only when its start stays put while the loop runs.
;; A list of names seen on the way up a chain of parents stays short, when
;; each name comes only from the one before it.
;; Sequence types and buffer ranges can depend on runtime values, so these
;; findings are hints for review.

;;; Code:
(require 'cl-lib)

(defun romacs-lint-complexity--mentions-p (name form)
  "Does FORM name NAME anywhere?"
  (let (found)
    (while (and (consp form) (not found))
      (setq found (romacs-lint-complexity--mentions-p name (pop form))))
    (or found (eq form name))))

(defun romacs-lint-complexity--step-p (var value)
  "Does VALUE leave VAR in place, or a fixed count or a fixed place away?"
  (pcase value
    ((or (pred integerp) '(point-min) `(or ,(pred (eq var)) . ,_) `(,(or '1+ '1-) ,(pred (eq var)))
         `(,(or '+ '-) ,(pred (eq var)) ,(pred integerp)) `(+ ,(pred integerp) ,(pred (eq var))))
     t)))

(defun romacs-lint-complexity--parent-p (var value)
  "Is VALUE what VAR leads to, as a parent or an alias, and no next item?"
  (and (consp value) (not (romacs-lint-complexity--step-p var value))
       (romacs-lint-complexity--mentions-p var value)
       (not (and (symbolp (car value))
                 (string-match-p "next\\|prev\\|sibling\\|c[ad]*dr\\'\\|forward\\|backward" (symbol-name (car value)))))))

(defun romacs-lint-complexity--update (var value own record)
  "Record facts about VAR assigned VALUE, respecting definitions in OWN."
  (when (and var (symbolp var))
    ;; A start a fixed step on can still copy most of the text again.
    (unless (romacs-lint-complexity--step-p var value) (funcall record 'assign var nil))
    (funcall record (if (romacs-lint-complexity--parent-p var value) 'chain 'fresh) var nil))
  (when (and var (symbolp var) (consp value) (proper-list-p value))
    (let ((op (car value)) (args (cdr value)))
      (cond
       ((not (memq var args)) (funcall record 'replace var op))
       ((gethash op own) nil)
       ((and (memq op '(append nconc concat)) (cdr args)
             (memq var (if (eq op 'concat) args (butlast args))))
        (unless (and (eq op 'nconc) (eq var (car args))) (funcall record 'build var op))
        (funcall record (if (eq op 'concat) 'array 'grow) var op))
       ((and (memq op '(cons append nconc)) (eq var (car (last args))))
        (funcall record 'grow var op))
       ((and (memq op '(cdr cddr nthcdr)) (eq var (car (last args))))
        (funcall record 'shrink var op))
       ((memq op '(1+ 1- + -)) (funcall record 'index var op))))))

(defun romacs-lint-complexity--sequence (op args test record)
  "Record sequence operations and evidence of cheap lengths in this loop."
  (pcase op
    ((or 'aref 'aset 'substring 'substring-no-properties 'string-width)
     (funcall record 'array (car args) op))
    ((or 'string-match 'string-match-p 'string-search 'next-property-change 'text-properties-at)
     (funcall record 'array (cadr args) op))
    ((or 'get-text-property 'next-single-property-change)
     (funcall record 'array (nth 2 args) op))
    ('length
     (let ((seq (car args)))
       (unless (or (stringp seq) (vectorp seq)
                   (memq (car-safe seq) '(vector make-vector string make-string concat substring)))
         (funcall record (if test 'length 'body-length) seq op))))
    ('nthcdr
     (pcase args
       (`(,index ,seq)
        (when (and seq (symbolp seq) (symbolp index))
          (funcall record 'tail index op seq)))))
    ((or 'nth 'elt)
     (let ((seq (if (eq op 'elt) (car args) (cadr args))))
       (unless (or (vectorp seq) (stringp seq))
         (funcall record 'lookup (if (eq op 'nth) (car args) (cadr args)) op seq))))))

(defun romacs-lint-complexity--observe (form own test record)
  "Record operations in FORM with OWN definitions.
TEST marks a repeated condition."
  (let ((op (car form)) (args (cdr form)))
    (pcase op
      ((or 'setq 'setq-default 'setf)
       (while args
         (romacs-lint-complexity--update (pop args) (pop args) own record)))
      ('nconc
       (when (and (cdr args) (car args) (symbolp (car args)))
         (funcall record 'build (car args) op)
         (funcall record 'grow (car args) op)))
      ('push (funcall record 'grow (cadr args) op))
      ('pop (funcall record 'shrink (car args) op))
      ((or 'cl-pushnew 'add-to-list)
       (let ((var (if (eq op 'cl-pushnew) (cadr args)
                    (and (eq (car-safe (car args)) 'quote) (car-safe (cdr-safe (car args)))))))
         (when (and var (symbolp var))
           (funcall record 'grow var op)
           (funcall record 'unique var op))))
      ((or 'cl-incf 'cl-decf) (funcall record 'index (car args) op))
      ((or 'member 'assoc 'memq 'assq) (funcall record 'search (cadr args) op (car args)))
      ('looking-back
       (when (or (null (cadr args)) (equal (cadr args) '(point-min)) (nth 2 args))
         (funcall record 'scan nil op)))
      ((or 'buffer-substring 'buffer-substring-no-properties)
       (when (or (member '(point-min) args) (member '(point-max) args)
                 (equal (car args) 1)
                 (and (symbolp (car args))
                      (or (symbolp (cadr args)) (equal (cadr args) '(point)))))
         ;; Up to a fixed end, a start that moves still copies the rest again.
         (funcall record 'scan (if (equal (cadr args) '(point-max)) '(point-max) (car args)) op)))
      (_ (romacs-lint-complexity--sequence op args test record)))))

(defun romacs-lint-complexity--advice (kind op)
  "Explain the repeated work of OP and suggest a replacement."
  (pcase kind
    ('build (if (eq op 'concat)
                "copies the accumulated string; fix: collect pieces and join once"
              "may repeatedly walk a list; fix: check growth, order and shared tails before changing how the list is built"))
    ('lookup "walks from the head for each index on lists; fix: traverse tails or use a vector")
    ('tail "walks from the head for each index; fix: for ascending indices, keep a tail and advance it with cdr")
    ('search "searches a growing list; fix: index entries with a hash table using the same equality test")
    ('unique "scans for duplicates on each insertion; fix: use a hash table for seen keys, preserving equality and list order")
    ('length "may recount a list each iteration; fix: cache invariant lengths or test the remaining tail")
    ('grow "recounts a growing list; fix: maintain a count as elements are added")
    ('shrink "recounts the remaining list; fix: walk the tail once or decrement a remaining count")
    ('scan (if (eq op 'looking-back)
               "may rescan the buffer; fix: bound the search or match forward"
             "may copy overlapping ranges; fix: advance the start or extract once"))))

(defun romacs-lint-complexity--advance-p (form next)
  "Does NEXT move the cursor to the end of the chunk just processed?"
  (and (memq (car form) '(nconc buffer-substring buffer-substring-no-properties))
       (symbolp (cadr form)) (nth 2 form) (null (nthcdr 3 form))
       (or (symbolp (nth 2 form))
           (and (not (eq (car form) 'nconc)) (equal (nth 2 form) '(point))))
       (equal next (list 'setq (cadr form) (nth 2 form)))))

(defun romacs-lint-complexity--without (record names)
  "Hide loop facts about NAMES rebound inside one iteration."
  (when record
    (lambda (kind var op &optional seq)
      (unless (and var (memq var names))
        (funcall record kind var op (and seq (not (memq seq names)) seq))))))

(defun romacs-lint-complexity--pattern-names (pattern)
  "The names `pcase' PATTERN binds, or a symbol PATTERN itself."
  (pcase pattern
    ((pred symbolp) (list pattern))
    (`(,'\, ,(and name (pred symbolp))) (list name))
    ((pred consp) (append (romacs-lint-complexity--inner-names (car pattern))
                          (romacs-lint-complexity--inner-names (cdr pattern))))))

(defun romacs-lint-complexity--inner-names (part)
  "The names unquoted in PART of a pattern."
  (and (consp part) (romacs-lint-complexity--pattern-names part)))

(defconst romacs-lint-complexity--binders
  '(let let* pcase-let pcase-let* when-let* if-let* and-let* when-let if-let)
  "Heads that bind names for one iteration, each from (NAME-OR-PATTERN VALUE).")

(defun romacs-lint-complexity--let (form own emit record test)
  "Visit bindings in evaluation order and hide iteration-local names."
  (let ((bindings (cadr form)) names)
    (when (proper-list-p bindings)
      (dolist (binding bindings)
        (romacs-lint-complexity--walk (car (last (and (proper-list-p binding) binding))) own emit
                                      (if (memq (car form) '(let pcase-let))
                                          record
                                        (romacs-lint-complexity--without record names))
                                      test)
        (when record
          (setq names (append (romacs-lint-complexity--pattern-names (if (consp binding) (car binding) binding))
                              names)))))
    (let ((inner (romacs-lint-complexity--without record names)))
      (cl-loop for (child after) on (cddr form)
               do (romacs-lint-complexity--walk child own emit inner test after)))))

(defun romacs-lint-complexity--walk (form own emit &optional record test next)
  "Walk executable FORM with OWN definitions and EMIT.
RECORD collects loop facts.  TEST marks a repeated condition.
NEXT follows FORM."
  (when (and (consp form) (proper-list-p form))
    (let ((op (car form)))
      (cond
       ((memq op '(quote \`)) nil)
       ((eq op 'lambda)
        (dolist (child (cddr form)) (romacs-lint-complexity--walk child own emit)))
       ((and (memq op '(while dolist dotimes cl-loop)) (not (gethash op own)))
        (romacs-lint-complexity--loop form own emit record))
       ((and (memq op romacs-lint-complexity--binders) (not (gethash op own)))
        (romacs-lint-complexity--let form own emit record test))
       (t
        (when (and record (not (gethash op own)) (not (romacs-lint-complexity--advance-p form next)))
          (romacs-lint-complexity--observe form own test record))
        (when (consp op) (romacs-lint-complexity--walk op own emit record test))
        (cl-loop for (child after) on (cdr form)
                 do (romacs-lint-complexity--walk child own emit record test
                                                 (if (and (eq op 'push) (eq child (cadr form))) next after))))))))

(defun romacs-lint-complexity--body (form own emit record outer)
  "Walk repeated portions of FORM with OWN, EMIT and RECORD.
The sequence or count expression runs in OUTER before the binding."
  (let ((op (car form)) (body (cdr form)) test)
    (pcase op
      ((or 'dotimes 'dolist)
       (let ((spec (pop body)))
         (funcall record (if (eq op 'dotimes) 'index 'bound) (car-safe spec) op)
         (romacs-lint-complexity--walk (car-safe (cdr-safe spec)) own emit outer)))
      ('while (setq test t)))
    (while body
      (let ((child (pop body)))
        (when (and (eq op 'cl-loop) (memq child '(for as and with)))
          (funcall record (if (memq (cadr body) '(from upfrom downfrom below to downto upto))
                              'index 'bound)
                   (car body) op))
        (romacs-lint-complexity--walk child own emit record test (car body))
        (setq test (and (eq op 'cl-loop) (memq child '(while until))))))))

(defun romacs-lint-complexity--fixed-p (form)
  "Recognize literal iteration counts, fixed lists and the windows on show."
  (let ((source (car-safe (cdr-safe (cadr form)))))
    (pcase (car form)
      ('dolist (memq (car-safe source) '(quote window-list window-list-1 frame-list)))
      ('dotimes (integerp source)))))

(defun romacs-lint-complexity--tail-uses (tails reads indices changed)
  "Report each indexed tail once, excluding CHANGED lists and matching READS.
Only use INDICES from this loop, where we can check the list updates."
  (let ((seen (make-hash-table :test #'equal)) uses)
    (dolist (read reads) (puthash read t seen))
    (dolist (pair tails)
      (when (and (memq (car pair) indices) (not (memq (cdr pair) changed))
                 (not (gethash pair seen)))
        (puthash pair t seen)
        (push (list 'tail (cdr pair) 'nthcdr) uses)))
    uses))

(defun romacs-lint-complexity--report (cost var op loop emit)
  "Pass EMIT the advice for COST of OP on VAR, repeated by LOOP."
  (when-let* ((advice (romacs-lint-complexity--advice cost op)))
    (funcall emit "complexity" "hint" op
             (format "`%s' in `%s'%s %s" op loop
                     (if (and var (symbolp var)) (format " on `%s'" var) "") advice))))

(defun romacs-lint-complexity--resolve (use facts fixed outer)
  "The cost of USE in a loop where FACTS hold, or nil when it is none.
USE is (KIND NAME OP SEQUENCE) and FACTS maps a kind of update to the names
it touches.  FIXED says the loop's turns are few.  Pass OUTER what only the
loop around this one can tell."
  (pcase-let ((`(,kind ,var ,op ,seq) use))
    (cl-flet ((is (fact name) (memq name (gethash fact facts))))
      (pcase kind
        ('lookup (if (is 'index var) kind
                   (when (and outer (not (is 'bound var))) (funcall outer kind var op))
                   nil))
        ('unique (unless fixed kind))
        ('search (and (is 'grow var) (or (is 'fresh seq) (not (is 'chain seq)))
                      ;; A few items a turn still add up over the turns of OUTER.
                      (if (not fixed) kind
                        (when outer (funcall outer 'grow var op) (funcall outer kind var op seq))
                        nil)))
        ('scan (and (or (null var) (not (or (is 'assign var) (is 'bound var)))) kind))
        ((or 'length 'body-length)
         (cond ((and (eq kind 'body-length) (is 'replace var)) nil)
               ((is 'shrink var) 'shrink)
               ((is 'grow var) 'grow)
               ((is 'array var) nil)
               ((eq kind 'length) kind)))
        (_ kind)))))

(defun romacs-lint-complexity--loop (form own emit outer)
  "Join uses with updates in FORM, forwarding free index uses to OUTER."
  (let ((facts (make-hash-table :test #'eq)) (fixed (romacs-lint-complexity--fixed-p form)) uses tails reads)
    (cl-flet ((record (kind var op &optional seq)
                (pcase kind
                  ((or 'index 'bound 'grow 'shrink 'replace 'assign 'chain 'fresh 'array)
                   (when (and var (symbolp var)) (push var (gethash kind facts))))
                  ('tail (when seq (push (cons var seq) tails)))
                  (_
                   (when (and seq (symbolp seq) (symbolp var)) (push (cons var seq) reads))
                   (push (list kind var op seq) uses)))))
      (romacs-lint-complexity--body form own emit #'record outer))
    (when (and tails (not fixed))
      (let ((changed (append (gethash 'bound facts) (gethash 'shrink facts) (gethash 'replace facts))))
        (setq uses (append (romacs-lint-complexity--tail-uses tails reads (gethash 'index facts) changed) uses))))
    (dolist (use (nreverse uses))
      (when-let* ((cost (romacs-lint-complexity--resolve use facts fixed outer)))
        (romacs-lint-complexity--report cost (nth 1 use) (nth 2 use) (car form) emit)))))

(defun romacs-lint-complexity-check (form own emit)
  "Report potential quadratic loops in source FORM with OWN definitions via EMIT."
  (romacs-lint-complexity--walk form own emit))

(provide 'romacs-lint-complexity)
;;; romacs-lint-complexity.el ends here
