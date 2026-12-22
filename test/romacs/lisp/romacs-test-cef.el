;;; romacs-test-cef.el --- The real browser for tests  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The one place that says which CEF and helper the real-browser tests run
;; on.  ROMACS_TEST_CEF names a runtime, on either system, and makes a
;; missing helper fail the tests.  Without it they use Linux's
;; /usr/lib/cef, and skip where it or the helper is missing.

;;; Code:

(require 'ert)

(defconst romacs-test-cef-default "/usr/lib/cef"
  "Where Linux distributions install CEF.")

(defun romacs-test-cef-directory ()
  "The CEF runtime the real-browser tests run on."
  (or (getenv "ROMACS_TEST_CEF") romacs-test-cef-default))

(defun romacs-test-cef-helper ()
  "The real helper to test, or nil: the one ROMACS_BROWSER_TEST_HELPER
names, else `romacs-browser' beside Romacs."
  (let* ((named (getenv "ROMACS_BROWSER_TEST_HELPER"))
         (helper (if (member named '(nil "")) (expand-file-name "romacs-browser" invocation-directory) named)))
    (and (file-regular-p helper) (file-executable-p helper) helper)))

(defun romacs-test-cef-required ()
  "The real helper, else skip the test, or fail it under ROMACS_TEST_CEF."
  (let ((helper (romacs-test-cef-helper)))
    (cond ((getenv "ROMACS_TEST_CEF") (should helper))
          ((not (file-exists-p (expand-file-name "libcef.so" romacs-test-cef-default)))
           (ert-skip (concat "no CEF at " romacs-test-cef-default)))
          ((not helper) (ert-skip "no browser helper (ROMACS_BROWSER_TEST_HELPER)")))
    helper))

(provide 'romacs-test-cef)
;;; romacs-test-cef.el ends here
