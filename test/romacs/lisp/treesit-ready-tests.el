;;; treesit-ready-tests.el --- Tree-sitter on byte visits  -*- lexical-binding: t -*-

(require 'ert)
(require 'ert-x)
(require 'treesit)
(require 'c-ts-mode)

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

(provide 'treesit-ready-tests)
;;; treesit-ready-tests.el ends here
