;;; romacs-lint-restore.el --- Flags an early exit leaves set  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A function raises a flag, works and lowers it:
;;
;;   (setq my-jumping t) (find-file name) (setq my-jumping nil)
;;
;; An error or C-g in the work leaves the flag up, for the session.  Report the
;; first assignment when a later one in the same body puts back another
;; constant, or the value saved before, and what runs between can fail.  A
;; variable the function binds is its own, and a flag set to its default first
;; is one a function raises for its caller.
;;
;; Not seen: assignments in different branches or bodies, a value that is worked
;; out, `set', `setf', and a flag lowered by another function.  Silence is no
;; proof.

;;; Code:

(require 'cl-lib)

(defconst romacs-lint-restore--harmless
  '(and catch cond condition-case function if lambda let let* or prog1 progn quote save-current-buffer save-excursion save-restriction
    setq while unwind-protect cons list set-marker message add-hook remove-hook run-at-time run-with-timer
    run-with-idle-timer cancel-timer force-mode-line-update make-local-variable set-buffer-modified-p)
  "Heads that do not fail by themselves, beside functions without effects.")

(defconst romacs-lint-restore--per-command '(this-command real-this-command last-command deactivate-mark)
  "Variables the command loop sets again for every command.")

(defvar romacs-lint-restore--special nil "The file's own dynamic variables.")
(defvar romacs-lint-restore--bound nil "Variables bound around the form walked.")
(defvar romacs-lint-restore--saved nil "Pairs (LOCAL . VARIABLE) whose value LOCAL holds.")
(defvar romacs-lint-restore--report nil "Called with a variable and what may fail for each finding.")

(defun romacs-lint-restore--constant-p (form)
  "Is FORM a constant?"
  (or (memq form '(t nil)) (keywordp form) (eq (car-safe form) 'quote) (and (atom form) (not (symbolp form)))))

(defun romacs-lint-restore--sets (form)
  "The assignments (VARIABLE . VALUE) FORM makes when it is a `setq'."
  (and (eq (car-safe form) 'setq) (cl-loop for (variable value) on (cdr form) by #'cddr collect (cons variable value))))

(defun romacs-lint-restore--parts (form)
  "The forms FORM evaluates itself."
  (pcase form
    ((or (pred atom) `(quote . ,_) `(function . ,_)) nil)
    (`(,(or 'let 'let*) ,bindings . ,body) (append (mapcar #'car-safe (mapcar #'cdr-safe bindings)) body))
    (`(cond . ,clauses) (apply #'append clauses))
    (`(condition-case ,_ ,body . ,handlers) (cons body (apply #'append (mapcar #'cdr handlers))))
    ((pred proper-list-p) (cdr form))))

(defun romacs-lint-restore--find (test form)
  "The first non-nil answer of TEST to FORM or a form in it that runs with it."
  (and (consp form)
       (or (funcall test form)
           (cl-some (lambda (part) (romacs-lint-restore--find test part)) (romacs-lint-restore--parts form)))))

(defun romacs-lint-restore--set-in (forms)
  "The variables FORMS assign."
  (let (variables)
    (dolist (form forms variables)
      (romacs-lint-restore--find
       (lambda (part) (setq variables (append (mapcar #'car (romacs-lint-restore--sets part)) variables)) nil) form))))

(defun romacs-lint-restore--may-fail (form)
  "The function in FORM that may exit early, or nil."
  (romacs-lint-restore--find
   (lambda (call)
     (let ((head (car call)))
       (and (symbolp head) (fboundp head) (proper-list-p call)
            (not (memq head romacs-lint-restore--harmless))
            (not (function-get head 'side-effect-free))
            head)))
   form))

(defun romacs-lint-restore--flag-p (variable value)
  "Is setting VARIABLE to constant VALUE raising a flag that outlives the call?
For `buffer-read-only' that is opening the buffer."
  (and (not (memq variable romacs-lint-restore--bound))
       (not (memq variable romacs-lint-restore--per-command))
       (or (special-variable-p variable) (gethash variable romacs-lint-restore--special))
       (if (eq variable 'buffer-read-only)
           (null value)
         (or (not (default-boundp variable))
             (not (equal (default-value variable) (if (consp value) (cadr value) value)))))))

(defun romacs-lint-restore--back-p (variable first later)
  "Does assigning LATER to VARIABLE undo its assignment of the constant FIRST?"
  (and (not (equal first later))
       (or (romacs-lint-restore--constant-p later) (eq variable (cdr (assq later romacs-lint-restore--saved))))))

(defun romacs-lint-restore--follow (variable value rest)
  "Report VARIABLE, just set to VALUE, when REST of the body may leave it so."
  (let (risk)
    (while rest
      (let* ((form (pop rest)) (set (assq variable (romacs-lint-restore--sets form))))
        (cond
         (set (when (and risk (romacs-lint-restore--back-p variable value (cdr set)))
                (funcall romacs-lint-restore--report variable risk))
              (setq rest nil))
         ;; Set on some way through the work: what holds after is not known.
         ((romacs-lint-restore--find (lambda (part) (assq variable (romacs-lint-restore--sets part))) form)
          (setq rest nil))
         (t (setq risk (or risk (romacs-lint-restore--may-fail form)))))))))

(defun romacs-lint-restore--splice (forms)
  "FORMS with the bodies of every `progn' among them in its place."
  (cl-loop for form in forms
           append (if (eq (car-safe form) 'progn) (romacs-lint-restore--splice (cdr form)) (list form))))

(defun romacs-lint-restore--body (forms)
  "Check FORMS, run one after the other."
  (let ((forms (romacs-lint-restore--splice forms))
        (romacs-lint-restore--saved romacs-lint-restore--saved))
    (while forms
      (let ((form (pop forms)))
        (romacs-lint-restore--walk form)
        (pcase-dolist (`(,variable . ,value) (romacs-lint-restore--sets form))
          (cond ((romacs-lint-restore--constant-p value)
                 (when (romacs-lint-restore--flag-p variable value)
                   (romacs-lint-restore--follow variable value forms)))
                ((symbolp value) (push (cons variable value) romacs-lint-restore--saved))))))))

(defun romacs-lint-restore--walk (form)
  "Check the bodies in FORM, expanded."
  (pcase form
    ((or (pred atom) `(quote . ,_)) nil)
    (`(function (lambda ,arguments . ,body))
     (let ((romacs-lint-restore--bound (append arguments romacs-lint-restore--bound))) (romacs-lint-restore--body body)))
    (`(,(or 'let 'let*) ,bindings . ,body)
     (let ((pairs (cl-remove-if-not #'consp bindings)) (romacs-lint-restore--bound romacs-lint-restore--bound))
       (dolist (binding bindings)
         (romacs-lint-restore--walk (car-safe (cdr-safe binding)))
         (when (eq (car form) 'let*) (push (or (car-safe binding) binding) romacs-lint-restore--bound)))
       (let ((romacs-lint-restore--bound (append (mapcar (lambda (binding) (or (car-safe binding) binding)) bindings)
                                                 romacs-lint-restore--bound))
             (romacs-lint-restore--saved
              (append (cl-loop for (local value) in pairs
                               when (and value (symbolp value)) collect (cons local value))
                      romacs-lint-restore--saved)))
         (romacs-lint-restore--body body))))
    (`(cond . ,clauses) (mapc #'romacs-lint-restore--body clauses))
    (`(condition-case ,_ ,body . ,handlers)
     (romacs-lint-restore--walk body)
     (dolist (handler handlers) (romacs-lint-restore--body (cdr handler))))
    (`(if ,test ,then . ,else)
     (romacs-lint-restore--walk test) (romacs-lint-restore--walk then) (romacs-lint-restore--body else))
    (`(,(or 'progn 'save-excursion 'save-current-buffer 'save-restriction) . ,body) (romacs-lint-restore--body body))
    (`(unwind-protect ,body . ,cleanup)
     ;; The cleanup puts back what it assigns.
     (let ((romacs-lint-restore--bound (append (romacs-lint-restore--set-in cleanup) romacs-lint-restore--bound)))
       (romacs-lint-restore--walk body))
     (romacs-lint-restore--body cleanup))
    (`(,(or 'while 'catch) ,first . ,body)
     (romacs-lint-restore--walk first) (romacs-lint-restore--body body))
    ((pred proper-list-p) (mapc #'romacs-lint-restore--walk form))))

(defun romacs-lint-restore-findings (forms special)
  "Report flags FORMS, each (LINE . FORM), may leave set by an early exit.
SPECIAL has the dynamic variables of the file.  Each finding is
\(LINE LEVEL TEXT)."
  (let ((romacs-lint-restore--special special) findings)
    (pcase-dolist (`(,line . ,form) forms)
      (pcase form
        (`(,(or 'defun 'cl-defun 'defsubst) ,name ,arguments . ,body)
         (let ((romacs-lint-restore--bound (flatten-tree arguments))
               (romacs-lint-restore--saved nil)
               (romacs-lint-restore--report
                (lambda (variable risk)
                  (cl-pushnew
                   (list line 'hint
                         (format "[early-exit] in %s: an error or C-g in `%s' %s"
                                 name risk
                                 (if (eq variable 'buffer-read-only)
                                     "leaves the buffer writable; fix: make it read-only first, then bind `buffer-read-only' to nil with `let' around the edits"
                                   (format "leaves `%s' changed; fix: put it back in the cleanup of an `unwind-protect'" variable))))
                   findings :test #'equal))))
           ;; A form that does not expand is reported where calls are judged.
           (ignore-errors (romacs-lint-restore--body (mapcar #'macroexpand-all body)))))))
    (nreverse findings)))

(provide 'romacs-lint-restore)
;;; romacs-lint-restore.el ends here
