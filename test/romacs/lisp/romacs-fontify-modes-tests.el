;;; romacs-fontify-modes-tests.el --- Shared Font Lock scheduling  -*- lexical-binding: t; -*-

(require 'ert)
(require 'romacs-fontify)

(ert-deftest romacs-fontify-uses-the-active-mode ()
  (let ((romacs-fontify-isolate-modes t))
    (dolist (mode '(sh-mode css-mode emacs-lisp-mode org-mode))
      (with-temp-buffer
        (funcall mode)
        (should (romacs-fontify--mode-p))
        (let ((romacs-fontify-isolate-modes nil))
          (should-not (romacs-fontify--mode-p)))
        (let ((romacs-fontify-isolate-modes '((emacs-lisp-mode))))
          (should (eq (and (romacs-fontify--mode-p) t) (eq mode 'emacs-lisp-mode))))))
    ;; A parser serves the session at any size, asked for by name or not.
    (dolist (mode '(rust-ts-mode python-mode c-ts-mode))
      (with-temp-buffer
        (funcall mode)
        (should-not (romacs-fontify--mode-p))
        (let ((romacs-fontify-isolate-modes (list (list major-mode))))
          (should-not (romacs-fontify--mode-p)))))
    (with-temp-buffer
      (special-mode)
      (should-not (romacs-fontify--mode-p)))))

(provide 'romacs-fontify-modes-tests)
;;; romacs-fontify-modes-tests.el ends here
