;;; syntax-ppss-steps-tests.el --- Small steps leave states behind -*- lexical-binding: t; -*-
;;; Code:
(require 'ert)
(require 'cl-lib)

(defun syntax-ppss-steps-tests--check (opener step)
  "Walk through lists after OPENER, STEP by STEP, then ask behind that."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert opener)
    (dotimes (_ 30000) (insert "(a \"b\") \n"))
    (cl-loop for pos from step to 250000 by step do (syntax-ppss pos))
    (let ((parse (symbol-function 'parse-partial-sexp)) (read 0) state)
      (cl-letf (((symbol-function 'parse-partial-sexp)
                 (lambda (from to &rest args)
                   (cl-incf read (- to from))
                   (apply parse from to args))))
        (setq state (syntax-ppss 150003)))
      (should (<= read (* 2 syntax-ppss-max-span)))
      (let ((whole (parse-partial-sexp 1 150003)))
        (dolist (i '(0 1 3 4 8 9))
          (should (equal (nth i state) (nth i whole))))))))

(ert-deftest syntax-ppss-steps-forward-serve-a-question-behind-them ()
  "A walk forward in small steps keeps states of the text it went past."
  (dolist (step '(6000 25000))
    (syntax-ppss-steps-tests--check "(" step) ; One list round it all.
    (syntax-ppss-steps-tests--check "" step))) ; Each list is at top level.

(provide 'syntax-ppss-steps-tests)
;;; syntax-ppss-steps-tests.el ends here
