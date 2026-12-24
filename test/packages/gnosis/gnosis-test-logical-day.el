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
(require 'gnosis-logical-day nil t)

(defun gnosis-test-logical-day--time (hour minute)
  "Return a fixed local time on 2025-06-15 at HOUR and MINUTE."
  (encode-time 0 minute hour 15 6 2025))

(defun gnosis-test-logical-day--in-zone (zone function)
  "Call FUNCTION while using time-zone rule ZONE."
  (let ((original (getenv "TZ")))
    (unwind-protect
        (progn
          (setenv "TZ" zone)
          (funcall function))
      (setenv "TZ" original))))

(ert-deftest gnosis-test-logical-day-before-boundary ()
  "Treat 02:59 as the previous logical day with a 03:00 boundary."
  (let ((gnosis-day-start-hour 3))
    (should (equal '(2025 6 14)
                   (gnosis-date
                    nil (gnosis-test-logical-day--time 2 59))))))

(ert-deftest gnosis-test-logical-day-at-boundary ()
  "Treat 03:00 as the current logical day with a 03:00 boundary."
  (let ((gnosis-day-start-hour 3))
    (should (equal '(2025 6 15)
                   (gnosis-date
                    nil (gnosis-test-logical-day--time 3 0))))))

(ert-deftest gnosis-test-logical-day-spring-forward-boundary ()
  "Treat spring-forward 03:00 as the current logical day."
  (gnosis-test-logical-day--in-zone
   "America/New_York"
   (lambda ()
     (let ((gnosis-day-start-hour 3))
       (should (equal '(2025 3 9)
                      (gnosis-date nil (encode-time 0 0 3 9 3 2025))))))))

(ert-deftest gnosis-test-logical-day-fall-back-before-boundary ()
  "Treat fall-back 02:30 as the previous logical day."
  (gnosis-test-logical-day--in-zone
   "America/New_York"
   (lambda ()
     (let ((gnosis-day-start-hour 3))
       (should (equal '(2025 11 1)
                      (gnosis-date nil (encode-time 0 30 2 2 11 2025))))))))

(provide 'gnosis-test-logical-day)

;;; gnosis-test-logical-day.el ends here
