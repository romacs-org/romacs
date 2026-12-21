;;; file-name-case-fold-tests.el --- When a file system's case rule is asked -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; `file-name-case-insensitive-p' reads the file system, which can wait for
;; the disk.  Its callers ask only when the answer changes their result, and
;; then every time.  A file name handler stands for the file system here, so
;; both answers run on any disk.  crates/romacs-vm/tests/savejourney.rs asks
;; a real casefold directory.

(require 'ert)
(require 'cl-lib)
(require 'project)

(defvar file-name-case-fold-tests--folds nil "The handler's answer.")
(defvar file-name-case-fold-tests--asked nil "The names it was asked about.")

(defun file-name-case-fold-tests--handler (_operation name)
  (push name file-name-case-fold-tests--asked)
  file-name-case-fold-tests--folds)
(put 'file-name-case-fold-tests--handler 'operations '(file-name-case-insensitive-p))

(defun file-name-case-fold-tests--run (folds function)
  "FUNCTION's value and how often it asked a file system that FOLDS case."
  (let* ((file-name-case-fold-tests--folds folds)
         (file-name-case-fold-tests--asked nil)
         (file-name-handler-alist '(("" . file-name-case-fold-tests--handler)))
         (value (funcall function)))
    (list value (length file-name-case-fold-tests--asked))))

(defmacro file-name-case-fold-tests--both (form)
  "FORM's (VALUE ASKED) where case is kept, then where it is ignored."
  `(list (file-name-case-fold-tests--run nil (lambda () ,form))
         (file-name-case-fold-tests--run t (lambda () ,form))))

(defmacro file-name-case-fold-tests--at-home (&rest body)
  `(with-environment-variables (("HOME" "/srv/Home"))
     (let ((abbreviated-home-dir nil) (directory-abbrev-alist nil))
       ,@body)))

(ert-deftest file-name-case-fold-tests-abbreviate ()
  (file-name-case-fold-tests--at-home
   (should (equal (file-name-case-fold-tests--both (abbreviate-file-name "/srv/Home/x"))
                  '(("~/x" 0) ("~/x" 0))))
   (should (equal (file-name-case-fold-tests--both (abbreviate-file-name "/opt/x"))
                  '(("/opt/x" 0) ("/opt/x" 0))))
   (should (equal (file-name-case-fold-tests--both (abbreviate-file-name "/srv/HOME/x"))
                  '(("/srv/HOME/x" 1) ("~/x" 1))))))

(ert-deftest file-name-case-fold-tests-abbreviate-by-a-user-regexp ()
  "Folding can also undo a match, as in a negated set."
  (file-name-case-fold-tests--at-home
   (let ((directory-abbrev-alist '(("\\`/[^A]pt" . "/o"))))
     (should (equal (file-name-case-fold-tests--both (abbreviate-file-name "/apt/x"))
                    '(("/o/x" 1) ("/apt/x" 1)))))))

(ert-deftest file-name-case-fold-tests-abbreviate-handler-comes-first ()
  (let ((file-name-handler-alist
         `(("\\`/far:" . ,(lambda (operation name) (list operation name))))))
    (should (equal (abbreviate-file-name "/far:/SRV") '(abbreviate-file-name "/far:/SRV")))))

(ert-deftest file-name-case-fold-tests-answer-is-not-remembered ()
  "A directory replaced or mounted over answers for itself at once."
  (file-name-case-fold-tests--at-home
   (let ((name "/srv/HOME/x"))
     (should (equal (mapcar (lambda (folds)
                              (car (file-name-case-fold-tests--run
                                    folds (lambda () (abbreviate-file-name name)))))
                            '(nil t nil))
                    (list name "~/x" name))))))

(ert-deftest file-name-case-fold-tests-missing-names-cost-no-host-call ()
  "The agent session list abbreviates hundreds of removed worktrees."
  (let ((calls (lambda ()
                 (cl-loop for (name _side count) in (romacs--host-calls)
                          when (member (format "%s" name) '("entry-type" "fs-type" "dir-flags" "case-sensitive"))
                          sum count)))
        (file-name-handler-alist nil))
    (abbreviate-file-name "/srv/gone")
    (let ((before (funcall calls)))
      (dotimes (i 700)
        (abbreviate-file-name (format "/srv/gone/agent-%d/deep" i)))
      (should (= (funcall calls) before)))
    (should-not (file-name-case-insensitive-p "/srv/gone/agent-1/deep"))
    (should (> (funcall calls) 0))))

(defun file-name-case-fold-tests--mode (name)
  (with-temp-buffer
    (setq buffer-file-name name)
    (unwind-protect
        (progn (set-auto-mode--apply-alist '(("\\.cft\\'" . text-mode)) nil nil)
               major-mode)
      (setq buffer-file-name nil))))

(ert-deftest file-name-case-fold-tests-mode-selection ()
  (let ((auto-mode-case-fold nil))
    (should (equal (file-name-case-fold-tests--both (file-name-case-fold-tests--mode "/srv/a.cft"))
                   '((text-mode 0) (text-mode 0))))
    (should (equal (file-name-case-fold-tests--both (file-name-case-fold-tests--mode "/srv/a.CFT"))
                   '((fundamental-mode 1) (text-mode 1)))))
  (let ((auto-mode-case-fold t))
    (should (equal (file-name-case-fold-tests--both (file-name-case-fold-tests--mode "/srv/a.CFT"))
                   '((text-mode 0) (text-mode 0))))))

(ert-deftest file-name-case-fold-tests-coding-lookup ()
  (let ((auto-coding-alist '(("\\.cft\\'" . no-conversion))))
    (should (equal (file-name-case-fold-tests--both (auto-coding-alist-lookup "/srv/a.cft"))
                   '((no-conversion 0) (no-conversion 0))))
    (should (equal (file-name-case-fold-tests--both (auto-coding-alist-lookup "/srv/a.CFT"))
                   '((nil 1) (no-conversion 1))))))

(ert-deftest file-name-case-fold-tests-relative-name ()
  (let ((read-file-name-completion-ignore-case nil))
    (should (equal (file-name-case-fold-tests--both (file-relative-name "/srv/a/b" "/srv/a"))
                   '(("b" 0) ("b" 0))))
    (should (equal (file-name-case-fold-tests--both (file-relative-name "/srv/A/b" "/srv/a"))
                   '(("../A/b" 1) ("b" 1)))))
  (let ((read-file-name-completion-ignore-case t))
    (should (equal (file-name-case-fold-tests--both (file-relative-name "/srv/A/b" "/srv/a"))
                   '(("b" 0) ("b" 0))))))

(ert-deftest file-name-case-fold-tests-project-markers ()
  (let ((dir (file-name-as-directory (make-temp-file "case-fold" t))))
    (unwind-protect
        (let ((find (lambda () (project--matching-markers dir '(".mark") "\\`\\.mark\\'"))))
          (should (equal (file-name-case-fold-tests--both (funcall find)) '((nil 0) (nil 0))))
          (make-directory (concat dir ".mark"))
          (should (equal (file-name-case-fold-tests--both (funcall find))
                         '(((".mark") 1) ((".mark") 1))))
          ;; Found by a lookup that ignores case, but not by its listing.
          (cl-letf (((symbol-function 'directory-files) (lambda (&rest _) nil)))
            (should (equal (file-name-case-fold-tests--both (funcall find))
                           '(((".mark") 1) (nil 1))))))
      (delete-directory dir t))))

(provide 'file-name-case-fold-tests)
;;; file-name-case-fold-tests.el ends here
