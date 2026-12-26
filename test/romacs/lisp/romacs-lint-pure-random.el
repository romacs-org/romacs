;;; romacs-lint-pure-random.el --- Random programs against the purity rule  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Does lisp/elisp/tools/romacs-lint-fresh.el miss a way to change a caller's
;; value?  Each program stores what it is given in lists and tables of its own
;; and then changes something it reaches through those.  One that changed its
;; argument when run has to be reported.  Run some hundred after a change of
;; that file:
;;
;;     HOST -Q --batch -l test/romacs/lisp/romacs-lint-pure-random.el \
;;         -f romacs-lint-pure-random-batch SEED COUNT
;;
;; prints each that was missed, and exits with 1 if one was.  That a program is
;; reported which changed nothing is no failure: a path not taken may.

;;; Code:

(require 'cl-lib)
(load (expand-file-name "romacs-lint-pure-tests" (file-name-directory load-file-name)) nil t)

(defconst romacs-lint-pure-random--forms
  '((PLACE (puthash KEY PLACE h) (puthash KEY (list 1 2) h) (gethash KEY h PLACE) (gethash KEY h) (car PLACE) (cdr PLACE)
           (cadr PLACE) (last PLACE) (or PLACE PLACE) (if (gethash 1 h) PLACE PLACE) (identity PLACE) (cons PLACE PLACE)
           (list PLACE PLACE) (append PLACE PLACE) (copy-sequence PLACE) (hash-table-values h) (seq-group-by #'identity PLACE)
           (plist-get PLACE 1) (assq 1 PLACE) (alist-get 1 PLACE) (let ((e PLACE)) INNER))
    (GIVEN x x (car x) (cdr x) (list x) (cons 1 x))
    (STORE (setcdr PLACE ITEM) (setcar PLACE ITEM) (nconc PLACE ITEM) (plist-put PLACE 1 ITEM) (setq VARIABLE ITEM)
           (push ITEM VARIABLE) (push ITEM (cdr PLACE)) (push ITEM (gethash KEY h)) (setf (alist-get 1 VARIABLE) ITEM)
           (setf (gethash 1 h) ITEM) (puthash KEY ITEM h) (puthash ITEM 1 h) (puthash 2 ITEM (puthash 1 (make-hash-table) h))
           (maphash (lambda (_ e) (setcdr INNER ITEM)) h) (dolist (e PLACE) (setcdr INNER ITEM)))
    (CHANGE (nreverse PLACE) (setcar PLACE 9) (setcdr PLACE 9) (nconc PLACE (list 9)) (dolist (e PLACE) (setcar INNER 9))
            (maphash (lambda (_ e) (nreverse INNER)) h) (maphash (lambda (e _) (setcar INNER 9)) h))
    (KEY 1 2) (VARIABLE l m))
  "What each word of a program stands for, one of these.")

(defun romacs-lint-pure-random--fill (form item depth &optional inner)
  "FORM with its words filled in at random, ITEM for what is stored.
INNER means that `e' is bound.  Only DEPTH more places are in a place."
  (pcase form
    ('ITEM item)
    ('INNER (romacs-lint-pure-random--fill 'PLACE item depth t))
    ((and 'PLACE (guard (or (<= depth 0) (= (random 3) 0)))) (seq-random-elt (if inner '(e l m) '(l m))))
    ((and (pred symbolp) (let `(,_ . ,choices) (assq form romacs-lint-pure-random--forms)))
     (romacs-lint-pure-random--fill (seq-random-elt choices) item (if (eq form 'PLACE) (1- depth) depth) inner))
    (`(,head . ,rest)
     (cons (romacs-lint-pure-random--fill head item depth inner) (romacs-lint-pure-random--fill rest item depth inner)))
    (_ form)))

(defun romacs-lint-pure-random--program ()
  "The body of a function of X, which stores and then changes something."
  (cl-flet ((fill (form item depth) (romacs-lint-pure-random--fill form item depth)))
    `(let* ((h (make-hash-table)) (l (list (list 1 2) (list 3))) (m (list 1 (list 2))))
       ,@(when (= (random 2) 0) (list (fill 'STORE (fill 'PLACE nil 1) 2)))
       ,(fill 'STORE (fill 'GIVEN nil 0) 2)
       ,@(when (= (random 2) 0) (list (fill 'STORE (fill 'PLACE nil 1) 2)))
       ,(fill 'CHANGE nil 3))))

;; A program may tie a list to itself, or a table's loop may feed the table.

(defun romacs-lint-pure-random--ending (list)
  "LIST, or an error where it has no end."
  (if (and (consp list) (not (proper-list-p list))) (signal 'circular-list nil) list))

(defun romacs-lint-pure-random--maphash (function table)
  "Call FUNCTION on what TABLE has now."
  (dolist (key (hash-table-keys table)) (funcall function key (gethash key table))))

(defmacro romacs-lint-pure-random--dolist (spec &rest body)
  "As `dolist' for SPEC and BODY, on the elements there are now."
  `(dolist (,(car spec) (copy-sequence (romacs-lint-pure-random--ending ,(cadr spec)))) ,@body))

(defconst romacs-lint-pure-random--safe
  (append '((maphash . romacs-lint-pure-random--maphash) (dolist . romacs-lint-pure-random--dolist))
          (cl-loop for name in '(nreverse nconc append copy-sequence last plist-put plist-get assq alist-get seq-group-by)
                   for safe = (intern (format "romacs-lint-pure-random--%s" name))
                   do (let ((name name))
                        (defalias safe (lambda (&rest arguments) (apply name (mapcar #'romacs-lint-pure-random--ending arguments)))))
                   collect (cons name safe)))
  "What to call for each function that might not end.")

(defun romacs-lint-pure-random--changes-p (program)
  "Whether PROGRAM, run, changes the value it is given."
  (let* ((given (list (list 1 2) (list 3 (list 4 5)) (list (list 6)) 1 (list 1 (list 7)))) (print-circle t)
         (before (prin1-to-string given)))
    (ignore-errors (funcall (eval `(lambda (x) ,(cl-sublis romacs-lint-pure-random--safe program)) t) given))
    (not (equal before (prin1-to-string given)))))

(defun romacs-lint-pure-random-run (seed count)
  "Judge and run COUNT programs that the string SEED gives; return those missed."
  (random seed)
  (let* ((programs (cl-loop repeat count collect (romacs-lint-pure-random--program)))
         (found (apply #'romacs-lint-pure-tests--core
                       (cl-loop for program in programs for i from 0 collect (format "(defun trial-%d (x) %S)" i program))))
         (reported (make-hash-table)))
    (dolist (text found)
      (when (string-match "in trial-\\([0-9]+\\): \\[purity-\\(?:argument\\|shared\\)" text)
        (puthash (string-to-number (match-string 1 text)) t reported)))
    (let ((changed (cl-loop for program in programs for i from 0
                            when (romacs-lint-pure-random--changes-p program) collect (cons i program))))
      (message "%d programs, %d reported, %d change what they are given" count (hash-table-count reported) (length changed))
      (cl-loop for (i . program) in changed unless (gethash i reported) collect program))))

(defun romacs-lint-pure-random-batch ()
  "Run the SEED and COUNT of the command line and exit."
  (let ((missed (romacs-lint-pure-random-run (pop command-line-args-left) (string-to-number (pop command-line-args-left)))))
    (dolist (program missed) (message "Missed: %S" program))
    (kill-emacs (if missed 1 0))))

(provide 'romacs-lint-pure-random)
;;; romacs-lint-pure-random.el ends here
