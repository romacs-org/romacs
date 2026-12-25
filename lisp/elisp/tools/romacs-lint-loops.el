;;; romacs-lint-loops.el --- What a loop form repeats -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Take a loop apart from its source, without expanding it: what it
;; evaluates once, what it evaluates every turn, the names each turn binds
;; and whether its turns are few.  A mapping function given a literal lambda
;; is a loop over the lambda's body.  Any other lambda is none, nothing says
;; how often it runs.
;;
;; A condition in `cl-loop' covers one clause, which its text can hide:
;; `romacs-lint-loops-check' reports where.

;;; Code:
(require 'cl-lib)
(require 'subr-x)

(cl-defstruct (romacs-lint-loop (:constructor romacs-lint-loop-make) (:copier nil))
  "A loop taken apart.
ONCE are the forms run before or after the turns, TURNS those of every turn
in order and TESTS the ones among them that end the loop.  ITEMS are the
names each turn binds anew, INDICES the ones that count and HELD the ones
that last from turn to turn.  FIXED says the source limits the turns.  CALL
is (NAME . HELD) when calling NAME starts the next turn with new values."
  once turns tests items indices held fixed call)

(defun romacs-lint-loop-names (loop)
  "Every name LOOP binds."
  (append (romacs-lint-loop-items loop) (romacs-lint-loop-indices loop) (romacs-lint-loop-held loop)))

;;;; Names and sources

(defun romacs-lint-loops--pattern-names (pattern names)
  "Push the names unquoted in PATTERN on NAMES."
  (while (and (consp pattern) (not (pcase pattern (`(,'\, ,(pred symbolp)) t))))
    (when (consp (car pattern)) (setq names (romacs-lint-loops--pattern-names (car pattern) names)))
    (pop pattern))
  (if (consp pattern) (cons (cadr pattern) names) names))

(defun romacs-lint-loops-pattern-names (pattern)
  "The names `pcase' PATTERN binds, or a symbol PATTERN itself."
  (if (symbolp pattern) (list pattern) (nreverse (romacs-lint-loops--pattern-names pattern nil))))

(defun romacs-lint-loops--symbols (tree names)
  "Push every symbol in TREE on NAMES."
  (while (consp tree) (setq names (romacs-lint-loops--symbols (pop tree) names)))
  (if (and tree (symbolp tree)) (cons tree names) names))

(defun romacs-lint-loops-symbols (tree)
  "Every symbol in TREE, an argument list or a destructured variable."
  (nreverse (romacs-lint-loops--symbols tree nil)))

(defun romacs-lint-loops-fixed-p (source scope)
  "Does the text of SOURCE limit how many items it has?
SCOPE is a table of the local names, each with a list of what is known of
it, first `few' for such a list."
  (pcase source
    ((or (pred stringp) (pred vectorp) `(quote ,(pred listp))
         `(,(or 'list 'vector 'window-list 'window-list-1 'frame-list) . ,_))
     t)
    ((and (pred symbolp) (pred identity)) (eq (car (gethash source scope)) 'few))
    (`(,'\` ,(and items (pred proper-list-p)))
     (not (cl-some (lambda (item) (eq (car-safe item) '\,@)) items)))
    (`(number-sequence . ,(and ends (pred proper-list-p))) (cl-every #'integerp ends))
    (`(,(or 'append 'nconc 'reverse 'nreverse) . ,(and parts (pred proper-list-p)))
     (cl-every (lambda (part) (or (null part) (romacs-lint-loops-fixed-p part scope))) parts))
    (`(,(or 'delq 'remq 'delete 'remove) ,_ ,items) (romacs-lint-loops-fixed-p items scope))))

(defun romacs-lint-loops--few-p (count scope)
  "Is COUNT, a number of turns, a literal or the length of a fixed list in SCOPE?"
  (pcase count
    ((pred integerp) t)
    (`(length ,source) (romacs-lint-loops-fixed-p source scope))))

;;;; Loop macros

(defun romacs-lint-loops--limited (test)
  "The names TEST holds below a literal."
  (pcase test
    (`(and . ,(and parts (pred proper-list-p))) (mapcan #'romacs-lint-loops--limited parts))
    ((or `(,(or '< '<=) ,(and name (pred symbolp)) ,(pred integerp))
         `(,(or '> '>=) ,(pred integerp) ,(and name (pred symbolp))))
     (list name))))

(defun romacs-lint-loops--counts-p (test body)
  "Does TEST hold a name below a literal that every turn of BODY adds one to?"
  (when-let* ((names (romacs-lint-loops--limited test)) (limited (make-hash-table :test #'eq)))
    (dolist (name names) (puthash name t limited))
    (cl-flet ((next-p (value) (pcase value (`(1+ ,name) (gethash name limited)))))
      (cl-some (lambda (form)
                 (pcase form
                   (`(,(or 'cl-incf 'incf) ,name) (gethash name limited))
                   (`(setq . ,(and pairs (pred proper-list-p))) (cl-some #'next-p pairs))))
               body))))

(defun romacs-lint-loops--while (form _scope)
  "Take apart a `while' FORM."
  (romacs-lint-loop-make :turns (cdr form) :tests (list (cadr form))
                         :fixed (romacs-lint-loops--counts-p (cadr form) (cddr form))))

(defun romacs-lint-loops--while-let (form _scope)
  "Take apart a `while-let' FORM, which binds its names on every turn."
  (romacs-lint-loop-make :turns (list (cons 'when-let* (cdr form)))))

(defun romacs-lint-loops--each (form scope)
  "Take apart FORM, a macro called like `dolist' or `dotimes', in SCOPE."
  (pcase form
    (`(,op (,pattern ,source . ,result) . ,body)
     (let* ((counts (memq op '(dotimes cl-dotimes dotimes-with-progress-reporter)))
            (names (romacs-lint-loops-pattern-names pattern))
            (report (and (memq op '(dolist-with-progress-reporter dotimes-with-progress-reporter))
                         (list (pop body)))))
       (romacs-lint-loop-make
        :once (cons source (append report (and (proper-list-p result) result)))
        :turns body :items (unless counts names) :indices (and counts names)
        :fixed (if counts (romacs-lint-loops--few-p source scope)
                 (romacs-lint-loops-fixed-p source scope)))))))

(defun romacs-lint-loops--named-let (form _scope)
  "Take apart a `named-let' FORM, whose next turn is a call of its name."
  (pcase form
    (`(named-let ,(and name (pred symbolp)) ,(and bindings (pred proper-list-p)) . ,body)
     (let ((vars (mapcar (lambda (binding) (or (car-safe binding) binding)) bindings)))
       (romacs-lint-loop-make
        :once (mapcar (lambda (binding) (car-safe (cdr-safe binding))) bindings)
        :turns body :held vars :call (cons name vars))))))

;;;; `cl-loop'

(defun romacs-lint-loops--equals (names tokens loop held)
  "Add to LOOP what follows \"NAMES =\" in TOKENS, and return the rest.
HELD marks a `with' clause, which runs once."
  (let ((value (pop tokens)))
    (cond (held (push value (romacs-lint-loop-once loop)))
          ((eq (car tokens) 'then)
           (pop tokens)
           (push value (romacs-lint-loop-once loop))
           (push (list 'setq (car names) (pop tokens)) (romacs-lint-loop-turns loop))
           (setq held t))
          (t (push value (romacs-lint-loop-turns loop))))
    (if held (cl-callf2 append names (romacs-lint-loop-held loop))
      (cl-callf2 append names (romacs-lint-loop-items loop)))
    tokens))

(defun romacs-lint-loops--source (word names source loop scope)
  "Add to LOOP the clause giving NAMES their values by WORD from SOURCE in SCOPE."
  (push source (romacs-lint-loop-once loop))
  (when (pcase word
          ((or 'in 'on 'across 'in-ref 'across-ref 'of 'of-ref)
           (cl-callf2 append names (romacs-lint-loop-items loop))
           (romacs-lint-loops-fixed-p source scope))
          ((or 'to 'upto 'below 'repeat) (romacs-lint-loops--few-p source scope)))
    (setf (romacs-lint-loop-fixed loop) t))
  (when (memq word '(from upfrom downfrom to upto downto above below))
    (cl-callf2 append names (romacs-lint-loop-indices loop))))

(defun romacs-lint-loops--clauses (form scope)
  "Take apart a `cl-loop' FORM in SCOPE."
  (let ((tokens (cdr form)) (loop (romacs-lint-loop-make)) clause names)
    (while tokens
      (let ((word (pop tokens)))
        (pcase word
          ((or 'for 'as 'with (and 'and (guard clause)))
           (unless (eq word 'and) (setq clause word))
           (setq names (romacs-lint-loops-symbols (pop tokens))))
          ('= (setq tokens (romacs-lint-loops--equals names tokens loop (eq clause 'with))))
          ((or 'in 'on 'across 'in-ref 'across-ref 'of 'of-ref 'by 'repeat
               'from 'upfrom 'downfrom 'to 'upto 'downto 'above 'below)
           (romacs-lint-loops--source word names (pop tokens) loop scope))
          ('using
           (pcase (pop tokens)
             (`(index ,name) (push name (romacs-lint-loop-indices loop)))
             (`(,_ ,name) (push name (romacs-lint-loop-items loop)))))
          ((or 'finally 'initially)
           (when (memq (car tokens) '(do return)) (pop tokens))
           (while (consp (car tokens)) (push (pop tokens) (romacs-lint-loop-once loop))))
          ((or 'while 'until)
           (setq clause nil)
           (let ((test (if (eq word 'until) (list 'not (pop tokens)) (pop tokens))))
             (push test (romacs-lint-loop-tests loop))
             (push test (romacs-lint-loop-turns loop))))
          ((pred consp) (push word (romacs-lint-loop-turns loop)))
          ((or 'do 'collect 'append 'nconc 'if 'when 'unless) (setq clause nil)))))
    (cl-callf nreverse (romacs-lint-loop-turns loop))
    (cl-callf nreverse (romacs-lint-loop-tests loop))
    loop))

;;;; Conditions in `cl-loop'

(defun romacs-lint-loops--skip-clause (tokens nested report)
  "The rest of `cl-loop' TOKENS after their first clause.
NESTED and REPORT are as for `romacs-lint-loops--skip-condition'."
  (pcase (car tokens)
    ((or 'if 'when 'unless) (romacs-lint-loops--skip-condition tokens nested report))
    ((or 'do 'doing) (cl-member-if-not #'consp (cdr tokens)))
    ((or 'collect 'collecting 'append 'appending 'nconc 'nconcing 'concat 'vconcat 'count 'counting
         'sum 'summing 'maximize 'maximizing 'minimize 'minimizing 'return)
     (if (eq (nth 2 tokens) 'into) (nthcdr 4 tokens) (cddr tokens)))
    (_ (cdr tokens))))

(defun romacs-lint-loops--skip-arm (tokens nested report)
  "The rest of `cl-loop' TOKENS after the clauses a condition covers.
NESTED and REPORT are as for `romacs-lint-loops--skip-condition'."
  (when (memq (car tokens) '(for as with repeat)) (funcall report 'clause (car tokens)))
  (let ((rest (romacs-lint-loops--skip-clause tokens nested report)))
    (while (eq (car rest) 'and)
      (setq rest (romacs-lint-loops--skip-clause (cdr rest) nested report)))
    rest))

(defun romacs-lint-loops--skip-condition (tokens nested report)
  "The rest of `cl-loop' TOKENS after the condition they start with.
NESTED says it is in what another condition covers.  Call REPORT with a
problem and the word it is about: `clause' for one no condition holds back,
`else' for one a reader may give to the outer condition."
  (let ((rest (romacs-lint-loops--skip-arm (cddr tokens) t report)))
    (when (eq (car rest) 'else)
      (let ((arm (cdr rest)))
        (setq rest (romacs-lint-loops--skip-arm arm nested report))
        ;; With an `else' of its own next, the outer condition leaves no doubt.
        (when (and nested (not (memq (car rest) '(else end)))
                   (not (eq (car (last (butlast arm (length rest)))) 'end)))
          (funcall report 'else (car tokens)))))
    (if (eq (car rest) 'end) (cdr rest) rest)))

(defun romacs-lint-loops-conditions (tokens)
  "What the conditions in `cl-loop' TOKENS cover other than they seem to.
Each is (PROBLEM . WORD) as `romacs-lint-loops--skip-condition' reports it."
  (let (problems)
    (while tokens
      (setq tokens (if (memq (car tokens) '(if when unless))
                       (romacs-lint-loops--skip-condition
                        tokens nil (lambda (problem word) (cl-pushnew (cons problem word) problems :test #'equal)))
                     (cdr tokens))))
    (nreverse problems)))

(defun romacs-lint-loops-check (form own emit)
  "Report through EMIT each condition of a `cl-loop' FORM that misleads.
A `cl-loop' that OWN defines is another macro."
  (when (and (eq (car form) 'cl-loop) (not (gethash 'cl-loop own)))
    (pcase-dolist (`(,problem . ,word) (romacs-lint-loops-conditions (cdr form)))
      (funcall emit "loop-condition" "warning" 'cl-loop
               (if (eq problem 'else)
                   (format "This `else' belongs to the inner `%s', not to the condition around it; fix: write `end' after the inner condition's clauses, before the `else' if the outer one is meant" word)
                 (format "A condition before `%s' does not guard the loop: the clauses after it run for every element, and a `for' it skips keeps its old value; fix: put the test in the value, (and TEST VALUE), or the condition after the last `for'" word))))))

;;;; Mapping functions

(defun romacs-lint-loops--lambda (form)
  "The lambda literal FORM is, or nil."
  (let ((code (pcase form (`(function ,code) code) (_ form))))
    (and (eq (car-safe code) 'lambda) (proper-list-p code) code)))

(defun romacs-lint-loops--function-p (form)
  "Is FORM a quoted function or the quoted name of one?"
  (pcase form (`(function ,_) t) (`(quote ,name) (and name (symbolp name)))))

(defun romacs-lint-loops--mapped (form scope)
  "Take apart mapping call FORM in SCOPE, or return nil without a literal lambda."
  (let (loop source bodies)
    (dolist (arg (cdr form))
      (if-let* ((code (romacs-lint-loops--lambda arg)))
          (let ((args (romacs-lint-loops-symbols (cadr code))) (body (cddr code)))
            (unless loop (setq loop (romacs-lint-loop-make)))
            (when (and (memq (car form) '(seq-reduce cl-reduce)) body)
              ;; What the lambda returns is its first argument on the next turn.
              (setq body (append (butlast body) (list (list 'setq (car args) (car (last body))))))
              (push (pop args) (romacs-lint-loop-held loop)))
            (when (and (memq (car form) '(seq-do-indexed seq-map-indexed)) (cdr args))
              (push (cadr args) (romacs-lint-loop-indices loop))
              (setq args (list (car args))))
            (cl-callf2 append args (romacs-lint-loop-items loop))
            (push body bodies))
        (unless (or source (romacs-lint-loops--function-p arg)) (setq source (list arg)))))
    (when loop
      (setf (romacs-lint-loop-turns loop) (apply #'append (nreverse bodies))
            (romacs-lint-loop-once loop) (cl-remove-if #'romacs-lint-loops--lambda (cdr form))
            (romacs-lint-loop-fixed loop) (romacs-lint-loops-fixed-p (car source) scope))
      loop)))

;;;; Which forms are loops

(defconst romacs-lint-loops--heads
  (let ((table (make-hash-table :test #'eq)))
    (pcase-dolist
        (`(,take . ,heads)
         `((romacs-lint-loops--while while)
           (romacs-lint-loops--while-let while-let)
           (romacs-lint-loops--each
            dolist cl-dolist pcase-dolist seq-doseq dolist-with-progress-reporter
            dotimes cl-dotimes dotimes-with-progress-reporter)
           (romacs-lint-loops--named-let named-let)
           (romacs-lint-loops--clauses cl-loop)
           (romacs-lint-loops--mapped
            mapc mapcar mapcan mapconcat maphash mapatoms map-keymap map-char-table sort
            map-do map-apply map-filter map-remove map-some map-every-p
            seq-do seq-each seq-do-indexed seq-map seq-map-indexed seq-mapn seq-mapcat seq-keep
            seq-filter seq-remove seq-some seq-find seq-every-p seq-count seq-position
            seq-positions seq-reduce seq-group-by seq-sort seq-sort-by seq-uniq seq-max seq-min
            cl-mapc cl-mapcar cl-mapcan cl-mapcon cl-mapl cl-maplist cl-some cl-every cl-notany
            cl-notevery cl-reduce cl-sort cl-stable-sort cl-remove-if cl-remove-if-not
            cl-delete-if cl-delete-if-not cl-find-if cl-find-if-not cl-position-if
            cl-position-if-not cl-count-if cl-count-if-not cl-member-if cl-assoc-if
            cl-remove-duplicates cl-delete-duplicates)))
      (dolist (head heads) (puthash head take table)))
    table)
  "How to take apart each loop, by its head.")

(defun romacs-lint-loops-heads ()
  "The head of every form that may be a loop."
  (hash-table-keys romacs-lint-loops--heads))

(defun romacs-lint-loops-take (form scope)
  "FORM taken apart as a `romacs-lint-loop', or nil when it is no loop.
SCOPE is as for `romacs-lint-loops-fixed-p'."
  (when-let* ((take (gethash (car form) romacs-lint-loops--heads)))
    (funcall take form scope)))

(provide 'romacs-lint-loops)
;;; romacs-lint-loops.el ends here
