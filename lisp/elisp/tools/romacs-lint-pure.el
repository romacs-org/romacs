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
;;   purity-argument    changes a value it was given
;;   purity-shared      changes a value nobody can tell is its own
;;   purity-signal      signals, where a core returns the refusal
;;   purity-unresolved  calls what cannot be followed
;;   purity-marker      a marker lost since the base, or one that is not read
;;
;; What a primitive does is in its Rust definition (`romacs--subr-effect').
;; Changing a value the function made is no finding, nor is calling a function
;; it was given: that is as pure as what the caller passes.  An invariant of
;; the program may signal through `cl-assert', or by hand under the comment
;; `;; SMELL(signal): REASON' above the function.  A private variable may hold a
;; table that is filled as the file loads.  To fill one with `with-memoization'
;; a function says so: `;; SMELL(memo): VARIABLE, REASON'.
;;
;; Not seen: advice, a function a caller hides in data, what a macro does as it
;; expands, and the top-level forms that run as the file loads.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(let ((sibling (and load-file-name (expand-file-name "romacs-lint-fresh.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-fresh (and sibling (file-exists-p sibling) sibling)))
(let ((sibling (and load-file-name (expand-file-name "romacs-lint-modules.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-modules (and sibling (file-exists-p sibling) sibling)))
(declare-function romacs-lint--effect "romacs-lint" (function))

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
  '((puthash 2) (remhash 1) (delq 1) (delete 1) (ntake 1) (nconc . butlast) (sort . in-place)
    (cl-delete 1) (cl-delete-if 1) (cl-delete-if-not 1) (cl-delete-duplicates 0) (cl-sort 0) (cl-stable-sort 0)
    (cl-merge 1 2) (cl-fill 0) (cl-replace 0) (cl-nsubst 2) (cl-nsubstitute 2) (cl-nunion 0 1)
    (cl-nintersection 0 1) (cl-nset-difference 0 1) (bool-vector-not 1) (bool-vector-union 2)
    (bool-vector-intersection 2) (bool-vector-set-difference 2) (bool-vector-exclusive-or 2))
  "Which arguments a function changes, unless it is the first of a primitive
whose class is `mutates-args': their positions, or a word for which.")

(defconst romacs-lint-pure--cell-mutators
  '(setcar setcdr aset puthash remhash clrhash fillarray put-text-property add-text-properties set-text-properties
    remove-text-properties remove-list-of-text-properties add-face-text-property)
  "Functions that change the object they are given, and not the conses after it.")

(defconst romacs-lint-pure--objects
  '((get-text-property . 2) (get-char-property . 2) (text-properties-at . 1) (next-property-change . 1) (previous-property-change . 1)
    (next-single-property-change . 2) (previous-single-property-change . 2) (next-single-char-property-change . 2)
    (previous-single-char-property-change . 2) (text-property-any . 4) (text-property-not-all . 4)
    (put-text-property 4) (add-text-properties 3) (set-text-properties 3) (remove-text-properties 3)
    (remove-list-of-text-properties 3) (add-face-text-property 4) (replace-match . 3))
  "The argument that a function works on instead of the current buffer.
In a list, it is changed.")

(defconst romacs-lint-pure--trusted
  '((sort 1) (assoc 2) (plist-get 2) (plist-member 2) (plist-put 3) (mapcar 0) (mapc 0) (mapcan 0) (mapconcat 0)
    (cl-mapcar 0) (cl--mapcar-many 0) (cl-mapcan 0) (cl-mapc 0) (cl-map 1) (cl-some 0) (cl-every 0) (cl-notany 0)
    (cl-notevery 0) (cl-coerce) (remove) (copy-tree) (intern))
  "Functions that do no more than call these arguments, by position.
`intern' is one: a name's symbol is the same one whoever asks first.
Of a primitive whose class is `calls', it is the first unless this says so.")

(defun romacs-lint-pure--told-p (name arguments scope)
  "Whether ARGUMENTS in SCOPE give NAME all that it would ask the machine for.
Without a time that is the clock's, and without a zone this machine's.  When
NAME is only named, ARGUMENTS is nil: a function of two times gets both."
  (pcase name
    ((or 'float-time 'time-to-seconds 'time-convert) (car arguments))
    ((or 'time-less-p 'time-equal-p 'time-add 'time-subtract) (not (memq nil arguments)))
    ('decode-time (and (car arguments) (cadr arguments)))
    ('format-time-string (and (nth 1 arguments) (nth 2 arguments)))
    ('truncate-string-to-width (or (not (eq (nth 4 arguments) t)) (assq 'truncate-string-ellipsis scope)))))

(defconst romacs-lint-pure--libraries '("seq" "cl-seq")
  "Libraries whose functions do no more than what they are given does.
Generic functions and dynamic keywords hide that from a walk.")

(defconst romacs-lint-pure--matching
  '(string-match match-string match-string-no-properties match-beginning match-end match-data set-match-data
                 match-data--translate replace-match)
  "Functions of the one match data, harmless in `save-match-data'.")

(defconst romacs-lint-pure--text-settings
  (rx bos (or "case-fold-search" (seq "print-" (* anything)) "float-output-format" "text-quoting-style"
              "truncate-string-ellipsis" "inhibit-changing-match-data")
      eos)
  "Variables whose binding makes a function of text answer the same everywhere.")

;;;; Walking a function

(cl-defstruct (romacs-lint-pure--function (:constructor romacs-lint-pure--make-function) (:copier nil))
  "A function by NAME, at LINE of the file judged, with its PARAMETERS, the
SCOPE and BODY of its expansion and the EVENTS of that, each
\(KIND NAME ARGUMENTS SCOPE).  QUIET says that it may signal, and MEMO is the
variable whose table it may fill."
  name line parameters scope body events quiet memo)

(defun romacs-lint-pure--parameters (arglist)
  "The names ARGLIST binds, nil in place of one that takes several arguments."
  (cl-loop with rest = nil
           for name in (and (proper-list-p arglist) arglist)
           if (memq name '(&optional &rest)) do (setq rest (eq name '&rest))
           else collect (if rest (cons 'rest name) name)))

(defun romacs-lint-pure--bound (names scope)
  "SCOPE with each of NAMES, `romacs-lint-pure--parameters', a parameter."
  (append (mapcar (lambda (name) (cons (or (cdr-safe name) name) (romacs-lint-fresh-cell-make :parameter t))) names)
          scope))

(cl-defstruct (romacs-lint-pure--walker (:constructor romacs-lint-pure--make-walker) (:copier nil))
  "What a walk needs besides its form: EMIT, called with each event's parts,
SCOPES, the table it notes each inner scope in, and SPECIAL-P."
  emit scopes special-p)

(defun romacs-lint-pure--assign (name value scope walker)
  "Note that the variable NAME is given VALUE in SCOPE, by WALKER."
  (if-let* ((cell (cdr (assq name scope))))
      (push (cons value scope) (romacs-lint-fresh-cell-values cell))
    (funcall (romacs-lint-pure--walker-emit walker) 'sets name nil scope)))

(defun romacs-lint-pure--walk-body (body scope walker)
  "Walk each form of BODY in SCOPE with WALKER."
  (dolist (form body) (romacs-lint-pure--walk form scope walker)))

(defun romacs-lint-pure--walk-lambda (function scope walker)
  "Walk FUNCTION, (function (lambda ...)), in SCOPE with WALKER."
  (pcase-let* ((`(,_ (,_ ,arglist . ,body)) function)
               (inner (romacs-lint-pure--bound (romacs-lint-pure--parameters arglist) scope)))
    (puthash function inner (romacs-lint-pure--walker-scopes walker))
    (romacs-lint-pure--walk-body body inner walker)))

(defun romacs-lint-pure--walk-let (form scope walker)
  "Walk the `let' or `let*' FORM in SCOPE with WALKER."
  (pcase-let ((`(,head ,bindings . ,body) form) (inner scope))
    (pcase form
      ;; What `save-match-data' expands to.
      (`(,_ ((,_ (match-data . ,_))) (unwind-protect ,saved (set-match-data . ,_)))
       (setq bindings nil body (list saved) inner (cons (list :match-data) scope))))
    (dolist (binding bindings)
      (let ((name (or (car-safe binding) binding)) (value (car-safe (cdr-safe binding)))
            (outer (if (eq head 'let) scope inner)))
        (romacs-lint-pure--walk value outer walker)
        ;; A dynamic variable bound here is known here, but is no lexical cell.
        (push (cons name (if (funcall (romacs-lint-pure--walker-special-p walker) name)
                             (progn (funcall (romacs-lint-pure--walker-emit walker) 'binds name nil scope) nil)
                           (romacs-lint-fresh-cell-make :values (list (cons value outer)))))
              inner)))
    (puthash form inner (romacs-lint-pure--walker-scopes walker))
    (romacs-lint-pure--walk-body body inner walker)))

(defun romacs-lint-pure--stored (form)
  "When FORM stores a value in a variable's, (NAME . VALUE) as if it made one."
  (pcase form
    (`(setcdr ,(and name (pred symbolp)) ,tail) (cons name `(cons nil ,tail)))
    ((or `(setcar ,(and name (pred symbolp)) ,item) `(aset ,(and name (pred symbolp)) ,_ ,item)
         `(puthash ,_ ,item ,(and name (pred symbolp))))
     (cons name `(list ,item)))))

(defun romacs-lint-pure--walk (form scope walker)
  "Pass WALKER what FORM, expanded, does in SCOPE beyond giving a value."
  (cl-flet ((emit (kind name &optional arguments)
              (funcall (romacs-lint-pure--walker-emit walker) kind name arguments scope))
            (walk (forms) (romacs-lint-pure--walk-body forms scope walker)))
    (pcase form
      ((or 'nil 't (pred keywordp) `(quote . ,_)) nil)
      ((pred symbolp) (unless (assq form scope) (emit 'reads form)))
      ((or (pred atom) (guard (not (proper-list-p form)))) nil)
      (`(function (lambda . ,_)) (romacs-lint-pure--walk-lambda form scope walker))
      (`(function ,name) (emit 'names name))
      (`(,(or 'let 'let*) . ,_) (romacs-lint-pure--walk-let form scope walker))
      (`(setq . ,pairs)
       (cl-loop for (name value) on pairs by #'cddr
                do (walk (list value)) (romacs-lint-pure--assign name value scope walker)))
      (`(cond . ,clauses) (mapc #'walk clauses))
      (`(condition-case ,name ,body . ,handlers)
       (walk (list body))
       (let ((inner (if name (romacs-lint-pure--bound (list name) scope) scope)))
         (dolist (handler handlers) (romacs-lint-pure--walk-body (cdr handler) inner walker))))
      (`((lambda . ,_) . ,arguments)
       (walk arguments)
       (romacs-lint-pure--walk-lambda (list 'function (car form)) scope walker))
      (`(,(and head (or 'interactive 'defvar 'defconst 'save-excursion 'save-restriction 'save-current-buffer)) . ,body)
       (emit 'form head)
       (unless (memq head '(interactive defvar defconst)) (walk body)))
      (`(,(and head (pred symbolp)) . ,arguments)
       (when-let* ((stored (romacs-lint-pure--stored form)) ((assq (car stored) scope)))
         (romacs-lint-pure--assign (car stored) (cdr stored) scope walker))
       (unless (special-form-p head) (emit 'call head arguments))
       (dolist (argument arguments)
         ;; A function named as an argument is judged with the call.
         (unless (and (eq (car-safe argument) 'function) (symbolp (cadr argument)))
           (romacs-lint-pure--walk argument scope walker)))))))

;;;; The functions there are

(cl-defstruct (romacs-lint-pure--run (:constructor romacs-lint-pure--make-run) (:copier nil))
  "One file being judged: ROOT and LAYOUT of its tree, its own functions in OWN,
its own variables in VARIABLES, those its functions change in CHANGED, the forms
it runs as it loads in LOADING and the names it declares dynamic in SPECIAL.
FILES has the source of each library asked for, FUNCTIONS each function walked,
VERDICTS what is known of each by name, FACTS what each does and WAYS what
calling each leads to.  CODE is for `romacs-lint-fresh-origins'."
  root layout own variables changed loading special code
  (files (make-hash-table :test #'equal)) (functions (make-hash-table :test #'eq))
  (verdicts (make-hash-table :test #'eq)) (facts (make-hash-table :test #'eq)) (ways (make-hash-table :test #'eq)))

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

(defun romacs-lint-pure--loading (entries)
  "The forms of ENTRIES, each (LINE . FORM), that do more than define a name."
  (cl-loop for (_ . form) in (romacs-lint-modules-flatten entries)
           unless (string-match-p "\\`\\(?:cl-\\)?def" (format "%s" (car-safe form))) collect form))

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

(defun romacs-lint-pure--defined (name type run)
  "Where NAME, a `defun' or `defvar' by TYPE, is defined, for RUN.
Give (KIND FILE LINE . FORM), KIND `own' in the file judged, else as in
`romacs-lint-pure--source'; nil without source."
  (if-let* ((own (gethash name (if (eq type 'defun) (romacs-lint-pure--run-own run) (romacs-lint-pure--run-variables run)))))
      (cons 'own (cons nil own))
    (when-let* ((alias (and (eq type 'defun) (symbol-function name))) ((symbolp alias)))
      (setq name alias))
    (when-let* ((file (symbol-file name type))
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

(defun romacs-lint-pure--walked (line form run)
  "Each function that top-level FORM at LINE defines, walked for RUN.
LINE is nil for a form of another file."
  (let ((scopes (romacs-lint-fresh-code-scopes (romacs-lint-pure--run-code run)))
        (special (romacs-lint-pure--run-special run)))
    (cl-loop for (name arglist . body) in (romacs-lint-pure--lambdas (ignore-errors (macroexpand-all form)))
             for parameters = (romacs-lint-pure--parameters arglist)
             for scope = (romacs-lint-pure--bound parameters nil)
             collect
             (let (events)
               (romacs-lint-pure--walk-body
                body scope
                (romacs-lint-pure--make-walker
                 :emit (lambda (&rest event) (push event events)) :scopes scopes
                 :special-p (lambda (name) (or (special-variable-p name) (and line (gethash name special))))))
               (romacs-lint-pure--make-function :name name :line line :parameters parameters
                                                :scope scope :body body :events (nreverse events))))))

(defun romacs-lint-pure--function (name run)
  "The function NAME, walked, when RUN has its source."
  (with-memoization (gethash name (romacs-lint-pure--run-functions run))
    (pcase (romacs-lint-pure--defined name 'defun run)
      (`(,_ ,_ ,_ . ,(and form (pred consp) (guard (not (memq (car form) '(cl-defgeneric defmacro))))))
       (car (romacs-lint-pure--walked nil form run))))))

(defun romacs-lint-pure--code-of (name run)
  "What `romacs-lint-fresh-code' has of the function NAME, for RUN."
  (pcase (romacs-lint-pure--defined name 'defun run)
    (`(,_ ,_ ,_ . accessor) (cons '(it) (cons (romacs-lint-pure--bound '(it) nil) '((aref it 1)))))
    ;; What its slots hold was given, by nobody knows whom.
    (`(,_ ,_ ,_ . maker) (list nil nil '(list unknown)))
    (_ (when-let* ((function (romacs-lint-pure--function name run)))
         (cons (romacs-lint-pure--function-parameters function)
               (cons (romacs-lint-pure--function-scope function) (romacs-lint-pure--function-body function)))))))

;;;; What a function does

(defconst romacs-lint-pure--generic '(purity-unresolved . "is generic: any file may give it a method")
  "The verdict on a generic function.")

(defun romacs-lint-pure--class (name)
  "The effect class of the primitive NAME names, or nil for no primitive."
  (and (fboundp name) (subrp (indirect-function name)) (or (romacs-lint--effect name) 'unknown)))

(defun romacs-lint-pure--of-library-p (name)
  "Whether NAME is of one of `romacs-lint-pure--libraries'."
  (member (file-name-base (or (symbol-file name 'defun) "")) romacs-lint-pure--libraries))

(defun romacs-lint-pure--judged (name run)
  "The verdict on the function NAME for RUN, by what is known of it."
  (let ((class (romacs-lint-pure--class name)) (alias (and (fboundp name) (symbol-function name))))
    (cond
     ((and alias (symbolp alias)) (romacs-lint-pure--verdict alias run))
     ((gethash name (romacs-lint-pure--run-own run))
      (pcase (cdr (gethash name (romacs-lint-pure--run-own run)))
        ((pred symbolp) nil)
        (`(cl-defgeneric . ,_) romacs-lint-pure--generic)
        (_ 'follow)))
     ((memq name '(cl--assertion-failed with-no-warnings)) nil)
     ((memq name romacs-lint-pure--signals) '(purity-signal . "signals"))
     ((memq name romacs-lint-pure--matching) '(purity-match . "uses the match data"))
     ((eq name 'truncate-string-to-width) '(purity-effect . "asks for the session's ellipsis"))
     ((or (assq name romacs-lint-pure--trusted) (memq class '(pure settings calls mutates-args))) nil)
     ((eq class 'reads) '(purity-effect . "reads the machine's state"))
     (class '(purity-effect . "reads or changes the machine's state"))
     ((romacs-lint-pure--of-library-p name) 'library)
     (t (pcase (romacs-lint-pure--defined name 'defun run)
          ((or `(core . ,_) `(,_ ,_ ,_ . ,(pred symbolp))) nil)
          (`(shell ,file . ,_)
           (cons 'purity-unresolved (format "is of %s, which declares no `Purity: core'" (file-name-nondirectory file))))
          (`(inherited ,_ ,_ cl-defgeneric . ,_) romacs-lint-pure--generic)
          (`(inherited . ,_) 'follow)
          (_ '(purity-unresolved . "has no source to follow")))))))

(defun romacs-lint-pure--verdict (name run)
  "What calling NAME comes to in RUN: nil for no more than a value, `follow'
when its body says, `library' when its arguments do, or (KIND . WORDS)."
  (let ((known (gethash name (romacs-lint-pure--run-verdicts run) 'none)))
    (if (eq known 'none)
        (puthash name (romacs-lint-pure--judged name run) (romacs-lint-pure--run-verdicts run))
      known)))

(defun romacs-lint-pure--constant-p (name run)
  "Whether the variable NAME always has one value, for RUN."
  (or (string-match-p "\\`\\(?:cl-struct-.*-tags\\|most-.*-fixnum\\)\\'" (symbol-name name))
      (pcase (romacs-lint-pure--defined name 'defvar run) (`(,_ ,_ ,_ defconst . ,_) t))))

(defun romacs-lint-pure--filled-p (name run)
  "Whether NAME is a private variable that the file RUN judges fills as it loads.
What no form of the file fills is for others to fill, unless a `defconst' says
that it is whole."
  (and (string-search "--" (symbol-name name))
       (cl-loop for form in (romacs-lint-pure--run-loading run) thereis (memq name (flatten-tree form)))))

(defun romacs-lint-pure--changed (name arguments run)
  "Those of ARGUMENTS that calling NAME changes, for RUN."
  (let ((object (alist-get name romacs-lint-pure--objects)))
    (pcase (or (alist-get name romacs-lint-pure--mutators) (and (consp object) object)
               (and (eq (romacs-lint-pure--class name) 'mutates-args) '(0))
               (and (eq (romacs-lint-pure--verdict name run) 'follow)
                    (nth 2 (romacs-lint-pure--facts name run))))
      ('butlast (butlast arguments))
      ('in-place (and (or (= (length arguments) 2) (plist-get (cdr arguments) :in-place)) (list (car arguments))))
      (positions (cl-loop for at in positions when (nth at arguments) collect it)))))

(defun romacs-lint-pure--called (name arguments run)
  "Those of ARGUMENTS that calling NAME calls, for RUN.
A library that is not followed says so by the names of its parameters."
  (append
   (cl-loop for (word value) on arguments
            when (memq word '(:key :test :test-not :if :if-not :lessp)) collect value)
   (pcase (or (alist-get name romacs-lint-pure--trusted) (romacs-lint-pure--class name))
     ((and positions (pred consp)) (mapcar (lambda (at) (nth at arguments)) positions))
     ('calls (list (car arguments)))
     (_ (pcase (romacs-lint-pure--verdict name run)
          ('follow (mapcar (lambda (at) (nth at arguments)) (nth 3 (romacs-lint-pure--facts name run))))
          ('library
           (cl-loop for parameter in (remq '&optional (nth 2 (cdddr (romacs-lint-pure--defined name 'defun run))))
                    for argument in arguments
                    when (memq parameter '(pred func function predicate cl-pred cl-func cl-function))
                    collect argument)))))))

;; A cause is (KIND WORDS NAME...): what is wrong, and the calls that lead to
;; the function or variable WORDS says it of, which is the last.  WORDS that are
;; a symbol are the parameter or variable changed.  Two more KINDs are no fault
;; yet: `calls', whose WORDS is the parameter it calls, and `reads', of a variable
;; of the file judged.  That is none when only loading the file fills it.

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
       (unless (or object (romacs-lint-pure--told-p name arguments scope)) (list (list kind words name)))))))

(defun romacs-lint-pure--value-causes (name value place scope function run)
  "The causes in that NAME changes what is at PLACE in VALUE in SCOPE.
FUNCTION, of RUN, is the one that calls it."
  (cl-loop for origin in (romacs-lint-fresh-origins value scope place (romacs-lint-pure--run-code run))
           for parameter = (car-safe origin)
           unless (and (eq name 'puthash) (eq origin (romacs-lint-pure--function-memo function)))
           collect (cond ((memq parameter (romacs-lint-pure--function-parameters function))
                          (list 'purity-argument parameter name))
                         ((or parameter (eq origin t)) (list 'purity-shared "changes a value that may belong to others" name))
                         (t (list 'purity-effect origin name)))))

(defun romacs-lint-pure--called-causes (name value scope function run)
  "The causes in that NAME calls the function VALUE in SCOPE.
FUNCTION, of RUN, calls NAME.  Return (CAUSES . NAMES), NAMES the functions
that VALUE quotes."
  (let ((code (romacs-lint-pure--run-code run)) causes names)
    (pcase-dolist (`(,leaf . ,scope) (romacs-lint-fresh-values value scope code))
      (pcase leaf
        (`(quote ,(and quoted (pred symbolp))) (push quoted names))
        ;; Some take a function or a string.
        ((pred stringp))
        (_ (dolist (origin (romacs-lint-fresh-origins leaf scope 0 code))
             (cond ((atom origin)
                    (push (list 'purity-unresolved "calls a function that was neither passed in nor named" name) causes))
                   ((memq (car origin) (romacs-lint-pure--function-parameters function))
                    (push (list 'calls (car origin) name) causes)))))))
    (cons causes names)))

(defun romacs-lint-pure--change-causes (name names arguments scope function run)
  "The causes in what the call of NAME on ARGUMENTS in SCOPE changes.
NAMES are the functions it is told to call.  FUNCTION, of RUN, calls it."
  (append
   (cl-loop for value in (romacs-lint-pure--changed name arguments run)
            append (romacs-lint-pure--value-causes
                    name value (if (memq name romacs-lint-pure--cell-mutators) 0 1) scope function run))
   (and (memq name '(mapcan cl-mapcan))
        (romacs-lint-pure--value-causes name (cons 'mapcar arguments) 3 scope function run))
   ;; (apply #'nconc lists) and (mapcar #'nreverse lists) change what LISTS holds.
   (cl-loop for named in names
            when (romacs-lint-pure--changed named arguments run)
            append (cl-loop for value in arguments
                            unless (memq (car-safe value) '(function quote))
                            append (romacs-lint-pure--value-causes named value (if (eq name 'funcall) 1 3)
                                                                   scope function run)))))

(defun romacs-lint-pure--call-facts (event function run)
  "What the call EVENT of FUNCTION does in RUN, as (CAUSES . NAMES)."
  (pcase-let* ((`(,_ ,name ,arguments ,scope) event)
               (called (mapcar (lambda (value) (romacs-lint-pure--called-causes name value scope function run))
                               (romacs-lint-pure--called name arguments run)))
               (names (append (cl-loop for argument in arguments
                                       when (pcase argument (`(function ,(and named (pred symbolp))) named)) collect it)
                              (mapcan #'cdr called))))
    (cons (append (romacs-lint-pure--name-cause name arguments scope run)
                  (mapcan #'car called)
                  (cl-loop for named in names append (romacs-lint-pure--name-cause named nil scope run))
                  (romacs-lint-pure--change-causes name names arguments scope function run))
          (cons name names))))

(defun romacs-lint-pure--event-facts (event function run)
  "What EVENT of FUNCTION does in RUN, as (CAUSES . NAMES)."
  (pcase-let* ((`(,kind ,name ,_ ,scope) event)
               (words
                (pcase kind
                  ('reads (unless (or (eq name (romacs-lint-pure--function-memo function)) (romacs-lint-pure--constant-p name run))
                            "is a variable it reads"))
                  ('sets "is a variable it sets")
                  ('binds (unless (string-match-p romacs-lint-pure--text-settings (symbol-name name))
                            "is a dynamic variable it binds"))
                  ('form (if (memq name '(save-excursion save-restriction save-current-buffer))
                             "works on the current buffer" "belongs at the top of a shell file")))))
    (cond (words (list (list (list (if (and (eq kind 'reads) (gethash name (romacs-lint-pure--run-variables run)))
                                       'reads 'purity-effect)
                                   words name))))
          ((eq kind 'names) (list (romacs-lint-pure--name-cause name nil scope run) name))
          ((eq kind 'call) (romacs-lint-pure--call-facts event function run)))))

(defun romacs-lint-pure--spoilt (function run)
  "The first effect that an event of FUNCTION has by its name alone, for RUN."
  (cl-loop for event in (romacs-lint-pure--function-events function)
           thereis (pcase event
                     (`(call ,name ,arguments ,scope)
                      (assq 'purity-effect (romacs-lint-pure--name-cause name arguments scope run)))
                     (_ (assq 'purity-effect (car (romacs-lint-pure--event-facts event function run)))))))

(defun romacs-lint-pure--gather (function run)
  "The facts of FUNCTION in RUN, as `romacs-lint-pure--facts' gives them."
  (let* ((found (mapcar (lambda (event) (romacs-lint-pure--event-facts event function run))
                        (romacs-lint-pure--function-events function)))
         (causes (delete-dups (apply #'append (mapcar #'car found))))
         (called (delete-dups (apply #'append (mapcar #'cdr found)))))
    (cl-flet ((positions (kind)
                (cl-loop for parameter in (romacs-lint-pure--function-parameters function) for at from 0
                         when (cl-loop for cause in causes thereis (and (eq (car cause) kind) (eq (cadr cause) parameter)))
                         collect at)))
      (list (cl-remove 'calls causes :key #'car)
            (cl-remove-if-not (lambda (name) (eq (romacs-lint-pure--verdict name run) 'follow)) called)
            (positions 'purity-argument) (positions 'calls)))))

(defun romacs-lint-pure--facts (name run)
  "What the body of function NAME does in RUN, as (CAUSES CALLED CHANGED CALLS).
CALLED are the functions to follow from it, CHANGED the positions of the
parameters it changes and CALLS of those it calls.  Of an inherited function
one effect is enough."
  (or (gethash name (romacs-lint-pure--run-facts run))
      (let* ((function (romacs-lint-pure--function name run))
             (spoilt (and function (not (romacs-lint-pure--function-line function))
                          (romacs-lint-pure--spoilt function run))))
        ;; A function that calls itself adds nothing by it.
        (puthash name (list nil) (romacs-lint-pure--run-facts run))
        (puthash name (cond (spoilt (list (list spoilt)))
                            (function (romacs-lint-pure--gather function run))
                            (t (list (list (list 'purity-unresolved "does not expand" name)))))
                 (romacs-lint-pure--run-facts run)))))

(defun romacs-lint-pure--visit (start next visit)
  "Walk from START to the names that NEXT gives for a name, nearest first.
Call VISIT with the way to each, a list from it back to START.  Return the
first value VISIT gives that is not nil, and go no further."
  (let ((seen (make-hash-table :test #'eq)) (ways (list (list start))) result)
    (puthash start t seen)
    (while (and ways (not result))
      (let (further)
        (while (and ways (not result))
          (let ((way (pop ways)))
            (unless (setq result (funcall visit way))
              (dolist (name (funcall next (car way)))
                (unless (gethash name seen)
                  (puthash name t seen)
                  (push (cons name way) further))))))
        (setq ways (nreverse further))))
    result))

(defun romacs-lint-pure--way (name run)
  "The shortest way from inherited function NAME to an effect, a cause, or `none'.
What it signals and the matches it makes are its own affair."
  (with-memoization (gethash name (romacs-lint-pure--run-ways run))
    (or (romacs-lint-pure--visit
         name (lambda (name) (nth 1 (romacs-lint-pure--facts name run)))
         (lambda (way)
           (when-let* ((cause (cl-find-if (lambda (cause) (memq (car cause) '(purity-effect purity-shared purity-unresolved)))
                                          (car (romacs-lint-pure--facts (car way) run)))))
             (append (list (car cause) (cadr cause)) (reverse way) (cddr cause)))))
        'none)))

;;;; The findings

(defun romacs-lint-pure--callers (name callers)
  "The longest way down to NAME, itself last, by CALLERS, from name to names.
Return (WAY . COUNT), COUNT how many functions reach NAME."
  (let ((count -1) longest)
    (romacs-lint-pure--visit name (lambda (name) (gethash name callers))
                             (lambda (way) (setq count (1+ count) longest way) nil))
    (cons longest count)))

(defconst romacs-lint-pure--fixes
  '((purity-effect . "pass what it gives in as an argument, or return what to do and let the caller do it")
    (purity-match . "use `string-match-p', or `save-match-data' around the match and what reads it")
    (purity-argument . "return a new value, or work on a copy")
    (variable . "work on a copy, or return what to change; for a memo write `;; SMELL(memo): VARIABLE, REASON' above the function")
    (purity-shared . "make the value in this function, or work on a copy")
    (purity-signal . "return the refusal as a value, or write `;; SMELL(signal): REASON' above the function for an invariant of the program")
    (purity-unresolved . "declare its file a core, or have the caller pass the function or its result in"))
  "What to do about a cause of each kind, or about a variable whose value changes.")

(defun romacs-lint-pure--finding (function causes callers)
  "The finding (LINE LEVEL TEXT) for CAUSES, of one kind, in FUNCTION.
CALLERS says who reaches it, as in `romacs-lint-pure--callers'."
  (pcase-let* ((`((,kind ,words . ,path) . ,others) causes)
               (name (romacs-lint-pure--function-name function))
               (`(,way . ,count) (romacs-lint-pure--callers name callers))
               (others (remq (car (last path)) (delete-dups (cl-loop for (_ _ . path) in others collect (car (last path)))))))
    (list (romacs-lint-pure--function-line function)
          (if (memq kind '(purity-shared purity-unresolved)) 'warning 'error)
          (format "in %s: [%s] %s: `%s' %s%s; fix: %s%s" name kind
                  (mapconcat #'symbol-name (append way path) " -> ") (car (last path))
                  (cond ((stringp words) words)
                        ((eq kind 'purity-argument) (format "changes the argument `%s'" words))
                        (t (format "changes the value of the variable `%s'" words)))
                  (if others (concat "; also " (mapconcat (lambda (name) (format "`%s'" name)) others ", ")) "")
                  (alist-get (if (and (eq kind 'purity-effect) (symbolp words)) 'variable kind) romacs-lint-pure--fixes)
                  (if (> count 0) (format " (%d more function%s of the core reach%s it)" count
                                          (if (= count 1) "" "s") (if (= count 1) "es" ""))
                    "")))))

(defun romacs-lint-pure--comment (line lines)
  "The comment directly above LINE, a number, of LINES, a vector of strings."
  (mapconcat #'identity (cl-loop for at downfrom (- line 2) to 0
                                 while (string-match-p "\\`[ \t]*;" (aref lines at)) collect (aref lines at))
             "\n"))

(defun romacs-lint-pure--excuse (function form lines)
  "Note what the comment above FUNCTION, whose source is FORM, allows it.
LINES has the lines of the file."
  (let ((comment (romacs-lint-pure--comment (romacs-lint-pure--function-line function) lines)))
    (setf (romacs-lint-pure--function-quiet function)
          (or (not (romacs-lint-pure--signals-p form)) (string-match-p "SMELL(signal):[ \t]*[^ \t\n]" comment))
          (romacs-lint-pure--function-memo function)
          (save-match-data
            (and (string-match "SMELL(memo):[ \t]*\\([^ \t\n,]+\\),[ \t]*[^ \t\n]" comment)
                 (intern (match-string 1 comment)))))))

(defun romacs-lint-pure--signals-p (form)
  "Whether source FORM signals in words of its own.
What a macro adds, as `pcase-exhaustive' does, is an assertion."
  (pcase form
    (`(condition-case ,_ ,body . ,handlers)
     (or (romacs-lint-pure--signals-p body) (romacs-lint-pure--signals-p (mapcar #'cdr-safe handlers))))
    (`(function ,name) (or (memq name romacs-lint-pure--signals) (romacs-lint-pure--signals-p (cdr-safe name))))
    ((pred consp)
     (or (memq (car form) romacs-lint-pure--signals)
         (cl-loop for tail = form then (cdr tail) while (consp tail)
                  thereis (romacs-lint-pure--signals-p (car tail)))))))

(defun romacs-lint-pure--own-facts (function run)
  "The facts of FUNCTION, of the file judged, in RUN.
Several can have one name, as methods do, and only the last is found by it."
  (let ((name (romacs-lint-pure--function-name function)))
    (if (eq function (gethash name (romacs-lint-pure--run-functions run)))
        (romacs-lint-pure--facts name run)
      (romacs-lint-pure--gather function run))))

(defun romacs-lint-pure--own-causes (function run)
  "What FUNCTION of the file judged does itself, in RUN.
What another function of the file does is said of that one."
  (pcase-let ((`(,causes ,called . ,_) (romacs-lint-pure--own-facts function run)))
    (cl-flet* ((own-p (name) (gethash name (romacs-lint-pure--run-own run)))
               ;; Unless this function changes it: that is said already.
               (ambient-p (name)
                 (and (or (memq name (romacs-lint-pure--run-changed run)) (not (romacs-lint-pure--filled-p name run)))
                      (cl-loop for (_ words by) in causes never (and (eq words name) (not (own-p by)))))))
      (append (cl-loop for (kind words name) in causes for (_ . cause) in causes
                       unless (or (and (or (eq kind 'purity-shared) (symbolp words)) (own-p name))
                                  (and (eq kind 'purity-signal) (romacs-lint-pure--function-quiet function))
                                  (and (eq kind 'reads) (not (ambient-p name))))
                       collect (cons (if (eq kind 'reads) 'purity-effect kind) cause))
              (cl-loop for name in called
                       for way = (and (not (own-p name)) (romacs-lint-pure--way name run))
                       when (consp way) collect way)))))

(defun romacs-lint-pure--changes (function run)
  "The variables that FUNCTION of RUN sets or binds, or whose value it changes."
  (append (list (romacs-lint-pure--function-memo function))
          (cl-loop for (kind name) in (romacs-lint-pure--function-events function)
                   when (memq kind '(sets binds)) collect name)
          (cl-loop for (kind words) in (car (romacs-lint-pure--own-facts function run))
                   when (and (eq kind 'purity-effect) (symbolp words)) collect words)))

(defun romacs-lint-pure--judge (entries text special root)
  "The findings in the functions of ENTRIES, (LINE . FORM) each of TEXT.
SPECIAL has the names the file declares dynamic, ROOT is its tree."
  (let* ((code (romacs-lint-fresh-code-make)) (index (romacs-lint-pure--index entries)) (lines (vconcat (split-string text "\n")))
         (run (romacs-lint-pure--make-run :root root :layout (romacs-lint-modules--layout root) :special special :code code
                                          :own (car index) :variables (cdr index)
                                          :loading (romacs-lint-pure--loading entries)))
         (callers (make-hash-table :test #'eq)) functions)
    (setf (romacs-lint-fresh-code-definition code) (lambda (name) (romacs-lint-pure--code-of name run)))
    (pcase-dolist (`(,line . ,form) (romacs-lint-modules-flatten entries))
      (unless (eq (car-safe form) 'cl-defstruct)
        (dolist (function (romacs-lint-pure--walked line form run))
          (romacs-lint-pure--excuse function form lines)
          (puthash (romacs-lint-pure--function-name function) function (romacs-lint-pure--run-functions run))
          (push function functions))))
    (dolist (function functions)
      (let ((name (romacs-lint-pure--function-name function)))
        (dolist (called (nth 1 (romacs-lint-pure--own-facts function run))) (cl-pushnew name (gethash called callers)))))
    (setf (romacs-lint-pure--run-changed run)
          (mapcan (lambda (function) (romacs-lint-pure--changes function run)) functions))
    (cl-loop for function in (nreverse functions)
             nconc (mapcar (lambda (causes) (romacs-lint-pure--finding function (cdr causes) callers))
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
