;;; neutral-ascii-joins-tests.el --- Binary HTTP request assembly  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'url-http)

(ert-deftest neutral-ascii-joins-http-post-with-default-user-agent ()
  "The ASCII version in the default User-Agent leaves POST octets intact."
  (with-temp-buffer
    (setq-local url-user-agent 'default
                url-privacy-level nil
                url-http-target-url (url-generic-parse-url "http://example.invalid/")
                url-http-proxy nil
                url-http-referer nil
                url-http-extensions-header nil
                url-http-extra-headers '(("Authorization" . "test"))
                url-http-method "POST"
                url-http-data "\xff\xfe")
    (let ((request (url-http-create-request)))
      (should (multibyte-string-p (romacs-version)))
      (should (string-search (url-http-user-agent-string) request))
      (should (string-search (concat "Romacs/" (romacs-version)) request))
      (should-not (multibyte-string-p request))
      (should (equal (vconcat (substring request -2)) [255 254])))))

;;; neutral-ascii-joins-tests.el ends here
