;;; romacs-remote-coding-tests.el --- A remote file keeps its coding system -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-remote)

(defconst romacs-remote-coding--files
  '(("dos" "a\r\nb\r\n") ("mixed" "a\r\nb\n") ("latin" "caf\351 na\357ve\n")
    ("cookie" ";; -*- coding: latin-1 -*-\ncaf\351\n") ("utf-8" "\316\261\n") ("bom" "\357\273\277abc\r\n")
    ("utf-16" "\377\376a\0b\0\n\0") ("binary" "\0\1\377\376\r\n") ("x.tar" "abc\r\n\351") ("y.tar" "\316\261\r\n")
    ("raw" ";; -*- coding: raw-text -*-\n\316\261\n") ("other-latin" "caf\351\n")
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

(ert-deftest romacs-remote-coding-explicit-iso-2022 ()
  "Both a coding cookie and a read override still decode JIS characters."
  (dolist (header '("" "-*- coding: iso-2022-7bit -*-\n"))
    (let ((file (make-temp-file "iso-" nil ".txt" (concat header "\e$B$\"\e(B\n"))))
      (unwind-protect
          (dolist (name (list file (concat "/mock:h:" file)))
            (with-temp-buffer
              (let ((coding-system-for-read (and (equal header "") 'iso-2022-7bit)))
                (insert-file-contents name)
                (should (eq last-coding-system-used 'iso-2022-7bit-unix))
                (should (equal (buffer-string) (concat header "あ\n"))))))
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
