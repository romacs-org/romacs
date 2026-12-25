;;; dired-first-use-tests.el --- What the first Dired leaves for later  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; One test, as its order matters: a guess loads dired-aux for good.

;;; Code:

(require 'ert)
(require 'dired)

(declare-function dired-guess-default "dired-aux" (files))

(ert-deftest dired-first-use-leaves-dired-aux-and-tar-for-later ()
  "A first Dired reads names without dired-aux; a guess looks for GNU tar."
  (let ((dir (make-temp-file "dired-first-use" t)))
    (unwind-protect
        (with-current-buffer (dired-noselect dir)
          (write-region "" nil (expand-file-name "a.tar" dir) nil 'silent)
          (revert-buffer)
          (should (dired-goto-file (expand-file-name "a.tar" dir)))
          (should (equal (dired-get-filename 'no-dir) "a.tar"))
          (should-not (featurep 'dired-aux))
          (should (eq dired-guess-shell-gnutar 'unspecified))
          ;; The context menu guesses commands for the file under the mouse.
          (switch-to-buffer (current-buffer))
          (let ((click `(mouse-3 (,(selected-window) ,(point) (0 . 0) 0))))
            (should (memq #'dired-mouse-find-file
                          (flatten-tree (dired-context-menu (make-sparse-keymap) click)))))
          (kill-buffer))
      (delete-directory dir t)))
  ;; The guesses read the option raw: a symbol in it would be an error.
  (should (string-suffix-p "tar xvf" (car (dired-guess-default '("a.tar")))))
  (should (string-suffix-p "tar" (or dired-guess-shell-gnutar "tar"))))

(provide 'dired-first-use-tests)
;;; dired-first-use-tests.el ends here
