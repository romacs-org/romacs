;;; jka-compr-damaged-tests.el --- A damaged compressed file is no whole one -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)

(ert-deftest jka-compr-undecided-preserves-escapes ()
  "Decompressed text keeps literal ISO escapes and its file's line endings."
  (skip-unless (executable-find "gzip"))
  (pcase-dolist (`(,suffix ,bytes ,coding ,text)
                 '((".txt.gz" "a\e(Bb\r\n" undecided-dos "a\e(Bb\n")
                   (".el.gz" "; \e$B$\"\e(B\n" prefer-utf-8-unix "; \e$B$\"\e(B\n")
                   (".txt.gz" "a\e(Bb\n" undecided-unix "a\e(Bb\n")
                   (".txt.gz" "a\e(B\0\n" no-conversion "a\e(B\0\n")))
    (let ((file (make-temp-file "escape-" nil suffix)))
      (unwind-protect
          (progn
            (let ((coding-system-for-write 'no-conversion))
              (write-region bytes nil file nil 'silent))
            (with-temp-buffer
              (insert-file-contents file t)
              (should (eq buffer-file-coding-system coding))
              (should (eq enable-multibyte-characters (not (eq coding 'no-conversion))))
              (should (equal (buffer-string) text))))
        (delete-file file)))))

(ert-deftest jka-compr-damaged-bzip2-is-an-error ()
  "Opened as if whole, the text that was left would be saved over the rest."
  (skip-unless (executable-find "bzip2"))
  (let ((file (make-temp-file "damaged-" nil ".bz2")))
    (unwind-protect
        (progn
          (with-temp-file file (dotimes (i 100000) (insert (number-to-string i) "\n")))
          (let ((size (file-attribute-size (file-attributes file))))
            (should (zerop (call-process "truncate" nil nil nil "-s" (number-to-string (/ size 2)) file))))
          (should-error (with-temp-buffer (insert-file-contents file)) :type 'compression-error))
      (delete-file file))))

;;; jka-compr-damaged-tests.el ends here
