;;; romacs-find-file-tests.el --- Local file visits  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'ert-x)
(require 'romacs-find-file)

(defvar romacs-gui-preserve-mode-line)
(defvar romacs-gui-visits)

(ert-deftest romacs-find-file-fresh-without-gui ()
  (ert-with-temp-file file :suffix ".txt" :text "original"
    (let* ((find-file-hook (list (lambda () (setq-local mode-line-format '("hook")))))
           (buffer (romacs-find-file-noselect file)))
      (unwind-protect
          (with-current-buffer buffer
            (should (equal (buffer-string) "original"))
            (should (equal mode-line-format '("hook")))
            (should-not (boundp 'romacs-gui-preserve-mode-line))
            (should-not (boundp 'romacs-gui-visits)))
        (kill-buffer buffer)))))

(ert-deftest romacs-find-file-reuse-without-gui ()
  (ert-with-temp-file file :suffix ".txt"
    (let ((buffer (find-file-noselect file)))
      (unwind-protect
          (with-current-buffer buffer
            (insert "unsaved")
            (should (eq (romacs-find-file-noselect file) buffer))
            (should-not (boundp 'romacs-gui-visits))
            (let ((romacs-gui-visits nil))
              (should (eq (romacs-find-file-noselect file) buffer))
              (should (equal romacs-gui-visits (list buffer))))
            (should (equal (buffer-string) "unsaved"))
            (should (buffer-modified-p)))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)))))

(ert-deftest romacs-find-file-gui-mode-line-and-registration ()
  (dolist (preserve '(nil t))
    (ert-with-temp-file file :suffix ".txt"
      (let* ((romacs-gui-preserve-mode-line preserve)
             (romacs-gui-visits nil)
             (find-file-hook (list (lambda () (setq-local mode-line-format '("hook")))))
             (buffer (romacs-find-file-noselect file)))
        (unwind-protect
            (with-current-buffer buffer
              (if preserve
                  (should (equal mode-line-format '("hook")))
                (should (member '(:eval (if (romacs-gui-dirty-p) "*" "-"))
                                mode-line-format)))
              (should (equal romacs-gui-visits (list buffer)))
              (should (eq (romacs-find-file-noselect file) buffer))
              (should (equal romacs-gui-visits (list buffer))))
          (kill-buffer buffer))))))

;;; romacs-find-file-tests.el ends here
