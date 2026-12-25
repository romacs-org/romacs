;;; org-copy-visible-tests.el --- Copy what a region shows  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org)

(ert-deftest org-copy-visible-ends-in-folded-text ()
  "A region that ends inside a fold copies what it shows, and returns."
  (with-temp-buffer
    (insert "* H\nbody one\nbody two\n* Next\n")
    (org-mode)
    (org-overview)
    (let ((next-change (symbol-function 'org-fold-next-visibility-change))
          (steps 0) kill-ring kill-ring-yank-pointer)
      ;; A loop that waits for nothing runs no timer: limit its steps.
      (cl-letf (((symbol-function 'org-fold-next-visibility-change)
                 (lambda (&rest args)
                   (when (> (cl-incf steps) 20) (error "Does not end"))
                   (apply next-change args))))
        (org-copy-visible 1 10)
        (should (equal (car kill-ring) "* H"))
        (org-copy-visible 6 10)
        (should (equal (car kill-ring) ""))
        (org-copy-visible (point-min) (point-max))
        (should (equal (car kill-ring) "* H\n* Next"))))))

(provide 'org-copy-visible-tests)
;;; org-copy-visible-tests.el ends here
