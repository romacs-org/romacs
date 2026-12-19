;;; lisp-indent-specform-tests.el --- Special form indentation  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'lisp-mode)

(ert-deftest lisp-indent-specform-body-boundary ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (let ((lisp-body-indent 2))
      (dolist (case '(("(progn\n" 0 2)
                      ("(progn x\n" 0 7)
                      ("(if x\n" 2 (4 1))
                      ("(if x y\n" 2 2)
                      ("(if x y ; comment\n  (f)\n" 2 7)))
        (erase-buffer)
        (insert (car case))
        (let ((at (point)))
          (should (equal (lisp-indent-specform (cadr case) (lisp-ppss at) at 7)
                         (nth 2 case))))))))

(ert-deftest lisp-indent-line-skips-prior-let-body ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(let ((x 1))\n")
    (dotimes (_ 100) (insert "  (f x)\n"))
    (insert "(g x))")
    (beginning-of-line)
    (let ((moves 0) (forward (symbol-function 'forward-sexp)))
      (cl-letf (((symbol-function 'forward-sexp)
                 (lambda (&optional n)
                   (cl-incf moves)
                   (funcall forward n))))
        (lisp-indent-line))
      (should (= (current-indentation) 2))
      (should (< moves 20)))))

;;; lisp-indent-specform-tests.el ends here
