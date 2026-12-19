;;; goto-addr-tests.el --- Tests for goto-addr URL/mail dispatch  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'goto-addr)
(require 'browse-url)

(defun goto-addr-tests--dispatch (&optional fn)
  "Invoke FN (default `goto-address-at-point') and return its target."
  (let (result)
    (cl-letf (((symbol-function 'compose-mail)
               (lambda (address &rest _) (setq result (list 'mail address))))
              ((symbol-function 'browse-url-button-open-url)
               (lambda (url) (setq result (list 'url url)))))
      (funcall (or fn #'goto-address-at-point)))
    result))

(ert-deftest goto-addr-url-embedding-mail-opens-url ()
  "A URL containing an e-mail address opens as a URL from any position."
  (let ((url "https://example.org/list/foo.bar@example.com/"))
    (with-temp-buffer
      (insert "See ")
      (save-excursion (insert url))
      (should (equal (goto-addr-tests--dispatch) (list 'url url)))
      (forward-char 10)
      (should (equal (goto-addr-tests--dispatch) (list 'url url)))
      (search-forward "@")
      (should (equal (goto-addr-tests--dispatch) (list 'url url)))
      (forward-char 1)
      (should (equal (goto-addr-tests--dispatch) (list 'url url))))))

(ert-deftest goto-addr-url-followed-by-mail-on-same-line ()
  "A URL followed by an e-mail address on the same line still opens the URL."
  (with-temp-buffer
    (insert "See ")
    (save-excursion (insert "https://example.net/ or foo@example.com"))
    (let ((start (point)))
      (should (equal (goto-addr-tests--dispatch) '(url "https://example.net/")))
      (should (= (point) start)))
    (search-forward "foo")
    (goto-char (match-beginning 0))
    (should (equal (goto-addr-tests--dispatch) '(mail "foo@example.com")))
    (search-forward "@")
    (should (equal (goto-addr-tests--dispatch) '(mail "foo@example.com")))))

(ert-deftest goto-addr-fontified-button-action-opens-url ()
  "Activating a fontified URL button opens the URL even with mail on the line."
  (let ((url "https://example.org/list/foo.bar@example.com/"))
    (with-temp-buffer
      (insert "See " url)
      (goto-address-fontify)
      (goto-char 5)
      (should (equal (goto-addr-tests--dispatch) (list 'url url)))
      (should (equal (goto-addr-tests--dispatch (lambda () (push-button 5)))
                     (list 'url url)))))
  (with-temp-buffer
    (insert "See https://example.net/ or foo@example.com")
    (goto-address-fontify)
    (goto-char 5)
    (should (equal (goto-addr-tests--dispatch) '(url "https://example.net/")))
    (should (equal (goto-addr-tests--dispatch (lambda () (push-button 5)))
                   '(url "https://example.net/")))))

(ert-deftest goto-addr-plain-mail-and-mailto-dispatch ()
  "Plain and angle-bracketed addresses compose mail; mailto: opens as a URL."
  (with-temp-buffer
    (insert "Contact foo@example.com or <bar@example.org> or mailto:baz@example.net")
    (goto-char (point-min))
    (search-forward "foo")
    (goto-char (match-beginning 0))
    (should (equal (goto-addr-tests--dispatch) '(mail "foo@example.com")))
    (search-forward "bar")
    (goto-char (match-beginning 0))
    (should (equal (goto-addr-tests--dispatch) '(mail "bar@example.org")))
    (search-forward "mailto:")
    (goto-char (match-beginning 0))
    (should (equal (goto-addr-tests--dispatch) '(url "mailto:baz@example.net")))))

(ert-deftest goto-addr-empty-point-errors ()
  "Calling `goto-address-at-point' with no URL or address signals an error."
  (with-temp-buffer
    (insert "   ")
    (goto-char 2)
    (should-error (goto-addr-tests--dispatch) :type 'error)))

(provide 'goto-addr-tests)
;;; goto-addr-tests.el ends here
