;;; romacs-names.el --- Romacs's own names for inherited commands  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Commands whose inherited name says Emacs have a Romacs name here, and
;; M-x offers only that one.  The inherited name stays the definition, so
;; packages that call, advise or remap it work unchanged
;; (ledger/divergences/LISP-OWN-NAME.md).

;;; Code:

;;;###autoload
(pcase-dolist (`(,old . ,new)
               '((browse-url-emacs . browse-url-in-buffer)
                 (browse-url-text-emacs . browse-url-in-terminal)
                 (chart-emacs-lists . chart-romacs-lists)
                 (chart-emacs-storage . chart-romacs-storage)
                 (emacs-init-time . romacs-init-time)
                 (emacs-lisp-byte-compile . romacs-lisp-byte-compile)
                 (emacs-lisp-byte-compile-and-load
                  . romacs-lisp-byte-compile-and-load)
                 (emacs-lisp-macroexpand . romacs-lisp-macroexpand)
                 (emacs-lisp-mode . romacs-lisp-mode)
                 (emacs-lock-mode . romacs-lock-mode)
                 (emacs-uptime . romacs-uptime)
                 (save-buffers-kill-emacs . romacs-quit)))
  (defalias new old)
  (put old 'completion-predicate #'ignore))

;; These have a Romacs command that does the job, or are for Lisp to call.
;;;###autoload
(dolist (old '(emacs-build-description
               emacs-lisp-compilation-recompile
               emacs-lisp-native-compile
               emacs-lisp-native-compile-and-load
               emacs-version
               inferior-emacs-lisp-mode
               kill-emacs
               report-emacs-bug
               report-emacs-bug-insert-to-mailer
               restart-emacs
               shadow-save-buffers-kill-emacs
               submit-emacs-patch
               suspend-emacs))
  (put old 'completion-predicate #'ignore))

(provide 'romacs-names)
;;; romacs-names.el ends here
