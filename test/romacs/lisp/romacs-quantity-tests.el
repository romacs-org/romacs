;;; romacs-quantity-tests.el --- Ages, durations and counts -*- lexical-binding: t; -*-
(require 'ert)
(require 'romacs-quantity)

(ert-deftest romacs-quantity-an-age-is-one-whole-unit ()
  (let ((day 86400))
    (dolist (pair `((59 "now") (60 "1m") (3599.9 "59m") (3600 "1h") (,(1- day) "23h") (,day "1d")
                    (,(1- (* 14 day)) "13d") (,(* 14 day) "2w") (,(* 45 day) "6w") (,(* 60 day) "2mo")
                    (,(1- (* 365 day)) "12mo") (,(* 731 day) "2y") (-5 "now")))
      (should (equal (romacs-age 0 (car pair)) (cadr pair)))))
  (should (equal (romacs-age nil 10) "")))

(ert-deftest romacs-quantity-a-duration-is-its-two-largest-units ()
  (dolist (pair '((-3 "0s") (0.4 "0s") (59.6 "1m") (312 "5m12s") (3600 "1h") (3725 "1h02m")
                  (86400 "1d") (90061 "1d1h")))
    (should (equal (romacs-duration (car pair)) (cadr pair)))))

(ert-deftest romacs-quantity-one-is-singular ()
  (should (equal (mapcar (lambda (n) (romacs-counted n "file")) '(nil 0 1 2)) '("0 files" "0 files" "1 file" "2 files")))
  (should (equal (romacs-counted 2 "branch" "branches") "2 branches"))
  (should (equal (mapcar #'romacs-grouped '(0 999 1000 21034 1234567 -1234)) '("0" "999" "1,000" "21,034" "1,234,567" "-1,234")))
  (should (equal (romacs-counted 48210 "message") "48,210 messages")))

(provide 'romacs-quantity-tests)
;;; romacs-quantity-tests.el ends here
