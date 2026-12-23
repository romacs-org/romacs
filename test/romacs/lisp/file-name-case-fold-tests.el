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
       ;; The first call makes the home directory's regexp, and asks.
       (abbreviate-file-name "/")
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

(defvar file-name-case-fold-tests--matched nil "Group 1 of the name, as the mode saw it.")
(defun file-name-case-fold-tests-mode ()
  (setq major-mode 'file-name-case-fold-tests-mode
        file-name-case-fold-tests--matched (match-string 1 buffer-file-name)))

(defun file-name-case-fold-tests--mode (name &optional alist)
  "The mode ALIST selects for NAME, or the error."
  (with-temp-buffer
    (setq buffer-file-name name)
    (unwind-protect
        (condition-case err
            (progn (set-auto-mode--apply-alist (or alist '(("\\.cft\\'" . text-mode))) nil nil)
                   major-mode)
          (error (car err)))
      (setq buffer-file-name nil))))

(ert-deftest file-name-case-fold-tests-mode-selection ()
  (let ((auto-mode-case-fold nil))
    (should (equal (file-name-case-fold-tests--both (file-name-case-fold-tests--mode "/srv/a.cft"))
                   '((text-mode 0) (text-mode 0))))
    (should (equal (file-name-case-fold-tests--both (file-name-case-fold-tests--mode "/srv/a.CFT"))
                   '((fundamental-mode 1) (text-mode 1)))))
  ;; Each name left when a suffix is taken off is looked at for itself.
  (let ((auto-mode-case-fold nil)
        (alist '(("\\.cft\\'" . text-mode) ("\\.gz\\'" nil t))))
    (should (equal (file-name-case-fold-tests--both (file-name-case-fold-tests--mode "/srv/a.cft.gz" alist))
                   '((text-mode 0) (text-mode 0))))
    (should (equal (file-name-case-fold-tests--both (file-name-case-fold-tests--mode "/srv/a.CFT.gz" alist))
                   '((fundamental-mode 1) (text-mode 1))))))

(ert-deftest file-name-case-fold-tests-mode-sees-its-own-match ()
  (let ((alist '(("\\.c\\'" . file-name-case-fold-tests-mode)
                 ("\\(a\\)\\.C\\'" . file-name-case-fold-tests-mode))))
    (should (equal (file-name-case-fold-tests--both
                    (progn (file-name-case-fold-tests--mode "/srv/a.C" alist)
                           file-name-case-fold-tests--matched))
                   '(("a" 1) (nil 1))))))

(ert-deftest file-name-case-fold-tests-one-selection-asks-once ()
  (let ((auto-mode-case-fold nil)
        (alist '(("\\.gz\\'" nil t) ("\\.cft\\'" . text-mode))))
    (should (equal (file-name-case-fold-tests--both (file-name-case-fold-tests--mode "/srv/a.CFT.GZ" alist))
                   '((fundamental-mode 1) (text-mode 1))))))

(ert-deftest file-name-case-fold-tests-kept-match-data-still-asks ()
  "A caller that keeps the match data must not make a match look like none."
  (let ((auto-coding-alist '(("\\.cft\\'" . no-conversion)))
        (inhibit-changing-match-data t))
    (set-match-data nil)
    (should (equal (file-name-case-fold-tests--both (auto-coding-alist-lookup "/srv/a.CFT"))
                   '((nil 1) (no-conversion 1))))
    (should-not (match-data))))

(ert-deftest file-name-case-fold-tests-unreached-invalid-regexp ()
  "An invalid regexp signals only where the file system's own rule reaches it."
  (let ((modes '(("/[^A]\\.C\\'" . text-mode) ("[" . fundamental-mode)))
        (auto-coding-alist '(("/[^A]\\.C\\'" . utf-8) ("[" . binary))))
    (should (equal (file-name-case-fold-tests--both (file-name-case-fold-tests--mode "/srv/a.C" modes))
                   '((text-mode 1) (invalid-regexp 1))))
    (should (equal (file-name-case-fold-tests--both
                    (condition-case err (auto-coding-alist-lookup "/srv/a.C") (error (car err))))
                   '((utf-8 1) (invalid-regexp 1))))))

(ert-deftest file-name-case-fold-tests-coding-lookup ()
  (let ((auto-coding-alist '(("\\.cft\\'" . no-conversion))))
    (should (equal (file-name-case-fold-tests--both (auto-coding-alist-lookup "/srv/a.cft"))
                   '((no-conversion 0) (no-conversion 0))))
    (should (equal (file-name-case-fold-tests--both (auto-coding-alist-lookup "/srv/a.CFT"))
                   '((nil 1) (no-conversion 1))))))

(ert-deftest file-name-case-fold-tests-coding-lookup-leaves-its-own-match ()
  (let ((auto-coding-alist '(("\\.c\\'" . utf-8) ("\\(a\\)\\.C\\'" . utf-8))))
    (should (equal (file-name-case-fold-tests--both
                    (progn (auto-coding-alist-lookup "/srv/a.C") (match-string 1 "/srv/a.C")))
                   '(("a" 1) (nil 1))))))

(ert-deftest file-name-case-fold-tests-coding-lookup-skips-a-folded-nil-entry ()
  "Trying the match that ignores case must not loop on an entry with no coding."
  (let ((auto-coding-alist '(("\\.c\\'" . nil) ("\\.C\\'" . utf-8))))
    (should (equal (with-timeout (5 'hangs)
                     (file-name-case-fold-tests--run
                      nil (lambda () (auto-coding-alist-lookup "/srv/a.C"))))
                   '(utf-8 1)))))

(defvar file-name-case-fold-tests--shaped nil "What the handler below was called with.")
(defun file-name-case-fold-tests--shape (_operation name)
  (push (list name case-fold-search) file-name-case-fold-tests--shaped)
  (concat name "/"))
(put 'file-name-case-fold-tests--shape 'operations '(file-name-as-directory))

(ert-deftest file-name-case-fold-tests-relative-name-runs-a-handler-once ()
  (let ((file-name-handler-alist '(("\\`/srv/a\\'" . file-name-case-fold-tests--shape)))
        (file-name-case-fold-tests--shaped nil)
        (case-fold-search 'callers))
    (should (equal (file-relative-name "/srv/a" "/srv") "a"))
    (should (equal file-name-case-fold-tests--shaped '(("/srv/a" callers))))))

(defun file-name-case-fold-tests--parent (_operation _name) "/srv/A/")
(put 'file-name-case-fold-tests--parent 'operations '(file-name-directory))

(ert-deftest file-name-case-fold-tests-relative-name-follows-a-handler ()
  "The names compared are the ones the walk's handlers give."
  (cl-flet ((relative (folds)
              (let ((read-file-name-completion-ignore-case nil)
                    (file-name-case-fold-tests--folds folds)
                    (file-name-case-fold-tests--asked nil)
                    (file-name-handler-alist
                     '(("/virtual\\'" . file-name-case-fold-tests--parent)
                       ("" . file-name-case-fold-tests--handler))))
                (list (file-relative-name "/srv/a/x" "/srv/virtual/")
                      (length file-name-case-fold-tests--asked)))))
    (should (equal (relative t) '("../x" 1)))))

(ert-deftest file-name-case-fold-tests-relative-name ()
  (let ((read-file-name-completion-ignore-case nil))
    (pcase-dolist (`(,file ,dir . ,expected)
                   '(("/srv/a/b" "/srv/a" ("b" 0) ("b" 0))
                     ("/srv/a" "/srv/a" ("." 0) ("." 0))
                     ("/srv" "/srv/a/c" ("../.." 0) ("../.." 0))
                     ("/srv/ab" "/srv/a" ("../ab" 0) ("../ab" 0))
                     ("/srv/a/x" "/srv/b/c" ("../../a/x" 0) ("../../a/x" 0))
                     ("/srv/A/b" "/srv/a" ("../A/b" 1) ("b" 1))
                     ("/srv/A" "/srv/a/c" ("../../A" 1) (".." 1))))
      (should (equal (file-name-case-fold-tests--both (file-relative-name file dir)) expected))))
  (let ((read-file-name-completion-ignore-case t))
    (should (equal (mapcar #'car (file-name-case-fold-tests--both (file-relative-name "/srv/A/b" "/srv/a")))
                   '("b" "b")))))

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
