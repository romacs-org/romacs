;;; outline-navigation-tests.el --- Navigation over folded headings  -*- lexical-binding: t -*-

(require 'ert)
(require 'outline)
(require 'cl-lib)

(ert-deftest outline-navigation-skips-folded-descendants ()
  (with-temp-buffer
    (outline-mode)
    (insert "* Left\n")
    (dotimes (_ 100) (insert "** Hidden\n"))
    (let ((right (point)) (checks 0)
          (property (symbol-function 'get-char-property)))
      (insert "* Right\n* Last\n")
      (goto-char (point-min))
      (outline-hide-subtree)
      (cl-letf (((symbol-function 'get-char-property)
                 (lambda (pos prop &optional object)
                   (when (eq prop 'invisible) (cl-incf checks))
                   (funcall property pos prop object))))
        (outline-next-visible-heading 1)
        (should (= (point) right))
        (outline-previous-visible-heading 1)
        (should (bobp))
        (should (< checks 20)))
      (outline-next-visible-heading 2)
      (should (looking-at "\\* Last"))
      (outline-previous-visible-heading 2)
      (should (bobp)))))

(ert-deftest outline-navigation-fold-to-narrowed-edges ()
  (with-temp-buffer
    (outline-mode)
    (insert "* A\n** B\n*** C\ntext\n* D\n** E")
    (narrow-to-region 3 26)
    (overlay-put (make-overlay (point-min) (point-max)) 'invisible 'outline)
    (goto-char 15)
    (should-not (outline-previous-visible-heading 1))
    (should (bobp))
    (goto-char 15)
    (should (equal (outline-next-visible-heading 1) 0))
    (should (= (point) 25))))

(ert-deftest outline-navigation-narrowed-to-start-of-hidden-line ()
  (with-temp-buffer
    (outline-mode)
    (insert "* A\n** B\n** C\n* D\n")
    (goto-char (point-min))
    (outline-hide-subtree)
    (narrow-to-region (point-min) 10)
    (should-not (outline-next-visible-heading 1))
    (should (eobp))))

;;; outline-navigation-tests.el ends here
