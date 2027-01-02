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
(require 'cl-lib)
(require 'dnd)
(require 'hex-util)
(require 'hmac-md5)
(require 'md4)
(require 'message)
(require 'ntlm)
(require 'ogonek)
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
  (should-error (rfc2104-hash 'md5 64 16 "key" "λ"))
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

;; The vectors of [MS-NLMP] 4.2: user User, password Password, domain
;; Domain, server challenge 0123456789abcdef.

(defun romacs-byte-builders-tests--as-text (thunk)
  "Call THUNK while `make-string' returns multibyte text."
  (let ((allocate (symbol-function 'make-string)))
    (cl-letf (((symbol-function 'make-string)
               (lambda (length init &optional _multibyte) (funcall allocate length init t))))
      (funcall thunk))))

(ert-deftest romacs-byte-builders-caesar-table-keeps-octets ()
  (let ((table (romacs-byte-builders-tests--as-text
                (lambda () (message-make-caesar-translation-table 13)))))
    (should-not (multibyte-string-p table))
    (should (= (aref table ?A) ?N))
    (should (= (aref table 254) 254))))

(ert-deftest romacs-byte-builders-ogonek-table-keeps-octets ()
  (let ((table (romacs-byte-builders-tests--as-text
                (lambda () (ogonek-build-table '((128 . 255)))))))
    (should-not (multibyte-string-p table))
    (should (= (aref table 128) 255))
    (should (= (aref table 255) 255))))

(defun romacs-byte-builders-tests--challenge (flag target)
  "An NTLM challenge with FLAG as its third byte of flags and TARGET information."
  (concat (string-to-unibyte "NTLMSSP\0") (unibyte-string 2 0 0 0)
          (unibyte-string 0 0 0 0 48 0 0 0)
          (unibyte-string 7 130 flag 0)
          (decode-hex-string "0123456789abcdef")
          (romacs-byte-builders-tests--bytes 8 0)
          (unibyte-string (length target) 0 (length target) 0 48 0 0 0)
          target))

(defun romacs-byte-builders-tests--response (level flag target)
  "The hexadecimal answers to a challenge of FLAG and TARGET at LEVEL."
  (let ((ntlm-compatibility-level level))
    (cl-letf (((symbol-function 'ntlm-generate-nonce)
               (lambda () (romacs-byte-builders-tests--bytes 8 #xaa)))
              ((symbol-function 'ntlm-compute-timestamp)
               (lambda () (romacs-byte-builders-tests--bytes 8 0))))
      (let ((packet (romacs-byte-builders-tests--hex
                     (ntlm-build-auth-response
                      (romacs-byte-builders-tests--challenge flag target)
                      (string-to-multibyte "User@Domain")
                      (ntlm-get-password-hashes (string-to-multibyte "Password"))))))
        (should (string-prefix-p "4e544c4d5353500003000000" packet))
        ;; After the 64 bytes of header: User, Domain and WORKSTATION.
        (substring packet (* 2 (+ 64 8 12 22)))))))

(ert-deftest romacs-byte-builders-ntlm-answers-a-challenge ()
  (let ((lm "98def7b87f88aa5dafe2df779688a172def11c7d5ccdef13")
        (nt "67c43011f30298a2ad35ece64f16331c44bdbed927841f94")
        (target (decode-hex-string (concat "02000c0044006f006d00610069006e00"
                                           "01000c00530065007200760065007200"
                                           "0000000000000000"))))
    (romacs-byte-builders-tests--as-text
     (lambda ()
       (should (equal (romacs-byte-builders-tests--hex
                       (ntlm-smb-owf-encrypt (ntlm-md4hash "Password")
                                             (decode-hex-string "0123456789abcdef")))
                      nt))
       (should (equal (romacs-byte-builders-tests--response 0 0 "") (concat lm nt)))
       ;; The NTLM2 session response sends its nonce, padded, as the LM one.
       (should (equal (romacs-byte-builders-tests--response 0 8 "")
                      (concat "aaaaaaaaaaaaaaaa" (make-string 32 ?0)
                              "7537f803ae367128ca458204bde7caf81e97ed2683267232")))
       (should (string-search "68cd0ab851e51c96aabc927bebef6a1c01010000000000"
                              (romacs-byte-builders-tests--response 5 0 target)))))))

(ert-deftest romacs-byte-builders-ntlm-request-is-bytes ()
  (romacs-byte-builders-tests--as-text
   (lambda ()
     (should (equal (romacs-byte-builders-tests--hex
                     (ntlm-build-auth-request (string-to-multibyte "me@lab")))
                    (concat "4e544c4d53535000" "01000000" "07920800"
                            "0200020020000000" "0300030022000000" "6d656c6162"))))))

(ert-deftest romacs-byte-builders-ntlm-hashes-a-password-beyond-ascii ()
  (romacs-byte-builders-tests--as-text
   (lambda ()
     (should (equal (romacs-byte-builders-tests--hex (cadr (ntlm-get-password-hashes "Café")))
                    "a3429624460f3ca2dd9ea020495e6fbc"))
     ;; Two characters, or the two bytes of one.
     (should (equal (ntlm-smb-passwd-hash (unibyte-string 195 137))
                    (ntlm-smb-passwd-hash "Ã\u0089"))))))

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
  (pcase-dolist (`(,coding ,uri ,name)
                 `((utf-8 ,(string-to-multibyte "file:///tmp/%CE%BB") "/tmp/λ")
                   (utf-8 "file:///tmp/λ%CE%BB.txt" "/tmp/λλ.txt")
                   (utf-8 ,(encode-coding-string "file:///tmp/λ%CE%BB" 'utf-8) "/tmp/λλ")
                   ;; Only the octets are in the coding of file names.
                   (iso-latin-1 "file:///tmp/é%20a" "/tmp/é a")
                   (iso-latin-1 ,(string-to-multibyte "file:///tmp/%E9%20a") "/tmp/é a")))
    (let ((file-name-coding-system coding))
      (should (equal (dnd-get-local-file-name uri) name)))))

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
