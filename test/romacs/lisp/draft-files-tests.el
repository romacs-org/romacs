;;; draft-files-tests.el --- Disposable draft filesystem boundary -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; tools/test-ert supplies a private HOME, removed after the run.

(require 'ert)

(defun draft-files-test-path (name)
  (expand-file-name (concat "~/" name)))

(ert-deftest draft-files-single-directory-and-private-modes ()
  (let* ((dir (draft-files-test-path "draft-files-private/"))
         (file (concat dir "message.draft")))
    (should-not (make-directory-internal dir))
    (set-file-modes dir #o700)
    (should (= (file-modes dir) #o700))
    (should-error (make-directory-internal dir) :type 'file-already-exists)
    (with-temp-buffer
      (insert "Subject: fixture\n\nDraft λ\n")
      (write-region (point-min) (point-max) file nil 'silent))
    (set-file-modes file #o600)
    (should (= (file-modes file) #o600))
    (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                  "Subject: fixture\n\nDraft λ\n"))
    (should-not (delete-file file nil))
    (should-not (file-attributes file))
    (should-not (delete-file file))
    (should-error (delete-file dir) :type 'file-error)
    (should (file-directory-p dir))))

(ert-deftest draft-files-does-not-create-parents ()
  (let ((parent (draft-files-test-path "draft-files-missing-parent/")))
    (should-error (make-directory-internal (concat parent "/child")) :type 'file-missing)
    (should-not (file-attributes parent))))

(ert-deftest draft-files-native-trash-is-explicitly-unsupported ()
  ;; GNU supports trash: this is deliberately a Romacs-only refusal contract.
  (unless (featurep 'emacs)
    (let ((file (draft-files-test-path "draft-files-trash.draft")))
      (with-temp-buffer (insert "retained") (write-region (point-min) (point-max) file nil 'silent))
      (let ((condition (condition-case e (delete-file file t) (error e))))
        (should (string-match "delete-file trash.*unsupported" (car (cdr condition)))))
      (should (file-attributes file))
      (delete-file file nil))))

(defun draft-files-handler-test--handler (&rest args) args)
(put 'draft-files-handler-test--handler 'operations '(delete-file))

(ert-deftest draft-files-delete-handler-preserves-arguments ()
  (let* ((path (expand-file-name "~/draft-files-handled/"))
         (file-name-handler-alist '(("draft-files-handled" . draft-files-handler-test--handler))))
    (should (equal (delete-file path nil) (list 'delete-file path nil)))
    (should (equal (delete-file path t) (list 'delete-file path t)))))

;;; draft-files-tests.el ends here
