;;; gnosis-test-import-owner.el --- Import view ownership -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Exercise public import commands with real disposable SQLite destinations.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-export-import)

(defmacro gnosis-test-import-owner--with-preview (&rest body)
  "Run BODY with an owned preview and disposable source and destination."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (save-window-excursion
       (let* ((buffers (buffer-list))
              (id (gnosis-test--add-basic-thema "Incoming α" "Answer" nil nil 101))
              (file (expand-file-name "incoming.gnosis" gnosis-dir))
              preview)
         (unwind-protect
             (progn
               (gnosis-export-db file)
               (gnosis-sqlite-execute gnosis-db "UPDATE themata SET keimenon = ?"
                                      '("Local β"))
               (gnosis-import-db file)
               (setq preview (current-buffer))
               (ignore id preview)
               ,@body)
           (dolist (buffer (seq-difference (buffer-list) buffers))
             (when (buffer-live-p buffer)
               (with-current-buffer buffer (set-buffer-modified-p nil))
               (kill-buffer buffer))))))))

(defun gnosis-test-import-owner--facts ()
  "Return every application table's rows in the current database."
  (mapcar (lambda (row)
            (cons (car row) (sqlite-select gnosis-db
                                          (format "SELECT * FROM %s" (car row)))))
          (sqlite-select gnosis-db
                         "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")))

(defun gnosis-test-import-owner--sentinel (&optional detach)
  "Repurpose the current view as a file with unsaved text.
When DETACH is non-nil, detach afterward without changing major mode."
  (set-visited-file-name (expand-file-name "successor.txt" gnosis-dir) t)
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert "Successor UNSAVED γ"))
  (when detach (set-visited-file-name nil t)))

(ert-deftest gnosis-import-owner-decline-and-quit-preserve-facts ()
  "Decline and quit leave reviewed contents and all destination rows intact."
  (dolist (answer '(decline quit))
    (gnosis-test-import-owner--with-preview
      (let ((facts (gnosis-test-import-owner--facts))
            (text (buffer-string))
            (hash (gnosis-import--file-sha256 file))
            cancelled)
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (&rest _) (when (eq answer 'quit) (signal 'quit nil)) nil)))
          (condition-case nil
              (call-interactively (key-binding (kbd "a")))
            ((user-error quit) (setq cancelled t))))
        (should cancelled)
        (should (equal text (buffer-string)))
        (should (equal facts (gnosis-test-import-owner--facts)))
        (should (equal hash (gnosis-import--file-sha256 file)))))))

(ert-deftest gnosis-import-owner-transaction-drift-rolls-back ()
  "Ownership lost after real writes rolls back before transaction commit."
  (gnosis-test-import-owner--with-preview
    (let ((facts (gnosis-test-import-owner--facts))
          (writer (symbol-function 'gnosis-import--write-changes))
          reached)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                ((symbol-function 'gnosis-import--write-changes)
                 (lambda (&rest args)
                   (apply writer args)
                   (setq reached t)
                   (gnosis-test-import-owner--sentinel t))))
        (should-error (call-interactively (key-binding (kbd "a"))) :type 'user-error))
      (should reached)
      (should (equal facts (gnosis-test-import-owner--facts)))
      (should (equal "Successor UNSAVED γ" (buffer-string)))
      (should (buffer-modified-p)))))

(ert-deftest gnosis-import-owner-confirmation-database-replacement ()
  "A second database and preview cannot acquire an old confirmation."
  (gnosis-test-import-owner--with-preview
    (let* ((original gnosis-db)
           (before (gnosis-test-import-owner--facts))
           (hash (gnosis-import--file-sha256 file))
           (second (gnosis-sqlite-open (expand-file-name "second.db" gnosis-dir)))
           (other (expand-file-name "other.gnosis" gnosis-dir))
           other-before other-hash successor)
      (unwind-protect
          (progn
            (let ((gnosis-db second))
              (gnosis-db-init)
              (gnosis-test--add-basic-thema "Other incoming" "B" nil nil id)
              (gnosis-export-db other)
              (gnosis-sqlite-execute gnosis-db "UPDATE themata SET keimenon = ?"
                                     '("Other local"))
              (setq other-before (gnosis-test-import-owner--facts)
                    other-hash (gnosis-import--file-sha256 other)))
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (&rest _)
                         (setq gnosis-db second)
                         (gnosis-import-db other)
                         (setq successor (current-buffer))
                         t)))
              (should-error (call-interactively (key-binding (kbd "a"))) :type 'user-error))
            (should (equal other-before (gnosis-test-import-owner--facts)))
            (should (equal other-hash (gnosis-import--file-sha256 other)))
            (should (buffer-live-p successor))
            (with-current-buffer successor
              (should (equal other gnosis-import--file))
              (should (string-search "Other incoming" (buffer-string))))
            (setq gnosis-db original)
            (should (equal before (gnosis-test-import-owner--facts)))
            (should (equal hash (gnosis-import--file-sha256 file))))
        (setq gnosis-db original)
        (sqlite-close second)))))

(provide 'gnosis-test-import-owner)
;;; gnosis-test-import-owner.el ends here
