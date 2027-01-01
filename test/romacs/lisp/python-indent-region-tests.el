;;; python-indent-region-tests.el --- Syntax properties around python-indent-region  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; `python-indent-region' holds syntax properties still while it moves lines.
;; Text after the region must get them all the same.

;;; Code:

(require 'ert)
(require 'python)

(ert-deftest python-indent-region-leaves-later-strings-propertized ()
  "A string after the region that nothing propertized yet is still a string."
  (with-temp-buffer
    (insert "def f():\n  x = 1\n    y = 2\n" (make-string 40000 ?\n)
            "y = \"\"\"it's\nz\n\"\"\"\n")
    (let ((python-indent-guess-indent-offset nil)) (python-mode))
    (python-indent-region (point-min) 25)
    (goto-char (point-min))
    (should (search-forward "\n    x = 1\n    y = 2\n" nil t))
    (search-forward "\nz")
    (should (eq t (nth 3 (syntax-ppss))))))

(ert-deftest python-mode-registers-dedent-in-active-eldoc-table ()
  (let ((python-indent-guess-indent-offset nil)
        (command 'python-indent-dedent-line-backspace)
        (parent (symbol-function 'prog-mode))
        (complete (symbol-function 'all-completions))
        (scans 0))
    (dolist (local '(nil t))
      (with-temp-buffer
        (let ((eldoc-message-commands (obarray-make))
              (table (obarray-make)))
          (cl-letf (((symbol-function 'prog-mode)
                     (lambda ()
                       (funcall parent)
                       (when local (setq-local eldoc-message-commands table))))
                    ((symbol-function 'all-completions)
                     (lambda (prefix &rest args)
                       (when (equal prefix (symbol-name command)) (cl-incf scans))
                       (apply complete prefix args))))
            (dolist (mode '(python-mode python-ts-mode))
              (funcall mode)
              (when local
                (should (local-variable-p 'eldoc-message-commands))
                (should (eq table eldoc-message-commands)))
              (should (intern-soft (symbol-name command) eldoc-message-commands))
              (eldoc-remove-command command)
              (should-not (intern-soft (symbol-name command) eldoc-message-commands)))))))
    (should (zerop scans))))

(provide 'python-indent-region-tests)
;;; python-indent-region-tests.el ends here
