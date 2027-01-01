;;; rfc6068-tests.el --- Mailto percent decoding  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'rfc6068)

(ert-deftest rfc6068-utf8-escapes-are-octets-before-decoding ()
  (let ((bytes (rfc6068-unhexify-string "%CE%B1" t)))
    (should-not (multibyte-string-p bytes))
    (should (equal bytes (unibyte-string 206 177))))
  (should (equal (rfc6068-unhexify-string "%CE%B1") "α")))

;;; rfc6068-tests.el ends here
