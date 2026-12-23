;;; gnosis-test-timer-entry.el --- Timer entry refusal -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; A timer must return, rather than retain a native review reader on its stack.

;;; Code:

(require 'ert)
(require 'gnosis-test-linked-native)

(defun gnosis-test-timer-entry--call (function)
  "Call FUNCTION from a real timer, returning its condition or nil."
  (let (done condition timer)
    (unwind-protect
        (progn
          (setq timer
                (run-at-time
                 0 nil (lambda ()
                         (condition-case err (funcall function)
                           ((error quit) (setq condition err)))
                         (setq done t))))
          (let ((deadline (+ (float-time) 3)))
            (while (and (not done) (< (float-time) deadline))
              (accept-process-output nil 0.01)))
          (should done)
          condition)
      (when timer (cancel-timer timer)))))

(ert-deftest gnosis-timer-entry-resume-preserves-pending-checkpoint ()
  (gnosis-test-linked--with (vector (gnosis-test-linked--question "q1"))
    ;; Capture an actual unaccepted native answer, not a fabricated checkpoint.
    (cl-letf (((symbol-function 'gnosis--read-string-with-input-method)
               (lambda (&rest _) "opens"))
              ((symbol-function 'gnosis-review--read-action)
               (lambda (_) (signal 'quit nil))))
      (should (eq 'paused
                  (condition-case nil (gnosis-agent-review--question-input state)
                    (quit 'paused)))))
    (setf (gnosis-review-state-launch-token state) "reserved-launch")
    (gnosis-review--save-session state)
    (let ((before (gnosis-review--session-target))
          (history (gnosis-select '* 'study-history))
          (buffers (buffer-list))
          reached)
      (cl-letf (((symbol-function 'gnosis-review--run-state)
                 (lambda (&rest _) (setq reached t))))
        (let ((condition (gnosis-test-timer-entry--call #'gnosis-review-resume)))
          (should (eq 'user-error (car condition)))
          (should (string-match-p "command loop" (error-message-string condition)))))
      (should-not reached)
      (should (equal before (gnosis-review--session-target)))
      (should (equal history (gnosis-select '* 'study-history)))
      (should (equal buffers (buffer-list)))
      (gnosis-test-linked--empty-evidence))))

(provide 'gnosis-test-timer-entry)
;;; gnosis-test-timer-entry.el ends here
