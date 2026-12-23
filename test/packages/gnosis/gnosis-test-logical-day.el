;;; gnosis-test-logical-day.el --- Logical review day tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>
;; Keywords: extensions
;; URL: https://git.thanosapollo.org/gnosis
;; Version: 0.0.1

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Verify scheduler-neutral logical review-day calculations.

;;; Code:

(require 'ert)
(require 'gnosis-logical-day)

(ert-deftest gnosis-test-logical-day-dates ()
  "The logical day starts at the boundary hour, in local time, then shifts."
  (let ((zone (getenv "TZ")))
    (unwind-protect
        ;; Zone, boundary hour, offset, local time and the logical date.
        (dolist (case '(("UTC" 3 nil (59 2 15 6 2025) (2025 6 14))
                        ("UTC" 3 nil (0 3 15 6 2025) (2025 6 15))
                        ("UTC" 3 nil (59 2 1 1 2025) (2024 12 31))
                        ("UTC" 3 1 (59 2 15 6 2025) (2025 6 15))
                        ("UTC" 3 -1 (0 3 1 3 2024) (2024 2 29))
                        ("UTC" 0 nil (15 0 15 6 2025) (2025 6 15))
                        ("UTC" 23 nil (59 22 15 6 2025) (2025 6 14))
                        ;; The clock skips 02:00 to 03:00, then repeats 01:00.
                        ("America/New_York" 3 nil (0 3 9 3 2025) (2025 3 9))
                        ("America/New_York" 3 nil (30 2 2 11 2025) (2025 11 1))))
          (pcase-let ((`(,rule ,gnosis-day-start-hour ,offset ,time ,date) case))
            (ert-info ((format "%S" case))
              (setenv "TZ" rule)
              (should (equal date (gnosis-date offset (apply #'encode-time 0 time)))))))
      (setenv "TZ" zone)))
  (should-error (gnosis-date 1.5) :type 'user-error)
  (dolist (gnosis-day-start-hour '(-1 24 3.5))
    (ert-info ((format "Boundary %S" gnosis-day-start-hour))
      (should-error (gnosis-date) :type 'user-error))))

(ert-deftest gnosis-test-logical-day-arithmetic ()
  "Count and compare days across months and years."
  (dolist (case '(((2024 12 31) (2025 1 1) 1) ((2025 1 1) (2025 1 31) 30)
                  ((2024 2 28) (2024 3 1) 2) ((2025 6 10) (2025 6 10) 0)))
    (ert-info ((format "%S" case))
      (pcase-let ((`(,start ,end ,days) case))
        (should (= days (gnosis-date-diff start end)))
        (should (eq (> days 0) (and (gnosis-date-later-p end start) t)))
        (should-not (gnosis-date-later-p start end)))))
  (should-error (gnosis-date-diff '(2025 1 2) '(2025 1 1))))

(provide 'gnosis-test-logical-day)

;;; gnosis-test-logical-day.el ends here
