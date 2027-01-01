;;; mailclient-tests.el --- MIME bodies in mailto URLs  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'mailclient)

(ert-deftest mailclient-send-it-utf8-body ()
  "Transfer decoding preserves UTF-8 octets in the outgoing mailto URL."
  (dolist (body '(("quoted-printable" . "=CE=B1 caf=C3=A9")
                  ("base64" . "zrEgY2Fmw6k=")))
    (with-temp-buffer
      (insert "To: a@example.org\nContent-Type: text/plain; charset=utf-8\n"
              "Content-Transfer-Encoding: " (car body) "\n"
              mail-header-separator "\n" (cdr body))
      (let ((mail-aliases nil)
            (mailclient-place-body-on-clipboard-flag nil)
            url)
        (cl-letf (((symbol-function 'browse-url) (lambda (value) (setq url value))))
          (mailclient-send-it))
        (should (string-prefix-p "mailto:a%40example.org?body=" url))
        (should (string-suffix-p "%ce%b1%20caf%c3%a9" url))))))

;;; mailclient-tests.el ends here
