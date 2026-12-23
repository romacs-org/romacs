;;; eshell-banner-tests.el --- Eshell greets as Romacs  -*- lexical-binding: t -*-

;;; Commentary:

;; GNU's em-prompt-test/forward-backward-paragraph tests look for its own
;; banner text, so they fail here (LISP-OWN-NAME).  This is their check of
;; paragraph motion over the banner Romacs shows.

;;; Code:

(require 'ert)
(require 'eshell)
(require 'em-banner)
(require 'em-prompt)

(ert-deftest eshell-banner-paragraph-motion ()
  "Paragraph motion goes from the first prompt to the banner, and back."
  (let* ((eshell-directory-name (make-temp-file "eshell" t))
         (eshell-buffer-name "*eshell-banner-tests*")
         (buffer (save-window-excursion (eshell t))))
    (unwind-protect
        (with-current-buffer buffer
          (goto-char (point-max))
          (let ((prompt (field-beginning (1- (point)))))
            (eshell-backward-paragraph 2)
            (should (looking-back "Welcome to the Romacs shell\n" (point-min)))
            (eshell-backward-paragraph)
            (should (bobp))
            (eshell-forward-paragraph 2)
            (should (>= (point) prompt))))
      (let (kill-buffer-query-functions)
        (kill-buffer buffer))
      (delete-directory eshell-directory-name t))))

;;; eshell-banner-tests.el ends here
