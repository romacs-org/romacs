;;; gnosis-test-insert-template.el --- Tests for template insertion  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for `gnosis-nodes-insert-template'.  No database needed.

;;; Code:

(require 'ert)
(require 'org)

(require 'gnosis-nodes)

(defvar gnosis-journal-dir)

(ert-deftest gnosis-test-insert-template-heading-levels ()
  "Heading markers nest under the heading at point; other text is literal."
  (pcase-dolist (`(,before ,template ,inserted)
                 '(("" "{*} Heading\n" "* Heading\n")
                   ("* Parent\n" "{*} Notes\n\n{**} Details \\& {x}\n{***} Deep\n"
                    "** Notes\n\n*** Details \\& {x}\n**** Deep\n")
                   ("* Parent\n** Sub\n" "{*} Heading\n" "*** Heading\n")))
    (ert-info (before)
      (let ((gnosis-nodes-templates (list (cons "Test" (lambda () template))))
            (gnosis-journal-dir "/nonexistent"))
        (with-temp-buffer
          (org-mode)
          (insert before)
          (gnosis-nodes-insert-template)
          (should (equal (concat before inserted) (buffer-string))))))))

(provide 'gnosis-test-insert-template)

;;; gnosis-test-insert-template.el ends here
