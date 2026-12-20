;;; romacs-lint-definition-tests.el --- Check unexpanded bodies -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'romacs-lint-snippet)

(ert-deftest romacs-lint-definition-bodies ()
  (dolist (code '("(cl-defgeneric seq-length (sequence) \"doc\" (length))"
                  "(cl-defgeneric f (x) (:method :after ((x (eql foo))) (length)))"
                  "(cl-defmethod f \"extra\" :around ((x list)) (length))"
                  "(cl-defun f (&key (x 1)) (length))"
                  "(defsubst f () (length))"))
    (let ((items (plist-get (romacs-lint-code code) :findings)))
      (should (equal (mapcar (lambda (item) (plist-get item :rule)) items) '("arity"))))))

(ert-deftest romacs-lint-definition-data ()
  (should-not
   (append (plist-get (romacs-lint-code
                       "(cl-defgeneric f (length)
                          (declare (indent 1))
                          (:argument-precedence-order length)
                          (:method ((length (eql foo))) (length length))
                          (length length))
                        (cl-defmethod f :after ((length list)) '(length))
                        (cl-defun f (&optional (length nil)) (length length))")
                      :findings) nil)))

(provide 'romacs-lint-definition-tests)
;;; romacs-lint-definition-tests.el ends here
