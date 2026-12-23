;;; completion-native-tests.el --- Native completion contracts -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)

(ert-deftest completion-prefix-and-exact-results ()
  (should (equal (try-completion "al" '("alpha" "alpine" "beta")) "alp"))
  (should (eq (try-completion "alpha" '("alpha" "beta")) t))
  (should (equal (all-completions "al" '("alpha" "alpine" "beta"))
                 '("alpha" "alpine"))))

(ert-deftest completion-predicates-survive-collection ()
  (let ((calls nil))
    (should
     (equal (all-completions "a" '("ab" "ac")
                             (lambda (entry)
                               (garbage-collect)
                               (setq calls (cons entry calls))
                               t))
            '("ab" "ac")))
    (should (equal calls '("ac" "ab")))))

;;; completion-native-tests.el ends here
