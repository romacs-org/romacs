;;; romacs-lint-definition-tests.el --- Check unexpanded bodies -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'romacs-lint-snippet)

(ert-deftest romacs-lint-definition-command-collision ()
  (romacs-lint-code "(cl-defstruct (example (:conc-name . 1)) field) (cl-defstruct . 1) (cl-defstruct (example . 1) field)")
  (require 'vc)
  (dolist (code '("(cl-defstruct vc-change root backend)"
                  "(cl-defstruct (vc-change (:conc-name)) backend)"
                  "(cl-defstruct (example (:conc-name vc-change-)) backend)"))
    (let ((items (plist-get (romacs-lint-code code) :findings)))
      (should (cl-find-if (lambda (item)
                            (and (equal (plist-get item :rule) "accessor-command")
                                 (equal (plist-get item :symbol) "vc-change-backend")))
                          items))))
  (should-not (cl-find "accessor-command"
                       (plist-get (romacs-lint-code "(cl-defstruct vc-change backend-name)") :findings)
                       :key (lambda (item) (plist-get item :rule)) :test #'equal)))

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
