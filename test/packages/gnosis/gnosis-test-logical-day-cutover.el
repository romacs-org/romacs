;;; gnosis-test-logical-day-cutover.el --- Logical-day cutover tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>
;; Keywords: extensions
;; URL: https://git.thanosapollo.org/gnosis
;; Version: 0.0.1

;;; Commentary:

;; The old day-boundary option and the stored form of the logical day.

;;; Code:

(require 'ert)
(require 'gnosis-logical-day)
(require 'gnosis-db)

(ert-deftest gnosis-test-logical-day-cutover-old-option ()
  "The day boundary an init file set under its old name survives loading."
  (with-temp-buffer
    (let ((status (call-process
                   (expand-file-name invocation-name invocation-directory) nil t nil
                   "-Q" "--batch" "-L" (file-name-directory (locate-library "gnosis-logical-day"))
                   "--eval" "(setq load-prefer-newer t gnosis-algorithm-day-start-hour 6)"
                   "-l" "gnosis-logical-day"
                   "--eval" "(princ (list gnosis-day-start-hour
 (progn (setq gnosis-algorithm-day-start-hour 7) gnosis-day-start-hour)))")))
      (should (equal (list status (buffer-string)) '(0 "(6 7)"))))))

(ert-deftest gnosis-test-logical-day-cutover-today-int ()
  "Stored days are the logical date written as YYYYMMDD."
  (cl-letf (((symbol-function 'gnosis-date) (lambda (&rest _) '(2025 6 5))))
    (should (= 20250605 (gnosis--today-int)))))

(provide 'gnosis-test-logical-day-cutover)

;;; gnosis-test-logical-day-cutover.el ends here
