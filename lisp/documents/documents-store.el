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
  "The database of documents' places and notes."
  :type 'file :group 'documents)

(defconst documents-store--notes-table
  "CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY AUTOINCREMENT,
     document TEXT NOT NULL REFERENCES documents(id), page INTEGER NOT NULL,
     label TEXT, quote TEXT, note TEXT, areas TEXT, author TEXT, created REAL NOT NULL,
     version INTEGER NOT NULL DEFAULT 1)")

(defun documents-store--create-schema (db)
  "Create or upgrade DB, keeping deleted notes separate for earlier readers."
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS documents (id TEXT PRIMARY KEY, file TEXT NOT NULL,
                        title TEXT, page INTEGER NOT NULL DEFAULT 1, opened REAL NOT NULL)")
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS paths (file TEXT PRIMARY KEY,
                        document TEXT NOT NULL REFERENCES documents(id))")
  ;; Remember the last file of documents known before paths were kept.
  (sqlite-execute db "INSERT OR IGNORE INTO paths (file, document) SELECT file, id FROM documents")
  (sqlite-execute db documents-store--notes-table)
  (unless (sqlite-select db "SELECT 1 FROM pragma_table_info('notes') WHERE name = 'version'")
    (sqlite-execute db "ALTER TABLE notes RENAME TO old_notes")
    (sqlite-execute db documents-store--notes-table)
    (sqlite-execute db "INSERT INTO notes (id, document, page, label, quote, note, areas, author, created)
                        SELECT id, document, page, label, quote, note, areas, author, created FROM old_notes")
    (sqlite-execute db "DROP TABLE old_notes"))
  (sqlite-execute db "CREATE INDEX IF NOT EXISTS notes_document ON notes (document, page)")
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS deleted_notes AS SELECT * FROM notes WHERE 0")
  (sqlite-execute db "CREATE UNIQUE INDEX IF NOT EXISTS deleted_note_id ON deleted_notes (id)")
  (sqlite-execute db "CREATE INDEX IF NOT EXISTS deleted_notes_document ON deleted_notes (document, page)"))

(defun documents-store--initialize (db)
  "Open an up-to-date DB without competing with a writer."
  ;; The archive and the rest of the schema commit together.  Two first
  ;; openers can both miss it, so check the columns under the write lock.
  (unless (sqlite-select db "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'deleted_notes'")
    (let (active)
      (unwind-protect
          (progn
            (sqlite-execute db "BEGIN IMMEDIATE")
            (setq active t)
            (documents-store--create-schema db)
            (sqlite-execute db "COMMIT")
            (setq active nil))
        (when active (sqlite-rollback db))))))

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
            (sqlite-pragma database "busy_timeout = 200")
            (sqlite-pragma database "journal_mode = WAL")
            (documents-store--initialize database)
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
    (when (sqlite-select database "SELECT 1 FROM documents WHERE id = ?" (list old))
      (with-sqlite-transaction database
        (sqlite-execute database "INSERT OR IGNORE INTO documents (id, file, title, page, opened)
                                  SELECT ?, file, title, page, opened FROM documents WHERE id = ?"
                        (list id old))
        (sqlite-execute database "UPDATE notes SET document = ?, version = version + 1 WHERE document = ?" (list id old))
        (sqlite-execute database "UPDATE deleted_notes SET document = ?, version = version + 1 WHERE document = ?"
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
        (with-sqlite-transaction (documents-store--database)
          (cl-loop for visit in visits
                   for (_ (id file page) title) = visit
                   when (condition-case problem
                            (progn (documents-store-visit id file title page) t)
                          (error (message "Documents: could not save place of %s: %s"
                                          file (error-message-string problem))
                                 nil))
                   collect visit))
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
  (caar (sqlite-select (documents-store--database)
                       "INSERT INTO notes (document, page, label, quote, note, areas, author, created)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?) RETURNING id"
                       (list id page label quote note (prin1-to-string areas) author (float-time)))))

(defun documents-store-notes (id &optional deleted)
  "Document ID's notes by page, or its restorable notes if DELETED.
Each is (:id :page :label :quote :note :areas :author :version)."
  (mapcar (pcase-lambda (`(,note ,page ,label ,quote ,text ,areas ,author ,version))
            (list :id note :page page :label label :quote quote :note text
                  :areas (and areas (read areas)) :author author :version version))
          (sqlite-select (documents-store--database)
                         (format "SELECT id, page, label, quote, note, areas, author, version FROM %s
                                  WHERE document = ? ORDER BY page, id"
                                 (if deleted "deleted_notes" "notes"))
                         (list id))))

(defun documents-store--change-note (db sql id note &rest values)
  "Run SQL with VALUES on exactly the version of NOTE seen in document ID."
  (unless (= 1 (sqlite-execute db (concat sql " WHERE document = ? AND id = ? AND version = ?")
                               (append values (list id (plist-get note :id) (plist-get note :version)))))
    (user-error "Note changed or is gone.  Choose it again")))

(defun documents-store-edit-note (id note text)
  "Replace the text of document ID's NOTE with TEXT if still current."
  (documents-store--change-note (documents-store--database)
                                "UPDATE notes SET note = ?, version = version + 1" id note text))

(defun documents-store--transfer-note (id note from to)
  "Move document ID's NOTE FROM one table TO the other and bump its version."
  (let ((db (documents-store--database)))
    (with-sqlite-transaction db
      (documents-store--change-note
       db (format "INSERT INTO %s (id, document, page, label, quote, note, areas, author, created, version)
                   SELECT id, document, page, label, quote, note, areas, author, created, version + 1 FROM %s"
                  to from)
       id note)
      (documents-store--change-note db (format "DELETE FROM %s" from) id note))))

(defun documents-store-delete-note (id note)
  "Delete document ID's NOTE if still current, keeping it for restoration."
  (documents-store--transfer-note id note "notes" "deleted_notes"))

(defun documents-store-restore-note (id note)
  "Restore document ID's deleted NOTE if still current, with its original id."
  (documents-store--transfer-note id note "deleted_notes" "notes"))

(provide 'documents-store)
;;; documents-store.el ends here
