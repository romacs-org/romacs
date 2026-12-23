;;; gnosis-test-bulk-link.el --- Bulk link tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for gnosis-utils-replace-string-with-link and
;; gnosis-utils-string-outside-links-p.  All tested functions are
;; pure — no database needed.

;;; Code:

(require 'ert)

(require 'gnosis-utils)

;; ──────────────────────────────────────────────────────────
;; gnosis-utils-string-outside-links-p
;; ──────────────────────────────────────────────────────────

;; ──────────────────────────────────────────────────────────
;; gnosis-utils-replace-string-with-link — basic
;; ──────────────────────────────────────────────────────────

;; ──────────────────────────────────────────────────────────
;; gnosis-utils-replace-string-with-link — skipping links
;; ──────────────────────────────────────────────────────────

(ert-deftest gnosis-test-replace-skip-link-target ()
  "String inside link target is NOT replaced."
  (let ((result (gnosis-utils-replace-string-with-link
                 "See [[id:emacs-ref][editor]]" "emacs" "node-1")))
    (should-not (car result))
    (should (string= (cdr result) "See [[id:emacs-ref][editor]]"))))

;; ──────────────────────────────────────────────────────────
;; Edge cases
;; ──────────────────────────────────────────────────────────

(ert-deftest gnosis-test-replace-case-insensitive ()
  "Replacement is case-insensitive, preserving original casing."
  (let ((result (gnosis-utils-replace-string-with-link
                 "emacs and Emacs" "Emacs" "node-1")))
    (should (car result))
    (should (string= (cdr result)
                     "[[id:node-1][emacs]] and [[id:node-1][Emacs]]"))))

(provide 'gnosis-test-bulk-link)

;;; gnosis-test-bulk-link.el ends here
