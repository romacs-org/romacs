;;; comp-common-length-type-tests.el --- Type specs for length comparisons -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'comp-common)
(require 'help-fns)

(ert-deftest comp-common-length-comparison-type-specs ()
  "`comp-function-type-spec' declares `t' and `integer' for `length<', `length=', and `length>'."
  (should (eq (car (cadr (car (comp-function-type-spec 'length)))) t))
  (dolist (fn '(length< length= length>))
    (should (equal (comp-function-type-spec fn)
                   '((function (t integer) boolean) . declared)))))

(ert-deftest comp-common-length-comparison-help-fns-display ()
  "`help-fns' displays the declared type for `length<', `length=', and `length>'."
  (dolist (fn '(length< length= length>))
    (with-temp-buffer
      (let ((standard-output (current-buffer))
            (help-display-function-type t))
        (describe-function-1 fn))
      (should (string-match-p
               "Declared type: (function (t integer) boolean)"
               (buffer-string))))))

(provide 'comp-common-length-type-tests)
;;; comp-common-length-type-tests.el ends here
