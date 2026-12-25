;;; jit-lock-defer-tests.el --- Text whose fontification was put off -*- lexical-binding: t; -*-
;;; Commentary:
;; Redisplay marks text `defer' when it puts its fontification off.  Whoever
;; needs that text fontified gets it so.
;;; Code:
(require 'ert)
(require 'jit-lock)

(ert-deftest jit-lock-defer-fontify-now-does-all-of-it ()
  (with-temp-buffer
    (insert (make-string 100 ?x))
    (let (done)
      (setq-local jit-lock-functions (list (lambda (beg end) (push (cons beg end) done) nil)))
      (put-text-property 1 101 'fontified 'defer)
      (put-text-property 20 40 'fontified t)
      (put-text-property 60 80 'fontified nil)
      (jit-lock-fontify-now)
      (should (equal (nreverse done) '((1 . 20) (40 . 101))))
      (should-not (text-property-not-all 1 101 'fontified t)))))

(provide 'jit-lock-defer-tests)
;;; jit-lock-defer-tests.el ends here
