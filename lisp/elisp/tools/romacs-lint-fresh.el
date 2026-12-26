;;; romacs-lint-fresh.el --- Whose a value is  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A function may change a value it has made: nobody else has it yet.  One it
;; was given, or one a constant holds, it may not.  This follows where the
;; value of a form of expanded code comes from, by every value its variables
;; are given anywhere in the function, whichever is given first.
;;
;; A place is a number, how far into a value one looks: 0 the object itself, 1
;; the conses after it too, 2 an object that those hold, 3 the conses after that,
;; and so on.  An origin is (PARAMETER . PLACE), what a parameter has at that
;; place, the name of a variable from outside the function, a string or a #'NAME
;; that the code holds, or t where nobody can tell.  A value without origins was
;; made here.
;;
;; Not seen: that two variables hold one value, when each took it from a place
;; of its own.  What is stored through one is not known to be in the other.
;;
;; Each list that `nconc' adds to one is told of every later one, so appending
;; N named lists to a list costs N cubed steps.  Other stores in it cost N.
;;
;; After a change here, run test/romacs/lisp/romacs-lint-pure-random.el: it
;; looks for programs that change what they are given and pass.

;;; Code:

(require 'cl-lib)

(cl-defstruct (romacs-lint-fresh-cell (:constructor romacs-lint-fresh-cell-make) (:copier nil))
  "A lexical variable, for as long as its scope: whether it is a PARAMETER,
each (FORM . SCOPE) it is given in VALUES, and in STORED those that were put
in one of these, by the place they were put at.
A scope is an alist from names to cells."
  parameter values stored)

(cl-defstruct (romacs-lint-fresh-code (:constructor romacs-lint-fresh-code-make) (:copier nil))
  "What following a value needs to know of code: the inner scope of each `let'
form in SCOPES, and DEFINITION, a function from a name to that function's
\(PARAMETERS SCOPE . BODY), or nil.  RETURNED has the origins of what each
function returns by (NAME . PLACE), and OPEN those still being found."
  (scopes (make-hash-table :test #'eq)) definition (returned (make-hash-table :test #'equal)) open)

(defconst romacs-lint-fresh--makers
  '(concat substring substring-no-properties mapconcat string-join make-string string propertize number-to-string
    split-string char-to-string make-hash-table make-sparse-keymap make-bool-vector number-sequence
    json-parse-string error user-error signal throw)
  "Functions whose value is new, as is all it holds, or that never return.")

(defconst romacs-lint-fresh--copies
  '((copy-sequence . 0) (reverse . 0) (copy-hash-table . 0) (copy-alist . 0) (cl-copy-list . 0) (butlast . 0)
    (take . 1) (remove . 1) (hash-table-values . 0) (seq-filter . 1) (seq-remove . 1)
    (seq-uniq . 0))
  "Functions whose value is new and holds what that argument does.")

(defconst romacs-lint-fresh--tails
  '((cdr . 0) (cdr-safe . 0) (cddr . 0) (nthcdr . 1) (last . 0) (memq . 1) (member . 1) (memql . 1)
    (nreverse . 0) (delq . 1) (delete . 1) (remq . 1) (ntake . 1) (cl-remove . 1)
    (cl-remove-if . 1) (cl-remove-if-not . 1) (cl-remove-duplicates . 0) (identity . 0))
  "Functions whose value is that argument, or a tail of it.")

(defconst romacs-lint-fresh--parts
  '((car . 0) (car-safe . 0) (nth . 1) (elt . 0) (aref . 0) (gethash . 1) (assq . 1) (assoc . 1) (plist-get . 0)
    (puthash . 2))
  "Functions whose value that argument holds.")

(defconst romacs-lint-fresh--deepest 7 "The last place to look at.")

(defun romacs-lint-fresh--branches (form)
  "The forms whose value FORM's may be, as a list, or `itself'."
  (pcase form
    (`(,(or 'progn 'let 'let* 'and 'with-no-warnings) . ,body) (last body))
    (`(or . ,forms) forms)
    (`(if ,_ ,then . ,else) (cons then (last else)))
    (`(cond . ,clauses) (mapcan #'last (mapcar #'copy-sequence clauses)))
    (`(setq . ,pairs) (last pairs))
    (`(,(or 'prog1 'unwind-protect) ,value . ,_) (list value))
    (`(condition-case ,_ ,body . ,handlers)
     (cons body (mapcan (lambda (handler) (last (copy-sequence (cdr handler)))) handlers)))
    (`(while . ,_) nil)
    (_ 'itself)))

(defun romacs-lint-fresh--values (form scope code &optional seen visit)
  "Each (FORM . SCOPE) that gives FORM its value in SCOPE of CODE.
Variables and branches are followed, up to a parameter, a call or a constant.
A variable in SEEN is not.  VISIT is called with the cell of any other, and
gives more to follow."
  (let ((pending (list (cons form scope))) (seen (or seen (make-hash-table :test #'eq))) found)
    (while pending
      (pcase-let* ((`(,form . ,scope) (pop pending))
                   (cell (and (symbolp form) (cdr (assq form scope))))
                   (branches (romacs-lint-fresh--branches form)))
        (cond ((and cell (not (romacs-lint-fresh-cell-parameter cell)))
               (unless (gethash cell seen)
                 (puthash cell t seen)
                 (setq pending (append (romacs-lint-fresh-cell-values cell) (and visit (funcall visit cell)) pending))))
              ((eq branches 'itself) (push (cons form scope) found))
              (t (let ((inner (gethash form (romacs-lint-fresh-code-scopes code) scope)))
                   (dolist (branch branches) (push (cons branch inner) pending)))))))
    (nreverse found)))

;; One step of a search gives a list of origins and of [FORM SCOPE PLACE]s to
;; look at next, so that each form and variable is looked at once for each place.

(defun romacs-lint-fresh--inside (cell place)
  "The steps to what was stored in the value of CELL and is at PLACE of it."
  (cl-loop for (at . items) in (romacs-lint-fresh-cell-stored cell)
           when (<= at place) nconc (cl-loop for (form . scope) in items collect (vector form scope (- place (logand at -2))))))

(defun romacs-lint-fresh-origins (form scope place code &optional item)
  "Where what is at PLACE in the value of FORM in SCOPE of CODE comes from.
Each variable that holds it is given ITEM too, an (AT FORM . SCOPE) stored at AT
from there: then no other function is looked into, which may not be walked yet."
  (let ((pending (list (vector form scope place))) (seen (make-vector (1+ romacs-lint-fresh--deepest) nil))
        (origins (make-hash-table :test #'equal))
        (code (if item (romacs-lint-fresh-code-make :scopes (romacs-lint-fresh-code-scopes code) :definition #'ignore) code)))
    (while pending
      (pcase-let ((`[,form ,scope ,place] (pop pending)))
        (if (> place romacs-lint-fresh--deepest) (puthash t t origins)
          (let ((seen (with-memoization (aref seen place) (make-hash-table :test #'eq))))
            (pcase-dolist (`(,leaf . ,scope)
                           (romacs-lint-fresh--values
                            form scope code seen
                            (lambda (cell)
                              (setq pending (nconc (romacs-lint-fresh--inside cell place) pending))
                              (when item
                                (push (cdr item) (alist-get (+ (car item) (logand place -2)) (romacs-lint-fresh-cell-stored cell))))
                              nil)))
              (unless (gethash leaf seen)
                (puthash leaf t seen)
                (dolist (step (romacs-lint-fresh--leaf leaf scope place code))
                  (if (vectorp step) (push step pending) (puthash step t origins)))))))))
    (hash-table-keys origins)))

(defun romacs-lint-fresh--leaf (form scope place code)
  "One step from FORM, a parameter, a constant or a call.
SCOPE, PLACE and CODE are as in `romacs-lint-fresh-origins'."
  (pcase form
    ((or 'nil ''nil 't (pred numberp) (pred keywordp) `(function (lambda . ,_))) nil)
    ((or `(,(or 'function 'quote) ,(pred symbolp)) (pred stringp)) (and (< place 2) (list form)))
    ((pred symbolp) (list (if (assq form scope) (cons form place) form)))
    (`(,(and head (pred symbolp)) . ,arguments)
     (romacs-lint-fresh--call head arguments place (lambda (form place) (list (vector form scope place))) code))
    (_ (list t))))

(defun romacs-lint-fresh--call (head arguments place of code)
  "One step from what is at PLACE in the value of calling HEAD on ARGUMENTS.
OF gives the step to an argument at a place.  CODE is as in
`romacs-lint-fresh-origins'."
  (cl-flet ((all (forms place) (mapcan (lambda (form) (funcall of form place)) forms))
            (argument (table) (nth (alist-get head table) arguments)))
    (let ((held (and (> place 1) (- place 2))))
      (cond
       ((or (memq head romacs-lint-fresh--makers) (and (eq head 'format) (cdr arguments))) nil)
       ;; Unless asked, it leaves vectors and records alone.
       ((eq head 'copy-tree) (and (member (nth 1 arguments) '(nil 'nil)) (list t)))
       ((eq head 'cons)
        (append (and held (funcall of (car arguments) held)) (and (> place 0) (funcall of (cadr arguments) place))))
       ((memq head '(list vector record)) (and held (all arguments held)))
       ((memq head '(make-vector make-list)) (and held (funcall of (cadr arguments) held)))
       ((eq head 'append) (all (if held arguments (last arguments)) place))
       ;; Nobody notes whose a key is.
       ((eq head 'hash-table-keys) (and held (list t)))
       ;; The groups are new, what is in them is not.
       ((eq head 'seq-group-by) (and (> place 3) (list t)))
       ((eq head 'vconcat) (and held (all arguments place)))
       ((eq head 'nconc) (all arguments place))
       ((eq head 'sort) (and (or held (= (length arguments) 2)) (funcall of (car arguments) (max 1 place))))
       ((assq head romacs-lint-fresh--copies) (and held (funcall of (argument romacs-lint-fresh--copies) place)))
       ((assq head romacs-lint-fresh--tails) (funcall of (argument romacs-lint-fresh--tails) (max 1 place)))
       ((eq head 'plist-put) (append (funcall of (car arguments) (max 1 place)) (and held (funcall of (nth 2 arguments) held))))
       ((assq head romacs-lint-fresh--parts)
        (append (funcall of (argument romacs-lint-fresh--parts) (+ place 2))
                ;; Or the default, or what is stored.
                (pcase head ('gethash (funcall of (nth 2 arguments) place)) ('puthash (funcall of (nth 1 arguments) place)))))
       ((memq head '(mapcar cl-mapcar seq-map)) (and held (romacs-lint-fresh--mapped arguments held of code)))
       ((memq head '(mapcan cl-mapcan)) (romacs-lint-fresh--mapped arguments (max 1 place) of code))
       (t (pcase (cons head arguments)
            (`(apply (function ,(and named (pred symbolp))) . ,rest)
             ;; `append' may give any of its arguments, when the last is nil.
             (romacs-lint-fresh--call (if (eq named 'append) 'nconc named)
                                      (append (butlast rest) `((car ,(car (last rest))))) place of code))
            (_ (romacs-lint-fresh--returned head arguments place of code))))))))

(defun romacs-lint-fresh--mapped (arguments place of code)
  "One step from what is at PLACE in a value that `mapcar' gets on ARGUMENTS.
OF and CODE are as in `romacs-lint-fresh--call'."
  (pcase arguments
    (`((function (lambda ,_ . ,body)) . ,_)
     (list (vector (car (last body)) (gethash (car arguments) (romacs-lint-fresh-code-scopes code)) place)))
    (`((function ,name) . ,lists)
     (romacs-lint-fresh--call name (mapcar (lambda (list) `(car ,list)) lists) place of code))
    (_ (list t))))

(defun romacs-lint-fresh--returned (name arguments place of code)
  "One step from what is at PLACE in the value of function NAME on ARGUMENTS.
A parameter of NAME comes from where OF says that its argument does.  CODE
is as in `romacs-lint-fresh-origins'."
  (pcase (funcall (romacs-lint-fresh-code-definition code) name)
    (`(,parameters . ,_)
     (mapcan (lambda (origin)
               (pcase origin
                 (`(,parameter . ,(and place (pred numberp)))
                  (if-let* ((at (cl-position parameter parameters))) (funcall of (nth at arguments) place) (list t)))
                 (_ (list origin))))
             (romacs-lint-fresh--result name place code)))
    (_ (list t))))

(defun romacs-lint-fresh--result (name place code)
  "The origins of what is at PLACE in what the function NAME of CODE returns."
  (let* ((key (cons name place)) (table (romacs-lint-fresh-code-returned code)) (known (gethash key table 'none))
         (open (romacs-lint-fresh-code-open code)))
    (cond
     ;; A function that returns its own value adds what is known of it so far.
     ((and (not (eq known 'none)) (or (equal key (car open)) (not (member key open)))) known)
     ((member key open) (list t))
     (t (pcase-let ((`(,_ ,scope . ,body) (funcall (romacs-lint-fresh-code-definition code) name)) (origins nil))
          (setf (romacs-lint-fresh-code-open code) (cons key open))
          (while (not (equal origins (gethash key table 'none)))
            (puthash key origins table)
            (setq origins (cl-union origins (romacs-lint-fresh-origins (car (last body)) scope place code) :test #'equal)))
          (setf (romacs-lint-fresh-code-open code) open)
          origins)))))

(provide 'romacs-lint-fresh)
;;; romacs-lint-fresh.el ends here
