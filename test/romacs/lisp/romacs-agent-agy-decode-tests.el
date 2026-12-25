;;; romacs-agent-agy-decode-tests.el --- Partial Antigravity replies  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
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

(provide 'romacs-agent-agy-decode-tests)
;;; romacs-agent-agy-decode-tests.el ends here
