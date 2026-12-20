;;; romacs-lint-snippet-tests.el --- Check agent drafts without running them -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'romacs-lint-snippet)

(defun romacs-lint-snippet-tests--rules (code)
  "Return the rule names reported for CODE."
  (mapcar (lambda (item) (plist-get item :rule))
          (plist-get (romacs-lint-code code) :findings)))

(ert-deftest romacs-lint-snippet-calls ()
  (let ((items (plist-get (romacs-lint-code "; draft\n(car)\n(buffer-read-only)") :findings)))
    (should (equal (plist-get (aref items 0) :rule) "arity"))
    (should (= (plist-get (aref items 0) :line) 2))
    (should (equal (plist-get (aref items 1) :rule) "variable-as-function")))
  (should (equal (romacs-lint-snippet-tests--rules "(romacs-lint-no-such-call)") '("undefined")))
  (should-not (romacs-lint-snippet-tests--rules
               "(if (fboundp 'romacs-lint-no-such-call) (romacs-lint-no-such-call))"))
  (should-not (romacs-lint-snippet-tests--rules "'((car) (romacs-lint-no-such-call))"))
  (should (equal (romacs-lint-snippet-tests--rules
                  "(draft 1) (defun draft (a b) (+ a b))") '("arity"))))

(ert-deftest romacs-lint-snippet-repair ()
  (let* ((print-level 1) (print-length 1)
         (report (romacs-lint-code "(romacs-lint-code)\n; comment\n(car"))
         (items (plist-get report :findings)))
    (should (equal "read" (plist-get (aref items 0) :rule)))
    (should (= 3 (plist-get (aref items 0) :line)))
    (should (string-search "(romacs-lint-code code)" (plist-get (aref items 1) :message)))))

(ert-deftest romacs-lint-snippet-owner ()
  (let* ((name 'romacs-lint-snippet-tests--owner)
         (old (get name 'romacs-lint-hint))
         (code "(romacs-lint-snippet-tests--owner 1)"))
    (cl-letf (((symbol-function name) #'identity))
      (unwind-protect
          (progn
            (should-not (romacs-lint-snippet-tests--rules code))
            (put name 'romacs-lint-hint "Use the native index")
            (should (equal (romacs-lint-snippet-tests--rules code) '("owner-hint")))
            (should (string-match-p "native index" (json-serialize (romacs-lint-code code))))
            (should-not (romacs-lint-snippet-tests--rules
                         (concat "(defun romacs-lint-snippet-tests--owner (x) x)" code))))
        (put name 'romacs-lint-hint old)))))

(defvar romacs-lint-snippet-tests--ran nil)
(defmacro romacs-lint-snippet-tests--macro ()
  (setq romacs-lint-snippet-tests--ran t))

(ert-deftest romacs-lint-snippet-no-execution ()
  (let ((romacs-lint-snippet-tests--ran nil))
    (should (equal (romacs-lint-snippet-tests--rules
                    "(setq romacs-lint-snippet-tests--ran t)
                     (defun romacs-lint-never-defined () nil)
                     (romacs-lint-snippet-tests--macro)") '("unexpanded")))
    (should-not romacs-lint-snippet-tests--ran)
    (should-not (fboundp 'romacs-lint-never-defined))))

(ert-deftest romacs-lint-snippet-worker ()
  (let ((body "(or (stringp x) (symbolp x) (floatp x) (integerp x)
                  (and (consp x) (eq (car x) (cdr x))))"))
    (should (equal (romacs-lint-snippet-tests--rules
                    (concat "(defun draft (x) " body ")")) '("worker-candidate")))
    (dolist (state '("fill-column" "(current-buffer)" "(when x (point))"))
      (should-not (member "worker-candidate" (romacs-lint-snippet-tests--rules
                                             (concat "(defun draft (x) " state " " body ")")))))))

(ert-deftest romacs-lint-snippet-data ()
  (dolist (code '("(alist-get 'a '((a . 1)))" "(let ((x '(1 . 2))) (car x))"
                  "; #1\n(+ #16rff 1)" "\"#42\""))
    (should-not (romacs-lint-snippet-tests--rules code)))
  (should (equal (romacs-lint-snippet-tests--rules "(lambda (x) (car))") '("arity")))
  (should (equal (romacs-lint-snippet-tests--rules
                  "(defun draft (x) (declare (indent 1)) (car))") '("arity"))))

(ert-deftest romacs-lint-snippet-malformed ()
  (dolist (code '("(defun . 1)" "(defun draft . 1)" "(defun draft (x) . 1) (draft)"))
    (should-error (romacs-lint-code code) :type 'user-error))
  (dolist (code '("(setq 1 2)" "(let ((1 2)) 3)" "(let* ((1 2)) 3)" "#'(lambda (1) 2)"))
    (should (equal (romacs-lint-snippet-tests--rules (concat code " (car)"))
                   '("malformed" "arity")))))

(ert-deftest romacs-lint-snippet-limits ()
  (should-error (romacs-lint-code (make-string 3000 ?λ)) :type 'user-error)
  (should-error (romacs-lint-code "#1=(x . #1#)") :type 'user-error)
  (should (equal (romacs-lint-snippet-tests--rules "(car") '("read")))
  (should (eq t (plist-get (romacs-lint-code (apply #'concat (make-list 80 "(car)"))) :truncated))))

(provide 'romacs-lint-snippet-tests)
;;; romacs-lint-snippet-tests.el ends here
