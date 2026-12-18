;;; flymake-project-tests.el --- Project diagnostic aggregation  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'project)
(require 'flymake)

(ert-deftest flymake-project-diagnostics-preserve-precedence-and-order ()
  (with-temp-buffer
    (insert "abc")
    (setq default-directory (expand-file-name "flymake-project/" temporary-file-directory)
          buffer-file-name (expand-file-name "main.c")
          flymake-mode t
          flymake--state (make-hash-table))
    (let* ((project (cons 'transient default-directory))
           (state (flymake--make-backend-state))
           (foreign (flymake--state-foreign-diags state))
           (other (expand-file-name "other.c"))
           (extra (expand-file-name "extra.c"))
           (local (flymake-make-diagnostic (current-buffer) 1 2 :error "local"))
           (first (flymake-make-diagnostic other '(1 . 0) nil :error "first"))
           (second (flymake-make-diagnostic other '(2 . 0) nil :error "second"))
           (last (flymake-make-diagnostic extra '(1 . 0) nil :error "last"))
           (flymake-list-only-diagnostics
            (list (list (copy-sequence buffer-file-name) first)
                  (list (propertize other 'eglot--server t) last)
                  (list (expand-file-name "../outside.c") second)
                  (list extra last))))
      (overlay-put (make-overlay 1 2) 'flymake-diagnostic local)
      (puthash 'backend state flymake--state)
      (puthash "main.c" (list first) foreign)
      (puthash "other.c" (list first second) foreign)
      (dotimes (_ 2)
        (should (equal (flymake--project-diagnostics project)
                       (list local first second last)))))))

(provide 'flymake-project-tests)
;;; flymake-project-tests.el ends here
