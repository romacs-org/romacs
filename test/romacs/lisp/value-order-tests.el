;;; value-order-tests.el --- GNU standard value ordering -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)

(ert-deftest value-order-default-sort-uses-standard-comparison ()
  (should
   (equal (condition-case err
              (sort (list "b" "a"))
            (error err))
          '("a" "b"))))

(ert-deftest value-order-default-sort-handles-nested-values ()
  (should
   (equal (sort (list '(1 b) '(1 a) nil))
          '(nil (1 a) (1 b)))))

(ert-deftest value-order-default-sort-preserves-type-errors ()
  (should
   (equal (condition-case err
              (sort (list "b" 'x))
            (error err))
          '(type-mismatch x "b"))))

;;; value-order-tests.el ends here
