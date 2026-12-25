;;; disass-tests.el --- What `disassemble' shows  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; There is no byte code to show.  A function whose body Romacs still holds
;; prints it; one it has compiled says so rather than signal.

;;; Code:

(require 'ert)
(require 'disass)

(defun disass-tests--shown (function)
  "What `disassemble' prints for FUNCTION."
  (with-temp-buffer
    (disassemble function (current-buffer))
    (buffer-string)))

(ert-deftest disass-shows-a-body-that-is-held ()
  (let ((shown (disass-tests--shown (eval '(lambda (n) (1+ n)) nil))))
    (should (string-search "args: (n)" shown))
    (should (string-search "Uncompiled body:  (1+ n)" shown))))

(ert-deftest disass-says-a-compiled-body-is-gone ()
  (let ((function (eval '(lambda (n) (1+ n)) t)))
    (should (= (funcall function 1) 2))
    (let ((shown (disass-tests--shown function)))
      (should (string-search "args: (n)" shown))
      (should (string-search "no byte code to show" shown)))))

(provide 'disass-tests)
;;; disass-tests.el ends here
