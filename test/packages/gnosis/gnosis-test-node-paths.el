;;; gnosis-test-node-paths.el --- Node path identity -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Save, rebuild, navigate and delete same-basename files in a nested vault.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-nodes)
(require 'gnosis-journal)

(defmacro gnosis-test-node-paths--with-vault (&rest body)
  "Run BODY with root A and nested B sharing a basename, and journal J."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let* ((gnosis-nodes-dir (expand-file-name "nodes/" gnosis-dir))
            (gnosis-journal-dir (expand-file-name "journal/" gnosis-nodes-dir))
            (gnosis-journal-file nil)
            (org-id-track-globally nil)
            (make-backup-files nil)
            (create-lockfiles nil)
            (a (expand-file-name "same.org" gnosis-nodes-dir))
            (b (expand-file-name "sub/same.org" gnosis-nodes-dir))
            (j (expand-file-name "same.org" gnosis-journal-dir)))
       (dolist (entry (list (cons a "root") (cons b "nested") (cons j "journal")))
         (make-directory (file-name-directory (car entry)) t)
         (with-temp-file (car entry)
           (insert (format ":PROPERTIES:\n:ID: %s\n:END:\n#+title: %s\n#+filetags: :kept:\nNeedle %s\n"
                           (cdr entry) (cdr entry) (cdr entry)))))
       (unwind-protect
           (save-window-excursion ,@body)
         (dolist (buffer (buffer-list))
           (with-current-buffer buffer
             (when (or (and buffer-file-name
                            (file-in-directory-p buffer-file-name gnosis-dir))
                       gnosis-nodes--deleted-file)
               (set-buffer-modified-p nil)
               (let ((kill-buffer-query-functions nil))
                 (kill-buffer buffer)))))))))

(defun gnosis-test-node-paths--bytes (file)
  "Return literal bytes of FILE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(defun gnosis-test-node-paths--index ()
  "Return the node, journal, tag and link indexes."
  (mapcar (lambda (table) (gnosis-select '* table))
          '(nodes journal node-tag node-links)))

(ert-deftest gnosis-test-node-paths-native-save-navigation-rebuild ()
  "Native saves and rebuilds retain both paths and visit the actual IDs."
  (gnosis-test-node-paths--with-vault
    (let ((root-bytes (gnosis-test-node-paths--bytes a)))
      (dolist (file (list a b))
        (with-current-buffer (find-file-noselect file)
          (should gnosis-nodes-mode)
          (goto-char (point-max))
          (insert "Saved.\n")
          (call-interactively #'save-buffer)))
      (should (equal '(("root" "same.org") ("nested" "sub/same.org"))
                     (gnosis-select '[id file] 'nodes)))
      (should (equal (concat root-bytes "Saved.\n")
                     (gnosis-test-node-paths--bytes a)))
      (dolist (entry (list (cons a "root") (cons b "nested")))
        (gnosis-nodes-goto-id (cdr entry))
        (should (equal buffer-file-name (car entry)))
        (should (equal (org-id-get) (cdr entry)))
        (should (eq (key-binding (kbd "C-c C-o")) #'gnosis-nodes-goto-id)))
      (let ((bytes (mapcar #'gnosis-test-node-paths--bytes (list a b j))))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (call-interactively #'gnosis-nodes-db-force-sync))
        (should (equal bytes (mapcar #'gnosis-test-node-paths--bytes (list a b j))))
        (should (equal '("nested" "root")
                       (sort (gnosis-select 'id 'nodes nil t) #'string<)))
        (should (equal '("journal") (gnosis-select 'id 'journal nil t)))
        (should (equal '("nested" "root")
                       (sort (gnosis-nodes-search-content "Needle") #'string<)))
        (gnosis-nodes-find "nested")
        (should (equal buffer-file-name b))))))

(ert-deftest gnosis-test-node-paths-incremental-discovery ()
  "Ordinary sync discovers descendants but skips journal and lock files."
  (gnosis-test-node-paths--with-vault
    (let ((lock (expand-file-name "sub/.#same.org" gnosis-nodes-dir)))
      (with-temp-file lock (insert ":PROPERTIES:\n:ID: lock\n:END:\n"))
      (gnosis-nodes-db-sync)
      (should (equal '("nested" "root")
                     (sort (gnosis-select 'id 'nodes nil t) #'string<)))
      (should (equal '("journal") (gnosis-select 'id 'journal nil t)))
      (let ((before (gnosis-test-node-paths--index)))
        (gnosis-nodes-db-sync)
        (should (equal before (gnosis-test-node-paths--index)))))))

(ert-deftest gnosis-test-node-paths-symlink-and-hardlink-owner-dedup ()
  "Deduplicate symlinks and hardlinks to the same physical file and keep retained owner."
  (gnosis-test-node-paths--with-vault
    (gnosis-nodes-db-sync t)
    (let ((sym (expand-file-name "alias-sym.org" gnosis-nodes-dir))
          (hard (expand-file-name "alias-hard.org" gnosis-nodes-dir)))
      (make-symbolic-link a sym)
      (add-name-to-file a hard)
      (let ((files (gnosis-nodes--files)))
        (should (= 2 (length files)))
        (should (member a files))
        (should (member b files))
        (should-not (member sym files))
        (should-not (member hard files)))
      (should (equal a (gnosis-nodes--node-file-owner sym)))
      (should (equal a (gnosis-nodes--node-file-owner hard))))))

(provide 'gnosis-test-node-paths)
;;; gnosis-test-node-paths.el ends here
