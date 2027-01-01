;;; documents-store.el --- Where documents' notes and places are kept  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; One SQLite database holds each document's place and its notes.  A
;; document is known by what is in it (`documents-store-identity'), so one
;; moved or renamed keeps them, and every file it was seen at is kept, so a
;; link to where it was finds where it is (`documents-store-locate').  The
;; document's own file is never written.

;;; Code:

(require 'cl-lib)
(require 'sqlite)

(defcustom documents-database (locate-user-emacs-file "documents.sqlite")
  "The database of documents' places and notes.
Before upgrading a populated file, Romacs saves a checked copy beside it
with a .before-RANDOM.sqlite suffix and reports its full name.  Ignore
.partial files from interrupted copies.  If copying fails, notes stay
readable.  Fix the reported problem and reopen the database.
To go back, close all sessions.  Preserve the current file together
with its -wal and -shm files elsewhere first.  Only this set contains
later changes.  Remove the old -wal and -shm files from the destination
before installing a duplicate of the saved copy there.  Otherwise SQLite
can silently show the upgraded notes.  Open the duplicate in older Romacs."
  :type 'file :group 'documents)

(defconst documents-store--notes-table
  "CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY AUTOINCREMENT,
     document TEXT NOT NULL REFERENCES documents(id), page INTEGER NOT NULL,
     label TEXT, quote TEXT, note TEXT, areas TEXT, author TEXT, created REAL NOT NULL,
     version INTEGER NOT NULL DEFAULT 1)")

(defun documents-store--compare (db old new &optional columns)
  "Require equal counts and rows in OLD and NEW, projecting NEW onto COLUMNS."
  (let ((a (concat "SELECT * FROM " old))
        (b (concat "SELECT " (or columns "*") " FROM " new)))
    (unless (sqlite-select db (format "SELECT 1 WHERE
        (SELECT count(*) FROM %s) = (SELECT count(*) FROM %s)
        AND NOT EXISTS (%s EXCEPT %s) AND NOT EXISTS (%s EXCEPT %s)" old new a b b a))
      (error "Documents differ between %s and %s" old new))))

(defun documents-store--check-copy (file copy tables &optional create)
  "Check COPY against FILE and TABLES under the upgrade's writer lock.
With CREATE, first VACUUM into COPY on a separate reader outside the
transaction, including committed WAL pages."
  (let ((reader (sqlite-open file t)))
    (unless reader (error "Cannot read %s to back it up" file))
    (unwind-protect
        (progn
          (when create (sqlite-execute reader "VACUUM INTO ?" (list copy)))
          (sqlite-execute reader "ATTACH DATABASE ? AS saved" (list copy))
          (unless (equal '(("ok")) (sqlite-select reader "PRAGMA saved.integrity_check"))
            (error "Documents copy failed its integrity check"))
          (documents-store--compare reader
                                    "(SELECT type,name,tbl_name,sql FROM main.sqlite_schema)"
                                    "(SELECT type,name,tbl_name,sql FROM saved.sqlite_schema)")
          (dolist (table tables)
            (documents-store--compare reader (concat "main." table) (concat "saved." table)))
          t)
      (sqlite-close reader))))

(defun documents-store--backup (db tables)
  "Return (FILE . CREATED) for a checked copy of DB and its TABLES.
A crash can leave a complete copy behind.  Recheck it under the same
lock as a fresh copy.  Never replace or delete a previous attempt."
  (let* ((file (caar (sqlite-execute db "SELECT file FROM pragma_database_list WHERE name='main'")))
         (prefix (concat file ".before-"))
         (pattern (concat "\\`" (regexp-quote (file-name-nondirectory prefix)) ".*\\.sqlite\\'"))
         (copies (directory-files (file-name-directory file) t pattern))
         (prior (cl-find-if (lambda (path)
                              (and (file-regular-p path)
                                   (not (file-equal-p file path))
                                   (ignore-errors (documents-store--check-copy file path tables))))
                            copies)))
    (if prior (cons prior nil)
      (let* ((temp (make-temp-file prefix nil ".partial"))
             (copy (concat (file-name-sans-extension temp) ".sqlite")))
        (unwind-protect
            (progn
              (documents-store--check-copy file temp tables t)
              (rename-file temp copy)
              (cons copy t))
          (when (file-exists-p temp) (delete-file temp)))))))

(defun documents-store--archive-triggers (db)
  "Keep earlier versions even when a session predating versioning writes DB."
  (dolist (event '(("delete" . "DELETE") ("edit" . "UPDATE OF note, document")))
    (sqlite-execute db (format "CREATE TRIGGER IF NOT EXISTS notes_before_%s BEFORE %s ON notes
                                 BEGIN INSERT INTO deleted_notes SELECT * FROM notes WHERE id=OLD.id; END"
                               (car event) (cdr event))))
  ;; Old writers do not advance the version.  Updating just the metadata
  ;; here cannot fire the archive trigger again.
  (sqlite-execute db "CREATE TRIGGER IF NOT EXISTS notes_legacy_update AFTER UPDATE OF note, document ON notes
                      WHEN NEW.version = OLD.version BEGIN
                        UPDATE notes SET version = OLD.version + 1,
                          author = CASE WHEN NEW.note IS OLD.note THEN NEW.author ELSE NULL END
                          WHERE id = NEW.id;
                        UPDATE deleted_notes SET document = NEW.document
                          WHERE id = NEW.id AND OLD.document IS NOT NEW.document;
                      END"))

(defun documents-store--create-schema (db saved)
  "Create or upgrade DB, keeping deleted notes separate for earlier readers."
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS documents (id TEXT PRIMARY KEY, file TEXT NOT NULL,
                        title TEXT, page INTEGER NOT NULL DEFAULT 1, opened REAL NOT NULL)")
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS paths (file TEXT PRIMARY KEY,
                        document TEXT NOT NULL REFERENCES documents(id))")
  (sqlite-execute db documents-store--notes-table)
  (let ((rebuild (not (sqlite-select db "SELECT 1 FROM pragma_table_info('notes') WHERE name = 'version'"))))
    (when rebuild
      (sqlite-execute db "ALTER TABLE notes RENAME TO old_notes")
      (sqlite-execute db documents-store--notes-table)
      (sqlite-execute db "INSERT INTO notes (id, document, page, label, quote, note, areas, author, created)
                          SELECT id, document, page, label, quote, note, areas, author, created FROM old_notes")
      (documents-store--compare db "old_notes" "notes" "id,document,page,label,quote,note,areas,author,created"))
    (dolist (table (if rebuild (remove "notes" saved) saved))
      (documents-store--compare db (concat "saved." table) (concat "main." table)))
    (when rebuild (sqlite-execute db "DROP TABLE old_notes")))
  ;; Backfill missing paths only after comparing the original rows.
  (sqlite-execute db "INSERT OR IGNORE INTO paths (file, document) SELECT file, id FROM documents")
  (sqlite-execute db "CREATE INDEX IF NOT EXISTS notes_document ON notes (document, page)")
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS deleted_notes AS SELECT * FROM notes WHERE 0")
  (sqlite-execute db "CREATE UNIQUE INDEX IF NOT EXISTS deleted_note_version ON deleted_notes (id, version)")
  (sqlite-execute db "DROP INDEX IF EXISTS main.deleted_note_id")
  (sqlite-execute db "CREATE INDEX IF NOT EXISTS deleted_notes_document ON deleted_notes (document, page)")
  (documents-store--archive-triggers db))

(defun documents-store--current-p (db)
  "Did DB commit the versioned archive and its triggers?"
  (sqlite-select db "SELECT 1 FROM sqlite_schema WHERE type = 'trigger' AND name = 'notes_legacy_update'"))

(defun documents-store--populated-tables (db)
  "Return the existing store tables if any contain data.
Use single-row queries that signal step errors even on an empty store."
  (let ((tables (cl-loop for name in '("documents" "paths" "notes" "deleted_notes" "sqlite_sequence")
                         when (equal '((1)) (sqlite-execute db "SELECT EXISTS
                                (SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?)" (list name)))
                         collect name)))
    (when (cl-some (lambda (table)
                     (equal '((1)) (sqlite-execute db (format "SELECT EXISTS (SELECT 1 FROM %s)" table))))
                   tables)
      tables)))

(defun documents-store--upgrade (db)
  "Exclude competing writers through the copy, comparison and commit of DB."
  (let (active backup attached)
    (unwind-protect
        (progn
          (sqlite-execute db "BEGIN IMMEDIATE")
          (setq active t)
          ;; Another opener may have finished while we waited.
          (unless (documents-store--current-p db)
            (let ((tables (documents-store--populated-tables db)))
              (when tables
                (setq backup (documents-store--backup db tables))
                (sqlite-execute db "ATTACH DATABASE ? AS saved" (list (car backup)))
                (setq attached t))
              (documents-store--create-schema db tables)))
          (sqlite-execute db "COMMIT")
          (setq active nil)
          (when backup
            (message "Documents: verified pre-upgrade copy at %s. See documents-database for recovery"
                     (car backup))))
      ;; A quit after COMMIT can leave ACTIVE set.  Only discard a new
      ;; copy when SQLite confirms that it actually rolled back.
      (let ((rolled-back (and active (sqlite-rollback db))))
        (when attached (sqlite-execute db "DETACH saved"))
        (when (and rolled-back (cdr backup)) (delete-file (car backup)))))))

(defvar documents-store--reader nil "Connection left on the old schema after a failed upgrade.")

(declare-function url-hexify-string "url-util" (string &optional allowed-chars))

(defun documents-store--read-only (db err)
  "Keep notes readable after ERR without changing the original file."
  (let* ((file (file-truename documents-database))
         ;; A closed WAL database needs writable space for sidecars even
         ;; to read.  Never bypass SQLite's journal recovery or a live WAL.
         (closed (and (not (file-writable-p (file-name-directory file)))
                      (not (file-exists-p (concat file "-wal")))
                      (not (file-exists-p (concat file "-journal")))))
         (uri (concat "file:" (url-hexify-string file) "?mode=ro" (when closed "&immutable=1"))))
    (sqlite-execute db "ATTACH DATABASE ? AS original" (list uri))
    (unless (sqlite-select db "SELECT 1 FROM original.sqlite_schema WHERE name='notes'")
      (signal (car err) (cdr err)))
    (sqlite-execute db "CREATE TEMP VIEW notes AS SELECT *, NULL AS version FROM original.notes")
    (unless (sqlite-select db "SELECT 1 FROM original.sqlite_schema WHERE name='deleted_notes'")
      (sqlite-execute db "CREATE TEMP VIEW deleted_notes AS SELECT * FROM notes WHERE 0"))
    (sqlite-execute db "PRAGMA query_only = ON")
    (setq documents-store--reader db)
    (message "Documents: %s read-only. Upgrade failed (%s). Fix this and restart Romacs. See documents-database"
             file (error-message-string err))))

(defun documents-store--initialize (db)
  "Open a current DB without competing with a writer, or upgrade it once."
  (sqlite-pragma db "busy_timeout = 200")
  (unless (documents-store--current-p db)
    ;; Give a simultaneous first opener time to finish checking its copy.
    (sqlite-pragma db "busy_timeout = 900")
    ;; Rebuilding must preserve notes even if an old document row is missing.
    (let ((foreign-keys (equal '((1)) (sqlite-execute db "PRAGMA foreign_keys"))))
      (unwind-protect
          (progn
            (sqlite-execute db "PRAGMA foreign_keys = OFF")
            (documents-store--upgrade db))
        (when foreign-keys (sqlite-execute db "PRAGMA foreign_keys = ON"))
        (sqlite-pragma db "busy_timeout = 200"))))
  (sqlite-pragma db "journal_mode = WAL"))

(defvar documents-store--connection nil "The open database: (FILE . CONNECTION), or nil.")

(defun documents-store--database ()
  "The open database `documents-database' names."
  (unless (and (equal (car documents-store--connection) documents-database)
               (sqlitep (cdr documents-store--connection)))
    (make-directory (file-name-directory (expand-file-name documents-database)) t)
    (let ((database (sqlite-open documents-database)))
      (unless (sqlitep database)
        (error "Could not open documents database %s" documents-database))
      (unwind-protect
          (progn
            (condition-case err
                (progn (documents-store--initialize database)
                       (setq documents-store--reader nil))
              (sqlite-locked-error (signal (car err) (cdr err)))
              (error
               (sqlite-close database)
               (setq database (sqlite-open))
               (documents-store--read-only database err)))
            (setq documents-store--connection (cons documents-database database)))
        (unless (eq database (cdr documents-store--connection))
          (sqlite-close database)))))
  (cdr documents-store--connection))

(defun documents-store-identity (file)
  "What FILE is wherever it lies: a digest of its size and its two ends.
A symbolic link is what it points to."
  (let ((file (file-truename file)))
    (documents-store--digest file (file-attribute-size (file-attributes file)))))

(defun documents-store--digest (file size)
  "A digest of SIZE and FILE's first and last 64 KiB, as if it were SIZE bytes."
  (let ((end 65536))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert (number-to-string size) "\n")
      (insert-file-contents-literally file nil 0 (min end size))
      (goto-char (point-max))
      (when (> size end)
        (insert-file-contents-literally file nil (max end (- size end)) size))
      (secure-hash 'sha256 (current-buffer)))))

(defun documents-store-adopt (file id)
  "Keep under ID what was kept under FILE's identity before links were followed.
Then a FILE that is a symbolic link was known by the link's own size, so
its place, notes and paths move to ID, joining what ID has."
  (when (file-symlink-p file)
    (let ((old (documents-store--digest file (file-attribute-size (file-attributes file)))))
      (unless (equal old id) (documents-store--move old id)))))

(defun documents-store--move (old id)
  "Move what document OLD has to document ID; ID's own place wins."
  (let ((database (documents-store--database)))
    (when (and (not (eq database documents-store--reader))
               (sqlite-select database "SELECT 1 FROM documents WHERE id = ?" (list old)))
      (with-sqlite-transaction database
        (sqlite-execute database "INSERT OR IGNORE INTO documents (id, file, title, page, opened)
                                  SELECT ?, file, title, page, opened FROM documents WHERE id = ?"
                        (list id old))
        (sqlite-execute database "UPDATE notes SET document = ?, version = version + 1 WHERE document = ?" (list id old))
        (sqlite-execute database "UPDATE deleted_notes SET document = ? WHERE document = ?"
                        (list id old))
        (sqlite-execute database "UPDATE paths SET document = ? WHERE document = ?" (list id old))
        (sqlite-execute database "DELETE FROM documents WHERE id = ?" (list old))))))

(defun documents-store-page (id)
  "The page document ID was last left at, or nil."
  (caar (sqlite-select (documents-store--database) "SELECT page FROM documents WHERE id = ?" (list id))))

(defun documents-store-know (id file title)
  "Record document ID, TITLE, as in FILE, and that it was seen there.
A document known already keeps the page it was left at."
  (let ((database (documents-store--database)) (file (expand-file-name file)))
    (sqlite-execute database
                    "INSERT INTO documents (id, file, title, page, opened) VALUES (?, ?, ?, 1, ?)
                     ON CONFLICT (id) DO UPDATE SET file = excluded.file, title = excluded.title"
                    (list id file title (float-time)))
    (sqlite-execute database "INSERT OR REPLACE INTO paths (file, document) VALUES (?, ?)" (list file id))))

(defun documents-store-visit (id file title page)
  "Record that document ID, TITLE in FILE, is at PAGE, and was seen at FILE."
  (documents-store-know id file title)
  (sqlite-execute (documents-store--database) "UPDATE documents SET page = ?, opened = ? WHERE id = ?"
                  (list page (float-time) id)))

(defun documents-store--save-places (visits)
  "Commit VISITS together, returning only the entries saved.
Each entry holds a caller token, (ID FILE PAGE), title and database name."
  (when visits
    (condition-case err
        (let ((db (documents-store--database)))
          (unless (eq db documents-store--reader)
            (with-sqlite-transaction db
              (cl-loop for visit in visits
                       for (_ (id file page) title) = visit
                       when (condition-case problem
                                (progn (documents-store-visit id file title page) t)
                              (error (message "Documents: could not save place of %s: %s"
                                              file (error-message-string problem))
                                     nil))
                       collect visit))))
      (error (message "Documents: could not save places of %s: %s"
                      (mapconcat (lambda (visit) (cadr (cadr visit))) visits ", ")
                      (error-message-string err))
             nil))))

(defun documents-store-locate (file)
  "Where the document once seen at FILE is now, or nil.
The file its identity was last recorded at, when it is not FILE and
still holds that document: it was moved or renamed and opened there
since, and not replaced by another edition after."
  (pcase-let* ((file (expand-file-name file))
               (`(,now ,id) (car (sqlite-select (documents-store--database)
                                                "SELECT d.file, d.id FROM documents d
                                                 JOIN paths p ON p.document = d.id WHERE p.file = ?"
                                                (list file)))))
    (and now (not (equal now file)) (file-readable-p now)
         (equal (documents-store-identity now) id)
         now)))

(cl-defun documents-store-add-note (id page &key label quote note areas author)
  "Keep a note on PAGE, labelled LABEL, of document ID: its id.
ID must be known (`documents-store-know').
QUOTE is the text it is about, over AREAS; NOTE what it says; AUTHOR who
wrote it, nil the user."
  (caar (sqlite-execute (documents-store--database)
                        "INSERT INTO notes (document, page, label, quote, note, areas, author, created)
                         VALUES (?, ?, ?, ?, ?, ?, ?, ?) RETURNING id"
                        (list id page label quote note (prin1-to-string areas) author (float-time)))))

(defconst documents-store--restorable
  "(SELECT * FROM deleted_notes AS d
     WHERE NOT EXISTS (SELECT 1 FROM notes WHERE id = d.id)
       AND version = (SELECT max(version) FROM deleted_notes WHERE id = d.id))"
  "Only the latest archived row of a note with no live row can be restored.")

(defun documents-store--read-notes (source condition values)
  "Read records from SOURCE matching CONDITION with VALUES."
  (mapcar (pcase-lambda (`(,note ,page ,label ,quote ,text ,areas ,author ,version))
            (list :id note :page page :label label :quote quote :note text
                  :areas (and areas (read areas)) :author author :version version))
          (sqlite-select (documents-store--database)
                         (format "SELECT id, page, label, quote, note, areas, author, version FROM %s WHERE %s"
                                 source condition)
                         values)))

(defun documents-store-notes (id &optional deleted)
  "Document ID's notes by page, or each deleted note's last version if DELETED.
Each is (:id :page :label :quote :note :areas :author :version)."
  (documents-store--read-notes (if deleted documents-store--restorable "notes")
                               "document = ? ORDER BY page, id" (list id)))

(defun documents-store-note-versions (id note)
  "Earlier versions of document ID's NOTE, oldest first, excluding NOTE.
Pass a live or deleted record from `documents-store-notes'.  Each record
has the same fields, with the author who wrote that version of the text."
  (documents-store--read-notes "deleted_notes" "document = ? AND id = ? AND version < ? ORDER BY version"
                               (list id (plist-get note :id) (plist-get note :version))))

(defun documents-store--change-note (db sql id note &rest values)
  "Run SQL with VALUES on exactly the version of NOTE seen in document ID."
  (unless (= 1 (sqlite-execute db (concat sql " WHERE document = ? AND id = ? AND version = ?")
                               (append values (list id (plist-get note :id) (plist-get note :version)))))
    (user-error "Note changed or is gone.  Choose it again")))

(defun documents-store-edit-note (id note text &optional author)
  "Replace document ID's NOTE with TEXT by AUTHOR if still current.
AUTHOR is a session id, or nil for a person.  Keep the earlier version."
  (documents-store--change-note (documents-store--database)
                                "UPDATE notes SET note = ?, author = ?, version = version + 1"
                                id note text author))

(defun documents-store-delete-note (id note)
  "Delete document ID's NOTE if still current, keeping it for restoration."
  (documents-store--change-note (documents-store--database) "DELETE FROM notes" id note))

(defun documents-store-restore-note (id note)
  "Restore document ID's latest deleted NOTE as a new version of its original id."
  (documents-store--change-note
   (documents-store--database)
   (concat "INSERT INTO notes (id, document, page, label, quote, note, areas, author, created, version)
            SELECT id, document, page, label, quote, note, areas, author, created, version + 1 FROM "
           documents-store--restorable)
   id note))

(provide 'documents-store)
;;; documents-store.el ends here
