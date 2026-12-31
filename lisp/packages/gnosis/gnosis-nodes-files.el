;;; gnosis-nodes-files.el --- Check files against the node index  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Link acceptance and sync check the same file contents.  Only a change
;; requires loading the Org parser and rebuilding rows.

;;; Code:

(require 'gnosis-db)
(declare-function gnosis-journal--directory "gnosis-journal")

(defgroup gnosis-nodes nil
  "Gnosis node management."
  :group 'gnosis)

(defcustom gnosis-nodes-dir (expand-file-name "Notes" "~")
  "Directory with gnosis nodes, including files in subdirectories."
  :type 'directory)

(defun gnosis-nodes--journal-dir ()
  "Return the journal directory, loading its owning module on demand."
  (require 'gnosis-journal)
  (gnosis-journal--directory))

(defun gnosis-nodes--file-key (file journal)
  "Return the index filename for FILE.
Retain the path relative to `gnosis-nodes-dir', or to the journal
directory when JOURNAL is non-nil.  A configured single journal file
may be outside that directory."
  (file-relative-name (expand-file-name file)
                      (if journal (gnosis-nodes--journal-dir)
                        gnosis-nodes-dir)))

(defun gnosis-nodes--attributes (file)
  "Return the attributes of the file FILE leads to, or nil if there is none."
  (when-let* ((attributes (file-attributes file)))
    (if (stringp (file-attribute-type attributes))
        (file-attributes (file-truename file))
      attributes)))

(defvar gnosis-nodes--hash-cache (make-hash-table :test #'equal)
  "Hash table of (STAMP . HASH) by file name: contents already read once.")

(defun gnosis-org--file-hash (file)
  "Compute SHA1 hash of FILE content."
  (with-temp-buffer
    (insert-file-contents file)
    (secure-hash 'sha1 (current-buffer))))

(defun gnosis-nodes--file-stamp (file)
  "Return a value that differs once FILE's contents do, or nil if none is safe.
A write always moves the status-change time, even one that restores the
modification time.  One in the last seconds could share it with a next write."
  (when-let* ((attributes (gnosis-nodes--attributes file))
              (changed (file-attribute-status-change-time attributes))
              ((time-less-p changed (time-subtract nil 2))))
    (list changed
          (file-attribute-modification-time attributes)
          (file-attribute-size attributes)
          (file-attribute-inode-number attributes)
          (file-attribute-device-number attributes))))

(defun gnosis-nodes--file-hash (file)
  "Return the hash of FILE's contents, reading it only if it changed."
  (let ((stamp (gnosis-nodes--file-stamp file))
        (known (gethash file gnosis-nodes--hash-cache)))
    (if (and stamp (equal stamp (car known)))
        (cdr known)
      (let ((hash (gnosis-org--file-hash file)))
        (if stamp
            (puthash file (cons stamp hash) gnosis-nodes--hash-cache)
          (remhash file gnosis-nodes--hash-cache))
        hash))))

(defun gnosis-nodes--file-changed-p (file table)
  "Return non-nil if FILE's contents differ from its index in TABLE.
TABLE is either \\='nodes or \\='journal.
Reading errors propagate so sync cannot silently accept an unreadable file."
  (let ((indexed (gnosis-get 'hash table `(= file ,(gnosis-nodes--file-key file (eq table 'journal))))))
    (not (and indexed (equal (gnosis-nodes--file-hash file) indexed)))))

(provide 'gnosis-nodes-files)
;;; gnosis-nodes-files.el ends here
