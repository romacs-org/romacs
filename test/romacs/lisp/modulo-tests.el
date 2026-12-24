;;; modulo-tests.el --- Arithmetic prerequisite for GNU kill-ring rotation -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)

(ert-deftest modulo-gnu-signs-and-numeric-types ()
  (should
   (equal (list (mod 5 3) (mod -5 3) (mod 5 -3) (mod -5 -3)
                (mod 5.5 3) (mod -5.5 3.0)
                (mod (* 123456789012345 1000000000000000) 97))
          '(2 1 -1 -2 2.5 0.5 55))))

(ert-deftest modulo-markers-and-errors ()
  (with-temp-buffer
    (insert "abc")
    (should (= (mod (copy-marker 3) 2) 1)))
  (should-error (mod 1 0) :type 'arith-error)
  (should-error (mod "bad" 2) :type 'wrong-type-argument))

;;; modulo-tests.el ends here
