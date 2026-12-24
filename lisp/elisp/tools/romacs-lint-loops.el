;;; romacs-lint-loops.el --- What a loop form repeats -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Take a loop apart from its source, without expanding it: what it
;; evaluates once, what it evaluates every turn, the names each turn binds
;; and whether its turns are few.  A mapping function given a literal lambda
;; is a loop over the lambda's body.  Any other lambda is none, nothing says
;; how often it runs.

;;; Code:
(require 'cl-lib)
(require 'subr-x)

(cl-defstruct (romacs-lint-loop (:constructor romacs-lint-loop-make) (:copier nil))
  "A loop taken apart.
ONCE are the forms run before or after the turns, TURNS those of every turn
in order and TESTS the ones among them that end the loop.  ITEMS are the
names each turn binds anew, INDICES the ones that count and HELD the ones
that last from turn to turn.  FIXED says the source limits the turns."
  once turns tests items indices held fixed)

(defun romacs-lint-loop-names (loop)
  "Every name LOOP binds."
  (append (romacs-lint-loop-items loop) (romacs-lint-loop-indices loop) (romacs-lint-loop-held loop)))

;;;; Names and sources

(defun romacs-lint-loops--inner-names (part)
  "The names unquoted in PART of a pattern."
  (and (consp part) (romacs-lint-loops-pattern-names part)))

(defun romacs-lint-loops-pattern-names (pattern)
  "The names `pcase' PATTERN binds, or a symbol PATTERN itself."
  (pcase pattern
    ((pred symbolp) (list pattern))
    (`(,'\, ,(and name (pred symbolp))) (list name))
    ((pred consp) (append (romacs-lint-loops--inner-names (car pattern))
                          (romacs-lint-loops--inner-names (cdr pattern))))))

(defun romacs-lint-loops-symbols (tree)
  "Every symbol in TREE, an argument list or a destructured variable."
  (cond ((null tree) nil)
        ((symbolp tree) (list tree))
        ((consp tree) (append (romacs-lint-loops-symbols (car tree))
                              (romacs-lint-loops-symbols (cdr tree))))))

(defun romacs-lint-loops-fixed-p (source scope)
  "Does the text of SOURCE limit how many items it has?
SCOPE maps local names to what is known of them, `few' for such a list."
  (pcase source
    ((or (pred stringp) (pred vectorp) `(,(or 'quote 'list 'vector 'window-list 'window-list-1 'frame-list) . ,_)) t)
    ((and (pred symbolp) (pred identity)) (eq (cdr (assq source scope)) 'few))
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

(defun romacs-lint-loops--counts-p (test body)
  "Does TEST hold a name below a literal that every turn of BODY adds one to?"
  (pcase test
    (`(and . ,(and parts (pred proper-list-p))) (cl-some (lambda (part) (romacs-lint-loops--counts-p part body)) parts))
    ((or `(,(or '< '<=) ,(and name (pred symbolp)) ,(pred integerp))
         `(,(or '> '>=) ,(pred integerp) ,(and name (pred symbolp))))
     (cl-some (lambda (form)
                (pcase form
                  (`(,(or 'cl-incf 'incf) ,(pred (eq name))) t)
                  (`(setq . ,(and pairs (pred proper-list-p))) (member (list '1+ name) pairs))))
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

(defun romacs-lint-loops--calls-to-setq (name vars form)
  "FORM with each call of the loop NAME as the `setq' of VARS it amounts to."
  (cond ((not (and (consp form) (proper-list-p form))) form)
        ((memq (car form) '(quote \`)) form)
        ((eq (car form) name)
         (cons 'setq (cl-loop for var in vars for value in (cdr form) nconc (list var value))))
        (t (mapcar (lambda (part) (romacs-lint-loops--calls-to-setq name vars part)) form))))

(defun romacs-lint-loops--named-let (form _scope)
  "Take apart a `named-let' FORM, whose next turn is a call of its name."
  (pcase form
    (`(named-let ,(and name (pred symbolp)) ,(and bindings (pred proper-list-p)) . ,body)
     (let ((vars (mapcar (lambda (binding) (or (car-safe binding) binding)) bindings)))
       (romacs-lint-loop-make
        :once (mapcar (lambda (binding) (car-safe (cdr-safe binding))) bindings) :held vars
        :turns (mapcar (lambda (part) (romacs-lint-loops--calls-to-setq name vars part)) body))))))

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
    loop))

;;;; Mapping functions

(defun romacs-lint-loops--lambda (form)
  "The lambda literal FORM is, or nil."
  (let ((code (pcase form (`(function ,code) code) (_ form))))
    (and (eq (car-safe code) 'lambda) (proper-list-p code) code)))

(defun romacs-lint-loops--mapped (form scope)
  "Take apart mapping call FORM in SCOPE, or return nil without a literal lambda."
  (let (loop source)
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
            (cl-callf append (romacs-lint-loop-turns loop) body))
        (unless (or source (eq (car-safe arg) 'function)) (setq source (list arg)))))
    (when loop
      (setf (romacs-lint-loop-once loop) (cl-remove-if #'romacs-lint-loops--lambda (cdr form))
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
