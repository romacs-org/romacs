;;; org-element-persist-hash-tests.el --- A stored cache is current in any coding  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'ert-x)
(require 'org-element)
(require 'org-persist)

(ert-deftest org-element-persist-hash-ignores-the-file-coding ()
  "The hash that says a stored cache is current is the one stored with it.
Raw bytes must not ask for a coding system either."
  (let ((org-element-cache-persistent t)
        (org-element-use-cache t))
    (dolist (coding '(utf-8-unix utf-8-dos iso-8859-7))
      (dolist (text (list "* Άλφα\nβήτα\n"
                          (format "* A\n%cβ\n" (unibyte-char-to-multibyte 200))))
        (ert-with-temp-file file :suffix ".org"
          (let ((buffer (find-file-noselect file)))
            (unwind-protect
                (with-current-buffer buffer
                  (insert text)
                  (setq buffer-file-coding-system coding)
                  (ert-info ((format "%s %S" coding text))
                    (cl-letf (((symbol-function 'read-coding-system)
                               (lambda (&rest _) (ert-fail "Asked for a coding system"))))
                      (let ((stored (org-persist--normalize-associated buffer)))
                        (should-not (org-element--cache-persist-before-read
                                     '(elisp org-element--cache) stored))
                        (insert "more")
                        (should (eq 'forbid (org-element--cache-persist-before-read
                                             '(elisp org-element--cache) stored)))))))
              (with-current-buffer buffer (set-buffer-modified-p nil))
              (kill-buffer buffer))))))))

(provide 'org-element-persist-hash-tests)
;;; org-element-persist-hash-tests.el ends here
