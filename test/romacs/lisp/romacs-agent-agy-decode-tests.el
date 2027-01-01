;;; romacs-agent-agy-decode-tests.el --- Partial Antigravity replies  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state))
(require 'romacs-mcp)
(require 'romacs-agent-agy)

(ert-deftest romacs-agent-agy-mixed-form-choices ()
  (let* ((choices (vector (romacs-mcp--object "const" "a" "title" "First")
                          :null (romacs-mcp--object "const" "b" "title" "Second")))
         (field (romacs-mcp--object "title" "Pick" "type" "string" "oneOf" choices))
         (schema (romacs-mcp--object "type" "object" "properties" (romacs-mcp--object "q1" field)))
         (form (romacs-mcp--object "mode" "form" "requestedSchema" schema))
         (question (car (romacs-agent--agy-elicitation-questions form))))
    (should (equal (plist-get (cdr question) :options) '("First" "Second")))
    (should (equal (gethash "q1" (romacs-agent--agy-elicitation-content form '(("Pick" . "Second")))) "b"))))

(ert-deftest romacs-agent-agy-mixed-usage-groups ()
  (let* ((bucket (romacs-mcp--object "id" "3p" "window" "5h" "remaining_fraction" 0))
         (group (romacs-mcp--object "name" "Claude and GPT models" "buckets" (vector bucket)))
         (data (romacs-mcp--object "groups" (vector :null group)))
         (reply (romacs-mcp--object "status" "SUCCESS" "command" (romacs-mcp--object "data" data)))
         (usage (romacs-agent-usage-apply nil (romacs-agent--agy-usage-report reply 1) 1)))
    (should (equal (plist-get (cdr (assoc "3p" (plist-get usage :windows))) :scope) "Claude & GPT"))
    (should (eq (plist-get (romacs-agent-usage-summary usage 1) :status) 'allowed))))

(ert-deftest romacs-agent-agy-copy-error-reason ()
  ;; Field 2 ends before HTTP details (a truncated prefix) or JSON (a printable tag).
  (let ((reason (concat (unibyte-string 18 66)
                        "INVALID_ARGUMENT (code 400): Request contains an invalid argument.")))
    (dolist (bytes (list (concat (unibyte-string 8 17 194 1 242 1 26 239 1)
                                 reason (unibyte-string 26 168 1) "HTTP 400\n")
                         (concat (unibyte-string 8 17 194 1 105 26 103)
                                 reason (unibyte-string 42 33) "{\"message\":\"not part of reason\"} ")))
      (let* ((context (list :error-step (romacs-agent--agy-error-text bytes)))
             (outcome (romacs-agent--agy-prompt-outcome context nil "end_turn" nil nil)))
        (should (equal (json-serialize (plist-get outcome :reason)) "\"Request contains an invalid argument.\""))))))

(provide 'romacs-agent-agy-decode-tests)
;;; romacs-agent-agy-decode-tests.el ends here
