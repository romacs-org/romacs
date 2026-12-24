;;; romacs-lint-restore-tests.el --- Flags an early exit leaves set  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The shapes of the bugs the rule first found, and the right code nearest to
;; each.

;;; Code:

(require 'ert)
(require 'romacs-lint)

(defvar demo-busy nil)
(defvar demo-mode 'idle)

(defun romacs-lint-restore-tests--findings (&rest body)
  "The findings for a function of BODY."
  (mapcar #'caddr (romacs-lint-restore-findings `((1 . (defun demo (name) ,@body))) (make-hash-table))))

(ert-deftest romacs-lint-restore-reports-a-flag-an-error-leaves ()
  (dolist (body '(((setq demo-busy t) (find-file name) (setq demo-busy nil))
                  ((let ((old demo-mode)) (setq demo-mode 'busy) (find-file name) (setq demo-mode old)))
                  ((when name (setq demo-busy t) (dolist (x name) (insert x)) (setq demo-busy nil)))
                  ;; Two variables at once, and a body in a function made here.
                  ((setq demo-busy t demo-mode name) (find-file name) (setq demo-busy nil))
                  ((mapc (lambda (x) (setq demo-busy t) (find-file x) (setq demo-busy nil)) name))))
    (let ((found (apply #'romacs-lint-restore-tests--findings body)))
      (should (equal (list body (length found)) (list body 1)))
      (should (string-search "changed; fix: put it back" (car found)))))
  (should (string-search "leaves the buffer writable"
                         (car (romacs-lint-restore-tests--findings
                               '(setq buffer-read-only nil) '(erase-buffer) '(setq buffer-read-only t))))))

(ert-deftest romacs-lint-restore-lets-right-code-be ()
  (dolist (body '(((setq demo-busy t) (unwind-protect (find-file name) (setq demo-busy nil)))
                  ((let ((demo-busy nil)) (setq demo-busy t) (find-file name) (setq demo-busy nil)))
                  ((let (busy) (setq busy t) (find-file name) (setq busy nil)))
                  ;; Nothing between can fail.
                  ((setq demo-busy t) (setq demo-mode (list name)) (setq demo-busy nil))
                  ;; Cleared for the work, raised for the caller.
                  ((setq demo-busy nil) (find-file name) (setq demo-busy t))
                  ;; The command loop sets it again.
                  ((setq this-command 'demo-start) (find-file name) (setq this-command 'demo))
                  ((setq demo-busy t) (when (find-file name) (setq demo-busy nil)) (setq demo-busy nil))
                  ;; The cleanup around it puts it back.
                  ((unwind-protect (progn (setq buffer-read-only nil) (insert name) (setq buffer-read-only t))
                     (setq buffer-read-only name)))
                  ;; An error leaves the buffer closed.
                  ((setq buffer-read-only t) (write-region nil nil name) (setq buffer-read-only nil))
                  ;; Names that are not calls.
                  ((setq demo-busy t) (let ((read name)) (setq name read)) (setq demo-busy nil))
                  ((setq demo-busy t) (condition-case nil (car name) (error nil)) (setq demo-busy nil))
                  ((let* ((demo-busy nil) (all (progn (setq demo-busy t) (find-file name) (setq demo-busy nil)))) all))
                  ((setq demo-busy t) (find-file name))))
    (should (equal (cons body (apply #'romacs-lint-restore-tests--findings body)) (list body)))))

(provide 'romacs-lint-restore-tests)
;;; romacs-lint-restore-tests.el ends here
