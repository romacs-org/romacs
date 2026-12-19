;;; romacs-agent-complete-slash-tests.el --- Slash command completion -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'romacs-agent-submit)
(require 'romacs-agent-claude)
(require 'romacs-agent-composer)
(require 'romacs-agent-complete-slash)

(ert-deftest romacs-agent-complete-slash-submission ()
  (with-temp-buffer
    (insert "/")
    (let* ((session (romacs-agent--make :driver '(:compact-input prompt :modes (("ask")))))
           (romacs-agent-slash-commands (copy-sequence romacs-agent-slash-commands)))
      (romacs-agent-define-slash-command "custom" "A new command" #'ignore)
      (let ((rows (romacs-agent-complete-slash session "")))
        (should (equal (assoc "/custom" rows) '("/custom" "A new command")))
        (should (equal (assoc "/compact" rows) '("/compact" "compress context")))
        (should (equal (assoc "/clear" rows) '("/clear" "new conversation")))
        (should (functionp (nth 2 (assoc "/mode" rows)))))
      (setf (romacs-agent-driver session) '(:display "Other"))
      (let ((rows (romacs-agent-complete-slash session "")))
        (should-not (assoc "/compact" rows))
        (should-not (assoc "/mode" rows)))
      (insert "cl")
      (save-excursion (insert "\nKeep this"))
      (should-not (assoc "/clear" (romacs-agent-complete-slash session "cl"))))))

(ert-deftest romacs-agent-complete-slash-directives ()
  (let ((session (romacs-agent--make :harness 'claude)))
    (with-temp-buffer
      (insert "Please finish\n/")
      (let ((rows (romacs-agent-complete-slash session "")))
        (should (assoc "/settle" rows))
        (should (assoc "/contact" rows))
        (should-not (assoc "/clear" rows)))
      (insert "settle\n/")
      (should-not (assoc "/contact" (romacs-agent-complete-slash session "")))
      (erase-buffer)
      (insert "  /")
      (should-not (assoc "/settle" (romacs-agent-complete-slash session "")))
      (insert "\n/")
      (setf (romacs-agent-options session) '(:parent "parent"))
      (should-not (assoc "/contact" (romacs-agent-complete-slash session "")))
      (should-not (assoc "/settle" (romacs-agent-complete-slash session ""))))))

(provide 'romacs-agent-complete-slash-tests)
;;; romacs-agent-complete-slash-tests.el ends here
