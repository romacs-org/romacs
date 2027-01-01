;;; rfc6068-tests.el --- Mailto percent decoding  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'rfc6068)

(ert-deftest rfc6068-utf8-escapes-are-octets-before-decoding ()
  (let ((bytes (rfc6068-unhexify-string "%CE%B1" t)))
    (should-not (multibyte-string-p bytes))
    (should (equal bytes (unibyte-string 206 177))))
  (should (equal (rfc6068-unhexify-string "%CE%B1") "α")))

(ert-deftest rfc6068-mixed-escapes-and-literal-text ()
  (let ((headers (rfc6068-parse-mailto-url "mailto:a@example.org?subject=café%CE%B1")))
    (should (equal (cdr (assoc "Subject" headers)) "caféα")))
  (dolist (input (list "café%CE%B1"
                       (concat "caf" (unibyte-string 195 169) "%CE%B1")
                       (concat "caf" (string #x3fffc3 #x3fffa9) "%CE%B1")))
    (should (equal (rfc6068-unhexify-string input t)
                   (unibyte-string 99 97 102 195 169 206 177)))))

;;; rfc6068-tests.el ends here
