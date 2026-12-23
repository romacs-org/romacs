;;; gnosis-test-insert-template.el --- Tests for template insertion  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for `gnosis-org-expand-headings' and `gnosis-nodes-insert-template'.
;; All pure -- no database needed.

;;; Code:

(require 'ert)
(require 'org)

(require 'gnosis-org)
(require 'gnosis-nodes)

;;; ---- Group 2: gnosis-nodes-insert-template level calculation ----

(ert-deftest gnosis-test-insert-template-nested-markers ()
  "{*} and {**} under level-1 should become ** and ***."
  (let ((gnosis-nodes-templates
         (list (cons "Test" (lambda () "{*} Notes\n\n{**} Details\n"))))
        (gnosis-journal-dir "/nonexistent"))
    (with-temp-buffer
      (org-mode)
      (insert "* Parent\n")
      (gnosis-nodes-insert-template)
      (should (string= "* Parent\n** Notes\n\n*** Details\n"
                        (buffer-string))))))

(provide 'gnosis-test-insert-template)

;;; gnosis-test-insert-template.el ends here