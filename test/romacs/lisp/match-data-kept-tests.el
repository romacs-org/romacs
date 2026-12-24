;;; match-data-kept-tests.el --- String helpers a parser calls between matches  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A parser matches, cleans one group and reads the next.  A helper that
;; matched again gave it another string's positions: an invite whose
;; attendee's name was quoted never finished importing.

;;; Code:

(require 'ert)
(require 'gnus-util)
(require 'icalendar)
(require 'url-util)

(ert-deftest match-data-kept-imports-an-invite-with-a-quoted-name ()
  (should (equal (icalendar--params ";CUTYPE=INDIVIDUAL;CN=\"Smith, Alice\";RSVP=TRUE")
                 '(("CUTYPE" . "INDIVIDUAL") ("CN" . "Smith, Alice") ("RSVP" . "TRUE")))))

(ert-deftest match-data-kept-by-the-helpers-that-clean-a-group ()
  (dolist (call '((string-trim "  a  ") (string-trim "xxa" "x+") (string-trim-left "  a")
                  (string-trim-left "xxa" "x+") (url-unhex-string "%61b") (gnus-url-unhex-string "%61b")))
    (string-match "b\\(c\\)" "abc")
    (apply (car call) (cdr call))
    (should (equal (cons call (match-data)) (list call 1 3 2 3)))))

(provide 'match-data-kept-tests)
;;; match-data-kept-tests.el ends here
