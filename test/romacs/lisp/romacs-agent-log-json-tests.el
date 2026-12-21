;;; romacs-agent-log-json-tests.el --- Tool input in agent chats  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'romacs-agent-log-render)

(ert-deftest romacs-agent-log-approval-shows-indented-unicode-json ()
  (let ((input (make-hash-table :test #'equal)))
    (puthash "values" ["éλ" :false nil] input)
    (should (equal (romacs-agent-log--ask-body (list :tool "Edit" :input input))
                   "{\n  \"values\": [\n    \"éλ\",\n    false,\n    null\n  ]\n}"))))

(ert-deftest romacs-agent-log-json-falls-back-to-lisp-for-unsupported-values ()
  (should (equal (romacs-agent-log--json [unsupported "éλ"])
                 "[unsupported \"éλ\"]")))

(provide 'romacs-agent-log-json-tests)
;;; romacs-agent-log-json-tests.el ends here
