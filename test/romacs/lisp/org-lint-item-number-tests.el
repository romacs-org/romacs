;;; org-lint-item-number-tests.el --- Org list numbering  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'org)
(require 'org-lint)

(ert-deftest org-lint-item-number-shared-structures ()
  "Number each ordered structure once per check, including its nested lists."
  (dolist (native '(t nil))
    (let ((org-romacs-native-engine native)
          (org-list-allow-alphabetical (not native)))
      (with-temp-buffer
        (org-mode)
        (insert "1. first\n4. wrong\n   - child\n   5. mixed\n2. [@7] reset\n9. next\n\nText\n\n"
                (if native "1) one\n4) two\n" "a) one\nD) two\n")
                "\nText\n\n- skip\n- skip\n")
        (let* ((ast (org-element-parse-buffer))
               (number (symbol-function 'org-list-item-numbers))
               (warning "Bullet counter \"%s\" is not the same with item position %d.  Consider adding manual [@%d] counter.")
               (expected (list (list 10 (format warning "4. " 2 4))
                               (list 30 (format warning "5. " 2 5))
                               (list 56 (format warning "9. " 8 9))
                               (list 78 (format warning (if native "4) " "D) ") 2 4)))))
          (dotimes (_ 2)
            (let (built)
              (cl-letf (((symbol-function 'org-list-item-numbers)
                         (lambda (structure)
                           (push structure built)
                           (funcall number structure))))
                (should (equal (org-lint-item-number ast) expected)))
              (should (= (length built) 2))
              (should-not (eq (car built) (cadr built))))))))))

;;; org-lint-item-number-tests.el ends here
