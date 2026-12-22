;;; environment-tests.el --- Environment lookups  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'ert-x)

(ert-deftest environment-tests-a-visit-s-coding-outlasts-a-lookup ()
  "What a visit was decoded by stays, a hook reading the environment or not."
  (ert-with-temp-file file :suffix ".txt" :coding 'utf-8-dos :text "λ\nbody\n"
    (let* ((find-file-hook (list (lambda () (should (stringp (getenv "HOME"))))))
           (buffer (find-file-noselect file)))
      (unwind-protect (should (eq last-coding-system-used 'utf-8-dos))
        (kill-buffer buffer)))))

(provide 'environment-tests)
;;; environment-tests.el ends here
