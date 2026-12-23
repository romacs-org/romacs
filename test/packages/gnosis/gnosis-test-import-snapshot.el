;;; gnosis-test-import-snapshot.el --- Import file-set safety -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Refuse incomplete SQLite sources without recovering another owner's files.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-export-import)

(defun gnosis-test-import-snapshot--source ()
  "Return a closed WAL-mode export with a changed local counterpart."
  (gnosis-test--add-basic-thema "Exported" "Answer" nil nil 101)
  (let ((file (expand-file-name "source.db" gnosis-dir)))
    (gnosis-export-db file)
    (let ((db (sqlite-open file)))
      (unwind-protect
          (sqlite-execute db "PRAGMA journal_mode=WAL")
        (sqlite-close db)))
    (gnosis-sqlite-execute gnosis-db "UPDATE themata SET keimenon = ?"
                          '("Local"))
    file))

(defun gnosis-test-import-snapshot--files ()
  "Return exact file bytes and symlink targets in the fixture directory.
The destination's own rollback journal is not part of the source."
  (mapcar (lambda (file)
            (list (file-name-nondirectory file)
                  (file-symlink-p file)
                  (and (file-exists-p file)
                       (gnosis-import--file-sha256 file))))
          (seq-remove (lambda (file) (string-suffix-p "gnosis.db-journal" file))
                      (directory-files gnosis-dir t directory-files-no-dot-files-regexp))))

(defun gnosis-test-import-snapshot--apply (file diff)
  "Apply reviewed DIFF from FILE."
  (gnosis-import--apply-changes file nil '(101) (nth 2 diff) (nth 3 diff)))

(defun gnosis-test-import-snapshot--refusal (action &optional files)
  "Assert ACTION refuses companions and preserves destination and files.
FILES returns the expected files afterwards, by default those present now."
  (let ((files (or files (let ((now (gnosis-test-import-snapshot--files)))
                           (lambda () now))))
        (rows (sqlite-select gnosis-db "SELECT * FROM themata")))
    (should (string-match-p
             "SQLite companions"
             (error-message-string (should-error (funcall action)
                                                 :type 'user-error))))
    (should (equal (funcall files) (gnosis-test-import-snapshot--files)))
    (should (equal rows (sqlite-select gnosis-db "SELECT * FROM themata")))
    (should-not (assoc 2 (sqlite-select gnosis-db "PRAGMA database_list")))))

(ert-deftest gnosis-import-snapshot-refuses-companion-names-and-aliases ()
  "Refuse each companion, including dangling links and canonical sources."
  (dolist (suffix '("-wal" "-shm" "-journal"))
    (dolist (kind '(regular dangling source-alias))
      (ert-info ((format "%s %s" kind suffix))
        (gnosis-test-with-db
          (let* ((file (gnosis-test-import-snapshot--source))
                 (diff (gnosis-import--diff file))
                 (companion (concat file suffix))
                 (input (if (eq kind 'source-alias)
                            (expand-file-name "alias.db" gnosis-dir)
                          file)))
            (if (eq kind 'dangling)
                (make-symbolic-link "missing-companion" companion)
              (write-region "Retained companion" nil companion nil 'silent))
            (when (eq kind 'source-alias) (make-symbolic-link file input))
            (gnosis-test-import-snapshot--refusal
             (lambda () (gnosis-import-db input)))
            (gnosis-test-import-snapshot--refusal
             (lambda () (gnosis-test-import-snapshot--apply input diff)))))))))

(ert-deftest gnosis-import-snapshot-refuses-companion-appearing-midway ()
  "Refuse a source another writer opens at any step of preview or apply.
The writer commits a row to its WAL without touching the reviewed file."
  (pcase-dolist (`(,label ,apply-p ,function ,trigger)
                 `((before-apply t gnosis-import--write-changes ignore)
                   (preview-copy nil copy-file ,(lambda (args) (string-suffix-p "source.db" (car args))))
                   (preview-read nil gnosis-import--diff-snapshot always)
                   (apply-copy t copy-file ,(lambda (args) (string-suffix-p "source.db" (car args))))
                   (apply-lock t sqlite-execute ,(lambda (args) (equal "BEGIN IMMEDIATE" (cadr args))))
                   (apply-write t gnosis-import--write-changes always)))
    (ert-info ((symbol-name label))
      (gnosis-test-with-db
        (let* ((file (gnosis-test-import-snapshot--source))
               (diff (gnosis-import--diff file))
               (original (symbol-function function))
               source files)
          (cl-flet ((write-source ()
                      (setq source (sqlite-open file))
                      (sqlite-execute source "PRAGMA wal_autocheckpoint=0")
                      (gnosis-sqlite-execute source "UPDATE themata SET keimenon = ?"
                                            '("Committed in WAL"))
                      (setq files (gnosis-test-import-snapshot--files))))
            (unwind-protect
                (progn
                  (when (eq label 'before-apply) (write-source))
                  (cl-letf (((symbol-function function)
                             (lambda (&rest args)
                               (prog1 (apply original args)
                                 (when (and (not source) (funcall trigger args))
                                   (write-source))))))
                    (gnosis-test-import-snapshot--refusal
                     (lambda ()
                       (if apply-p (gnosis-test-import-snapshot--apply file diff)
                         (gnosis-import-db file)))
                     (lambda () files)))
                  (should (equal (nth 2 diff) (gnosis-import--file-sha256 file)))
                  (should (equal '(("Committed in WAL"))
                                 (gnosis-sqlite-select source "SELECT keimenon FROM themata"))))
              (when source (sqlite-close source)))))))))

(ert-deftest gnosis-import-snapshot-closed-source-remains-supported ()
  "A closed standalone export still supports preview and apply."
  (gnosis-test-with-db
    (let* ((file (gnosis-test-import-snapshot--source))
           (diff (gnosis-import--diff file))
           (before (assoc "source.db" (gnosis-test-import-snapshot--files))))
      (should (equal '(101) (mapcar #'car (cadr diff))))
      (gnosis-test-import-snapshot--apply file diff)
      (should (equal "Exported" (gnosis-get 'keimenon 'themata '(= id 101))))
      (should (equal (list before) (seq-filter (lambda (entry) (string-prefix-p "source" (car entry)))
                                               (gnosis-test-import-snapshot--files)))))))

(provide 'gnosis-test-import-snapshot)
;;; gnosis-test-import-snapshot.el ends here
