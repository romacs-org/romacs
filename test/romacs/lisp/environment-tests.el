;;; environment-tests.el --- Environment lookups  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'ert-x)

(ert-deftest environment-tests-a-visit-s-coding-outlasts-a-lookup ()
  "What a visit was decoded by stays, a hook reading the environment or not."
  (ert-with-temp-file file :suffix ".txt" :coding 'utf-8-dos :text "λ\nbody\n"
    (with-environment-variables (("ROMACS_λ" "å"))
      (dolist (name (list "HOME" (string-to-multibyte "HOME") "ROMACS_λ"))
        (let* ((find-file-hook (list (lambda () (should (stringp (getenv name))))))
               (buffer (find-file-noselect file)))
          (unwind-protect
              (should (equal (cons name last-coding-system-used) (cons name 'utf-8-dos)))
            (kill-buffer buffer))))
      (should (equal (getenv "ROMACS_λ") "å")))))

(provide 'environment-tests)
;;; environment-tests.el ends here
