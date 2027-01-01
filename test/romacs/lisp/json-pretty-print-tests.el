;;; json-pretty-print-tests.el --- What json-pretty-print must not change -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; `json-pretty-print' prints a document as `json-read' reads it.  These
;; hold it to the document's own text, keys and errors, whatever the
;; settings of `json-read' and the encoder.

;;; Code:

(require 'ert)
(require 'json)

(defun json-pretty-print-tests--minimized (text)
  "TEXT as `json-pretty-print-buffer' minimizes it."
  (with-temp-buffer
    (set-buffer-multibyte (multibyte-string-p text))
    (insert text)
    (json-pretty-print-buffer t)
    (buffer-string)))

(ert-deftest json-pretty-print-keeps-the-bytes-of-a-unibyte-buffer ()
  (let ((bytes (encode-coding-string "{ \"😀αé\": \"😀αé\" }" 'utf-8)))
    (should (equal (json-pretty-print-tests--minimized bytes)
                   (encode-coding-string "{\"😀αé\":\"😀αé\"}" 'utf-8)))))

(ert-deftest json-pretty-print-refuses-non-ascii-escapes-in-a-unibyte-buffer ()
  (dolist (escape '("\\u00ff" "\\u03b1"))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert "[ \"" escape "\" ]")
      (let ((original (buffer-string)))
        (should-error (json-pretty-print-buffer t))
        (should (equal (buffer-string) original))))))

(ert-deftest json-pretty-print-keeps-an-object-whose-key-has-a-raw-byte ()
  (should (equal (json-pretty-print-tests--minimized
                  (concat "{\"a\":1,\"caf" (string #x3fffe9) "\":2,\"b\":3}"))
                 "{\"a\":1,\"caf\\\\351\":2,\"b\":3}")))

(ert-deftest json-pretty-print-leaves-no-key-behind ()
  (let ((obarray (obarray-make))
        (text "{\"abc\":42}"))
    (should (equal (json-pretty-print-tests--minimized text) text))
    (dolist (name '("abc" ":abc"))
      (should-not (intern-soft name)))))

(ert-deftest json-pretty-print-sorts-by-string-keys ()
  (let ((json-encoding-object-sort-predicate
         (lambda (a b) (< (length a) (length b)))))
    (should (equal (json-pretty-print-tests--minimized "{\"ccc\":1,\"a\":2}")
                   "{\"a\":2,\"ccc\":1}"))))

(ert-deftest json-pretty-print-refuses-a-scalar-that-runs-on ()
  (dolist (text '("123\"foo\"" "null[1]"))
    (should-error (json-pretty-print-tests--minimized text) :type 'json-error)))

(ert-deftest json-pretty-print-keeps-arrays-whatever-the-array-type ()
  (let ((json-array-type 'list)
        (text "[{\"a\":1},[null,2]]"))
    (should (equal (json-pretty-print-tests--minimized text) text))))

(ert-deftest json-pretty-print-keeps-what-stands-between-values ()
  "Every value before and after every other, with each kind of blank."
  (let ((values '("1" "-2.5" "true" "null" "\"a\"" "[3]" "{\"b\":4}")))
    (dolist (blank '("\n" "\r\n" "\r" " \t "))
      (let ((text (mapconcat (lambda (value) (string-join values (concat blank value blank)))
                             values blank)))
        (should (equal (json-pretty-print-tests--minimized text) text))))))

(provide 'json-pretty-print-tests)
;;; json-pretty-print-tests.el ends here
