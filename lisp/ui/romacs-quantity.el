;;; romacs-quantity.el --- Ages, durations and counts in words  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Purity: core

;;; Commentary:
;; How every view says how long ago, how long and how many, so that two
;; views say one quantity alike.  `seconds-to-string' rounds: 90 minutes
;; are 2h in it, and a month is 1M beside a minute's 1m.

;;; Code:

;;;###autoload
(defun romacs-age (time now)
  "How long before NOW TIME is, both in seconds.
One whole unit in at most four columns: now, 5m, 3h, 2d, 6w, 4mo or 2y.
The empty string when TIME is not a number."
  (if (not (numberp time)) ""
    (let ((s (truncate (max 0 (- now time)))))
      (cond ((< s 60) "now")
            ((< s 3600) (format "%dm" (/ s 60)))
            ((< s 86400) (format "%dh" (/ s 3600)))
            ((< s (* 14 86400)) (format "%dd" (/ s 86400)))
            ((< s (* 60 86400)) (format "%dw" (/ s (* 7 86400))))
            ((< s (* 365 86400)) (format "%dmo" (/ s (* 30 86400))))
            (t (format "%dy" (/ s (* 365 86400))))))))

(defun romacs-quantity--two (more unit less format)
  "MORE of UNIT, then LESS as FORMAT has it unless it is zero."
  (concat (number-to-string more) unit (if (zerop less) "" (format format less))))

;;;###autoload
(defun romacs-duration (seconds)
  "SECONDS in their two largest units: 45s, 5m12s, 1h02m or 2d4h."
  (let ((s (max 0 (round seconds))))
    (cond ((< s 60) (format "%ds" s))
          ((< s 3600) (romacs-quantity--two (/ s 60) "m" (% s 60) "%02ds"))
          ((< s 86400) (romacs-quantity--two (/ s 3600) "h" (/ (% s 3600) 60) "%02dm"))
          (t (romacs-quantity--two (/ s 86400) "d" (/ (% s 86400) 3600) "%dh")))))

;;;###autoload
(defun romacs-grouped (count)
  "The whole number COUNT with a comma between thousands: 21,034."
  (let ((text (number-to-string count)))
    (while (string-match "\\`\\(-?[0-9]+\\)\\([0-9]\\{3\\}\\)" text)
      (setq text (replace-match "\\1,\\2" t nil text)))
    text))

;;;###autoload
(defun romacs-counted (count one &optional many)
  "COUNT, nil for none, and what it counts: \"1 file\", \"3,000 files\".
ONE names a single one, MANY several, by default ONE and an s."
  (let ((count (or count 0)))
    (format "%s %s" (romacs-grouped count) (ngettext one (or many (concat one "s")) count))))

(provide 'romacs-quantity)
;;; romacs-quantity.el ends here
