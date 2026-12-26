;;; romacs-lint-match.el --- Match groups read after another match  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Every match writes the one match data.  A parser that reads a group, calls
;; a helper that matches, and reads the next group gets a place in another
;; string:
;;
;;   (list (match-string 1 s) (clean (match-string 2 s)) (match-string 3 s))
;;
;; Follow the match data through each function, in the order its code runs.
;; Report a read when a group was read before the call, the callee matches on
;; every way through it, and nothing matched again since.  The first read says
;; that the match was in use, where a caller of a function whose job is to
;; match reads only after it, or asks it as a test and reads when it says yes.  Callees are followed on demand, through the
;; file's own definitions and the source of what the machine has loaded.
;;
;; Not seen: a callee that matches on some ways only or that catches a throw,
;; a second match written in the function itself, a second helper that matches
;; after the first (its match may be the one wanted), `funcall' and hooks, a
;; read inside a callee, a handler entered after the call, the way out of a
;; `catch', and a loop that is sure to run.  Silence is no proof.

;;; Code:

(require 'cl-lib)

(defconst romacs-lint-match--matchers
  '((string-match . 4) (posix-string-match . 4) (looking-at . 2) (posix-looking-at . 2)
    (re-search-forward) (re-search-backward) (search-forward) (search-backward)
    (search-forward-regexp) (search-backward-regexp) (looking-back))
  "Functions that match, and which argument keeps the match data.")

(defconst romacs-lint-match--readers
  '(match-string match-string-no-properties match-beginning match-end replace-match match-substitute-replacement)
  "Functions that read the match data.")

(defconst romacs-lint-match--exits
  '(throw signal error user-error cl--block-throw keyboard-quit top-level)
  "Functions that never return.")

(defconst romacs-lint-match--depth 12 "How many calls to follow into a callee.")

(defvar romacs-lint-match--own nil "The file's definitions: name to body.")
(defvar romacs-lint-match--files nil "Library file to the bodies it defines, by name.")
(defvar romacs-lint-match--known nil "Function to whether it always matches.")
(defvar romacs-lint-match--open nil "The functions being judged, innermost first.")
(defvar romacs-lint-match--cut nil "Functions whose answer rests on one not worked out.")

(defun romacs-lint-match--match-p (form)
  "Does the call FORM itself match and write the match data?"
  (when-let* ((matcher (assq (car form) romacs-lint-match--matchers)))
    (not (and (cdr matcher) (nth (cdr matcher) form)))))

(defun romacs-lint-match--signals-p (form)
  "Does the match FORM signal when it fails, as a search does unless told not to?"
  (and (string-search "search-" (symbol-name (car form))) (null (nth 3 form))))

(defun romacs-lint-match--restores-p (form)
  "Does FORM or a part of it set the match data back?
A part that keeps it around itself, as `save-match-data' does, says nothing of
the rest."
  (pcase form
    ((or (pred atom) `(quote . ,_)) nil)
    (`(set-match-data . ,_) t)
    (`(unwind-protect ,body . ,_)
     (and (not (romacs-lint-match--keeps-p form)) (romacs-lint-match--restores-p body)))
    (_ (let (found)
         (while (and (consp form) (not found))
           (setq found (romacs-lint-match--restores-p (pop form))))
         found))))

(defun romacs-lint-match--keeps-p (form)
  "Is FORM an `unwind-protect' whose cleanup sets the match data back?"
  (and (eq (car-safe form) 'unwind-protect) (cl-some #'romacs-lint-match--restores-p (cddr form))))

(defun romacs-lint-match--inhibits-p (binding)
  "Does BINDING keep the match data as it is from there on?"
  (pcase binding (`(inhibit-changing-match-data ,value) value)))

;;;; Callees

(defun romacs-lint-match--bodies (file)
  "The bodies of the functions library FILE defines at top level, by name."
  (let ((bodies (make-hash-table :test #'eq)))
    (with-temp-buffer
      (insert-file-contents file)
      (condition-case nil
          (while t
            (pcase (read (current-buffer))
              (`(,(or 'defun 'defsubst 'cl-defun) ,name ,_ . ,body) (puthash name body bodies))))
        (error nil)))
    bodies))

(defun romacs-lint-match--body (name)
  "The body of the function NAME: the file's own, or a loaded library's.
None for advised NAME, which may keep the match data around it."
  (unless (and (fboundp name) (fboundp 'advice--p) (advice--p (symbol-function name)))
    (or (gethash name romacs-lint-match--own)
        (when-let* ((file (and (functionp name) (not (subrp (symbol-function name)))
                               (symbol-file name 'defun)))
                    (file (if (string-suffix-p ".elc" file) (substring file 0 -1) file))
                    ((string-suffix-p ".el" file))
                    ((file-readable-p file)))
          (gethash name (with-memoization (gethash file romacs-lint-match--files)
                          (romacs-lint-match--bodies file)))))))

(defun romacs-lint-match--rest ()
  "Note that the answers of the open functions rest on one not worked out."
  (setq romacs-lint-match--cut (cl-union romacs-lint-match--open romacs-lint-match--cut)))

(defun romacs-lint-match--judge (name)
  "Judge whether calling NAME always matches, with NAME open."
  (let ((romacs-lint-match--open (cons name romacs-lint-match--open)))
    (when-let* ((body (romacs-lint-match--body name))
                (body (ignore-errors (macroexpand-all (macroexp-progn body))))
                ((not (romacs-lint-match--restores-p body))))
      (romacs-lint-match--always-p body))))

;; SMELL(impure-predicate): romacs-lint-match--known, a memo of the answers.
;; SMELL(impure-predicate): romacs-lint-match--cut, the memo's answers to take back.
(defun romacs-lint-match--always-call-p (name)
  "Does calling NAME, when it returns, always match?
A call to a function being judged is taken to: it returns only by a way that
does not call itself, which is judged too.  Answers that rest on that, or on a
call too deep to follow, are kept only while the outermost function is judged
and until one of them turns out no."
  (let ((known (gethash name romacs-lint-match--known 'none)))
    (cond
     ((not (eq known 'none)) known)
     ((memq name romacs-lint-match--open) (romacs-lint-match--rest) t)
     ((>= (length romacs-lint-match--open) romacs-lint-match--depth) (romacs-lint-match--rest) nil)
     (t (let ((always (romacs-lint-match--judge name)))
          (when (or (not always) (null romacs-lint-match--open))
            (dolist (cut romacs-lint-match--cut) (remhash cut romacs-lint-match--known))
            (unless romacs-lint-match--open (setq romacs-lint-match--cut nil)))
          (puthash name always romacs-lint-match--known))))))

(defun romacs-lint-match--always-cond-p (clauses)
  "Does a `cond' of CLAUSES, expanded, match whichever clause it takes?"
  (or (romacs-lint-match--always-p (caar clauses))
      ;; The first test does not: it was just asked, and is not again.
      (and (assq t clauses)
           (cl-some #'romacs-lint-match--always-p (cdar clauses))
           (cl-every (lambda (clause) (cl-some #'romacs-lint-match--always-p clause)) (cdr clauses)))))

(defun romacs-lint-match--always-p (form)
  "Does evaluating FORM, expanded, always match?"
  (cl-flet ((any (forms) (cl-some #'romacs-lint-match--always-p forms)))
    (pcase form
      ;; A `catch' may be left before the match, but not before its first test.
      (`(catch ,_ (,(or 'if 'and 'or 'while) ,test . ,_) . ,_) (any (list test)))
      ((or (pred atom) (pred romacs-lint-match--keeps-p) `(,(or 'quote 'function 'catch 'condition-case) . ,_)) nil)
      (`(if ,test ,then . ,else) (or (any (list test)) (and (any (list then)) (any else))))
      (`(cond . ,clauses) (romacs-lint-match--always-cond-p clauses))
      (`(,(or 'and 'or 'while) ,first . ,_) (any (list first)))
      (`(,(or 'let 'let*) ,bindings . ,body)
       (and (not (cl-some #'romacs-lint-match--inhibits-p bindings))
            (or (any (mapcar #'car-safe (mapcar #'cdr-safe bindings))) (any body))))
      (`((lambda ,_ . ,body) . ,arguments) (or (any arguments) (any body)))
      (`(,(and head (pred symbolp)) . ,arguments)
       (or (any arguments) (romacs-lint-match--match-p form)
           (and (not (special-form-p head)) (romacs-lint-match--always-call-p head)))))))

;;;; One function

;; What the match data is on the way through a function:
;;
;;   nil                 not known, or no match yet
;;   (held READ)         a match, and whether a group of it was read
;;   (lost CALLEE)       a match read before CALLEE matched again
;;   (own CALLEE)        the same, and CALLEE said yes: its match is wanted
;;   (either VAR T . F)  T when the variable VAR is true, else F
;;   gone                nothing runs here
;;
;; A form gives two of them, (T . F): after its value was true, and after nil.
;; A match that fails leaves the one before.  A callee that matches answers for
;; its own match when it says yes, so only its no loses the one before.

(defvar romacs-lint-match--report nil "Called with a callee and a reader for each finding.")
(defvar romacs-lint-match--done nil "Form to its results, an alist by state.")

(defun romacs-lint-match--join (one other)
  "What is known after a branch that left the match data ONE or OTHER."
  (pcase (cons one other)
    ((guard (equal one other)) one)
    ((or `(gone . ,known) `(,known . gone)) known)
    (`((held ,read) . (held ,also)) (list 'held (and read also)))
    (`((own ,_) . (own ,_)) one)
    (`((lost ,_) . (lost ,_)) one)
    ((or `((own ,callee) . (lost ,callee)) `((lost ,callee) . (own ,callee))) (list 'lost callee))))

(defun romacs-lint-match--both (state) "The results of a form that says nothing of STATE." (cons state state))

(defun romacs-lint-match--settle (state)
  "STATE without what a variable says of it."
  (pcase state (`(either ,_ ,true . ,false) (romacs-lint-match--join true false)) (_ state)))

(defun romacs-lint-match--after (form state)
  "The match data after FORM from STATE, whatever its value."
  (pcase-let ((`(,true . ,false) (romacs-lint-match--eval form state)))
    (romacs-lint-match--join true false)))

(defun romacs-lint-match--progn (forms state)
  "The results of FORMS from STATE."
  (while (cdr forms) (setq state (romacs-lint-match--after (pop forms) state)))
  (if forms (romacs-lint-match--eval (car forms) state) (cons 'gone state)))

(defun romacs-lint-match--merge (one other)
  "The results of two branches with the results ONE and OTHER."
  (cons (romacs-lint-match--join (car one) (car other)) (romacs-lint-match--join (cdr one) (cdr other))))

(defun romacs-lint-match--call (form state)
  "The results of the call FORM, its arguments evaluated, from STATE."
  (let ((head (car form)) (state (romacs-lint-match--settle state)))
    (cond ((eq state 'gone) '(gone . gone))
          ((memq head romacs-lint-match--exits) '(gone . gone))
          ((romacs-lint-match--match-p form)
           (cons (list 'held nil) (if (romacs-lint-match--signals-p form) 'gone state)))
          ((eq head 'set-match-data) '(nil . nil))
          ((memq head romacs-lint-match--readers)
           (pcase state
             (`(held ,_) (romacs-lint-match--both '(held t)))
             (`(own ,_) '(nil . nil))
             (`(lost ,callee) (funcall romacs-lint-match--report callee head) '(nil . nil))
             (_ (romacs-lint-match--both state))))
          ((or (member state '(nil (held nil))) (special-form-p head)
               (not (romacs-lint-match--always-call-p head)))
           (romacs-lint-match--both state))
          ;; What the callee leaves as a value is lost, unless another helper
          ;; matched before it: then its match may be the one wanted.
          (t (cons (list 'own head) (if (eq (car state) 'lost) state (list 'lost head)))))))

(defun romacs-lint-match--cond (clauses state)
  "The results of the `cond' CLAUSES from STATE."
  (let ((results '(gone . gone)))
    (pcase-dolist (`(,test . ,body) clauses)
      (pcase-let ((`(,true . ,false) (romacs-lint-match--eval test state)))
        (setq results (romacs-lint-match--merge results (if body (romacs-lint-match--progn body true) (cons true 'gone)))
              state false)))
    (romacs-lint-match--merge results (cons 'gone state))))

(defun romacs-lint-match--and (forms state)
  "The results of the `and' FORMS from STATE."
  (let ((true state) (false 'gone))
    (dolist (form forms (cons true false))
      (pcase-let ((`(,yes . ,no) (romacs-lint-match--eval form true)))
        (setq true yes false (romacs-lint-match--join false no))))))

(defun romacs-lint-match--while (test body state)
  "The results of a `while' of TEST and BODY from STATE.
A few rounds settle what is known: it only shrinks."
  (let ((rounds 4) (before 'none))
    (while (and (> rounds 0) (not (equal before state)))
      (setq before state rounds (1- rounds)
            state (romacs-lint-match--join
                   state (romacs-lint-match--after (cons 'progn body) (car (romacs-lint-match--eval test state))))))
    (cons 'gone (cdr (romacs-lint-match--eval test state)))))

(defun romacs-lint-match--let (sequential bindings body state)
  "The results of a `let' of BINDINGS and BODY from STATE.
SEQUENTIAL says that it is a `let*'."
  (let (inhibited)
    (dolist (binding bindings)
      (unless (and inhibited sequential)
        (when (consp binding)
          (pcase-let ((`(,true . ,false) (romacs-lint-match--eval (cadr binding) state)))
            (setq state (if (equal true false) true (cons 'either (cons (car binding) (cons true false)))))))
        (when (romacs-lint-match--inhibits-p binding) (setq inhibited t))))
    (if inhibited (romacs-lint-match--both state) (romacs-lint-match--progn body state))))

(defun romacs-lint-match--protect (body cleanup state)
  "The results of an `unwind-protect' of BODY and CLEANUP from STATE."
  (pcase-let ((`(,true . ,false) (romacs-lint-match--eval body state))
              (restores (cl-some #'romacs-lint-match--restores-p cleanup)))
    (cl-flet ((clean (after)
                (let ((then (romacs-lint-match--after (cons 'progn cleanup) after)))
                  (if (or (eq then 'gone) (not restores)) then state))))
      (cons (clean true) (clean false)))))

(defun romacs-lint-match--handle (body handlers state)
  "The results of a `condition-case' of BODY and HANDLERS from STATE."
  (let ((results (romacs-lint-match--eval body state)))
    (pcase-dolist (`(,_ . ,handler) handlers results)
      (setq results (romacs-lint-match--merge results (romacs-lint-match--progn handler state))))))

(defun romacs-lint-match--evaluate (form state)
  "The results of FORM, a list, from STATE."
  (pcase form
    (`(quote ,value) (if value (cons state 'gone) (cons 'gone state)))
    (`(function ,function)
     ;; Runs some other time, on some other match.
     (when (eq (car-safe function) 'lambda) (romacs-lint-match--progn (cddr function) nil))
     (cons state 'gone))
    (`(if ,test ,then . ,else)
     (pcase-let ((`(,true . ,false) (romacs-lint-match--eval test state)))
       (romacs-lint-match--merge (romacs-lint-match--eval then true) (romacs-lint-match--progn else false))))
    (`(cond . ,clauses) (romacs-lint-match--cond clauses state))
    (`(or . ,forms) (romacs-lint-match--cond (mapcar #'list forms) state))
    (`(and . ,forms) (romacs-lint-match--and forms state))
    (`(,(or 'not 'null) ,value)
     (pcase-let ((`(,true . ,false) (romacs-lint-match--eval value state))) (cons false true)))
    (`(progn . ,forms) (romacs-lint-match--progn forms state))
    ;; Its value is the last one assigned.
    (`(setq . ,pairs) (romacs-lint-match--progn (cl-loop for (_ value) on pairs by #'cddr collect value) state))
    (`(while ,test . ,body) (romacs-lint-match--while test body state))
    (`(unwind-protect ,body . ,cleanup) (romacs-lint-match--protect body cleanup state))
    (`(condition-case ,_ ,body . ,handlers) (romacs-lint-match--handle body handlers state))
    (`(catch ,_ . ,body)
     ;; A throw may arrive too, from any place in it.
     (let ((after (romacs-lint-match--progn body state)))
       (romacs-lint-match--both (if (equal after '(gone . gone)) nil (romacs-lint-match--join (car after) (cdr after))))))
    (`(,(and head (or 'let 'let*)) ,bindings . ,body)
     (romacs-lint-match--let (eq head 'let*) bindings body state))
    (`((lambda ,_ . ,body) . ,arguments)
     (romacs-lint-match--progn body (cdr (romacs-lint-match--progn (append arguments '(nil)) state))))
    (`(,(pred symbolp) . ,arguments)
     (dolist (argument arguments) (setq state (romacs-lint-match--after argument state)))
     (romacs-lint-match--call form state))
    (_ (romacs-lint-match--both state))))

(defun romacs-lint-match--eval (form state)
  "The results of FORM, expanded, from STATE, worked out once for each."
  (cond
   ((eq state 'gone) '(gone . gone))
   ((null form) (cons 'gone state))
   ((or (eq form t) (keywordp form)) (cons state 'gone))
   ((symbolp form)
    (pcase state
      (`(either ,(pred (eq form)) . ,results) results)
      (_ (romacs-lint-match--both state))))
   ((atom form) (cons state 'gone))
   (t (let ((done (gethash form romacs-lint-match--done)))
        (cdr (or (assoc state done)
                 (let ((results (romacs-lint-match--evaluate form state)))
                   (push (cons state results) (gethash form romacs-lint-match--done))
                   (assoc state (gethash form romacs-lint-match--done)))))))))

;;;; A file

(defun romacs-lint-match--definitions (forms)
  "Index the bodies of the functions FORMS, each (LINE . FORM), define."
  (let ((own (make-hash-table :test #'eq)))
    (pcase-dolist (`(,_ . ,form) forms own)
      (pcase form
        (`(,(or 'defun 'cl-defun 'defsubst) ,name ,_ . ,body) (puthash name body own))))))

(defun romacs-lint-match-findings (forms)
  "Report reads of lost match data in FORMS, each (LINE . FORM).
Each finding is (LINE LEVEL TEXT)."
  (let ((romacs-lint-match--own (romacs-lint-match--definitions forms))
        (romacs-lint-match--files (make-hash-table :test #'equal))
        (romacs-lint-match--known (make-hash-table :test #'eq))
        romacs-lint-match--open romacs-lint-match--cut
        findings)
    (pcase-dolist (`(,line . ,form) forms)
      (let ((romacs-lint-match--done (make-hash-table :test #'eq))
            (romacs-lint-match--report
             (lambda (callee reader)
               (cl-pushnew
                (list line 'hint
                      (format "[match-data] %s`%s' matches again, so `%s' after it reads that match; fix: read every group before the call, or put the call in `save-match-data'"
                              (if (symbolp (car-safe (cdr-safe form))) (format "in %s: " (cadr form)) "")
                              callee reader))
                findings :test #'equal))))
        ;; A form that does not expand is reported where calls are judged.
        (ignore-errors (romacs-lint-match--eval (macroexpand-all form) nil))))
    (nreverse findings)))

(provide 'romacs-lint-match)
;;; romacs-lint-match.el ends here
