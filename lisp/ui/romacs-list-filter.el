;;; romacs-list-filter.el --- A list's filter, read as it is typed  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Every list reads its filter with `romacs-list-read-filter', which
;; romacs-list.el autoloads; what it then shows is the list's own.

;;; Code:

(defun romacs-list-read-filter (initial show)
  "Read a list's filter in the minibuffer from INITIAL, calling SHOW with
its text as it is typed and once read.  Quitting shows INITIAL again."
  (let ((done nil))
    (unwind-protect
        (progn (funcall show (minibuffer-with-setup-hook
                                 (lambda ()
                                   (add-hook 'post-command-hook
                                             (lambda ()
                                               (with-demoted-errors "Filter: %S"
                                                 (funcall show (minibuffer-contents-no-properties))))
                                             nil t))
                               (read-from-minibuffer "Filter: " initial)))
               (setq done t))
      (unless done (funcall show initial)))))

(provide 'romacs-list-filter)
;;; romacs-list-filter.el ends here
