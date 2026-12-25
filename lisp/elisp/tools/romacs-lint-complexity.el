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
;; `romacs-lint-loops' says which forms are loops and what each turn runs.

;;; Code:
(require 'cl-lib)
(let ((file (and load-file-name (expand-file-name "romacs-lint-loops.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-loops (and file (file-exists-p file) file)))

(defvar romacs-lint-complexity--scope nil
  "Table of the local names around the form walked.
Each has a list of what is known of its bindings, the innermost first:
`few' for a list its own text limits, `text' for a string, else nil.")

(defvar romacs-lint-complexity--changed nil
  "Table of the bindings of each `let' surveyed.
The value says whether the body changes the list the binding holds.")

(defvar romacs-lint-complexity--calls nil
  "The `named-let' loops around the form walked, each (NAME . VARIABLES).")

(defvar romacs-lint-complexity--caught nil
  "The quoted tags caught between the innermost loop and the form walked,
with `error' for a handler of errors.")

(defun romacs-lint-complexity--bind (name known)
  "Enter a binding of NAME, of which KNOWN is known."
  (push known (gethash name romacs-lint-complexity--scope)))

(defun romacs-lint-complexity--unbind (names)
  "Leave the innermost binding of each of NAMES."
  (dolist (name names) (pop (gethash name romacs-lint-complexity--scope))))

;; A record is (FUNCTION HIDDEN . TRAIL).  HIDDEN is a table of the names
;; whose value here is one turn's own, TRAIL lists them, the last hidden first.
(defun romacs-lint-complexity--note (record kind var op &optional seq)
  "Tell RECORD that OP does KIND to VAR, with SEQ, unless VAR is hidden.
A hidden SEQ is not told."
  (unless (and var (gethash var (cadr record)))
    (funcall (car record) kind var op (and seq (not (gethash seq (cadr record))) seq))))

(defun romacs-lint-complexity--hide (record names)
  "Hide NAMES from RECORD, if any."
  (when record
    (dolist (name names)
      (unless (gethash name (cadr record))
        (puthash name t (cadr record))
        (push name (cddr record))))))

(defun romacs-lint-complexity--show (record trail)
  "Show RECORD what it hid since its trail was TRAIL."
  (while (not (eq (cddr record) trail))
    (remhash (pop (cddr record)) (cadr record))))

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

(defun romacs-lint-complexity--text-p (value)
  "Is VALUE a string, or a call that returns one?"
  (or (stringp value)
      (memq (car-safe value)
            '(match-string match-string-no-properties substring substring-no-properties concat
              format format-message buffer-substring buffer-substring-no-properties buffer-string
              encode-coding-string decode-coding-string symbol-name number-to-string
              char-to-string prin1-to-string make-string propertize downcase upcase capitalize
              mapconcat string-join string-trim string-replace replace-regexp-in-string
              file-name-nondirectory file-name-directory))))

(defun romacs-lint-complexity--update (var value own record)
  "Record facts about VAR assigned VALUE, respecting definitions in OWN."
  (when (and var (symbolp var))
    ;; A start a fixed step on can still copy most of the text again.
    (unless (romacs-lint-complexity--step-p var value) (romacs-lint-complexity--note record 'assign var nil))
    (romacs-lint-complexity--note record (if (romacs-lint-complexity--parent-p var value) 'chain 'fresh) var nil)
    (when (romacs-lint-complexity--text-p value) (romacs-lint-complexity--note record 'array var nil)))
  (when (and var (symbolp var) (consp value) (proper-list-p value))
    (let ((op (car value)) (args (cdr value)))
      (cond
       ((not (memq var args)) (romacs-lint-complexity--note record 'replace var op))
       ((gethash op own) nil)
       ((and (memq op '(append nconc concat)) (cdr args)
             (memq var (if (eq op 'concat) args (butlast args))))
        (unless (and (eq op 'nconc) (eq var (car args))) (romacs-lint-complexity--note record 'build var op))
        (romacs-lint-complexity--note record (if (eq op 'concat) 'array 'grow) var op))
       ((and (memq op '(cons append nconc)) (eq var (car (last args))))
        (romacs-lint-complexity--note record 'grow var op))
       ((and (memq op '(cdr cddr nthcdr)) (eq var (car (last args))))
        (romacs-lint-complexity--note record 'shrink var op))
       ((memq op '(1+ 1- + -)) (romacs-lint-complexity--note record 'index var op))))))

(defun romacs-lint-complexity--array (var op record)
  "Record that OP reads VAR as a string or a vector, whose length is at hand."
  (when-let* ((local (and var (symbolp var) (gethash var romacs-lint-complexity--scope))))
    (unless (car local) (setcar local 'text)))
  (romacs-lint-complexity--note record 'array var op))

(defun romacs-lint-complexity--sequence (op args test record)
  "Record sequence operations and evidence of cheap lengths in this loop."
  (pcase op
    ((or 'aref 'aset 'substring 'substring-no-properties 'string-width 'vectorp 'arrayp)
     (romacs-lint-complexity--array (car args) op record))
    ((or 'string-match 'string-match-p 'string-search 'next-property-change 'text-properties-at)
     (romacs-lint-complexity--array (cadr args) op record))
    ((or 'get-text-property 'next-single-property-change)
     (romacs-lint-complexity--array (nth 2 args) op record))
    ('length
     (let ((seq (car args)))
       (unless (or (stringp seq) (vectorp seq)
                   (memq (car-safe seq) '(vector make-vector string make-string concat substring)))
         (romacs-lint-complexity--note record (if test 'length 'body-length) seq op))))
    ('nthcdr
     (pcase args
       (`(,index ,seq)
        (when (and seq (symbolp seq) (symbolp index))
          (romacs-lint-complexity--note record 'tail index op seq)))))
    ((or 'nth 'elt)
     (let ((seq (if (eq op 'elt) (car args) (cadr args))))
       (unless (or (vectorp seq) (stringp seq))
         (romacs-lint-complexity--note record 'lookup (if (eq op 'nth) (car args) (cadr args)) op seq))))))

(defun romacs-lint-complexity--scan (seq op record)
  "Record that OP calls Lisp for each item of SEQ, when SEQ is a name.
An option or a constant stays short, so a global has to grow in the loop."
  (when (and seq (symbolp seq) (not (keywordp seq)))
    (let ((local (gethash seq romacs-lint-complexity--scope)))
      (unless (eq (car local) 'few) (romacs-lint-complexity--note record (if local 'rescan 'collect) seq op)))))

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
         (romacs-lint-complexity--note record 'build (car args) op)
         (romacs-lint-complexity--note record 'grow (car args) op)))
      ('push (romacs-lint-complexity--note record 'grow (cadr args) op))
      ('pop (romacs-lint-complexity--note record 'shrink (car args) op))
      ((or 'cl-pushnew 'add-to-list)
       (let ((var (if (eq op 'cl-pushnew) (cadr args)
                    (and (eq (car-safe (car args)) 'quote) (car-safe (cdr-safe (car args)))))))
         (when (and var (symbolp var))
           (romacs-lint-complexity--note record 'grow var op)
           (romacs-lint-complexity--note record 'unique var op))))
      ((or 'cl-incf 'cl-decf) (romacs-lint-complexity--note record 'index (car args) op))
      ((or 'member 'assoc 'memq 'assq) (romacs-lint-complexity--note record 'search (cadr args) op (car args)))
      ((or 'seq-some 'seq-find 'seq-filter 'seq-remove 'seq-count 'seq-every-p
           'cl-some 'cl-every 'cl-notany 'cl-notevery 'cl-find 'cl-find-if 'cl-position
           'cl-position-if 'cl-member 'cl-member-if 'cl-assoc 'cl-assoc-if 'cl-remove-if
           'cl-remove-if-not 'cl-count 'cl-count-if)
       (romacs-lint-complexity--scan (cadr args) op record))
      ((or 'seq-contains-p 'seq-position) (romacs-lint-complexity--scan (car args) op record))
      ('looking-back
       (when (or (null (cadr args)) (equal (cadr args) '(point-min)) (nth 2 args))
         (romacs-lint-complexity--note record 'scan nil op)))
      ((or 'buffer-substring 'buffer-substring-no-properties)
       (when (or (member '(point-min) args) (member '(point-max) args)
                 (equal (car args) 1)
                 (and (symbolp (car args))
                      (or (symbolp (cadr args)) (equal (cadr args) '(point)))))
         ;; Up to a fixed end, a start that moves still copies the rest again.
         (romacs-lint-complexity--note record 'scan (if (equal (cadr args) '(point-max)) '(point-max) (car args)) op)))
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
    ('collect "calls Lisp for each item of a growing list; fix: index entries with a hash table when the test allows one")
    ('rescan "calls Lisp for each item of a sequence that stays the same; fix: index it once before the loop, or walk both in order")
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

(defconst romacs-lint-complexity--roles
  (let ((roles (make-hash-table :test #'eq)))
    (dolist (head (romacs-lint-loops-heads)) (puthash head 'loop roles))
    (pcase-dolist
        (`(,role . ,heads)
         '((data quote \`)
           (function lambda defun defmacro defsubst cl-defun cl-defmacro cl-defsubst cl-defgeneric
                     cl-defmethod define-inline)
           (binder let let* pcase-let pcase-let* when-let* if-let* and-let* when-let if-let)
           (leaver throw error user-error signal)
           (catcher catch condition-case condition-case-unless-debug ignore-errors ignore-error
                    with-demoted-errors)
           (limit < <= > >=)))
      (dolist (head heads) (puthash head role roles)))
    roles)
  "How to walk a form, by its head, when it is more than a call.
A `binder' binds names for one iteration, each from (NAME-OR-PATTERN VALUE).")

(defconst romacs-lint-complexity--places
  '(car cdr cadr cddr car-safe cdr-safe nth nthcdr elt aref gethash get plist-get alist-get
    assoc assq rassq assoc-default assoc-string symbol-value default-value process-get overlay-get
    get-char-property frame-parameter window-parameter or and if cond)
  "Heads that may answer with a value kept from an earlier turn.")

(defun romacs-lint-complexity--fresh-p (var value)
  "Does setting VAR to VALUE start it anew, with nothing it held before?
An alias or a stored value may bring back what an earlier turn left."
  (and var (symbolp var)
       (or (null value) (stringp value)
           (and (consp value) (not (memq (car value) romacs-lint-complexity--places))
                (not (romacs-lint-complexity--step-p var value))
                (not (romacs-lint-complexity--mentions-p var value))))))

(defun romacs-lint-complexity--renewed (form &optional holds)
  "The names FORM starts anew whenever it runs, or also HOLDS, is non-nil."
  (pcase (and (proper-list-p form) (car form))
    ('setq (cl-loop for (var value) on (cdr form) by #'cddr
                    when (romacs-lint-complexity--fresh-p var value) collect var))
    ('progn (mapcan #'romacs-lint-complexity--renewed (cdr form)))
    ;; The first arm always runs, the others only when those before them hold.
    ('and (mapcan (lambda (arm) (romacs-lint-complexity--renewed arm holds))
                  (if holds (cdr form) (list (cadr form)))))
    ((or 'not 'null) (romacs-lint-complexity--renewed (cadr form)))))

(defun romacs-lint-complexity--known (value binding form)
  "What is known of the name that BINDING of FORM, a `let', gives VALUE."
  (cond ((romacs-lint-complexity--text-p value) 'text)
        ((and value (romacs-lint-loops-fixed-p value romacs-lint-complexity--scope)
              (not (romacs-lint-complexity--changed-p binding form)))
         'few)))

(defun romacs-lint-complexity--changed-p (binding form)
  "Does the body of FORM, a `let', change the list its BINDING holds?"
  (when (eq (gethash binding romacs-lint-complexity--changed 'unknown) 'unknown)
    (romacs-lint-complexity--survey form))
  (gethash binding romacs-lint-complexity--changed))

(defun romacs-lint-complexity--survey (form)
  "Fill `romacs-lint-complexity--changed' for each `let' in FORM, in one walk."
  (let ((last (make-hash-table :test #'eq)) (count 0))
    (cl-labels
        ((note (part)
           (puthash (pcase part (`(quote ,name) name) (_ part)) count last))
         (visit (form)
           (when (and (consp form) (proper-list-p form) (not (eq (car form) 'quote)))
             (when (memq (car form) '(setq setf push cl-pushnew add-to-list nconc cl-callf cl-callf2))
               (cl-incf count)
               (mapc #'note (cdr form)))
             (if (or (eq (car form) 'while-let) (eq (gethash (car form) romacs-lint-complexity--roles) 'binder))
                 (body (cadr form) (cddr form))
               (mapc #'visit form))))
         (body (bindings forms)
           (visit bindings)
           (let ((before count))
             (mapc #'visit forms)
             (dolist (binding (and (proper-list-p bindings) bindings))
               (when (consp binding)
                 (puthash binding (> (gethash (car binding) last 0) before)
                          romacs-lint-complexity--changed))))))
      (visit form))))

;;;; Walking

(defun romacs-lint-complexity--in-order (forms own emit record test &optional lead)
  "Walk FORMS, which run in order.
OWN, EMIT and RECORD are as for `romacs-lint-complexity--walk', and so is
TEST, or it lists in order the FORMS that end the loop when nil.  LEAD
follows the first form in place of the second."
  (while forms
    (let* ((form (pop forms)) (ends (and (consp test) (eq form (car test)))))
      (when ends (pop test))
      (when (consp form)
        (romacs-lint-complexity--walk form own emit record (or ends (eq test t)) (or lead (car forms)))
        (when ends (romacs-lint-complexity--hide record (romacs-lint-complexity--renewed form t))))
      (setq lead nil))))

(defun romacs-lint-complexity--let (form own emit record test)
  "Visit bindings in evaluation order and hide iteration-local names."
  (let ((together (memq (car form) '(let pcase-let))) names)
    (dolist (binding (and (proper-list-p (cadr form)) (cadr form)))
      (let ((value (car (last (and (proper-list-p binding) binding)))))
        (romacs-lint-complexity--walk value own emit record test)
        (dolist (name (romacs-lint-loops-pattern-names (if (consp binding) (car binding) binding)))
          (push name names)
          (romacs-lint-complexity--bind
           name (and (consp binding) (eq name (car binding))
                     (romacs-lint-complexity--known value binding form)))
          (unless together (romacs-lint-complexity--hide record (list name))))))
    (when together (romacs-lint-complexity--hide record names))
    (if (memq (car form) '(if-let if-let*))
        (romacs-lint-complexity--branches nil (list (caddr form)) (cdddr form) own emit record test)
      (romacs-lint-complexity--in-order (cddr form) own emit record test))
    (romacs-lint-complexity--unbind names)))

(defun romacs-lint-complexity--branches (condition then else own emit record test)
  "Walk the forms THEN, run when CONDITION holds, apart from the forms ELSE."
  (let ((trail (cddr record)))
    (romacs-lint-complexity--hide record (romacs-lint-complexity--renewed condition t))
    (romacs-lint-complexity--in-order then own emit record test)
    (romacs-lint-complexity--show record trail)
    (romacs-lint-complexity--in-order else own emit record test)))

(defun romacs-lint-complexity--leaves-p (form)
  "Does FORM end the innermost loop, so that its arguments run once?"
  (pcase form
    (`(throw (quote ,tag) . ,_) (not (memq tag romacs-lint-complexity--caught)))
    (`(,(or 'error 'user-error 'signal) . ,_) (not (memq 'error romacs-lint-complexity--caught)))))

(defun romacs-lint-complexity--caught-by (form)
  "What FORM, a `catch' or a handler of errors, catches."
  (pcase form
    (`(catch (quote ,tag) . ,_) tag)
    (`(catch . ,_) nil)
    (_ 'error)))

(defun romacs-lint-complexity--capped-p (form)
  "Does FORM, a loop's test, hold a length below a literal limit?"
  (pcase form
    ((or `(,(or '< '<=) (length ,_) ,(pred integerp)) `(,(or '> '>=) ,(pred integerp) (length ,_))) t)))

(defun romacs-lint-complexity--walk (form own emit &optional record test next)
  "Walk executable FORM with OWN definitions and EMIT.
RECORD collects loop facts, without names FORM starts anew once it ran.
TEST marks a repeated condition.  NEXT follows FORM."
  (when (and (consp form) (proper-list-p form))
    (when romacs-lint-complexity--calls (setq form (romacs-lint-complexity--next-turn form)))
    (let* ((op (car form)) (role (gethash op romacs-lint-complexity--roles)) (trail (cddr record)) loop)
      (when (and role (gethash op own)) (setq role nil))
      (pcase role
        ('data nil)
        ('function (romacs-lint-complexity--function form own emit))
        ((and 'loop (guard (setq loop (romacs-lint-loops-take form romacs-lint-complexity--scope))))
         (when record (romacs-lint-complexity--observe form own test record))
         (romacs-lint-complexity--loop op loop own emit record))
        ('binder (romacs-lint-complexity--let form own emit record test))
        ((and 'leaver (guard (and record (romacs-lint-complexity--leaves-p form))))
         (romacs-lint-complexity--in-order (cdr form) own emit nil nil))
        ((and 'limit (guard (and test (romacs-lint-complexity--capped-p form))))
         ;; The length stays small, what it measures may still scan.
         (dolist (arg (cdr form))
           (romacs-lint-complexity--walk (car-safe (cdr-safe arg)) own emit record)))
        ('catcher
         (let ((romacs-lint-complexity--caught
                (cons (romacs-lint-complexity--caught-by form) romacs-lint-complexity--caught)))
           (romacs-lint-complexity--call form own emit record test next)))
        (_ (romacs-lint-complexity--call form own emit record test next)))
      ;; What any other form sets anew, it may not have reached.
      (unless (or (null record) (memq op '(setq and progn not null)))
        (romacs-lint-complexity--show record trail)))))

(defun romacs-lint-complexity--next-turn (form)
  "The `setq' that FORM amounts to when it calls a `named-let', or FORM."
  (if-let* ((call (assq (car-safe form) romacs-lint-complexity--calls))
            ((proper-list-p form)))
      (cons 'setq (cl-loop for name in (cdr call) for value in (cdr form) nconc (list name value)))
    form))

(defun romacs-lint-complexity--function (form own emit)
  "Walk the body of FORM, a lambda or a definition, which no loop here repeats."
  (let* ((romacs-lint-complexity--caught nil)
         (tail (if (eq (car form) 'lambda) (cdr form) (cddr form)))
         (names (romacs-lint-loops-symbols (cl-find-if #'listp tail))))
    (dolist (name names) (romacs-lint-complexity--bind name nil))
    (dolist (child (cdr tail)) (romacs-lint-complexity--walk child own emit))
    (romacs-lint-complexity--unbind names)))

(defun romacs-lint-complexity--call (form own emit record test next)
  "Record what the call or special form FORM does, then walk its arguments."
  (let ((op (car form)) (args (cdr form)))
    (when (and record (not (gethash op own)) (not (romacs-lint-complexity--advance-p form (romacs-lint-complexity--next-turn next))))
      (romacs-lint-complexity--observe form own test record))
    (when (consp op) (romacs-lint-complexity--walk op own emit record test))
    (cond
     ((and record (memq op '(if when)))
      (romacs-lint-complexity--walk (car args) own emit record test)
      (pcase-let ((`(,then . ,else) (if (eq op 'if) (cons (take 1 (cdr args)) (cddr args)) (list (cdr args)))))
        (romacs-lint-complexity--branches (car args) then else own emit record test)))
     ((and record (eq op 'and))
      (romacs-lint-complexity--walk (car args) own emit record test (cadr args))
      ;; Only the first arm always runs.
      (let ((trail (cddr record)))
        (romacs-lint-complexity--in-order (cdr args) own emit record test)
        (romacs-lint-complexity--show record trail)))
     (record
      (romacs-lint-complexity--in-order args own emit record test (and (eq op 'push) next))
      (when (eq op 'setq) (romacs-lint-complexity--hide record (romacs-lint-complexity--renewed form))))
     ;; Outside a loop there is nothing to record, only loops to find.
     (t (dolist (arg args) (when (consp arg) (romacs-lint-complexity--walk arg own emit)))))))

;;;; Judging a loop

(defun romacs-lint-complexity--fact-p (facts name &rest kinds)
  "Do FACTS hold one of KINDS for NAME?"
  (cl-some (lambda (kind) (memq kind kinds)) (gethash name facts)))

(defun romacs-lint-complexity--tail-uses (tails reads facts)
  "Report each of TAILS, indexed in a loop of FACTS, once, unless in READS.
The index has to count in this loop, where we can check the list updates."
  (let ((seen (make-hash-table :test #'equal)) uses)
    (dolist (read reads) (puthash read t seen))
    (dolist (pair tails)
      (when (and (romacs-lint-complexity--fact-p facts (car pair) 'index)
                 (not (romacs-lint-complexity--fact-p facts (cdr pair) 'bound 'shrink 'replace))
                 (not (gethash pair seen)))
        (puthash pair t seen)
        (push (list 'tail (cdr pair) 'nthcdr) uses)))
    uses))

(defun romacs-lint-complexity--message (cost var op loop)
  "The advice for COST of OP on VAR, repeated by LOOP, or nil."
  (when-let* ((advice (romacs-lint-complexity--advice cost op)))
    (format "`%s' in `%s'%s %s" op loop
            (if (and var (symbolp var)) (format " on `%s'" var) "") advice)))

(defun romacs-lint-complexity--cost (use facts)
  "The cost of USE in a loop where FACTS hold, or nil when it is none.
USE is (KIND NAME OP SEQUENCE) and FACTS maps a name to the kinds of update
that touch it."
  (pcase-let ((`(,kind ,var ,_ ,seq) use))
    (cl-flet ((is (&rest kinds) (apply #'romacs-lint-complexity--fact-p facts var kinds)))
      (pcase kind
        ((guard (and var (is 'bound))) nil)
        ('search (and (is 'grow) (or (romacs-lint-complexity--fact-p facts seq 'fresh)
                                       (not (romacs-lint-complexity--fact-p facts seq 'chain)))
                      kind))
        ((or 'collect 'rescan)
         (cond ((is 'grow) 'collect) ((and (eq kind 'rescan) (not (is 'assign 'shrink))) kind)))
        ('scan (and (or (null var) (not (is 'assign))) kind))
        ((or 'length 'body-length)
         (cond ((and (eq kind 'body-length) (is 'replace)) nil)
               ((or (is 'array) (eq (car (gethash var romacs-lint-complexity--scope)) 'text)) nil)
               ((is 'shrink) 'shrink)
               ((is 'grow) 'grow)
               ((and (eq kind 'length) (not (and (consp var) (romacs-lint-complexity--of-turn-p var facts)))) kind)))
        (_ kind)))))

(defun romacs-lint-complexity--of-turn-p (form facts)
  "Does FORM read a name that FACTS say each turn changes?"
  (let (found)
    (while (and (consp form) (not found))
      (setq found (romacs-lint-complexity--of-turn-p (pop form) facts)))
    (or found (romacs-lint-complexity--fact-p facts form 'assign 'shrink 'bound 'index))))

(defun romacs-lint-complexity--resolve (use facts fixed outer)
  "The cost of USE by FACTS in a loop, or nil.
Pass OUTER what only the loop around this one can tell: the index of a
lookup, and what the few turns of a FIXED loop add up to over its turns."
  (pcase-let ((`(,kind ,var ,op ,seq) use))
    (cond
     ((not (eq kind 'lookup))
      (let ((cost (romacs-lint-complexity--cost use facts)))
        (cond ((not fixed) cost)
              ((and cost outer)
               (when (romacs-lint-complexity--fact-p facts var 'grow) (romacs-lint-complexity--note outer 'grow var op))
               (romacs-lint-complexity--note outer kind var op seq)
               nil))))
     ((romacs-lint-complexity--fact-p facts var 'index) (unless fixed kind))
     (outer (romacs-lint-complexity--note outer kind var op) nil))))

(defun romacs-lint-complexity--facts (loop own emit outer)
  "Walk the turns of LOOP with OWN and EMIT, and return (FACTS . USES).
What it runs once is for OUTER."
  (let ((facts (make-hash-table :test #'eq)) uses tails reads)
    (dolist (form (romacs-lint-loop-once loop)) (romacs-lint-complexity--walk form own emit outer))
    (dolist (name (romacs-lint-loop-items loop)) (push 'bound (gethash name facts)))
    (dolist (name (romacs-lint-loop-indices loop)) (push 'index (gethash name facts)))
    (cl-flet ((record (kind var op &optional seq)
                (pcase kind
                  ((or 'index 'grow 'shrink 'replace 'assign 'chain 'fresh 'array)
                   (when (and var (symbolp var)) (cl-pushnew kind (gethash var facts))))
                  ('tail (when seq (push (cons var seq) tails)))
                  (_
                   (when (and seq (symbolp seq) (symbolp var)) (push (cons var seq) reads))
                   (push (list kind var op seq) uses)))))
      (let ((romacs-lint-complexity--caught nil)
            (romacs-lint-complexity--calls
             (if (romacs-lint-loop-call loop) (cons (romacs-lint-loop-call loop) romacs-lint-complexity--calls)
               romacs-lint-complexity--calls))
            (names (romacs-lint-loop-names loop)))
        (dolist (name names) (romacs-lint-complexity--bind name nil))
        (romacs-lint-complexity--in-order
         (romacs-lint-loop-turns loop) own emit (list #'record (make-hash-table :test #'eq))
         (romacs-lint-loop-tests loop))
        (romacs-lint-complexity--unbind names)))
    (setq uses (nreverse uses))
    (when (and tails (not (romacs-lint-loop-fixed loop)))
      (cl-callf append uses (romacs-lint-complexity--tail-uses tails reads facts)))
    (cons facts uses)))

(defun romacs-lint-complexity--loop (op loop own emit outer)
  "Report through EMIT what the turns of LOOP, an OP form, repeat.
OWN is as for `romacs-lint-complexity--walk'.  OUTER records for the loop
around this one, which knows nothing of the names LOOP binds."
  (romacs-lint-complexity--hide outer (romacs-lint-loop-names loop))
  (pcase-let ((`(,facts . ,uses) (romacs-lint-complexity--facts loop own emit outer))
              (told (make-hash-table :test #'equal)))
    (dolist (use uses)
      (when-let* ((cost (romacs-lint-complexity--resolve use facts (romacs-lint-loop-fixed loop) outer))
                  (message (romacs-lint-complexity--message cost (nth 1 use) (nth 2 use) op)))
        (unless (gethash message told)
          (puthash message t told)
          (funcall emit "complexity" "hint" (nth 2 use) message))))))

(defun romacs-lint-complexity-check (form own emit)
  "Report potential quadratic loops in source FORM with OWN definitions via EMIT."
  (let ((romacs-lint-complexity--scope (make-hash-table :test #'eq))
        (romacs-lint-complexity--changed (make-hash-table :test #'eq)))
    (romacs-lint-complexity--walk form own emit)))

(provide 'romacs-lint-complexity)
;;; romacs-lint-complexity.el ends here
