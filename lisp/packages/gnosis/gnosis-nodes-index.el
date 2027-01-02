;;; gnosis-nodes-index.el --- Index of node files  -*- lexical-binding: t; -*-
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>
;; Keywords: extensions

;;; Commentary:

;; The Org files under `gnosis-nodes-dir' are the notes.  The node tables
;; are an index of them, rebuilt from the files alone.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'org-element)
(require 'gnosis-org)
(require 'gnosis-db)
(require 'gnosis-sqlite)
(require 'gnosis-nodes-settle)
(require 'gnosis-nodes-rows)
(require 'gnosis-nodes-files)
(declare-function gnosis-journal--configured-file "gnosis-journal")
(declare-function gnosis-journal--file-p "gnosis-journal")
(declare-function gnosis-journal-db-sync "gnosis-journal")
(declare-function gnosis-journal--source-files "gnosis-journal")

;;; Tables

(defun gnosis-nodes-select (value table &optional restrictions flatten)
  "Select VALUE from TABLE, optionally with RESTRICTIONS.
Optional argument FLATTEN, when non-nil, flattens the result.
Delegates to `gnosis-select'."
  (gnosis-select value table restrictions flatten))

(defun gnosis-nodes--delete (table value)
  "From TABLE use where to delete VALUE.
Delegates to `gnosis--delete' (unified DB)."
  (gnosis--delete table value))

;;; Files

(defun gnosis-nodes-ensure-directories ()
  "Create node directories if they do not exist."
  (unless (file-directory-p gnosis-nodes-dir)
    (make-directory gnosis-nodes-dir t)))

(defun gnosis-nodes--journal-file-p (file)
  "Return non-nil if FILE belongs to the configured journal."
  (and file
       (or (file-in-directory-p file (gnosis-nodes--journal-dir))
           (progn
             (require 'gnosis-journal)
             (gnosis-journal--file-p file)))))

(defun gnosis-nodes--org-file-p (file)
  "Return non-nil for regular Org FILE inputs, excluding Emacs lockfiles."
  (and (not (string-prefix-p ".#" (file-name-nondirectory file)))
       (string-match-p "\\.org\\(?:\\.gpg\\)?$" file)
       (file-regular-p file)))

(defvar-local gnosis-nodes--deleted-file nil
  "File and database of a deleted node retained in this recovery buffer.
The value is (FILE DATABASE), optionally followed by journal index
filenames and their rows before deletion.  The buffer no longer visits
FILE, so an ordinary save cannot silently recreate the deleted file.")

(defun gnosis-nodes--file-buffer (file)
  "Return FILE's visiting buffer or its detached deletion recovery buffer."
  (or (get-file-buffer file)
      (seq-find (lambda (buffer)
                  (with-current-buffer buffer
                    (and (not buffer-file-name)
                         (equal (seq-take gnosis-nodes--deleted-file 2)
                                (list (expand-file-name file) gnosis-db)))))
                (buffer-list))))

(defun gnosis-nodes--file-info (file &optional buffer journal)
  "Parse FILE or its widened BUFFER, applying JOURNAL title rules if set."
  (if (or buffer journal)
      (with-temp-buffer
        (if buffer
            (insert (with-current-buffer buffer
                      (save-restriction (widen) (buffer-string))))
          (insert-file-contents file))
        (when (and journal (string-suffix-p ".gpg" file)
                   (save-excursion
                     (goto-char (point-min))
                     (or (looking-at-p "-----BEGIN PGP MESSAGE-----")
                         (re-search-forward "[\0\200-\377]" nil t))))
          (error "Journal still contains encrypted data"))
        (gnosis-org-get-buffer-info journal))
    (gnosis-org-get-file-info file)))

(defun gnosis-nodes--file-identity (file)
  "Return a physical identity key for existing FILE, or nil if absent.
Uses (DEVICE . INODE), or `file-truename' where the filesystem has neither."
  (when-let* ((attributes (gnosis-nodes--attributes file)))
    (let ((device (file-attribute-device-number attributes))
          (inode (file-attribute-inode-number attributes)))
      (if (and device inode)
          (cons device inode)
        (file-truename file)))))

(defun gnosis-nodes--node-file-owner (file)
  "Return the indexed note path physically identical to FILE, or FILE.
IDs alone never establish physical ownership."
  (or (when-let* ((id (gnosis-nodes--file-identity file)))
        (cl-loop for (key) in (gnosis-sqlite-select
                               (gnosis--ensure-db)
                               "SELECT DISTINCT file FROM nodes ORDER BY file")
                 for owner = (expand-file-name key gnosis-nodes-dir)
                 when (equal id (gnosis-nodes--file-identity owner))
                 return owner))
      file))

(defun gnosis-nodes--walk ()
  "Return Org files under `gnosis-nodes-dir'.
Leave out Git's directory and the journal's."
  (unless (file-in-directory-p gnosis-nodes-dir (gnosis-nodes--journal-dir))
    (seq-filter #'gnosis-nodes--org-file-p
                (directory-files-recursively
                 gnosis-nodes-dir "\\.org\\(?:\\.gpg\\)?\\'" nil
                 (lambda (directory)
                   (not (or (equal ".git" (file-name-nondirectory directory))
                            (gnosis-nodes--journal-file-p
                             (file-name-as-directory directory)))))))))

(defun gnosis-nodes--files (&optional indexed)
  "Return one path for each physical note, leaving out the journal.
Of several names for one file, keep the one in INDEXED, a hash table keyed
by index filename (default the current index)."
  (let* ((indexed (or indexed (gnosis-nodes--node-hashes)))
         (single (progn (require 'gnosis-journal) (gnosis-journal--configured-file)))
         (single-id (and single (not (file-directory-p single))
                         (gnosis-nodes--file-identity single)))
         (names (make-hash-table :test #'equal))
         ids)
    (dolist (file (gnosis-nodes--walk))
      ;; A file can go between the walk and this look.
      (when-let* ((id (gnosis-nodes--file-identity file))
                  ((not (or (equal id single-id)
                            (and (file-symlink-p file)
                                 (gnosis-nodes--journal-file-p file))))))
        (let ((other (gethash id names)))
          (unless other (push id ids))
          (when (or (not other)
                    (and (gethash (gnosis-nodes--file-key file nil) indexed)
                         (not (gethash (gnosis-nodes--file-key other nil) indexed))))
            (puthash id file names)))))
    (mapcar (lambda (id) (gethash id names)) (nreverse ids))))

;;; Ownership

(defun gnosis-nodes--legacy-journal-ids (file ids)
  "Return legacy node IDs owned by journal FILE containing current IDS.
Legacy rows store only a basename and the hash of their whole file.
A surviving ID identifies that old snapshot, including removed headings.
Keep snapshots identified by the ordinary same-basename file.  If any
snapshot has no unambiguous owner, require an index-only full rebuild."
  (let* ((basename (file-name-nondirectory file))
         (rows (gnosis-nodes-select '[id hash] 'nodes `(= file ,basename)))
         (other-file (expand-file-name basename gnosis-nodes-dir)))
    (when rows
      (let* ((other-info (when (and (or (gnosis-nodes--file-buffer other-file)
                                         (file-exists-p other-file))
                                    (not (equal (expand-file-name file) other-file))
                                    (not (file-equal-p file other-file)))
                           (gnosis-nodes--file-info
                            other-file (gnosis-nodes--file-buffer other-file))))
             (other-ids (mapcar (lambda (item) (plist-get item :id))
                                (butlast other-info 2)))
             (hashes (delete-dups
                      (cl-loop for (id hash) in rows
                               when (member id ids) collect hash)))
             (other-hashes (delete-dups
                            (cl-loop for (id hash) in rows
                                     when (member id other-ids) collect hash))))
        (dolist (row rows)
          (let ((hash (cadr row)))
            (unless (and (stringp hash) (not (string-empty-p hash))
                         (if (member hash hashes)
                             (not (member hash other-hashes))
                           (member hash other-hashes)))
              (user-error "Ambiguous legacy journal index; run gnosis-nodes-db-force-sync"))))
        (cl-loop for (id hash) in rows
                 when (member hash hashes) collect id)))))

(defun gnosis-nodes--check-node-ownership (file &optional excluded cleanup replacement)
  "Require unambiguous ordinary basename rows before acting on FILE.
REPLACEMENT is the parse for FILE alone.
EXCLUDED contains IDs already assigned to the configured journal.
Old descendant saves used basenames: a surviving root ID identifies its
whole snapshot, including removed headings.  Unidentified snapshots need
an explicit index-only rebuild, not a guess based on the requested path.
When CLEANUP is non-nil, permit missing-root index-only cleanup if no
same-basename source survives.  Never use a successor buffer as evidence."
  (let* ((basename (file-name-nondirectory file))
         (rows (seq-remove
                (lambda (row) (member (car row) excluded))
                (gnosis-nodes-select '[id hash] 'nodes `(= file ,basename)))))
    (when rows
      (let* ((root (expand-file-name basename gnosis-nodes-dir))
             (info (or (and (equal (expand-file-name file) root) replacement)
                       (let ((buffer (gnosis-nodes--file-buffer root)))
                         (when (or buffer (file-exists-p root))
                           (gnosis-nodes--file-info root buffer)))))
             (ids (make-hash-table :test #'equal))
             (_ (dolist (id (gnosis-nodes--info-ids info)) (puthash id t ids)))
             (hashes (cl-loop for (id hash) in rows
                              when (and (gethash id ids)
                                        (stringp hash)
                                        (not (string-empty-p hash)))
                              collect hash)))
        (unless (or (seq-every-p
                     (lambda (row)
                       (or (gethash (car row) ids)
                           (member (cadr row) hashes)))
                     rows)
                    (and cleanup (not info)
                         (equal (expand-file-name file) root)
                         (not (seq-some
                               (lambda (other)
                                 (equal (file-name-nondirectory other) basename))
                               (gnosis-nodes--files)))))
          (user-error "Unresolved basename node index; run gnosis-nodes-db-force-sync (index-only rebuild)"))))))

(defun gnosis-nodes--journal-ownership (file &optional info journal)
  "Resolve ordinary rows belonging to the journal affected by FILE.
Return (JOURNAL-FILE OWNED-IDS), or nil if no related ordinary
rows exist.  INFO is FILE's parsed replacement, when available.
An explicit relative path owns its whole snapshot even after IDs change
or the file disappears.  Basename rows still need legacy owner evidence.
Use this same resolution before physical deletion and index cleanup.
JOURNAL retains FILE's journal classification across physical deletion."
  (let* ((journal-p (or journal (gnosis-nodes--journal-file-p file)))
         (journal-file
          (cond
           (journal-p file)
           (t
            (when-let* ((single (progn
                                  (require 'gnosis-journal)
                                  (gnosis-journal--configured-file))))
              (when (equal (file-name-nondirectory file)
                           (file-name-nondirectory single))
                single))))))
    (when journal-file
      (let* ((basename (file-name-nondirectory journal-file))
             (key (gnosis-nodes--file-key journal-file nil))
             (explicit (unless (equal key basename)
                         (gnosis-nodes-select 'id 'nodes `(= file ,key) t))))
        (when (or explicit (gnosis-nodes-select 'id 'nodes `(= file ,basename)))
          (let* ((journal-info
                  (or (and journal-p info)
                      (when (or (gnosis-nodes--file-buffer journal-file)
                                (file-exists-p journal-file))
                        (gnosis-nodes--file-info
                         journal-file (gnosis-nodes--file-buffer journal-file) t))))
                 (ids (mapcar (lambda (item) (plist-get item :id))
                              (butlast journal-info 2)))
                 (owned (append explicit
                                (gnosis-nodes--legacy-journal-ids journal-file ids))))
            (list journal-file owned)))))))

(defun gnosis-nodes--journal-indexed-file-p (file)
  "Return non-nil for journal FILE or its missing retained index path.
An exact index filename remains evidence after unlinking an external alias;
do not infer ownership from an ID shared with another physical file."
  (or (gnosis-nodes--journal-file-p file)
      (and file (not (file-exists-p file))
           (gnosis-nodes-select 'id 'journal
                                `(= file ,(gnosis-nodes--file-key file t))))))

(defun gnosis-nodes--journal-index-files (file)
  "Return index filenames owned by journal FILE, including physical aliases.
Keep FILE's own key even without rows, for cleanup after physical deletion.
Only filesystem identity, never shared IDs or hashes, establishes an alias."
  (let ((key (gnosis-nodes--file-key file t))
        (directory (gnosis-nodes--journal-dir)))
    (cons key
          (seq-filter
           (lambda (other)
             (and (not (equal key other))
                  (file-equal-p file (expand-file-name other directory))))
           (mapcar #'car (gnosis-sqlite-select
                          (gnosis--ensure-db) "SELECT DISTINCT file FROM journal"))))))

;;; Rows

(defvar gnosis-nodes--generation 0
  "Counts the writes to the node index.
A sync that read notes while another turn wrote starts over.")

(defun gnosis-nodes--delete-file (&optional file info journal-owner)
  "Delete contents for FILE in database.
Removes node rows, their tags and the links they make.  Links from other
notes stay in the index, broken or not, as they stay in those notes.
With INFO, keep existing ordinary rows for comparison with the replacement.
JOURNAL-OWNER is (FILENAMES ROWS), captured before physical deletion.
Reconcile journal ownership and check ordinary basename ownership before
erasing evidence; refuse unresolved ownership without changing the index."
  (let* ((file (or file (buffer-file-name)))
         (journal-p (or journal-owner (gnosis-nodes--journal-indexed-file-p file))))
    (gnosis-sqlite-with-transaction (gnosis--ensure-db)
      (let* ((ownership (gnosis-nodes--journal-ownership file info journal-p))
             ;; Ownership parsing can run Org hooks.  Resolve aliases afterward.
             (filenames (if journal-p
                            (or (car journal-owner) (gnosis-nodes--journal-index-files file))
                          (list (gnosis-nodes--file-key file nil)))))
        (when (and journal-owner
                   (not (equal (cadr journal-owner)
                               (gnosis-nodes-select '* 'journal
                                                    `(in file ,(vconcat filenames))))))
          (user-error "Journal index changed since deletion; sync surviving files"))
        (pcase ownership
          (`(,journal-file ,owned)
           (if journal-p
               (dolist (id owned)
                 ;; Tags and outgoing links cascade; backlinks stay.
                 (gnosis-nodes--delete 'nodes `(= id ,id)))
             (when owned
               ;; Use the index operation, never the journal's TODO save hook.
               (gnosis-nodes--update-file
                journal-file t (gnosis-nodes--file-buffer journal-file))))))
        ;; Resolve rows only after adoption, so an ordinary namesake cannot
        ;; delete the journal rows or their surviving incoming links.
        (unless journal-p
          (gnosis-nodes--check-node-ownership file nil (not info) info))
        ;; A node's tags and links cascade.  A journal entry has none: those
        ;; of its ID are of a note with the same one.
        (when (or journal-p (not info))
          (gnosis-nodes--delete (if journal-p 'journal 'nodes)
                                `(in file ,(vconcat filenames))))
        (cl-incf gnosis-nodes--generation)))))

(defun gnosis-nodes--insert-settled (parsed owners &optional existing)
  "Insert PARSED, ((KEY MTIME . INFO) ...), keeping old rows if EXISTING.
OWNERS is as for `gnosis-nodes--settle-ids'.  Return its problems."
  (let ((times (make-hash-table :test #'equal)))
    (pcase-let ((`(,settled . ,problems)
                 (gnosis-nodes--settle-ids
                  (mapcar (pcase-lambda (`(,key ,mtime . ,info))
                            (puthash key mtime times)
                            (cons key info))
                          parsed)
                  owners)))
      (pcase-dolist (`(,key . ,info) settled)
        (gnosis-nodes--insert-file-data
         'nodes key
         (if (assoc key problems) gnosis-nodes--unsettled (gethash key times))
         info existing))
      problems)))

(defun gnosis-nodes--mtime (file)
  "Return FILE's modification time as the index stores it."
  (format-time-string "%s" (file-attribute-modification-time (file-attributes file))))

(defun gnosis-nodes--update-journal (file info)
  "Replace the index of journal FILE with its parsed INFO."
  (gnosis-sqlite-with-transaction (gnosis--ensure-db)
    (gnosis-nodes--delete-file file info)
    (gnosis-nodes--insert-file-data
     'journal (gnosis-nodes--file-key file t) (gnosis-nodes--mtime file) info)))

(defun gnosis-nodes--parsed (file info)
  "Return (KEY MTIME . INFO), all an index of note FILE needs.
A transaction must not look at files, since that can let another turn run."
  `(,(gnosis-nodes--file-key file nil) ,(gnosis-nodes--mtime file) . ,info))

(defun gnosis-nodes--id-owners (info)
  "Return the (ID FILE) index rows of the notes that have an ID in INFO.
Settling INFO alone asks for no other owner.  Look after its old rows are
reconciled, since that can move a journal's rows out of the notes."
  (gnosis-sqlite-select-batch
   (gnosis--ensure-db) "SELECT id, file FROM nodes WHERE id IN (%s)"
   (delete-dups (gnosis-nodes--info-ids info))))

(defun gnosis-nodes--update-file (file &optional journal buffer)
  "Replace the index of FILE atomically, preserving incoming links.
If JOURNAL is non-nil, index journal entries instead of regular nodes.
When BUFFER is non-nil, parse its widened contents instead of reading FILE.
Signal parsing or storage errors without changing the previous index.
Say which IDs of a note stay out because another note has them."
  (let ((info (gnosis-nodes--file-info file buffer journal)))
    (if journal
        (gnosis-nodes--update-journal
         (expand-file-name file (gnosis-nodes--journal-dir)) info)
      (let* ((path (gnosis-nodes--node-file-owner
                    (expand-file-name file gnosis-nodes-dir)))
             (parsed (gnosis-nodes--parsed path info)))
        (when-let* ((problems
                     (gnosis-sqlite-with-transaction (gnosis--ensure-db)
                       (gnosis-nodes--delete-file path info)
                       (gnosis-nodes--insert-settled
                        (list parsed) (gnosis-nodes--id-owners info) t))))
          (message "Gnosis: %s" (gnosis-nodes--problems-text problems)))))))

(defun gnosis-nodes-update-file (&optional file index-only)
  "Update contents of FILE in database.
Reconcile changed rows of an ordinary note or replace journal entries.
When FILE is the current buffer's file, parses the buffer directly
instead of re-reading from disk (avoids re-decrypting .gpg files).
INDEX-ONLY is accepted for compatibility and ignored; journal
saves never complete external tasks.
Unresolved basename ownership requires `gnosis-nodes-db-force-sync'."
  (ignore index-only)
  (let* ((file (or file (buffer-file-name)))
	 (journal-p (gnosis-nodes--journal-file-p file))
	 (buf (and file (find-buffer-visiting file))))
    (gnosis-nodes--update-file file journal-p buf)))

;;; Reading what changed

(defvar gnosis-nodes--set-aside (list nil)
  "(DATABASE . TABLE) of notes that syncs with DATABASE leave alone.
TABLE maps an index filename to (HASH KIND . REASONS), for contents with HASH.
KIND is `failed' for contents that do not parse and `empty' for contents
without an ID.  For a note waiting for IDs others have it is the
`gnosis-nodes--generation' of the index that was seen in, and no other.")

(defun gnosis-nodes--set-aside ()
  "Return the table of notes set aside for the current database."
  (unless (eq (car gnosis-nodes--set-aside) (gnosis--ensure-db))
    (setq gnosis-nodes--set-aside
          (cons (gnosis--ensure-db) (make-hash-table :test #'equal))))
  (cdr gnosis-nodes--set-aside))

(defconst gnosis-nodes--unsettled "unsettled"
  "Stored as the mtime of a note some of whose IDs another note has.
Each sync looks at such a note again, since the other one may let go.")

(defun gnosis-nodes--node-hashes ()
  "Return a hash table of the indexed content hash by index filename.
The value of a note to index again whatever it holds is `unsettled', also
if its rows are not all from one reading."
  (let ((table (make-hash-table :test #'equal)))
    (pcase-dolist (`(,file ,hash ,mtime)
                   (gnosis-sqlite-select
                    (gnosis--ensure-db) "SELECT DISTINCT file, hash, mtime FROM nodes"))
      (puthash file
               (if (and hash (not (equal mtime gnosis-nodes--unsettled))
                        (not (gethash file table)))
                   hash 'unsettled)
               table))
    table))

(defun gnosis-nodes--changes (files indexed force)
  "Compare FILES with INDEXED, a table from `gnosis-nodes--node-hashes'.
Return (CHANGED GONE PROBLEMS): files to index, index filenames without a
file, and (KEY . REASON) for the notes left alone.  A note can only get the
ID it waits for once another changes or goes.  With FORCE, all changed."
  (let ((present (make-hash-table :test #'equal))
        (aside (gnosis-nodes--set-aside))
        changed waiting gone problems)
    (dolist (file files)
      (let ((key (gnosis-nodes--file-key file nil)))
        (puthash key t present)
        (condition-case err
            (let ((hash (unless force (gnosis-nodes--file-hash file))))
              (pcase (gethash key aside)
                ((guard force) (push file changed))
                ((guard (equal hash (gethash key indexed))))
                (`(,(pred (equal hash)) ,(pred (eql gnosis-nodes--generation)) . ,reasons)
                 (push `(,file ,key . ,reasons) waiting))
                ((and `(,(pred (equal hash)) ,kind ,reason)
                      ;; Rows of earlier contents must still go.
                      (guard (or (eq kind 'failed)
                                 (and (eq kind 'empty) (not (gethash key indexed))))))
                 (push (cons key reason) problems))
                (_ (push file changed))))
          (file-error (push (cons key (error-message-string err)) problems)))))
    (maphash (lambda (key _) (unless (gethash key present) (push key gone))) indexed)
    (if (or changed gone)
        (setq changed (append changed (mapcar #'car waiting)))
      (pcase-dolist (`(,_ ,key . ,reasons) waiting)
        (dolist (reason reasons) (push (cons key reason) problems))))
    (list (nreverse changed) (nreverse gone) (nreverse problems))))

;;; Sync

(defun gnosis-nodes--read-note (file live)
  "Parse FILE, or its visiting buffer if LIVE.  Return (INFO . REASON).
REASON says why it holds no node, or is nil.  Set such a file aside."
  (let* ((aside (gnosis-nodes--set-aside))
         (key (gnosis-nodes--file-key file nil))
         (buffer (and live (find-buffer-visiting file)))
         ;; What a buffer holds says nothing about the file.
         (hash (unless buffer (ignore-errors (gnosis-nodes--file-hash file)))))
    (remhash key aside)
    (condition-case err
        (let ((info (gnosis-nodes--file-info file buffer)))
          (if (gnosis-nodes--info-ids info) (list info)
            (puthash key `(,(car (last info)) empty "No ID property") aside)
            (cons info "No ID property")))
      (error
       (let ((reason (error-message-string err)))
         ;; Not if it was being written: the finished note may parse.
         (when (and hash (equal hash (ignore-errors (gnosis-nodes--file-hash file))))
           (puthash key `(,hash failed ,reason) aside))
         (cons nil reason))))))

(defun gnosis-nodes--read-notes (files live)
  "Parse FILES, or their visiting buffers if LIVE.
Return (PARSED . PROBLEMS), ((KEY MTIME . INFO) ...) and ((KEY . REASON) ...).
A file without IDs is in both: its old rows go."
  (let (parsed problems)
    (gnosis-org-with-parse-buffer
      (dolist (file files)
        (pcase-let ((`(,info . ,reason) (gnosis-nodes--read-note file live)))
          (when info
            (condition-case err
                (push (gnosis-nodes--parsed file info) parsed)
              (error (setq reason (error-message-string err)))))
          (when reason
            (push (cons (gnosis-nodes--file-key file nil) reason) problems)))))
    (cons (nreverse parsed) (nreverse problems))))

(defun gnosis-nodes--snapshot ()
  "Return a value that differs once the index, vault or journal is another."
  (list gnosis-nodes--generation (gnosis--ensure-db) gnosis-nodes-dir
        (gnosis-nodes--journal-dir) (gnosis-journal--configured-file)))

(defun gnosis-nodes--journal-aliases ()
  "Group indexed journal filenames by physical file for a rebuild."
  (let ((aliases (make-hash-table :test #'equal)))
    (pcase-dolist (`(,key) (gnosis-sqlite-select
                           (gnosis--ensure-db) "SELECT DISTINCT file FROM journal"))
      (when-let* ((id (gnosis-nodes--file-identity
                       (expand-file-name key (gnosis-nodes--journal-dir)))))
        (push key (gethash id aliases))))
    aliases))

(defun gnosis-nodes--read-journal ()
  "Return (KEPT ENTRIES PROBLEMS) for a forced journal rebuild.
Keep failed files and their aliases, or missing files if the journal
is unmounted.  Each entry is (KEY MTIME INFO FILENAMES)."
  (let ((files (gnosis-journal--source-files))
        (aliases (gnosis-nodes--journal-aliases)) kept entries problems)
    (unless files
      (setq kept (seq-remove
                  (lambda (key)
                    (file-exists-p (expand-file-name key (gnosis-nodes--journal-dir))))
                  (delete-dups (gnosis-nodes-select 'file 'journal nil t)))))
    (dolist (file files)
      (let* ((key (gnosis-nodes--file-key file t))
             (names (cons key (gethash (gnosis-nodes--file-identity file) aliases))))
        (condition-case err
            (let* ((mtime (gnosis-nodes--mtime file))
                   (info (gnosis-nodes--file-info file (find-buffer-visiting file) t)))
              (push (list key mtime info names) entries))
          (error
           (setq kept (append names kept))
           (push (cons key (error-message-string err)) problems)))))
    (gnosis-nodes--settle-journal
     kept (nreverse entries) (nreverse problems)
     (gnosis-nodes-select '[id file] 'journal))))

(defun gnosis-nodes--index-journal (kept entries)
  "Replace the journal's rows, but those of the files KEPT, with ENTRIES."
  (dolist (key (delete-dups (gnosis-nodes-select 'file 'journal nil t)))
    (unless (member key kept) (gnosis-nodes--delete 'journal `(= file ,key))))
  (pcase-dolist (`(,key ,mtime ,info ,_) entries)
    (gnosis-nodes--insert-file-data 'journal key mtime info)))

(defun gnosis-nodes--release-journal ()
  "Drop the journal entries that are notes now.
Those are the ones whose ID a note has and whose own file is gone, or no
journal's.  Index what is left of such a file again if it comes back."
  (let ((db (gnosis--ensure-db)))
    (pcase-dolist (`(,key) (gnosis-sqlite-select
                            db "SELECT DISTINCT file FROM journal
                                WHERE id IN (SELECT id FROM nodes)"))
      (let ((file (expand-file-name key (gnosis-nodes--journal-dir))))
        (unless (and (file-exists-p file) (gnosis-nodes--journal-file-p file))
          (gnosis-sqlite-with-transaction db
            (gnosis-sqlite-execute
             db "DELETE FROM journal WHERE file = ? AND id IN (SELECT id FROM nodes)"
             (list key))
            (gnosis-sqlite-execute
             db "UPDATE journal SET hash = NULL WHERE file = ?" (list key))))))))

(defun gnosis-nodes--wait (parsed problems)
  "Set aside those of PARSED, ((KEY MTIME . INFO) ...), with some of PROBLEMS.
PROBLEMS are those of the index as it is now.  Do nothing in a transaction,
which can still be rolled back."
  (pcase-dolist (`(,key ,_ . ,info) parsed)
    (when-let* (((not (memq (gnosis--ensure-db) gnosis-sqlite--transaction-dbs)))
                (reasons (cl-loop for (other . reason) in problems
                                  when (equal other key) collect reason)))
      (puthash key `(,(car (last info)) ,gnosis-nodes--generation . ,reasons)
               (gnosis-nodes--set-aside)))))

(defun gnosis-nodes--index (parsed gone snapshot &optional journal)
  "Index PARSED, ((KEY MTIME . INFO) ...), and drop the index filenames GONE.
JOURNAL, if any, is from `gnosis-nodes--read-journal', to index as well.
Links to a dropped node stay, as they do in the notes that make them.
Return ((KEY . REASON) ...) for the IDs left out, or `stale', with nothing
written, if `gnosis-nodes--snapshot' is no longer SNAPSHOT."
  (gnosis-sqlite-with-transaction (gnosis--ensure-db)
    (if (not (equal snapshot (gnosis-nodes--snapshot))) 'stale
      (cl-incf gnosis-nodes--generation)
      (dolist (key gone)
        (gnosis-nodes--delete 'nodes `(= file ,key)))
      (let ((owners (gnosis-nodes-select '[id file] 'nodes)))
        ;; Every note is at hand, so whose rows these were needs no evidence,
        ;; unlike in `gnosis-nodes--delete-file'.
        (pcase-dolist (`(,key . ,_) parsed)
          (gnosis-nodes--delete 'nodes `(= file ,key)))
        (prog1 (gnosis-nodes--insert-settled parsed owners)
          (when journal
            (gnosis-nodes--index-journal (car journal) (cadr journal))))))))

(defun gnosis-nodes--scan (plain)
  "Return (FILES . INDEXED), the notes there are and the index of them.
INDEXED is a table from `gnosis-nodes--node-hashes'.  If PLAIN, leave out
encrypted notes.  Refuse a vault without notes if the index has some: it is
more likely unmounted than emptied."
  (let* ((indexed (gnosis-nodes--node-hashes))
         (files (and (file-directory-p gnosis-nodes-dir) (gnosis-nodes--files indexed))))
    (when (and (null files) (> (hash-table-count indexed) 0))
      (user-error "No notes in %s; the index is unchanged" gnosis-nodes-dir))
    (when plain
      (setq files (seq-remove (lambda (file) (string-suffix-p ".gpg" file)) files))
      (maphash (lambda (key _) (when (string-suffix-p ".gpg" key) (remhash key indexed)))
               indexed))
    (cons files indexed)))

(defun gnosis-nodes--sync (&optional force plain)
  "Bring the index in step with the notes.
With FORCE, index every note and journal entry again, from its visiting
buffer if any.  If PLAIN, leave encrypted notes as they are.  Return a
report: (:indexed KEYS :removed KEYS :problems ((KEY . REASON) ...)).
One bad note never keeps the others out."
  (when force (clrhash (gnosis-nodes--set-aside)))
  ;; Reading files can let another turn run, so nothing is locked meanwhile.
  (pcase-let* ((snapshot (gnosis-nodes--snapshot))
               (journal (when force (gnosis-nodes--read-journal)))
               (`(,files . ,indexed) (gnosis-nodes--scan plain))
               (`(,changed ,gone ,known) (gnosis-nodes--changes files indexed force))
               (`(,parsed . ,unread) (gnosis-nodes--read-notes changed force))
               (unsettled (when (or parsed gone journal)
                            (gnosis-nodes--index parsed gone snapshot journal))))
    (if (eq unsettled 'stale)
        (gnosis-nodes--sync force plain)
      (gnosis-nodes--wait parsed unsettled)
      (gnosis-nodes--release-journal)
      (let ((problems (append known unread unsettled)))
        (list :indexed (seq-remove (lambda (key) (assoc key problems))
                                   (mapcar (lambda (file) (gnosis-nodes--file-key file nil))
                                           changed))
              :removed gone
              :problems (append (nth 2 journal) problems))))))

(defun gnosis-nodes--problems-text (problems)
  "Describe PROBLEMS, ((KEY . REASON) ...), in one line."
  (let ((more (- (length problems) 3)))
    (concat (mapconcat (pcase-lambda (`(,key . ,reason)) (format "%s: %s" key reason))
                       (seq-take problems 3) "; ")
            (when (> more 0) (format "; and %d more" more)))))

;;;###autoload
(defun gnosis-nodes-db-sync (&optional force)
  "Index every note and journal entry that changed, and drop notes gone.
When FORCE (prefix arg), index all of them again.  A note that does not parse
keeps its rows, and an ID two notes have stays with the one that had it.
Return the report of `gnosis-nodes--sync'."
  (interactive "P")
  (require 'gnosis-journal)
  (let* ((gc-cons-threshold most-positive-fixnum)
         (report (if force (gnosis-nodes--sync t)
                   ;; Reconcile legacy journal snapshots before notes of the
                   ;; same basename can erase their ownership evidence.
                   (gnosis-journal-db-sync)
                   (gnosis-nodes--sync)))
         (problems (plist-get report :problems)))
    (message "Notes: %d indexed, %d removed%s"
             (length (plist-get report :indexed))
             (length (plist-get report :removed))
             (if problems (concat "; left out " (gnosis-nodes--problems-text problems)) ""))
    report))

;;;###autoload
(defun gnosis-nodes-db-force-sync ()
  "Force rebuild node data from files."
  (interactive)
  (when (y-or-n-p "Force rebuild node database from files?")
    (gnosis-nodes-db-sync 'force)))

;;; Reading the index

(defvar gnosis-nodes--told nil
  "The problems `gnosis-nodes-refresh' last told the user about.")

(defun gnosis-nodes--refresh ()
  "Index the notes that changed outside Romacs and return the sync report.
Cheap when none did.  Journals and encrypted notes wait for
`gnosis-nodes-db-sync', since reading them can ask for a passphrase."
  (gnosis-nodes--sync nil t))

;;;###autoload
(defun gnosis-nodes-refresh ()
  "Bring the node index in step with the note files before reading it.
On an error say so and leave the index as it was."
  (condition-case err
      (let ((problems (plist-get (gnosis-nodes--refresh) :problems)))
        (unless (equal problems gnosis-nodes--told)
          (setq gnosis-nodes--told problems)
          (when problems
            (message "Gnosis: %s" (gnosis-nodes--problems-text problems)))))
    (error (message "Gnosis: notes not refreshed: %s" (error-message-string err)))))

(defun gnosis-nodes-path (id)
  "Return the note or journal file that holds ID now, or nil."
  (gnosis-nodes-refresh)
  (seq-some (pcase-lambda (`(,table . ,directory))
              (when-let* ((key (car (gnosis-nodes-select 'file table `(= id ,id) t)))
                          (path (expand-file-name key directory))
                          ((file-exists-p path)))
                path))
            `((nodes . ,gnosis-nodes-dir) (journal . ,(gnosis-nodes--journal-dir)))))

(provide 'gnosis-nodes-index)
;;; gnosis-nodes-index.el ends here
