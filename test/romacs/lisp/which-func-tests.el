;;; which-func-tests.el --- Which Function mode and large files  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'which-func)
(require 'conf-mode)

(defun which-func-tests--visit (maxout)
  "Visit a file of two sections with `which-func-maxout' MAXOUT.
Return whether opening indexed it, whether the idle update then did, and
the name shown once Imenu was used."
  ;; No name `add-log-current-defun' would guess: only the index has them.
  (let ((file (make-temp-file "which-func-" nil ".ini" "[one]\n1=1\n[two]\n2=2\n"))
        (which-func-maxout maxout)
        (mode which-function-mode))
    (unwind-protect
        (progn
          (which-function-mode 1)
          (with-current-buffer (find-file-noselect file)
            (unwind-protect
                (save-window-excursion
                  (switch-to-buffer (current-buffer))
                  (goto-char (point-max))
                  (list (and imenu--index-alist t)
                        (progn (which-func-update) (and imenu--index-alist t))
                        (progn (imenu--make-index-alist t) (which-function))))
              (kill-buffer))))
      (which-function-mode (if mode 1 -1))
      (delete-file file))))

(ert-deftest which-func-leaves-a-large-file-until-imenu-is-used ()
  (should (equal (which-func-tests--visit 10) '(nil nil "2")))
  (should (equal (which-func-tests--visit 1000) '(t t "2"))))

;;; which-func-tests.el ends here
