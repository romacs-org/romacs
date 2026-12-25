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

;; The first two dropped every earlier log of a live agent, or cut them all.
(ert-deftest romacs-lint-loops-condition ()
  "A condition says what it covers, or the lint does."
  (cl-flet ((said (loop)
              (cl-loop for item across (plist-get (romacs-lint-code (format "(defun trial (xs) (ignore (pcase xs (_ %s))))" loop)) :findings)
                       when (equal (plist-get item :rule) "loop-condition")
                       collect (if (string-prefix-p "This `else'" (plist-get item :message)) 'else 'clause))))
    (dolist (loop '("(cl-loop for p in xs if (car p) when (> (cdr p) 0) collect (cons p 1) else collect p)"
                    "(cl-loop for p in xs when (car p) collect 1 and if (cdr p) collect p else collect 2)"
                    "(cl-loop for p in xs unless (car p) if (cdr p) do (ignore p) (ignore xs) else return p)"))
      (ert-info (loop) (should (equal (said loop) '(else)))))
    (dolist (loop '("(cl-loop for p in xs if (car p) for q = (cdr p) when q collect q else collect p)"
                    "(cl-loop for p in xs when (consp p) for q = (car p) for r = (cdr p) collect (list q r))"
                    "(cl-loop for p in xs unless p with q = 3 collect q)"))
      (ert-info (loop) (should (equal (said loop) '(clause)))))
    (dolist (loop '("(cl-loop for p in xs if (car p) when (cdr p) collect 1 end else collect p)"
                    "(cl-loop for p in xs if (car p) when (cdr p) collect 1 else collect 2 end)"
                    "(cl-loop for p in xs if (car p) if (cdr p) collect 1 else collect 2 else collect 3)"
                    "(cl-loop for p in xs if (car p) collect 1 else if (cdr p) collect 2 else collect 3)"
                    "(cl-loop for p in xs if (car p) collect p into a else collect p into b finally return (cons a b))"
                    "(cl-loop for p in xs for q = (cdr p) when q collect q)"
                    "(cl-loop for p in xs when (car p) while (cdr p) collect p)"
                    "(cl-loop for p in xs when (car p) collect p and do (ignore '(if a if b c else d)))"))
      (ert-info (loop) (should-not (said loop))))))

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

(ert-deftest romacs-lint-loops-alias ()
  "A replaced standard loop stays opaque, whatever its target."
  (dolist (alias '("(defmacro skip (&rest _) nil) (defalias 'dolist #'skip)"
                   "(fset 'dolist (symbol-function 'skip))"
                   "(autoload 'dolist \"skip\" nil nil 'macro)"
                   "(define-obsolete-function-alias 'dolist 'skip \"1\")"
                   "(progn (defalias #'dolist (make-skip)))"))
    (let ((code (concat alias " (dolist (x xs) (car x 1))")))
      (ert-info (code)
        (should-not (romacs-lint-loops-tests--symbols "arity" code))
        (should (member "dolist" (romacs-lint-loops-tests--symbols "unexpanded" code))))))
  (should-not (romacs-lint-loops-tests--symbols "arity" "(defalias 'dotimes #'skip) (dotimes (x 3) (car x 1))"))
  ;; Another alias leaves the standard loop alone.
  (should (romacs-lint-loops-tests--symbols "arity" "(defalias 'each #'dolist) (dolist (x xs) (car x 1))")))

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

(ert-deftest romacs-lint-loops-global-write ()
  "A worker cannot publish a global variable back to the main VM."
  (dolist (body '("(defvar draft-cache x)" "(defconst draft-cache x)" "(atom x)"))
    (let* ((code (format ";;; demo.el --- Test -*- lexical-binding: t -*-\n(defun draft-loop (xs)
  (while xs (dolist (x (car xs)) %s) (setq xs (cdr xs))))" body))
           (file (make-temp-file "draft-loop" nil ".el" code)))
      (unwind-protect
          (progn
            (should (eq (equal body "(atom x)")
                        (and (romacs-lint-loops-tests--symbols "worker-candidate" code) t)))
            (unless (equal body "(atom x)")
              (should-not (string-match-p "Worker candidate" (prin1-to-string (romacs-lint-files (list file)))))))
        (delete-file file)))))

(provide 'romacs-lint-loops-tests)
;;; romacs-lint-loops-tests.el ends here
