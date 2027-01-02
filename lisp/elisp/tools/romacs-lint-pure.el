;;; romacs-lint-pure.el --- Hold a declared pure core to it  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A file whose header has the line
;;
;;   ;; Purity: core
;;
;; says that its functions take values and return values: they observe nothing
;; else and change nothing a caller can see.  This holds them to it.  Calls are
;; followed through the file and through the source of what Romacs inherits.
;; Another file of Romacs must declare itself a core too: then each is judged
;; where it changes, and an unchanged caller need not be linted again.
;;
;;   purity-effect      reaches the machine: a variable, a buffer, the clock
;;   purity-match       uses the match data, which every match writes
;;   purity-syntax      matches by the current buffer's syntax or category table
;;   purity-argument    changes a value it was given
;;   purity-shared      changes a value nobody can tell is its own
;;   purity-signal      signals, where a core returns the refusal
;;   purity-unresolved  calls what cannot be followed
;;   purity-marker      a marker lost since the base, or one that is not read
;;
;; What a primitive does is in its Rust definition (`romacs--subr-effect').
;; Most functions of a file name are effects, since a handler for the name may
;; run any Lisp: `file-name-nondirectory' too.  `file-name-concat',
;; `directory-name-p' and `convert-standard-filename' ask no handler.
;; Changing a value the function made is no finding, nor is calling a function
;; it was given: that is as pure as what the caller passes.  An invariant of
;; the program may signal through `cl-assert', or by hand under the comment
;; `;; SMELL(signal): REASON' above the function.  A table that only loading the
;; file fills is a `defconst'.  To fill one with `with-memoization' a function
;; says so: `;; SMELL(memo): VARIABLE, REASON'.
;;
;; What `mapc' and its like pass to a function counts as shared, even of a list
;; made here: walk that with `dolist'.
;;
;; Not seen:
;; - advice, what a macro does as it expands, and what runs as the file loads;
;; - a constant's table that another file changes;
;; - what a function changes that is applied to another, (apply #'mapcar ...);
;; - an error that a macro makes, as `pcase-exhaustive' does: it is an assertion;
;; - a time that is nil when the program runs, which is the clock's;
;; - `case-fold-search', which every match reads, and the session's preferred
;;   coding, by which `secure-hash' takes the characters outside ASCII;
;; - a regexp that no string in the code spells, as `rx-to-string' makes;
;; - a marker lost as a core is split, or renamed with most of its text changed;
;; - a parameter that holds a buffer, given to a function that takes a string too;
;; - a value that another function stores in its argument, as `ring-insert' does;
;; - a key changed through the plist or the table that has it;
;; - an array that `remove' gave back as it was, changed by a function that takes
;;   lists too, as `nreverse' and `sort' do;
;; - an object given to JSON as `:null-object' or `:false-object', in its value;
;; - a string or a table in what `copy-tree' copies, which stays shared.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(let ((sibling (and load-file-name (expand-file-name "romacs-lint-fresh.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-fresh (and sibling (file-exists-p sibling) sibling)))
(let ((sibling (and load-file-name (expand-file-name "romacs-lint-modules.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-modules (and sibling (file-exists-p sibling) sibling)))

(defun romacs-lint--effect (function)
  "The effect class of primitive FUNCTION (`pure', `reads', ...), or nil."
  (let ((definition (indirect-function function)))
    (and (subrp definition) (romacs--subr-effect definition))))

;;;; The marker

(defun romacs-lint-pure--markers (text)
  "Each `;; Purity:' line of TEXT, as (LINE VALUE IN-HEADER)."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (let ((code (save-excursion (if (re-search-forward "^(" nil t) (point) (point-max)))) found)
      (while (re-search-forward "^;+[ \t]*Purity:[ \t]*\\(.*?\\)[ \t]*$" nil t)
        (push (list (line-number-at-pos) (match-string 1) (< (point) code)) found))
      (nreverse found))))

(defun romacs-lint-pure-declared-p (text)
  "Whether TEXT, a Lisp file's, declares the file a pure core."
  (and (rassoc '("core" t) (romacs-lint-pure--markers text)) t))

(defun romacs-lint-pure--marker-findings (text base)
  "What is wrong with the marker in TEXT, whose earlier text was BASE or nil."
  (append
   (cl-loop for (line . marker) in (romacs-lint-pure--markers text)
            unless (equal marker '("core" t))
            collect (list line 'warning "[purity-marker] this declares nothing; fix: write `;; Purity: core' above the first form"))
   (and base (romacs-lint-pure-declared-p base) (not (romacs-lint-pure-declared-p text))
        (list (list 1 'warning "[purity-marker] the file is no longer a declared pure core; fix: keep `;; Purity: core' and move what has an effect to the file that calls it")))))

;;;; What is known of functions that are not followed

(defconst romacs-lint-pure--signals '(error signal user-error)
  "Functions a core may not call to refuse its arguments.  Nil allows them.")

(defconst romacs-lint-pure--mutators
  '((puthash 2) (remhash 1) (delq 1) (delete 1) (ntake 1) (nconc . butlast) (sort . in-place) (match-data 1)
    (romacs--timer-delete 1) (romacs--timer-insert 1 2) (romacs--theme-setting-delete 1)
    (romacs--subst-char-in-string 2)
    (cl-delete 1) (cl-delete-if 1) (cl-delete-if-not 1) (cl-delete-duplicates 0) (cl-sort 0) (cl-stable-sort 0)
    (cl-merge 1 2) (cl-fill 0) (cl-replace 0) (cl-nsubst 2) (cl-nsubstitute 2) (cl-nunion 0 1)
    (cl-nsubst-if 2) (cl-nsubst-if-not 2) (cl-nsublis 1) (\(setf\ seq-elt\) 1)
    (cl-nsubstitute-if 2) (cl-nsubstitute-if-not 2)
    (cl-nintersection 0 1) (cl-nset-difference 0 1) (bool-vector-not 1) (bool-vector-union 2)
    (bool-vector-intersection 2) (bool-vector-set-difference 2) (bool-vector-exclusive-or 2))
  "Which arguments a function changes, unless it is the first of a primitive
whose class is `mutates-args': their positions, or a word for which.")

(defconst romacs-lint-pure--objects
  '((get-text-property . 2) (get-char-property . 2) (text-properties-at . 1) (next-property-change . 1) (previous-property-change . 1)
    (next-single-property-change . 2) (previous-single-property-change . 2) (next-single-char-property-change . 2)
    (previous-single-char-property-change . 2) (text-property-any . 4) (text-property-not-all . 4) (object-intervals . 0)
    (put-text-property 4) (add-text-properties 3) (set-text-properties 3) (remove-text-properties 3)
    (remove-list-of-text-properties 3) (add-face-text-property 4) (replace-match . 3)
    (match-string . 1) (match-string-no-properties . 1))
  "The argument that a function works on instead of the current buffer.
In a list, it is changed.")

(defconst romacs-lint-pure--trusted
  `((sort 1) (assoc 2) (plist-get 2) (plist-member 2) (plist-put 3) (mapcar 0) (mapc 0) (mapcan 0) (mapconcat 0)
    (cl-mapcar 0) (cl--mapcar-many 0) (cl-mapcan 0) (cl-mapc 0) (cl-map 1) (cl-some 0) (cl-every 0) (cl-notany 0)
    (cl-notevery 0) (cl-coerce) (remove) (copy-tree) (cl--assertion-failed) (with-no-warnings)
    (romacs--replace-regexp-in-string)
    ;; Their arguments are taken to be numbers, or to hold no marker, whose position
    ;; is the machine's, and no symbol that was uninterned.
    ,@(mapcar #'list '(+ - * / % mod 1+ 1- < <= > >= = /= max min logand logior logxor car-less-than-car
                       equal equal-including-properties member rassoc gethash sxhash-equal keywordp)))
  "Functions that do no more than call these arguments, by position.
Of a primitive whose class says that it calls, it is the first unless this
says so.")

(defconst romacs-lint-pure--regexps
  '((string-match 0) (string-match-p 0) (replace-regexp-in-string 0) (romacs--replace-regexp-in-string 0)
    (split-string 1 3) (romacs--split-string 1) (string-trim 1 2)
    (string-trim-left 1) (string-trim-right 1))
  "Which arguments of a function of text are regexps.")

(defun romacs-lint-pure--told-p (name arguments scope)
  "Whether ARGUMENTS in SCOPE give NAME all that it would ask the machine for.
Without a time that is the clock's, and without a zone this machine's.  When
NAME is only named, ARGUMENTS is nil: a function of two times gets both."
  (pcase name
    ('make-hash-table (member (plist-get arguments :test) '(nil 'eq #'eq 'eql #'eql 'equal #'equal)))
    ;; The keys of an alist or a plist are interned, a table's are strings.
    ('json-parse-string
     (and arguments (cl-loop for (key value) on (cdr arguments) by #'cddr
                             always (if (eq key :object-type) (equal value ''hash-table) (keywordp key)))))
    ;; Of a symbol it is random data, of a buffer what gives the buffer is reported.
    ('secure-hash (and (nth 1 arguments) (not (eq (car-safe (nth 1 arguments)) 'quote))))
    ;; Unless it is to change the string, it works on a copy.
    ((or 'subst-char-in-string 'romacs--subst-char-in-string) (and arguments (null (nth 3 arguments))))
    ((or 'float-time 'time-to-seconds 'time-convert) (car arguments))
    ((or 'time-less-p 'time-equal-p 'time-add 'time-subtract) (not (memq nil arguments)))
    ('decode-time (and (car arguments) (cadr arguments)))
    ('format-time-string (and (nth 1 arguments) (nth 2 arguments)))
    ('truncate-string-to-width (or (not (eq (nth 4 arguments) t)) (assq 'truncate-string-ellipsis scope)))))

(defconst romacs-lint-pure--text-settings
  "\\`\\(?:case-fold-search\\|print-.*\\|float-output-format\\|text-quoting-style\\|truncate-string-ellipsis\\|\
inhibit-changing-match-data\\)\\'"
  "Variables whose binding makes a function of text answer the same everywhere.")

;;;; Walking a function

(cl-defstruct (romacs-lint-pure--function (:constructor romacs-lint-pure--make-function) (:copier nil))
  "A function by NAME, at LINE of the file judged, with its PARAMETERS and the
SCOPE and BODY of its expansion.  The walk of that puts what it does by itself
in CAUSES, each call in CALLS as (NAME ARGUMENTS SCOPE), and in STORES each
\(TARGET SCOPE PLACE ITEM) as `romacs-lint-fresh-store' has them.  QUIET says
that it may signal, and MEMO is the variable whose table it may fill."
  name line parameters scope body causes calls stores quiet memo)

(defun romacs-lint-pure--parameters (arglist)
  "The names ARGLIST binds, nil in place of one that takes several arguments."
  (cl-loop with rest = nil
           for name in (and (proper-list-p arglist) arglist)
           if (memq name '(&optional &rest)) do (setq rest (eq name '&rest))
           else collect (if rest (cons 'rest name) name)))

(defun romacs-lint-pure--bound (names scope &optional kind)
  "SCOPE with each of NAMES, `romacs-lint-pure--parameters', a parameter.
KIND is `lambda' for those that are not the function's own."
  (append (mapcar (lambda (name) (cons (or (cdr-safe name) name) (romacs-lint-fresh-cell-make :parameter (or kind t)))) names)
          scope))

(defun romacs-lint-pure--note (function name words)
  "Note the effect that WORDS say NAME has in FUNCTION."
  (push (list 'purity-effect words name) (romacs-lint-pure--function-causes function)))

(defun romacs-lint-pure--walk-body (body scope function run)
  "Walk each form of BODY in SCOPE of FUNCTION for RUN."
  (dolist (form body) (romacs-lint-pure--walk form scope function run)))

(defun romacs-lint-pure--walk-lambda (form scope function run &optional values)
  "Walk FORM, (function (lambda ...)), in SCOPE of FUNCTION for RUN.
VALUES are forms for what its parameters are given, nil for an unknown one."
  (pcase-let* ((`(,_ (,_ ,arglist . ,body)) form)
               (inner (romacs-lint-pure--bound (romacs-lint-pure--parameters arglist) scope 'lambda)))
    (cl-loop for value in values for (_ . cell) in inner
             when value do (setf (romacs-lint-fresh-cell-parameter cell) nil
                                 (romacs-lint-fresh-cell-values cell) (list (cons value scope))))
    (puthash form inner (romacs-lint-fresh-code-scopes (romacs-lint-pure--run-code run)))
    (romacs-lint-pure--walk-body body inner function run)))

(defun romacs-lint-pure--walk-let (form scope function run)
  "Walk the `let' or `let*' FORM in SCOPE of FUNCTION for RUN."
  (pcase-let ((`(,head ,bindings . ,body) form) (inner scope))
    (pcase form
      ;; What `save-match-data' expands to.
      (`(,_ ((,_ (match-data . ,_))) (unwind-protect ,saved (set-match-data . ,_)))
       (setq bindings nil body (list saved) inner (cons (list :match-data) scope))))
    (dolist (binding bindings)
      (let ((name (or (car-safe binding) binding)) (value (car-safe (cdr-safe binding)))
            (outer (if (eq head 'let) scope inner)) cell)
        (romacs-lint-pure--walk value outer function run)
        ;; A dynamic variable bound here is known here, but is no lexical cell.
        (cond ((not (or (special-variable-p name)
                        (and (romacs-lint-pure--function-line function) (gethash name (romacs-lint-pure--run-special run)))))
               (setq cell (romacs-lint-fresh-cell-make :values (list (cons value outer)))))
              ((not (string-match-p romacs-lint-pure--text-settings (symbol-name name)))
               (romacs-lint-pure--note function name "is a dynamic variable it binds")))
        (push (cons name cell) inner)))
    (puthash form inner (romacs-lint-fresh-code-scopes (romacs-lint-pure--run-code run)))
    (romacs-lint-pure--walk-body body inner function run)))

(defun romacs-lint-pure--walk-setq (pairs scope function run)
  "Walk PAIRS, a variable and its new value each, in SCOPE of FUNCTION for RUN."
  (cl-loop for (name value) on pairs by #'cddr
           for cell = (cdr (assq name scope))
           do (romacs-lint-pure--walk value scope function run)
           (if cell (push (cons value scope) (romacs-lint-fresh-cell-values cell))
             (romacs-lint-pure--note function name "is a variable it sets"))))

(defun romacs-lint-pure--stored (form)
  "Each (TARGET PLACE . ITEM) that FORM stores, ITEM at PLACE in TARGET's value."
  (pcase form
    (`(,(or 'setcdr 'rplacd) ,target ,tail) `((,target 1 . ,tail)))
    (`(nconc . ,lists) (cl-loop for (target . tails) on lists while tails collect `((last ,target) 1 . (nconc ,@tails))))
    (`(plist-put ,target ,_ ,item . ,_) `(((last ,target) 2 . ,item)))
    ;; Each cons may get what another held.
    ((or `(nreverse ,target) `(,(or 'cl-sort 'cl-stable-sort) ,target . ,_) (and `(sort ,target . ,_) (guard (romacs-lint-fresh-sorts-in-place-p (cdr form)))))
     `(((last ,target) 2 . (car ,target))))
    (`(cl-replace ,target ,from . ,_) `(((last ,target) 2 . (car ,from))))
    (`(cl-nsublis ,alist ,target . ,_) `(((last ,target) 2 . (cdr (car ,alist)))))
    ((or `(,(or 'cl-nsubst 'cl-nsubst-if 'cl-nsubst-if-not 'cl-nsubstitute 'cl-nsubstitute-if 'cl-nsubstitute-if-not) ,item ,_ ,target . ,_) `(cl-fill ,target ,item . ,_))
     `(((last ,target) 2 . ,item)))
    ((or `(,(or 'setcar 'rplaca 'fillarray) ,target ,item) `(aset ,target ,_ ,item) `(puthash ,_ ,item ,target)
         `(\(setf\ seq-elt\) ,item ,target ,_))
     `((,target 2 . ,item)))))

(defun romacs-lint-pure--walk (form scope function run)
  "Note in FUNCTION what FORM, expanded, does in SCOPE, for RUN."
  (cl-flet ((walk (forms) (romacs-lint-pure--walk-body forms scope function run)))
    (pcase form
      ((or 'nil 't (pred keywordp)) nil)
      ((pred symbolp)
       (unless (or (assq form scope) (eq form (romacs-lint-pure--function-memo function)) (romacs-lint-pure--constant-p form run))
         (romacs-lint-pure--note function form "is a variable it reads, no `defconst'")))
      ((or (pred atom) (guard (not (proper-list-p form)))) nil)
      (`(function (lambda . ,_)) (romacs-lint-pure--walk-lambda form scope function run))
      ;; A function that is only named does nothing until it is called.
      (`(,(or 'function 'quote) ,_) nil)
      (`(,(or 'let 'let*) . ,_) (romacs-lint-pure--walk-let form scope function run))
      (`(setq . ,pairs) (romacs-lint-pure--walk-setq pairs scope function run))
      (`(cond . ,clauses) (mapc #'walk clauses))
      (`(condition-case ,name ,body . ,handlers)
       (walk (list body))
       (let ((inner (if name (romacs-lint-pure--bound (list name) scope 'lambda) scope)))
         (dolist (handler handlers) (romacs-lint-pure--walk-body (cdr handler) inner function run))))
      (`((lambda . ,_) . ,arguments)
       (walk arguments)
       (romacs-lint-pure--walk-lambda (list 'function (car form)) scope function run))
      (`(,(and head (or 'interactive 'defvar 'defconst)) . ,_)
       (romacs-lint-pure--note function head "belongs at the top of a shell file"))
      (`(,(and head (pred symbolp)) . ,arguments)
       (cond ((not (special-form-p head)) (push (list head arguments scope) (romacs-lint-pure--function-calls function)))
             ((memq head '(save-excursion save-restriction save-current-buffer))
              (romacs-lint-pure--note function head "works on the current buffer")))
       (pcase form
         (`(maphash ,(and lambda `(function (lambda (,_ ,_) . ,_))) ,table)
          (romacs-lint-pure--walk-lambda lambda scope function run `(nil (gethash nil ,table)))
          (walk (list table)))
         (_ (walk arguments)))
       (pcase-dolist (`(,target ,place . ,item) (romacs-lint-pure--stored form))
         (push (list target scope place (cons item scope)) (romacs-lint-pure--function-stores function)))))))

(defun romacs-lint-pure--settle-once (functions run)
  "Tell the variables of FUNCTIONS what is stored in them, as far as RUN knows.
Return whether one learnt more."
  ;; What a function returns is known for good only when all is settled.
  (let ((code (romacs-lint-fresh-code-make :scopes (romacs-lint-fresh-code-scopes (romacs-lint-pure--run-code run))
                                           :definition (romacs-lint-fresh-code-definition (romacs-lint-pure--run-code run))))
        learnt)
    (dolist (function functions learnt)
      (pcase-dolist (`(,target ,scope ,place ,item) (romacs-lint-pure--function-stores function))
        (when (romacs-lint-fresh-store target scope place item code) (setq learnt t))))))

(defun romacs-lint-pure--settle (functions run)
  "Tell the variables of FUNCTIONS, walked, all that is stored in them, for RUN.
What one learns may show another store where its value is.  A function first
walked on the way may call these back, so it is settled along with them."
  (let ((busy (romacs-lint-pure--run-settling run)) (more t))
    (setf (romacs-lint-pure--run-settling run) (append functions busy))
    (unless busy
      (while more
        (let ((known (romacs-lint-pure--run-settling run)))
          (setq more (or (romacs-lint-pure--settle-once known run)
                         (not (eq known (romacs-lint-pure--run-settling run)))))))
      (setf (romacs-lint-pure--run-settling run) nil))))

;;;; The functions there are

(cl-defstruct (romacs-lint-pure--run (:constructor romacs-lint-pure--make-run) (:copier nil))
  "One file being judged: ROOT and LAYOUT of its tree, its LINES, its own
functions in OWN, its own variables in VARIABLES and the names it declares
dynamic in SPECIAL.  FILES has the source of each library asked for, FUNCTIONS
each function walked and VERDICTS what is known of each by name, FACTS what
each does and WAYS what calling each leads to.  PARTS has what a table decides
in each constant that is a regexp, in a list.  CODE is for
`romacs-lint-fresh-origins', and SETTLING has the functions whose stores are
being followed.  PRELUDES are the files of this host's lisp/vm/."
  root layout lines own variables special code settling
  (preludes (file-expand-wildcards (expand-file-name "vm/*.el" lisp-directory)))
  (files (make-hash-table :test #'equal)) (functions (make-hash-table :test #'eq))
  (parts (make-hash-table :test #'eq)) (verdicts (make-hash-table :test #'eq)) (facts (make-hash-table :test #'eq)) (ways (make-hash-table :test #'eq)))

(defun romacs-lint-pure--index (entries)
  "Index what ENTRIES, each (LINE . FORM), define by name, as (LINE . FORM).
Return (FUNCTIONS . VARIABLES).  A function a structure generates has the word
`accessor' or `maker' as FORM."
  (let ((index (make-hash-table :test #'eq)) (variables (make-hash-table :test #'eq)))
    (pcase-dolist (`(,line . ,form) (romacs-lint-modules-flatten entries) (cons index variables))
      (pcase form
        (`(cl-defstruct ,head . ,slots)
         (pcase-let ((`(,name . ,options) (romacs-lint-modules-struct-spec form)))
           (let ((accessors (cons (intern (format "%s-p" name)) (romacs-lint-modules--accessors name options slots))))
             (dolist (each (append (cdr (assq :copier options)) (romacs-lint-modules--struct-names head slots)))
               (puthash each (cons line (if (memq each accessors) 'accessor 'maker)) index)))))
        (`(,head ,(and name (pred symbolp)) . ,_)
         (when-let* ((table (cond ((memq head '(defconst defvar)) variables)
                                  ((memq head '(defun defsubst cl-defun cl-defsubst define-inline cl-defgeneric defmacro))
                                   index))))
           (puthash name (cons line form) table)))))))

(defun romacs-lint-pure--source (file run)
  "The source of library FILE as (KIND FUNCTIONS . VARIABLES), for RUN.
KIND is `inherited', `core' for a file of Romacs that declares itself one, or
`shell' for any other.  The Lisp half of the primitives, lisp/vm/, is inherited."
  (with-memoization (gethash file (romacs-lint-pure--run-files run))
    (let ((relative (romacs-lint-modules--relative file (romacs-lint-pure--run-root run))))
      (cons (cond ((or (string-prefix-p "lisp/vm/" (or relative ""))
                       (not (romacs-lint-modules--own-p relative (romacs-lint-pure--run-layout run))))
                   'inherited)
                  ((romacs-lint-pure-declared-p (with-temp-buffer (insert-file-contents file) (buffer-string))) 'core)
                  (t 'shell))
            (romacs-lint-pure--index (romacs-lint-modules--file-forms file))))))

(defun romacs-lint-pure--prelude (name type run)
  "The file of lisp/vm/ that defines NAME, a `defun' or `defvar' by TYPE, for RUN.
The machine loads those before there is a `load-history' to name them."
  (cl-find-if (lambda (file)
                (pcase-let ((`(,_ ,functions . ,variables) (romacs-lint-pure--source file run)))
                  (gethash name (if (eq type 'defun) functions variables))))
              (romacs-lint-pure--run-preludes run)))

(defun romacs-lint-pure--defined (name type run)
  "Where NAME, a `defun' or `defvar' by TYPE, is defined, for RUN.
Give (KIND FILE LINE . FORM), KIND `own' in the file judged, else as in
`romacs-lint-pure--source'; nil without source."
  (if-let* ((own (gethash name (if (eq type 'defun) (romacs-lint-pure--run-own run) (romacs-lint-pure--run-variables run)))))
      (cons 'own (cons nil own))
    (when-let* ((alias (and (eq type 'defun) (symbol-function name))) ((symbolp alias)))
      (setq name alias))
    (when-let* ((file (or (symbol-file name type) (romacs-lint-pure--prelude name type run)))
                (file (if (string-suffix-p ".elc" file) (substring file 0 -1) file))
                ((and (string-suffix-p ".el" file) (file-readable-p file)))
                (source (romacs-lint-pure--source file run))
                (entry (gethash name (if (eq type 'defun) (cadr source) (cddr source)))))
      (cons (car source) (cons file entry)))))

(defun romacs-lint-pure--lambdas (form)
  "Each function that expanded top-level FORM defines, as (NAME ARGLIST . BODY)."
  (pcase form
    ((or `(defalias (quote ,name) (function (lambda . ,function)) . ,_)
         `(cl-generic-define-method (function ,name) ,_ ,_ ,_ (function (lambda . ,function)) . ,_))
     (list (cons name function)))
    (`(,(or 'progn 'prog1 'if) . ,forms) (mapcan #'romacs-lint-pure--lambdas forms))))

(defun romacs-lint-pure--signals-p (form)
  "Whether source FORM signals in words of its own, not as a handler's name."
  (when (proper-list-p form)
    (or (memq (car form) romacs-lint-pure--signals)
        (memq (pcase form (`(function ,name) name) (`(,(or 'apply 'funcall) ',name . ,_) name)) romacs-lint-pure--signals)
        (cl-some #'romacs-lint-pure--signals-p
                 (if (eq (car form) 'condition-case) (cons (nth 2 form) (mapcar #'cdr-safe (nthcdr 3 form))) form)))))

(defun romacs-lint-pure--walked (line form run)
  "Each function that top-level FORM at LINE defines, walked for RUN.
LINE is nil for a form of another file, else the comment above it may allow it
to signal or to fill a table."
  (let ((comment (if line (romacs-lint-modules-comment line (romacs-lint-pure--run-lines run)) "")))
    (cl-loop for (name arglist . body) in (romacs-lint-pure--lambdas (ignore-errors (macroexpand-all form)))
             for parameters = (romacs-lint-pure--parameters arglist)
             for scope = (romacs-lint-pure--bound parameters nil)
             for function = (romacs-lint-pure--make-function
                             :name name :line line :parameters parameters :scope scope :body body
                             :quiet (or (string-match-p "SMELL(signal):[ \t]*[^ \t\n]" comment)
                                        (not (romacs-lint-pure--signals-p form)))
                             :memo (save-match-data
                                     (and (string-match "SMELL(memo):[ \t]*\\([^ \t\n,]+\\),[ \t]*[^ \t\n]" comment)
                                          (intern (match-string 1 comment)))))
             do (romacs-lint-pure--walk-body body scope function run)
             collect function)))

(defun romacs-lint-pure--function (name run)
  "The function NAME, walked, when RUN has its source."
  (let ((functions (romacs-lint-pure--run-functions run)))
    (or (gethash name functions)
        (pcase (romacs-lint-pure--defined name 'defun run)
          (`(,_ ,_ ,_ . ,(and form (pred consp) (guard (not (memq (car form) '(cl-defgeneric defmacro))))))
           (when-let* ((function (car (romacs-lint-pure--walked nil form run))))
             (puthash name function functions)
             (romacs-lint-pure--settle (list function) run)
             function))))))

(defun romacs-lint-pure--code-of (name run)
  "What `romacs-lint-fresh-code' has of the function NAME, for RUN."
  (pcase (romacs-lint-pure--defined name 'defun run)
    (`(,_ ,_ ,_ . accessor) (cons '(it) (cons (romacs-lint-pure--bound '(it) nil) '((aref it 1)))))
    ;; What its slots hold was given, by nobody knows whom.
    (`(,_ ,_ ,_ . maker) (list nil nil '(list (unknown))))
    (_ (when-let* ((function (romacs-lint-pure--function name run)))
         (cons (romacs-lint-pure--function-parameters function)
               (cons (romacs-lint-pure--function-scope function) (romacs-lint-pure--function-body function)))))))

;;;; What a function does

(defun romacs-lint-pure--class (name)
  "The effect class of the primitive NAME names, or nil for no primitive."
  (and (fboundp name) (subrp (indirect-function name)) (or (romacs-lint--effect name) 'unknown)))

(defun romacs-lint-pure--verdict (name run)
  "What calling NAME comes to in RUN: `value' for no more than one, `follow'
when its body says, `core' when that is judged in its own file, `library' when
its arguments say, or (KIND . WORDS)."
  (with-memoization (gethash name (romacs-lint-pure--run-verdicts run))
    (let ((class (romacs-lint-pure--class name)) (alias (and (fboundp name) (symbol-function name))))
      (cond
       ((and alias (symbolp alias)) (romacs-lint-pure--verdict alias run))
       ((memq name romacs-lint-pure--signals) '(purity-signal . "signals"))
       ((memq name '(string-match match-string match-string-no-properties match-beginning match-end match-data
                                  set-match-data match-data--translate replace-match romacs--split-string))
        '(purity-match . "uses the match data"))
       ((eq name 'seq-random-elt) '(purity-effect . "draws a random element"))
       ((eq name 'truncate-string-to-width) '(purity-effect . "asks for the session's ellipsis"))
       ((or (assq name romacs-lint-pure--trusted) (memq class '(pure settings calls mutates-args mutates-calls))) 'value)
       ((eq class 'reads) '(purity-effect . "reads the machine's state"))
       (class '(purity-effect . "reads or changes the machine's state"))
       ;; Generic functions and dynamic keywords hide from a walk that these do no
       ;; more than what they are given does.
       ((member (file-name-base (or (symbol-file name 'defun) "")) '("seq" "cl-seq")) 'library)
       (t (pcase (romacs-lint-pure--defined name 'defun run)
            ('nil '(purity-unresolved . "has no source to follow"))
            (`(,_ ,_ ,_ . ,(pred symbolp)) 'value)
            (`(shell ,file . ,_)
             (cons 'purity-unresolved (format "is of %s, which declares no `Purity: core'" (file-name-nondirectory file))))
            (`(,_ ,_ ,_ cl-defgeneric . ,_) '(purity-unresolved . "is generic: any file may give it a method"))
            ((guard (not (romacs-lint-pure--function name run))) '(purity-unresolved . "does not expand"))
            (`(,kind . ,_) (if (eq kind 'core) 'core 'follow))))))))

(defun romacs-lint-pure--constant-p (name run)
  "Whether the variable NAME always has one value, for RUN."
  (or (string-match-p "\\`\\(?:cl-struct-.*-tags\\|most-.*-fixnum\\)\\'" (symbol-name name))
      (pcase (romacs-lint-pure--defined name 'defvar run) (`(,_ ,_ ,_ defconst . ,_) t))))

(defun romacs-lint-pure--changed (name arguments run)
  "Those of ARGUMENTS that calling NAME changes, for RUN."
  (let ((object (alist-get name romacs-lint-pure--objects)))
    (pcase (or (alist-get name romacs-lint-pure--mutators) (and (consp object) object)
               (and (memq (romacs-lint-pure--class name) '(mutates-args mutates-calls)) '(0))
               (and (eq (romacs-lint-pure--verdict name run) 'follow)
                    (nth 2 (romacs-lint-pure--facts (romacs-lint-pure--function name run) run))))
      ('butlast (butlast arguments))
      ('in-place (and (romacs-lint-fresh-sorts-in-place-p arguments) (list (car arguments))))
      (positions (cl-loop for at in positions when (nth at arguments) collect it)))))

(defun romacs-lint-pure--called (name arguments run)
  "Those of ARGUMENTS that calling NAME calls, for RUN.
A library that is not followed says so by the names of its parameters."
  (append
   (cl-loop for (word value) on arguments
            when (memq word '(:key :test :test-not :if :if-not :lessp)) collect value)
   (pcase (or (alist-get name romacs-lint-pure--trusted) (romacs-lint-pure--class name))
     ((and positions (pred consp)) (mapcar (lambda (at) (nth at arguments)) positions))
     ;; What these call is their table's test, which is not among ARGUMENTS.
     ((guard (memq name '(gethash puthash remhash))) nil)
     ((or 'calls 'mutates-calls) (list (car arguments)))
     (_ (pcase (romacs-lint-pure--verdict name run)
          ((or 'follow 'core)
           (mapcar (lambda (at) (nth at arguments))
                   (nth 3 (romacs-lint-pure--facts (romacs-lint-pure--function name run) run))))
          ('library
           (cl-loop for parameter in (remq '&optional (nth 2 (cdddr (romacs-lint-pure--defined name 'defun run))))
                    for argument in arguments
                    when (memq parameter '(pred func function predicate testfn cl-pred cl-func cl-function))
                    collect argument)))))))

(defun romacs-lint-pure--by-table (regexp)
  "The first part of REGEXP that a syntax or category table decides, or nil."
  (cl-loop with at = 0
           ;; An escape, or a set of characters with the classes in it.
           while (string-match "\\\\[_sScC]?[^z-a]\\|\\[^?]?\\(?:\\[:[a-z]+:]\\|[^]]\\)*]" regexp at)
           for part = (match-string 0 regexp) do (setq at (match-end 0))
           when (if (eq (aref part 0) ?\\) (memq (aref part 1) '(?_ ?< ?> ?b ?B ?w ?W ?s ?S ?c ?C))
                  (string-match-p "\\[:\\(?:punct\\|space\\|word\\):]" part 1))
           return part))

(defun romacs-lint-pure--constant-part (name run)
  "As `romacs-lint-pure--table-part' for the constant NAME, read once for RUN."
  (let ((parts (romacs-lint-pure--run-parts run)))
    (car (or (gethash name parts)
             (progn
               (puthash name (list nil) parts)
               (pcase (romacs-lint-pure--defined name 'defvar run)
                 (`(,_ ,_ ,_ defconst ,_ ,value . ,_)
                  (let ((value (macroexpand-all value)))
                    ;; Its variables have to be known before they are followed.
                    (let ((function (romacs-lint-pure--make-function)))
                      (romacs-lint-pure--walk value nil function run)
                      (romacs-lint-pure--settle (list function) run))
                    (puthash name (list (romacs-lint-pure--table-part value nil run)) parts)))))))))

(defun romacs-lint-pure--table-part (form scope run &optional seen)
  "The first part of the regexp FORM in SCOPE that a table decides, or nil.
RUN has the constants it names.  SEEN are the variables it was looked for in."
  (cl-loop with seen = (or seen (make-hash-table :test #'eq))
           for (form . scope) in (romacs-lint-fresh--values form scope (romacs-lint-pure--run-code run) seen
                                                            (lambda (cell) (mapcan (lambda (at) (copy-sequence (cdr at))) (romacs-lint-fresh-cell-stored cell))))
           thereis (pcase form
                     ((pred stringp) (romacs-lint-pure--by-table form))
                     ((pred symbolp) (unless (assq form scope) (romacs-lint-pure--constant-part form run)))
                     (`(quote ,data) (cl-some #'romacs-lint-pure--by-table (cl-remove-if-not #'stringp (flatten-tree data))))
                     ;; What these make asks no table, whatever they are given.
                     (`(regexp-opt ,_ . ,paren) (cdr (assoc paren '((('words) . "\\<") (('symbols) . "\\_<")))))
                     (`(,head . ,arguments)
                      (unless (eq head 'regexp-quote)
                        (cl-some (lambda (argument) (romacs-lint-pure--table-part argument scope run seen)) arguments))))))

;; A cause is (KIND WORDS NAME...): what is wrong, and the calls that lead to
;; the function or variable WORDS says it of, which is the last.  WORDS that are
;; a symbol are the parameter or variable changed.  One more KIND is no fault:
;; `calls', whose WORDS is the parameter it calls.

(defun romacs-lint-pure--name-cause (name arguments scope run)
  "The cause in calling NAME on ARGUMENTS in SCOPE, for RUN, as a list."
  (let* ((at (alist-get name romacs-lint-pure--objects))
         (object (and at (nth (or (car-safe at) at) arguments))))
    (pcase (romacs-lint-pure--verdict name run)
      ((pred symbolp) nil)
      ((and `(purity-match . ,words) (guard (or object (not at))))
       ;; With a fourth argument, `string-match' leaves the match data alone.
       (unless (or (assq :match-data scope) (and (eq name 'string-match) (nth 3 arguments)))
         (list (list 'purity-match words name))))
      (`(purity-match . ,_) (list (list 'purity-effect "works on the current buffer" name)))
      (`(,kind . ,words)
       (unless object (list (list kind words name)))))))

(defun romacs-lint-pure--syntax-causes (name arguments scope run)
  "The cause in that NAME matches a regexp of ARGUMENTS by a table of the buffer.
SCOPE is that of the call, for RUN."
  (cl-loop for at in (alist-get name romacs-lint-pure--regexps)
           for part = (romacs-lint-pure--table-part (nth at arguments) scope run)
           when part collect (list 'purity-syntax (format "matches `%s' by the current buffer's table" part) name)))

(defun romacs-lint-pure--value-causes (name value place scope function run)
  "The causes in that NAME changes what is at PLACE in VALUE in SCOPE.
FUNCTION, of RUN, is the one that calls it."
  (cl-loop for origin in (romacs-lint-fresh-origins value scope place (romacs-lint-pure--run-code run)
                                                     ;; These change arrays alone.
                                                     (or (memq name '(aset fillarray subst-char-in-string romacs--subst-char-in-string
                                                                           store-substring clear-string))
                                                         (consp (alist-get name romacs-lint-pure--objects))))
           for parameter = (car-safe origin)
           ;; Nobody changes a function's name.
           unless (or (consp (cdr-safe origin)) (and (eq name 'puthash) (eq origin (romacs-lint-pure--function-memo function))))
           collect (cond ((memq parameter (romacs-lint-pure--function-parameters function))
                          (list 'purity-argument parameter name))
                         ((or parameter (eq origin t) (stringp origin))
                          (list 'purity-shared "changes a value that may belong to others" name))
                         (t (list 'purity-effect origin name)))))

(defun romacs-lint-pure--called-causes (name value scope function run)
  "The causes in that NAME calls the function VALUE in SCOPE.
FUNCTION, of RUN, calls NAME.  Return (CAUSES . NAMES), NAMES the functions
that VALUE names."
  (cl-loop for origin in (romacs-lint-fresh-origins value scope 0 (romacs-lint-pure--run-code run))
           for parameter = (car-safe origin)
           if (consp (cdr-safe origin)) collect (cadr origin) into names
           else if (memq parameter (romacs-lint-pure--function-parameters function))
           collect (list 'calls parameter name) into causes
           ;; Some take a function or a string.
           else unless (or parameter (stringp origin))
           collect (list 'purity-unresolved "calls a function that was neither passed in nor named" name) into causes
           finally return (cons causes names)))

(defconst romacs-lint-pure--reach
  '((nreverse . 1) (plist-put . 1) (nconc . 1) (delq . 1) (delete . 1) (ntake . 1) (sort . 1) (match-data . 1)
    (romacs--timer-delete . 1) (romacs--timer-insert . 1) (romacs--theme-setting-delete . 1)
    (romacs-records-reshape . 2) (romacs--nconc-list . 3))
  "The place, as in `romacs-lint-fresh', that a primitive changes.
Any other changes the object, and Lisp a list's conses.")

(defun romacs-lint-pure--change-causes (name names arguments scope function run)
  "The causes in what the call of NAME on ARGUMENTS in SCOPE changes.
NAMES are the functions it is told to call.  FUNCTION, of RUN, calls it."
  (append
   (cl-loop for value in (romacs-lint-pure--changed name arguments run)
            append (romacs-lint-pure--value-causes
                    name value (alist-get name romacs-lint-pure--reach (if (romacs-lint-pure--class name) 0 1))
                    scope function run))
   (and (memq name '(mapcan cl-mapcan))
        (romacs-lint-pure--value-causes name (cons 'mapcar arguments) 3 scope function run))
   ;; (apply #'nconc lists) and (mapcar #'nreverse lists) change what LISTS holds.
   (cl-loop for named in names
            when (romacs-lint-pure--changed named arguments run)
            append (cl-loop for value in arguments
                            unless (memq (car-safe value) '(function quote))
                            append (romacs-lint-pure--value-causes named value (if (eq name 'funcall) 1 3)
                                                                   scope function run)))))

(defun romacs-lint-pure--call-facts (call function run)
  "What CALL, one of FUNCTION's, does in RUN, as (CAUSES . NAMES).
NAMES are the functions it calls, without one that is told all it asks for."
  (pcase-let ((`(,name ,arguments ,scope) call))
    (unless (romacs-lint-pure--told-p name arguments scope)
      (let* ((called (mapcar (lambda (value) (romacs-lint-pure--called-causes name value scope function run))
                             (romacs-lint-pure--called name arguments run)))
             (names (cl-remove-if (lambda (named) (romacs-lint-pure--told-p named nil scope)) (mapcan #'cdr called))))
        (cons (append (romacs-lint-pure--name-cause name arguments scope run)
                      (romacs-lint-pure--syntax-causes name arguments scope run)
                      (mapcan #'car called)
                      (cl-loop for named in names append (romacs-lint-pure--name-cause named nil scope run))
                      (romacs-lint-pure--change-causes name names arguments scope function run))
              (cons name names))))))

(defun romacs-lint-pure--gather (function run)
  "The facts of FUNCTION in RUN, as `romacs-lint-pure--facts' gives them."
  (let* ((causes (reverse (romacs-lint-pure--function-causes function)))
         ;; Of an inherited function one effect is enough.
         (found (unless (and causes (not (romacs-lint-pure--function-line function)))
                  (mapcar (lambda (call) (romacs-lint-pure--call-facts call function run))
                          (reverse (romacs-lint-pure--function-calls function)))))
         (causes (delete-dups (apply #'append causes (mapcar #'car found)))))
    (cl-flet ((positions (kind)
                (cl-loop for parameter in (romacs-lint-pure--function-parameters function) for at from 0
                         when (cl-loop for cause in causes thereis (and (eq (car cause) kind) (eq (cadr cause) parameter)))
                         collect at)))
      (list (cl-remove 'calls causes :key #'car)
            (cl-remove-if-not (lambda (name) (eq (romacs-lint-pure--verdict name run) 'follow))
                              (delete-dups (apply #'append (mapcar #'cdr found))))
            (positions 'purity-argument) (positions 'calls)))))

(defun romacs-lint-pure--facts (function run)
  "What the body of FUNCTION does in RUN, as (CAUSES CALLED CHANGED CALLS).
CALLED are the functions to follow from it, CHANGED the positions of the
parameters it changes and CALLS of those it calls."
  (let ((facts (romacs-lint-pure--run-facts run)))
    (or (gethash function facts)
        (progn
          ;; A function that calls itself adds nothing by it.
          (puthash function (list nil) facts)
          (puthash function (romacs-lint-pure--gather function run) facts)))))

(defun romacs-lint-pure--way (name run)
  "The shortest way from inherited function NAME to an effect, a cause, or `none'.
What it signals and the matches it makes are its own affair."
  (with-memoization (gethash name (romacs-lint-pure--run-ways run))
    (let ((seen (make-hash-table :test #'eq)) (ways (list (list name))) found)
      (cl-flet ((facts (way) (romacs-lint-pure--facts (romacs-lint-pure--function (car way) run) run)))
        (while (and ways (not found))
          (setq found (cl-loop for way in ways
                               for (kind words . path) = (cl-find-if (lambda (cause) (memq (car cause) '(purity-effect purity-syntax purity-shared purity-unresolved)))
                                                                     (car (facts way)))
                               when kind return `(,kind ,words ,@(reverse way) ,@path))
                ways (cl-loop for way in ways
                              nconc (cl-loop for next in (nth 1 (facts way))
                                             unless (gethash next seen) do (puthash next t seen) and collect (cons next way))))))
      (or found 'none))))

;;;; The findings

(defconst romacs-lint-pure--fixes
  '((purity-effect . "pass what it gives in as an argument, or return what to do and let the caller do it")
    (purity-match . "use `string-match-p', or `save-match-data' around the match and what reads it")
    (purity-syntax . "spell out the characters, or have the caller match, under a syntax table that it chooses")
    (purity-argument . "return a new value, or work on a copy")
    (variable . "work on a copy, or return what to change; for a memo write `;; SMELL(memo): VARIABLE, REASON' above the function")
    (purity-shared . "make the value in this function, or work on a copy (vectors, by `copy-tree' with a second argument)")
    (purity-signal . "return the refusal as a value, or write `;; SMELL(signal): REASON' above the function for an invariant of the program")
    (purity-unresolved . "declare its file a core, or have the caller pass the function or its result in"))
  "What to do about a cause of each kind, or about a variable whose value changes.")

(defun romacs-lint-pure--finding (function causes)
  "The finding (LINE LEVEL TEXT) for CAUSES, of one kind, in FUNCTION."
  (pcase-let* ((`(,kind ,words . ,path) (or (cl-find-if #'symbolp causes :key #'cadr) (car causes)))
               (names (delete-dups (mapcar (lambda (cause) (car (last cause))) causes)))
               (name (car (last path))))
    (list (romacs-lint-pure--function-line function)
          (if (eq kind 'purity-shared) 'warning 'error)
          (format "in %s: [%s] `%s' %s%s%s; fix: %s" (romacs-lint-pure--function-name function) kind name
                  (cond ((stringp words) words)
                        ((eq kind 'purity-argument) (format "changes the argument `%s'" words))
                        (t (format "changes the value of the variable `%s'" words)))
                  (if (cdr path) (format ", through %s" (mapconcat #'symbol-name (butlast path) " -> ")) "")
                  (if (cdr names) (format "; also %s" (mapconcat (lambda (name) (format "`%s'" name)) (remq name names) ", ")) "")
                  (alist-get (if (and (eq kind 'purity-effect) (symbolp words)) 'variable kind) romacs-lint-pure--fixes)))))

(defun romacs-lint-pure--own-causes (function run)
  "What FUNCTION of the file judged does itself, in RUN.
What another function of the file does is said of that one."
  (pcase-let ((`(,causes ,called . ,_) (romacs-lint-pure--facts function run)) (own (romacs-lint-pure--run-own run)))
    (append (cl-loop for cause in causes for (kind words name) = cause
                     unless (or (and (or (eq kind 'purity-shared) (symbolp words)) (gethash name own))
                                (and (eq kind 'purity-signal) (romacs-lint-pure--function-quiet function)))
                     collect cause)
            (cl-loop for name in called
                     for way = (and (not (gethash name own)) (romacs-lint-pure--way name run))
                     when (consp way) collect way))))

(defun romacs-lint-pure--judge (entries text special root)
  "The findings in the functions of ENTRIES, (LINE . FORM) each of TEXT.
SPECIAL has the names the file declares dynamic, ROOT is its tree."
  (let* ((code (romacs-lint-fresh-code-make)) (index (romacs-lint-pure--index entries))
         (run (romacs-lint-pure--make-run :root root :layout (romacs-lint-modules--layout root) :special special :code code
                                          :lines (vconcat (split-string text "\n")) :own (car index) :variables (cdr index)))
         functions)
    (setf (romacs-lint-fresh-code-definition code) (lambda (name) (romacs-lint-pure--code-of name run)))
    (pcase-dolist (`(,line . ,form) (romacs-lint-modules-flatten entries))
      (unless (eq (car-safe form) 'cl-defstruct)
        (dolist (function (romacs-lint-pure--walked line form run))
          (puthash (romacs-lint-pure--function-name function) function (romacs-lint-pure--run-functions run))
          (push function functions))))
    (romacs-lint-pure--settle functions run)
    (cl-loop for function in (nreverse functions)
             nconc (mapcar (lambda (causes) (romacs-lint-pure--finding function (cdr causes)))
                           (seq-group-by #'car (romacs-lint-pure--own-causes function run))))))

(defun romacs-lint-pure-findings (text base entries special root)
  "What keeps the Lisp file with TEXT from being the pure core it declares.
BASE is its earlier text or nil, ENTRIES its top-level forms as (LINE . FORM),
SPECIAL a table of the names it declares dynamic and ROOT its source tree.
Each finding is (LINE LEVEL TEXT)."
  (append (romacs-lint-pure--marker-findings text base)
          (cond ((not (romacs-lint-pure-declared-p text)) nil)
                ((romacs-lint--effect 'car) (romacs-lint-pure--judge entries text special root))
                (t '((1 hint "[purity-unresolved] not judged: this host gives `car' no effect class; fix: lint with a host built from this tree"))))))

(provide 'romacs-lint-pure)
;;; romacs-lint-pure.el ends here
