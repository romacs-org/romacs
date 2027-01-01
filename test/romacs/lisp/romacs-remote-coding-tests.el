;;; romacs-remote-coding-tests.el --- A remote file keeps its coding system -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-remote)

(defconst romacs-remote-coding--files
  '(("dos" "a\r\nb\r\n") ("mixed" "a\r\nb\n") ("latin" "caf\351 na\357ve\n")
    ("cookie" ";; -*- coding: latin-1 -*-\ncaf\351\n") ("utf-8" "\316\261\n") ("bom" "\357\273\277abc\r\n")
    ("utf-16" "\377\376a\0b\0\n\0") ("binary" "\0\1\377\376\r\n") ("x.tar" "abc\r\n\351") ("y.tar" "\316\261\r\n")
    ("raw" ";; -*- coding: raw-text -*-\n\316\261\n") ("other-latin" "-*- coding: latin-1 -*-\ncaf\351\n")
    ("esc.txt" "a\e(Bb\n" undecided-unix "a\e(Bb\n" "x\n")
    ("esc.el" "; \e(B\n" prefer-utf-8-unix "; \e(B\n" "x\n")
    ("esc-dos" "a\e$B$\"\e(Bb\r\n" undecided-dos "a\e$B$\"\e(Bb\n" "x\r\n")
    ("esc-mac" "a\e(Bb\r" undecided-mac "a\e(Bb\n" "x\r")
    ("esc-nul" "a\e(B\0\r\n" no-conversion "a\e(B\0\r\n" "x\n")
    ("esc-nul-lf" "a\e(B\0\n" no-conversion "a\e(B\0\n" "x\n"))
  "Name and bytes, optionally followed by expected coding, text and appended bytes.")

(defvar romacs-remote-coding--asked nil)

(defun romacs-remote-coding--choose (from to &rest args)
  "Answer UTF-8 for text with an alpha Latin-1 cannot hold; else choose as usual."
  (if (and (integerp from) (eq (coding-system-base buffer-file-coding-system) 'iso-latin-1)
           (string-search "α" (buffer-substring from to)))
      (progn (setq romacs-remote-coding--asked t) 'utf-8-unix)
    (apply #'select-safe-coding-system from to args)))

(defun romacs-remote-coding--edit (name bytes text)
  "Visit BYTES as NAME, add TEXT, and return saved bytes, prompt flag, coding and original text."
  (let ((coding-system-for-write 'no-conversion))
    (write-region bytes nil (file-local-name name) nil 'silent))
  (let* ((romacs-remote-coding--asked nil)
         (select-safe-coding-system-function 'romacs-remote-coding--choose)
         (buffer (let ((auto-mode-alist nil)) (find-file-noselect name))))
    (unwind-protect
        (with-current-buffer buffer
          (let ((coding buffer-file-coding-system) (original (buffer-string)))
            (goto-char (point-max))
            (insert text)
            (let ((make-backup-files nil)) (save-buffer))
            (with-temp-buffer
              (set-buffer-multibyte nil)
              (insert-file-contents-literally (file-local-name name))
              (list (buffer-string) romacs-remote-coding--asked coding original))))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer))))

(ert-deftest romacs-remote-coding-saves-the-bytes-a-local-file-would ()
  "Visiting, changing and saving a remote file converts nothing else in it,
and text its coding system cannot hold is asked about, not dropped."
  (let ((dir (file-name-as-directory (make-temp-file "remote-coding-" t))))
    (unwind-protect
        (pcase-dolist (`(,name ,bytes . ,expected) romacs-remote-coding--files)
          (let* ((text (if (equal name "other-latin") "α\n" "x\n"))
                 (file (concat dir name))
                 (remote (romacs-remote-coding--edit (concat "/mock:h:" file) bytes text)))
            (if expected
                (pcase-let ((`(,coding ,original ,suffix) expected))
                  (should (equal remote (list (concat bytes suffix) nil coding original))))
              (let ((local (romacs-remote-coding--edit file bytes text)))
                (should (equal (list name (car remote) (cadr remote))
                               (list name (car local) (cadr local))))))))
      (delete-directory dir t))))

(ert-deftest romacs-local-coding-saves-literal-escapes ()
  "Native visits must also keep the exact text, coding and saved bytes."
  (let ((dir (file-name-as-directory (make-temp-file "local-coding-" t))))
    (unwind-protect
        (pcase-dolist (`(,name ,bytes . ,expected) romacs-remote-coding--files)
          (when expected
            (pcase-let ((`(,coding ,original ,suffix) expected))
              (should (equal (romacs-remote-coding--edit (concat dir name) bytes "x\n")
                             (list (concat bytes suffix) nil coding original))))))
      (delete-directory dir t))))

(defun romacs-remote-coding--revert-escapes (host)
  "Return the text and coding after reverting a file on HOST through REPLACE."
  (let ((file (make-temp-file "escape-revert-" nil ".txt" "aoldb\n")))
    (unwind-protect
        (with-current-buffer (find-file-noselect (concat host file))
          (unwind-protect
              (progn
                (let ((coding-system-for-write 'no-conversion))
                  (write-region "a\e(Bb\r\n" nil file nil 'silent))
                (set-file-times file 1000)
                (revert-buffer t t)
                (list (buffer-string) buffer-file-coding-system))
            (kill-buffer)))
      (delete-file file))))

(ert-deftest romacs-remote-coding-revert-preserves-escapes ()
  (should (equal (romacs-remote-coding--revert-escapes "/mock:h:") '("a\e(Bb\n" undecided-dos))))

(ert-deftest romacs-local-coding-revert-preserves-escapes ()
  (let ((before inhibit-iso-escape-detection))
    (should (equal (romacs-remote-coding--revert-escapes "") '("a\e(Bb\n" undecided-dos)))
    (should (eq inhibit-iso-escape-detection before))))

(defun romacs-remote-coding--paths (bytes check)
  "Call CHECK on local, mock and gzip files containing BYTES."
  (let* ((file (make-temp-file "coding-" nil ".txt"))
         (gzip (concat file ".gz")))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'no-conversion))
            (write-region bytes nil file nil 'silent)
            (write-region bytes nil gzip nil 'silent))
          (dolist (name (list file (concat "/mock:h:" file) gzip))
            (ert-info ((format "%s, bytes %S" name bytes))
              (with-temp-buffer (funcall check name)))))
      (delete-file file)
      (when (file-exists-p gzip) (delete-file gzip)))))

(defun romacs-remote-coding--read (input override expected text)
  "Read INPUT with OVERRIDE and check EXPECTED coding, TEXT and octets."
  (let ((bytes (string-to-unibyte input)))
    (romacs-remote-coding--paths
     bytes
     (lambda (name)
       (let ((coding-system-for-read override))
         (insert-file-contents name))
       (let ((coding last-coding-system-used))
         (should (eq coding expected))
         (should (equal (buffer-string) text))
         (should (equal (encode-coding-string (buffer-string) coding) bytes)))))))

(defun romacs-remote-coding--raw (bytes)
  "Check that BYTES survive as literal raw text on each file path."
  (romacs-remote-coding--read bytes nil 'raw-text-unix (string-to-multibyte bytes)))

(ert-deftest romacs-remote-coding-high-bytes-without-controls ()
  "SS2 and SS3 still participate in ordinary detection."
  (with-coding-priority '(utf-8 iso-2022-7bit iso-latin-1)
    (romacs-remote-coding--raw "\216ivot caf\351\n")
    (romacs-remote-coding--raw "caf\216 cr\217me\n")
    (romacs-remote-coding--read "caf\351 na\357ve\n" nil 'iso-latin-1-unix "café naïve\n"))
  (with-coding-priority (get-language-info "Chinese-GB" 'coding-priority)
    (romacs-remote-coding--read "\304\343\272\303\n" nil 'chinese-iso-8bit-unix "你好\n"))
  (with-coding-priority (get-language-info "Japanese" 'coding-priority)
    (romacs-remote-coding--read "\244\242\244\244\n" nil 'japanese-iso-8bit-unix "あい\n")
    (romacs-remote-coding--read "\216\261\217\242\257\n" nil 'japanese-iso-8bit-unix "ｱ˘\n")))

(ert-deftest romacs-remote-coding-high-bytes-with-controls ()
  "Neither ISO detection nor elimination may consume ESC, SO or SI."
  (with-coding-priority '(utf-8 iso-2022-7bit iso-latin-1)
    (romacs-remote-coding--raw "\e(B\e[mcaf\216\n")
    (romacs-remote-coding--read "\16abcd\17\351\n" nil 'iso-latin-1-unix "\16abcd\17é\n"))
  (with-coding-priority (get-language-info "Chinese-GB" 'coding-priority)
    (dolist (bytes '("\223hi\224 \e(B\e[m\n" "caf\351 \e(B\e[m\n" "caf\351\16\n" "caf\351\17\n"))
      (romacs-remote-coding--raw bytes))))

(ert-deftest romacs-remote-coding-undecided-subsidiaries ()
  (define-coding-system-alias 'romacs-test-dos 'undecided-dos)
  (dolist (coding '(undecided-dos dos romacs-test-dos prefer-utf-8))
    (romacs-remote-coding--read "a\e(Bb\0\n" coding 'no-conversion "a\e(Bb\0\n")
    (romacs-remote-coding--read "a\e(Bb\r\n" coding
                                (if (eq coding 'prefer-utf-8) 'prefer-utf-8-dos coding)
                                "a\e(Bb\n")))

(ert-deftest romacs-remote-coding-undecided-null-save ()
  "A fixed DOS read must not add CR to a NUL file on save."
  (define-coding-system-alias 'romacs-test-dos 'undecided-dos)
  (dolist (coding-system-for-read '(undecided-dos dos romacs-test-dos prefer-utf-8))
    (dolist (host '("" "/mock:h:"))
      (let ((file (make-temp-file "null-save-" nil ".txt")))
        (unwind-protect
            (should (equal (romacs-remote-coding--edit (concat host file) "a\e(Bb\0\n" "x\n")
                           '("a\e(Bb\0\nx\n" nil no-conversion "a\e(Bb\0\n")))
          (delete-file file))))))

(ert-deftest romacs-remote-coding-undecided-null-attribute ()
  "Omit the ISO attribute, and exercise each NUL policy with both flag values."
  (pcase-dolist (`(,coding ,attribute) '((romacs-test-null nil)
                                         (romacs-test-null-conditional 0)
                                         (romacs-test-null-always t)))
    (define-coding-system coding "File detection test."
      :coding-type 'undecided :mnemonic ?- :charset-list '(ascii)
      :inhibit-null-byte-detection attribute)
    (dolist (inhibit-null-byte-detection '(nil t))
      (let ((ignore-null (or (eq attribute t) (and attribute inhibit-null-byte-detection))))
        (romacs-remote-coding--read
         "a\e(Bb\0\r\n" coding
         (if ignore-null (coding-system-change-eol-conversion coding 1) 'no-conversion)
         (if ignore-null "a\e(Bb\0\n" "a\e(Bb\0\r\n"))))))

(ert-deftest romacs-remote-coding-explicit-iso-2022 ()
  "Both a coding cookie and a read override still decode JIS characters."
  (dolist (header '("" "-*- coding: iso-2022-7bit -*-\n"))
    (romacs-remote-coding--paths
     (concat header "\e$B$\"\e(B\n")
     (lambda (name)
       (let ((coding-system-for-read (and (equal header "") 'iso-2022-7bit)))
         (insert-file-contents name)
         (should (eq last-coding-system-used 'iso-2022-7bit-unix))
         (should (equal (buffer-string) (concat header "あ\n"))))))))

(defun romacs-remote-coding--iso-save (bytes)
  "Check the cookie and designations in BYTES after a local and mock save."
  (let* ((file (make-temp-file "iso-save-" nil ".txt"))
         (header "-*- coding: iso-2022-7bit -*-\n")
         (input (concat header bytes)))
    (unwind-protect
        (dolist (host '("" "/mock:h:"))
          (let ((saved (romacs-remote-coding--edit (concat host file) input "x\n")))
            (should (eq (nth 2 saved) 'iso-2022-7bit-unix))
            (should (equal (car saved) (concat input "x\n")))))
      (delete-file file))))

(ert-deftest romacs-remote-coding-iso-2022-designations ()
  "The same hiragana can have a different source charset at each position."
  (define-coding-system 'romacs-test-iso-bol "Designate at the start of a line."
    :coding-type 'iso-2022 :mnemonic ?J :charset-list 'iso-2022
    :designation [(ascii t) nil nil nil]
    :flags '(short ascii-at-eol ascii-at-cntl 7-bit designation designate-at-bol))
  (let ((order (charset-priority-list))
        (jis "\e$B$\"") (gb "\e$A$\"") (end "\e(B\n"))
    (unwind-protect
        (dolist (first '(chinese-gb2312 japanese-jisx0208))
          (set-charset-priority first)
          (let ((fresh (concat (if (eq first 'chinese-gb2312) gb jis) end)))
            (let* ((other (if (eq first 'chinese-gb2312) jis gb))
                   (original (concat other end))
                   (text (decode-coding-string original 'iso-2022-7bit-unix)))
              (should (equal (encode-coding-string (concat text "あ\n") 'iso-2022-7bit-unix)
                             (concat original fresh))))
            (dolist (prop '(nil no-such-charset ascii))
              (let ((text (if prop (propertize "あ\n" 'charset prop) "あ\n")))
                (should (equal (encode-coding-string text 'iso-2022-7bit-unix) fresh)))))
          (dolist (pair (list jis (concat jis gb) (concat gb jis)))
            (let* ((bytes (concat pair end))
                   (text (decode-coding-string bytes 'iso-2022-7bit-unix)))
              (dolist (coding '(iso-2022-7bit-unix romacs-test-iso-bol-unix))
                (should (equal (encode-coding-string text coding) bytes)))
              (romacs-remote-coding--iso-save bytes))))
      (apply #'set-charset-priority order))))

(ert-deftest romacs-remote-coding-iso-2022-region ()
  "The first line expands to CRLF after clipping the source to a region."
  (let ((file (make-temp-file "iso-region-"))
        (bytes "x\r\n\e$B$\"\e$A$\"\e(B\r\n")
        (coding-system-for-write 'iso-2022-7bit-dos))
    (unwind-protect
        (with-temp-buffer
          (insert "αβ" (decode-coding-string bytes coding-system-for-write) "γ")
          (narrow-to-region 3 (1- (point-max)))
          (should (equal (encode-coding-region (point-min) (point-max) coding-system-for-write t) bytes))
          (write-region (point-min) (point-max) file nil 'silent)
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally file)
            (should (equal (buffer-string) bytes))))
      (delete-file file))))

(ert-deftest romacs-remote-coding-iso-2022-restricted ()
  "A GB property cannot authorize a GB designation in ISO-2022-JP."
  (let ((file (make-temp-file "iso-jp-"))
        (coding-system-for-write 'iso-2022-jp-unix)
        (shared (decode-coding-string "\e$A$\"\e(B" 'iso-2022-7bit-unix))
        (only-gb (decode-coding-string "\e$A0.\e(B" 'iso-2022-7bit-unix)))
    (unwind-protect
        (progn
          (should (equal only-gb "爱"))
          (should (equal (encode-coding-string shared coding-system-for-write) "\e$B$\"\e(B"))
          (write-region shared nil file nil 'silent)
          (should-error (write-region only-gb nil file nil 'silent))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally file)
            (should (equal (buffer-string) "\e$B$\"\e(B"))))
      (delete-file file))))

(ert-deftest romacs-remote-coding-callback-isolation ()
  (romacs-remote-coding--paths
   "a\e(Bb\r\n"
   (lambda (name)
     (dolist (initial '(nil t))
       (dolist (outcome '(nil error quit))
         (let* ((inhibit-iso-escape-detection initial)
                (seen nil)
                (set-auto-coding-function
                 (lambda (_path _length)
                   (push inhibit-iso-escape-detection seen)
                   (when outcome (signal outcome nil))
                   'undecided)))
           (should (eq outcome (condition-case nil
                                   (progn (insert-file-contents name) nil)
                                 (error 'error) (quit 'quit))))
           (should (equal seen (list initial)))
           (should (eq inhibit-iso-escape-detection initial))))))))

(defvar romacs-remote-coding--loaded nil)

(ert-deftest romacs-remote-coding-non-file-detection ()
  "The string, region, process and Lisp loader retain their own detection."
  (let ((bytes "a\e(Bb\r\n") (inhibit-iso-escape-detection nil))
    (should (equal (decode-coding-string bytes 'undecided) "ab\n"))
    (with-temp-buffer
      (insert bytes)
      (decode-coding-region (point-min) (point-max) 'undecided)
      (should (equal (buffer-string) "ab\n")))
    (with-temp-buffer
      (let ((coding-system-for-read 'undecided))
        (should (zerop (call-process "printf" nil t nil bytes))))
      (should (equal (buffer-string) "ab\n")))
    (let ((file (make-temp-file "coding-" nil ".el" "(setq romacs-remote-coding--loaded \"a\e(Bb\")\n"))
          (romacs-remote-coding--loaded nil))
      (unwind-protect
          (progn (load file nil t t)
                 (should (equal romacs-remote-coding--loaded "a\e(Bb")))
        (delete-file file)))))

(ert-deftest romacs-remote-coding-revert-keeps-point-and-markers ()
  "A revert touches only the text that changed on the host."
  (let ((file (make-temp-file "remote-revert-")))
    (unwind-protect
        (with-current-buffer (progn (write-region "one\ntwo\nthrée\n" nil file nil 'silent)
                                    (find-file-noselect (concat "/mock:h:" file)))
          (search-forward "tw")
          (let ((marker (copy-marker (1+ (point)))))
            (write-region "zero\none\ntwo\nthrée\n" nil file nil 'silent)
            (set-file-times file 1000)
            (revert-buffer t t)
            (should (equal (buffer-string) "zero\none\ntwo\nthrée\n"))
            (should (equal (buffer-substring (- marker 3) marker) "two")))
          ;; The shared suffix must stop before it overlaps the prefix.
          (dolist (text '("top\nx\nx\nend\n" "top\nx\nend\n" "top\nx\nx\nend\n"))
            (write-region text nil file nil 'silent)
            (set-file-times file (length text))
            (revert-buffer t t)
            (should (equal (buffer-string) text)))
          (kill-buffer))
      (delete-file file))))

;; Comparing the two texts in full takes seconds at this size, and grows
;; with its square.
(ert-deftest romacs-remote-coding-revert-of-a-changed-file-is-as-a-local-one ()
  "A file that changed throughout reverts at once, and leaves point where a local one does."
  (let* ((file (make-temp-file "remote-revert-"))
         (text (lambda (word) (concat "top\n" (mapconcat (lambda (n) (format "%s %d é\n" word (* n 7))) (number-sequence 1 4000)) "end\n")))
         (reverted
          (lambda (name)
            (write-region (funcall text "old") nil file nil 'silent)
            (with-current-buffer (find-file-noselect name)
              (let ((end (copy-marker (- (point-max) 4))) (start (float-time (get-internal-run-time))))
                (goto-char 5000)
                (write-region (funcall text "changed") nil file nil 'silent)
                (set-file-times file 1000)
                (revert-buffer t t)
                (should (< (- (float-time (get-internal-run-time)) start) 1))
                (prog1 (list (buffer-string) (point) (marker-position end))
                  (kill-buffer)))))))
    (unwind-protect
        (let ((local (funcall reverted file)))
          (should (equal (car local) (funcall text "changed")))
          (should (equal (funcall reverted (concat "/mock:h:" file)) local)))
      (delete-file file))))

;;; romacs-remote-coding-tests.el ends here
