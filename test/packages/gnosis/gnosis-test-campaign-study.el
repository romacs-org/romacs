;;; gnosis-test-campaign-study.el --- Study boundary regressions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; A source view retires only its own occurrence and header.

;;; Code:
(require 'ert)
(require 'gnosis-review)

(ert-deftest gnosis-campaign-study-source-successor-cleanup ()
  (with-temp-buffer
    (setq-local header-line-format "Original")
    (gnosis-link-view-mode 1)
    (let ((old gnosis-link-view--owner))
      (setq-local header-line-format "Successor header")
      (gnosis-link-view-mode 1)
      (let ((new gnosis-link-view--owner) (header header-line-format))
        (gnosis-link-view--cleanup old)
        (should gnosis-link-view-mode)
        (should (eq new gnosis-link-view--owner))
        (should (eq header header-line-format))
        (gnosis-link-view--cleanup new)
        (should-not gnosis-link-view-mode)
        (should (equal "Successor header" header-line-format)))))
  (with-temp-buffer
    (gnosis-link-view-mode 1)
    (setq-local header-line-format "Changed while viewing")
    (gnosis-link-view-mode -1)
    (should (equal "Changed while viewing" header-line-format))))

(provide 'gnosis-test-campaign-study)
;;; gnosis-test-campaign-study.el ends here
