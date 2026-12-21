;;; romacs-lint-loops-tests.el --- Draft lint inside standard loops  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The draft lint walks `dolist' and `dotimes' without expanding them.
;; Their scopes are held to the real expansion.  Malformed, redefined and
;; other loop macros stay opaque.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-lint)
(require 'romacs-lint-snippet)

(defun romacs-lint-loops-tests--symbols (rule code)
  "The symbols RULE reports in draft CODE."
  (cl-loop for item across (plist-get (romacs-lint-code code) :findings)
           when (equal (plist-get item :rule) rule) collect (plist-get item :symbol)))

(defun romacs-lint-loops-tests--free (form unexpanded)
  "Free variables in FORM, walked with the UNEXPANDED draft table or nil."
  (let ((romacs-lint--unexpanded unexpanded) names)
    (romacs-lint--walk form nil nil (make-hash-table :test #'eq)
                       (lambda (event) (when (eq (car event) 'free) (push (cadr event) names))))
    (nreverse names)))

(ert-deftest romacs-lint-loops-surplus-argument ()
  "A surplus argument is an error in the input, body and result."
  (dolist (head '("dolist" "dotimes"))
    (dolist (tail '("(x (car xs 1)) (ignore x)" "(x xs) (car x 1)" "(x xs (car xs 1)) (ignore x)"
                    "(x xs) (when x (dolist (y x) (car y 1)))"))
      (let ((code (format "(defun trial (xs) (%s %s))" head tail)))
        (ert-info (code)
          (should (equal (romacs-lint-loops-tests--symbols "arity" code) '("car")))
          (should-not (romacs-lint-loops-tests--symbols "unexpanded" code))))))
  (should-not (romacs-lint-loops-tests--symbols "arity" "(dolist (x xs) (car x))")))

(ert-deftest romacs-lint-loops-scope ()
  "Input, body and result see the variables the real expansion shows them."
  (pcase-dolist (`(,form . ,free)
                 '(((dolist (trial-x trial-x) trial-x) trial-x)
                   ((dolist (trial-x nil trial-x) trial-x) trial-x)
                   ((dolist (trial-x nil) trial-x))
                   ((dotimes (trial-x trial-x) trial-x) trial-x)
                   ((dotimes (trial-x 3 trial-x) trial-x))
                   ((dotimes (trial-x 3) trial-x trial-y) trial-y)))
    (ert-info ((prin1-to-string form))
      (should (equal (romacs-lint-loops-tests--free form (make-hash-table :test #'eq)) free))
      (should (equal (romacs-lint-loops-tests--free (romacs-lint--expand form) nil) free)))))

(ert-deftest romacs-lint-loops-guards ()
  "A guard covers a loop until its variable hides the guarded process."
  (cl-flet ((unsafe (loop) (romacs-lint-loops-tests--symbols
                            "process-buffer" (format "(when (process-buffer p) %s)" loop))))
    (should-not (unsafe "(dolist (x xs) (kill-buffer (process-buffer p)))"))
    (should (unsafe "(dolist (p xs) (kill-buffer (process-buffer p)))"))
    (should-not (unsafe "(dolist (p xs (kill-buffer (process-buffer p))) (ignore p))"))
    (should (unsafe "(dotimes (p 3 (kill-buffer (process-buffer p))) (ignore p))"))))

(ert-deftest romacs-lint-loops-opaque ()
  "Malformed and redefined loops, and other macros, are not judged inside."
  (pcase-dolist (`(,head . ,code)
                 '(("dolist" . "(dolist x (car x 1))")
                   ("dolist" . "(dolist (x) (car x 1))")
                   ("dolist" . "(dolist (x xs nil nil) (car x 1))")
                   ("dolist" . "(dolist (x . xs) (car x 1))")
                   ("dolist" . "(dolist (x xs . y) (car x 1))")
                   ("dolist" . "(dolist ((x) xs) (car x 1))")
                   ("dolist" . "(dolist (nil xs) (car xs 1))")
                   ("dotimes" . "(dotimes (:x 3) (car xs 1))")
                   ("dotimes" . "(dotimes (t 3) (car xs 1))")
                   ("dolist" . "(defmacro dolist (&rest body) nil) (dolist (x xs) (car x 1))")
                   ("dotimes" . "(defmacro dotimes (&rest body) nil) (dotimes (x 3) (car x 1))")
                   ("cl-dolist" . "(cl-dolist (x xs) (car x 1))")
                   ("pcase-dolist" . "(pcase-dolist (`(,x) xs) (car x 1))")))
    (ert-info (code)
      (should (member head (romacs-lint-loops-tests--symbols "unexpanded" code)))
      (should-not (romacs-lint-loops-tests--symbols "arity" code))
      (should-not (romacs-lint-loops-tests--symbols "malformed" code))))
  (should-not (romacs-lint-loops-tests--symbols "arity" "'(dolist (x xs) (car x 1))")))

(ert-deftest romacs-lint-loops-never-expands ()
  "Drafts are walked without running the loop macros."
  ;; The lint's own source expands on its first run.
  (romacs-lint-loops-tests--symbols "arity" "(dolist (x xs) (car x 1))")
  (cl-letf (((symbol-function 'macroexpand-all) (lambda (&rest _) (error "Expanded")))
            ((symbol-function 'macroexpand-1) (lambda (&rest _) (error "Expanded"))))
    (should (romacs-lint-loops-tests--symbols "arity" "(dolist (x xs) (car x 1))"))))

;;;; Redefinition and special variables

(ert-deftest romacs-lint-loops-aliased-macro ()
  "A loop aliased to a macro stays opaque, however the alias is spelled."
  (dolist (alias '("(defalias 'dolist #'skip)"
                   "(fset 'dolist (symbol-function 'skip))"
                   "(define-obsolete-function-alias 'dolist 'skip \"1\")"
                   "(defalias 'dolist #'hop) (defalias 'hop #'skip)"
                   "(defalias 'dolist (cons 'macro (lambda (&rest _) nil)))"
                   "(defalias 'dolist (make-skip))"
                   "(progn (defalias 'dolist #'skip))"))
    ;; The macro may follow its alias.
    (dolist (form (list (concat "(defmacro skip (&rest _) nil)" alias) (concat alias "(defmacro skip (&rest _) nil)")))
      (let ((code (concat form " (dolist (x xs) (car x 1))")))
        (ert-info (code)
          (should-not (romacs-lint-loops-tests--symbols "arity" code))
          (should (member "dolist" (romacs-lint-loops-tests--symbols "unexpanded" code)))))))
  ;; The macro may come from a context file.
  (should-not (cl-find "arity" (plist-get (romacs-lint-sources
                                           '((nil . "(defalias 'dolist #'skip) (dolist (x xs) (car x 1))"))
                                           '(("c.el" . "(defmacro skip (&rest _) nil)")))
                                          :findings)
                       :key (lambda (item) (plist-get item :rule)) :test #'equal)))

(ert-deftest romacs-lint-loops-aliased-function ()
  "An alias of a function keeps its target's arity.  Cycles end."
  (should (equal (romacs-lint-loops-tests--symbols
                  "arity" "(defun one (x) x) (defalias 'uno #'one) (uno 1 2)")
                 '("uno")))
  (should-not (romacs-lint-loops-tests--symbols
               "arity" "(defun one (x) x) (defalias 'uno #'one) (uno 1)"))
  (should-not (romacs-lint-loops-tests--symbols "arity" "(defalias 'a #'b) (defalias 'b #'a) (a 1 2)")))

(ert-deftest romacs-lint-loops-trusted-alias ()
  "The original-source checks of a trusted file respect the alias too."
  (cl-flet ((findings (&rest forms)
              (romacs-lint-modules-source-findings (mapcar (lambda (form) (cons 1 form)) forms))))
    (let ((loop '(dolist (x xs) (mapcar #'cons x))))
      (should (findings loop))
      (should-not (findings '(defmacro skip (&rest _) nil) '(defalias 'dolist #'skip) loop)))))

(ert-deftest romacs-lint-loops-accumulator ()
  "A `dotimes' result reads its own binding, not the one the body grew."
  (cl-flet ((hints (code) (romacs-lint-loops-tests--symbols "special-accumulator" code)))
    (should-not (hints "(dotimes (tab-width 3 tab-width) (setq tab-width (1+ tab-width)))"))
    (should-not (hints "(dolist (tab-width xs tab-width) (setq tab-width (1+ tab-width)))"))
    (should (hints "(dotimes (tab-width 3) (setq tab-width (1+ tab-width)) (print tab-width))"))))

(ert-deftest romacs-lint-loops-declared-special ()
  "A loop variable the draft declares special is machine state."
  (skip-unless (and (fboundp 'isolate-spawn) (fboundp 'romacs--subr-effect)))
  (cl-flet ((hints (declaration &optional cookie)
              (cl-loop for item across
                       (plist-get (romacs-lint-sources
                                   (list (cons "a.el" (concat ";;; a.el --- a  -*- lexical-binding: " (or cookie "t") " -*-\n" declaration
                                                              "(defun draft (xs) (dolist (draft-foo xs) (car draft-foo))"
                                                              " (while xs (setq xs (cdr xs))))"))))
                                  :findings)
                       when (equal (plist-get item :rule) "worker-candidate") collect (plist-get item :symbol))))
    (should (equal (hints "") '("draft")))
    (should-not (hints "" "nil"))
    (dolist (declaration '("(defvar draft-foo 8)" "(defvar draft-foo)" "(defconst draft-foo 8)"
                           "(defcustom draft-foo 8 \"D.\" :type 'integer)" "(defvar-local draft-foo 8)"))
      (ert-info (declaration) (should-not (hints declaration))))))

(provide 'romacs-lint-loops-tests)
;;; romacs-lint-loops-tests.el ends here
