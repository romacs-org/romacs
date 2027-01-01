;;; romacs-byte-builders-tests.el --- Lisp that builds bytes returns bytes -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Published vectors for the digests and codecs written in Lisp.  ASCII
;; input is given as multibyte text, and each result must be unibyte: a
;; buffer allocated as text holds U+00C3 where the byte 195 belongs.

;;; Code:

(require 'ert)
(require 'auth-source)
(require 'bindat)
(require 'dnd)
(require 'hex-util)
(require 'hmac-md5)
(require 'md4)
(require 'ntlm)
(require 'qp)
(require 'rfc2104)
(require 'uuid)

(defun romacs-byte-builders-tests--bytes (count byte)
  "A unibyte string of COUNT times BYTE."
  (apply #'unibyte-string (make-list count byte)))

(defun romacs-byte-builders-tests--hex (bytes)
  "BYTES in hexadecimal, once they are known to be unibyte."
  (should-not (multibyte-string-p bytes))
  (mapconcat (lambda (byte) (format "%02x" byte)) bytes ""))

(ert-deftest romacs-byte-builders-hmac-md5-matches-rfc-2202 ()
  (let ((key (romacs-byte-builders-tests--bytes 16 #xaa))
        (data (romacs-byte-builders-tests--bytes 50 #xdd))
        (digest "56be34521d144c88dbb8c733f0e8b3f6"))
    (should (equal (romacs-byte-builders-tests--hex (hmac-md5 data key)) digest))
    (should (equal (rfc2104-hash 'md5 64 16 key data) digest)))
  (should (equal (romacs-byte-builders-tests--hex
                  (hmac-md5 (string-to-multibyte "Test Using Larger Than Block-Size Key - Hash Key First")
                            (romacs-byte-builders-tests--bytes 80 #xaa)))
                 "6b1ab7fe4bd7bf8f0b62e6ce61b9d0cd")))

(ert-deftest romacs-byte-builders-md4-matches-rfc-1320 ()
  (pcase-dolist (`(,text . ,digest)
                 `(("" . "31d6cfe0d16ae931b73c59d7e0c089c0")
                   ("abc" . "a448017aaf21d8525fc10ae87aa6729d")
                   (,(mapconcat #'identity (make-list 8 "1234567890") "")
                    . "e33b4ddc9c38f2199c3e7b164fcc0536")))
    (should (equal (romacs-byte-builders-tests--hex (md4 (string-to-multibyte text) (length text)))
                   digest)))
  (should (equal (romacs-byte-builders-tests--hex (md4-pack-int16 #xc3a9)) "a9c3")))

(ert-deftest romacs-byte-builders-md4-refuses-text-that-is-not-bytes ()
  (should-error (md4 "λ" 1)))

(ert-deftest romacs-byte-builders-ntlm-hashes-a-password ()
  (let ((password (string-to-multibyte "password")))
    (should (equal (mapcar #'romacs-byte-builders-tests--hex (ntlm-get-password-hashes password))
                   '("e52cac67419a9a224a3b108f3fa6cb6d" "8846f7eaee8fb117ad06bdd830b7586c")))
    (should (equal (romacs-byte-builders-tests--hex (ntlm-ascii2unicode password 2)) "70006100")))
  (should (equal (romacs-byte-builders-tests--hex
                  (ntlm-smb-str-to-key (romacs-byte-builders-tests--bytes 7 #xff)))
                 "fefefefefefefefe")))

(ert-deftest romacs-byte-builders-uuid-packs-its-namespace ()
  (should (equal (romacs-byte-builders-tests--hex
                  (uuid-to-bytes (alist-get 'dns uuid-namespace-alist)))
                 "6ba7b8109dad11d180b400c04fd430c8"))
  (should (equal (uuid-to-string (uuid-v5 'dns (string-to-multibyte "www.example.com")))
                 "2ed6657d-e927-568b-95e1-2665a8aea6a2")))

(ert-deftest romacs-byte-builders-decoders-return-octets ()
  (should (equal (romacs-byte-builders-tests--hex (decode-hex-string (string-to-multibyte "c3a9ff")))
                 "c3a9ff"))
  (should (equal (romacs-byte-builders-tests--hex
                  (quoted-printable-decode-string (string-to-multibyte "=C3=A9x")))
                 "c3a978")))

(ert-deftest romacs-byte-builders-dropped-uri-names-a-greek-file ()
  (let ((file-name-coding-system 'utf-8))
    (dolist (uri '("file:///tmp/%CE%BB.txt" "file:///tmp/λ.txt"))
      (should (equal (dnd-get-local-file-name (string-to-multibyte uri)) "/tmp/λ.txt")))))

(ert-deftest romacs-byte-builders-auth-source-saves-to-a-greek-path ()
  (let* ((directory (make-temp-file "byte-builders" t))
         (default-directory (file-name-as-directory directory))
         (auth-source-save-behavior t)
         (auth-source-gpg-encrypt-to nil)
         (auth-source-netrc-cache nil))
    (unwind-protect
        (progn
          (auth-source-netrc-saver "αρχείο" "κωδικός")
          ;; HMAC-MD5 of the UTF-8 line, keyed by the UTF-8 file name.
          (should (equal (caar auth-source-netrc-cache) "αρχείο b67fe385d95b5fdff3ecdfcd6ccfa6b2"))
          (should (equal (with-temp-buffer
                           (let ((coding-system-for-read 'utf-8)) (insert-file-contents "αρχείο"))
                           (buffer-string))
                         "κωδικός\n")))
      (delete-directory directory t))))

(provide 'romacs-byte-builders-tests)

;;; romacs-byte-builders-tests.el ends here
