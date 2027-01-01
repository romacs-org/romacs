;;; romacs-guards-escapes-tests.el --- Byte inputs and Unicode ranges -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state))
(require 'bindat)
(require 'eglot)
(require 'library-scan)
(require 'pcomplete)
(require 'romacs-agent-log-core)
(require 'uuid)

(ert-deftest romacs-guards-bindat-unpacks-ascii-text ()
  (let ((spec '((byte u8))))
    (should (equal (bindat-unpack spec (string-to-multibyte "A")) '((byte . 65))))
    (should-error (bindat-unpack spec "λ"))))

(ert-deftest romacs-guards-bindat-packs-into-the-callers-bytes ()
  (let ((spec '((byte u8)))
        (fields '((byte . 255)))
        (raw (unibyte-string 0)))
    (should-error (bindat-pack spec fields (string-to-multibyte "A")))
    (bindat-pack spec fields raw)
    (should (equal raw (unibyte-string 255)))))

(ert-deftest romacs-guards-uuid-requires-sixteen-bytes ()
  (let ((text (string-to-multibyte "0123456789abcdef")))
    (should (equal (uuid-to-bytes (uuid-from-bytes text)) (string-to-unibyte text))))
  (dolist (invalid '("short" "0123456789abcdefg" "é" "λ" "0123456789abcdeé" "0123456789abcdeλ" [0]))
    (should-error (uuid-from-bytes invalid) :type 'uuid-invalid-bytes)))

(ert-deftest romacs-escapes-pcomplete-counts-exact-suffix-characters ()
  (let ((case-fold-search t))
    (should (= 4 (pcomplete--common-suffix "same" "same")))
    (should (= 0 (pcomplete--common-suffix "" "text")))
    (should (= 0 (pcomplete--common-suffix "text" "")))
    (should (= 0 (pcomplete--common-suffix "ab" "cd")))
    (should (= 2 (pcomplete--common-suffix "a\nb" "c\nb")))
    (should (= 1 (pcomplete--common-suffix "Ab" "ab")))
    (should (= 2 (pcomplete--common-suffix "αβγ" "βγ")))))

(ert-deftest romacs-escapes-eglot-utf-8-counts-raw-bytes-once ()
  (with-temp-buffer
    (insert "aλ🙂b" (string (unibyte-char-to-multibyte #xff)) "xy")
    (let ((pos (point-min)))
      (dolist (offset '(0 1 3 7 8 9 10 11))
        (eglot-move-to-utf-8-linepos offset)
        (should (= (point) pos))
        (should (= (eglot-utf-8-linepos) offset))
        (setq pos (1+ pos))))))

(ert-deftest romacs-escapes-raw-bytes-are-distinct-from-latin-1 ()
  (let ((mixed (concat "ÿ" (string (unibyte-char-to-multibyte #xff)))))
    (should (equal "ÿ�" (romacs-agent-log--sealed mixed)))
    (should (equal "�" (romacs-agent-log--sealed "\377")))
    (should (library-scan--raw-p mixed))
    (should (library-scan--raw-p "\377"))
    (should-not (library-scan--raw-p "ÿ"))))

(provide 'romacs-guards-escapes-tests)
;;; romacs-guards-escapes-tests.el ends here
