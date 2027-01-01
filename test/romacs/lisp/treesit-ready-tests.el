;;; treesit-ready-tests.el --- Tree-sitter on byte visits  -*- lexical-binding: t -*-

(require 'ert)
(require 'ert-x)
(require 'cl-lib)
(require 'treesit)
(require 'c-ts-mode)
(require 'json-ts-mode)

(ert-deftest treesit-ready-requires-multibyte-text ()
  (with-temp-buffer
    (when (treesit-language-available-p 'c)
      (should (treesit-ready-p 'c t)))
    (set-buffer-multibyte nil)
    (should-not (treesit-ready-p 'c t))
    (should-not (treesit-ready-p '(c) 'message))))

(ert-deftest treesit-ready-c-byte-visit-then-decode ()
  "C mode must finish on bytes and parse the same buffer after decoding."
  (skip-unless (treesit-language-available-p 'c))
  (ert-with-temp-file file :suffix ".c" :text "int n;\n"
    (let* ((major-mode-remap-alist '((c-mode . c-ts-mode)))
           (visits nil)
           ;; A mode error during a visit can leave major-mode set but skip its hook.
           (c-ts-mode-hook (cons (lambda () (push enable-multibyte-characters visits))
                                 c-ts-mode-hook))
           (buffer (let ((coding-system-for-read 'no-conversion))
                     (find-file-noselect file))))
      (unwind-protect
          (with-current-buffer buffer
            (should-not enable-multibyte-characters)
            (let ((coding-system-for-read 'utf-8))
              (revert-buffer nil t))
            (should enable-multibyte-characters)
            (should (memq 'c (mapcar #'treesit-parser-language (treesit-parser-list))))
            (should (equal visits '(t nil))))
        (kill-buffer buffer)))))

(ert-deftest treesit-ready-direct-modes-on-bytes ()
  "Installed grammars must not cause parser creation on raw bytes."
  (require 'csharp-mode)
  (require 'ruby-ts-mode)
  (require 'php-ts-mode)
  (require 'java-ts-mode)
  (dolist (mode '(json-ts-mode html-ts-mode mhtml-ts-mode java-ts-mode
                  csharp-ts-mode ruby-ts-mode php-ts-mode))
    (ert-info ((symbol-name mode))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert (unibyte-string 255))
        (cl-letf (((symbol-function 'treesit-ensure-installed) #'always))
          (funcall mode))
        (should (eq major-mode mode))
        (should-not enable-multibyte-characters)
        (should-not treesit-primary-parser)))))

(ert-deftest treesit-ready-json-byte-visit-then-decode ()
  "Reverting a byte visit as UTF-8 restores the JSON parser."
  (skip-unless (treesit-language-available-p 'json))
  (ert-with-temp-file file :suffix ".json" :text "[\"α\"]"
    (let* ((visits nil)
           (json-ts-mode-hook (list (lambda () (push enable-multibyte-characters visits))))
           (buffer (let ((coding-system-for-read 'no-conversion))
                     (find-file-noselect file))))
      (unwind-protect
          (with-current-buffer buffer
            (should (eq major-mode 'json-ts-mode))
            (should-not enable-multibyte-characters)
            (should (equal visits '(nil)))
            (let ((coding-system-for-read 'utf-8))
              (revert-buffer nil t))
            (should (equal (buffer-string) "[\"α\"]"))
            (should (equal visits '(t nil)))
            (should (eq (treesit-parser-language treesit-primary-parser) 'json)))
        (kill-buffer buffer)))))

(provide 'treesit-ready-tests)
;;; treesit-ready-tests.el ends here
