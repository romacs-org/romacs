;;; warm-restart-launch-tests.el --- Relaunch and checkpoint identity  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-checkpoint)

(ert-deftest warm-restart-launch-uses-the-guis-repeatable-options ()
  (let ((process-environment (copy-sequence process-environment))
        (romacs-restart-command nil)
        (romacs--restart-flags '("--loadup" "--geometry" "900x640" "-Q")))
    (setenv "ROMACS_RESTART_COMMAND" nil)
    (should (equal (cdr (car (romacs-restart--command))) romacs--restart-flags))
    (let ((romacs-restart-command '("/tmp/other" "--live")))
      (should (equal (romacs-restart--command) '(("/tmp/other" "--live") . t))))))

(ert-deftest warm-restart-launch-darwin-checkpoint-owner ()
  (let ((system-type 'darwin))
    (cl-letf (((symbol-function 'process-attributes)
               (lambda (pid) (when (= pid 123) '((state . "S") (start 123456789000 . 1000000000)))))
              ((symbol-function 'list-system-processes) (lambda () '(1 123))))
      (should (equal (romacs-checkpoint--proc-start 123) "123456789"))
      (should (plist-get (romacs-checkpoint--proc-info 1) :alive))
      (should-not (plist-get (romacs-checkpoint--proc-info 456) :alive)))))

;;; warm-restart-launch-tests.el ends here
