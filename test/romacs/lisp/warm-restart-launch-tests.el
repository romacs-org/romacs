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

;; The restore has said "Session restored" by then.
(ert-deftest warm-restart-launch-a-verdict-shows-only-when-the-restart-failed ()
  (dolist (case '(("verified" nil " verified: /new/romacs")
                  ("rolled-back" t " rolled back to /old/romacs: no socket")
                  ("failed" t "failed no socket")))
    (pcase-let ((`(,verdict ,shows ,says) case)
                (file (make-temp-file "restart-record")) (inhibit-message nil) (said nil) (told nil))
      (unwind-protect
          (progn
            (with-temp-file file
              (insert (json-serialize
                       (list :verdict verdict :failed "no socket" :phases [(:at 2.5)]
                             :plan '(:id "r1" :requester "asker" :target (:exe "/new/romacs") :old (:exe "/old/romacs"))))))
            (cl-letf (((symbol-function 'message)
                       (lambda (&rest args) (push (cons (apply #'format args) (not inhibit-message)) said)))
                      ((symbol-function 'require) #'always)
                      ((symbol-function 'romacs-agent-load-session) #'identity)
                      ((symbol-function 'romacs-agent-tools--deliver) (lambda (_session text &rest _) (push text told))))
              (romacs-restart-verdict file))
            (should (equal (mapcar #'cdr said) (list shows)))
            (should (string-search says (caar said)))
            ;; The agent that asked is told either way, in full.
            (should (equal told (list (format "%s\nRecord: %s" (caar said) file)))))
        (delete-file file)))))

;;; warm-restart-launch-tests.el ends here
