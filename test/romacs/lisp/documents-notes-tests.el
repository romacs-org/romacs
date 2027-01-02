;;; documents-notes-tests.el --- Correcting kept notes  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'ert-x)
(require 'documents)
(require 'documents-notes)
(require 'romacs-complete)
(require 'documents-test-fixture)

(defun documents-notes-tests--close ()
  (when documents-store--connection
    (sqlite-close (cdr documents-store--connection))
    (setq documents-store--connection nil)))

(defmacro documents-notes-tests--with-store (&rest body)
  (declare (indent 0))
  `(let* ((dir (make-temp-file "document-notes-" t))
          (documents-database (expand-file-name "documents.sqlite" dir))
          (documents-store--connection nil))
     (unwind-protect (progn ,@body)
       (documents-notes-tests--close)
       (delete-directory dir t))))

(defun documents-notes-tests--legacy ()
  "Make the original schema with a gap in its ids and a moved document."
  (let ((db (sqlite-open documents-database)))
    (unwind-protect
        (dolist (sql '("CREATE TABLE documents (id TEXT PRIMARY KEY, file TEXT NOT NULL, title TEXT,
                         page INTEGER NOT NULL DEFAULT 1, opened REAL NOT NULL)"
                       "CREATE TABLE notes (id INTEGER PRIMARY KEY, document TEXT NOT NULL REFERENCES documents(id),
                         page INTEGER NOT NULL, label TEXT, quote TEXT, note TEXT, areas TEXT, author TEXT, created REAL NOT NULL)"
                       "CREATE INDEX notes_document ON notes (document, page)"
                       "CREATE TABLE paths (file TEXT PRIMARY KEY, document TEXT NOT NULL REFERENCES documents(id))"
                       "INSERT INTO documents VALUES ('book','/new','Book',17,12.5)"
                       "INSERT INTO paths VALUES ('/old','book'),('/new','book')"
                       "INSERT INTO notes VALUES (4,'book',3,'iii','α',NULL,'((1 2 3 4))','agent',2.5),
                                                 (9,'book',8,NULL,NULL,'text','nil',NULL,4.5)"))
          (sqlite-execute db sql))
      (sqlite-close db))))

(defun documents-notes-tests--contents (db)
  "Read DB through the original columns."
  (list (sqlite-select db "SELECT id,document,page,label,quote,note,areas,author,created FROM notes ORDER BY id")
        (sqlite-select db "SELECT * FROM documents")
        (sqlite-select db "SELECT * FROM paths ORDER BY file")))

(ert-deftest documents-notes-copy-includes-wal-and-survives-reopen ()
  "A file copy loses recent commits.  Reopening must leave the single copy alone."
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (let ((writer (sqlite-open documents-database)))
      (unwind-protect
          (progn
            (sqlite-pragma writer "journal_mode = WAL")
            (sqlite-execute writer "WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<998)
                                   INSERT INTO notes (id,document,page,quote,note,created)
                                   SELECT 10+i*2,'book',i,'λόγος عربى é',
                                          CASE WHEN i=1 THEN printf('%100000s','end') ELSE i END,i FROM n")
            (let ((before (documents-notes-tests--contents writer)))
              (should (equal before (documents-notes-tests--contents (documents-store--database))))
              (documents-notes-tests--close)
              (documents-store-add-note "book" 1 :note "later")
              (let ((copies (directory-files dir t "\\.before-.*\\.sqlite\\'")))
                (should (= 1 (length copies)))
                (let ((copy (sqlite-open (car copies) t)))
                  (unwind-protect
                      (should (equal before (documents-notes-tests--contents copy)))
                    (sqlite-close copy))))))
        (sqlite-close writer)))))

(defun documents-notes-tests--check-original ()
  "Inspect the file directly, independent of the store's read-only views."
  (let ((db (sqlite-open documents-database t)))
    (unwind-protect
        (progn
          (should-not (sqlite-select db "SELECT 1 FROM pragma_table_info('notes') WHERE name='version'"))
          (should-not (sqlite-select db "SELECT name FROM sqlite_schema WHERE name='deleted_notes'")))
      (sqlite-close db))))

(ert-deftest documents-notes-reject-copy-with-wrong-path ()
  "A valid SQLite file with matching row counts can still contain stale paths."
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (let ((execute (symbol-function 'sqlite-execute)))
      (cl-letf (((symbol-function 'sqlite-execute)
                 (lambda (db sql &rest args)
                   (prog1 (apply execute db sql args)
                     (when (string-prefix-p "VACUUM INTO" sql)
                       (let ((copy (sqlite-open (caar args))))
                         (unwind-protect
                             (funcall execute copy "UPDATE paths SET file='/wrong' WHERE file='/old'")
                           (sqlite-close copy))))))))
        (should (= 2 (length (documents-store-notes "book"))))
        (should-not (directory-files dir nil "\\.before-.*\\.sqlite\\'"))
        (documents-notes-tests--check-original)))))

(ert-deftest documents-notes-no-copy-keeps-the-original-readable ()
  "A full directory must neither upgrade the file nor hide unversioned notes."
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (cl-letf (((symbol-function 'make-temp-file) (lambda (&rest _) (error "No space left"))))
      (should (equal "text" (plist-get (cadr (documents-store-notes "book")) :note)))
      (documents-notes-tests--check-original)
      (let* ((kill-ring nil)
             (target (list (current-buffer) documents-database "book" 1 nil))
             (err (should-error (documents-keep-note target :note "unsaved") :type 'user-error)))
        (should (equal "unsaved" (car kill-ring)))
        (should (string-match-p "read-only.*No space left" (error-message-string err))))
      (should-error (sqlite-execute (documents-store--database) "CREATE TABLE accidental (x)")))))

(ert-deftest documents-notes-reject-silent-changes-before-drop ()
  "A same-size rewrite can change text or lose NULLs without losing rows."
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (let ((execute (symbol-function 'sqlite-execute)))
      (cl-letf (((symbol-function 'sqlite-execute)
                 (lambda (db sql &rest args)
                   (prog1 (apply execute db sql args)
                     (when (string-match-p "FROM old_notes" sql)
                       (funcall execute db "UPDATE notes SET note = '' WHERE note IS NULL"))))))
        (should-not (plist-get (car (documents-store-notes "book")) :note))
        (documents-notes-tests--check-original)))))

(ert-deftest documents-notes-lock-loser-retries-and-saves-places ()
  "A busy first open must not leave the reader permanently unable to write."
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (let ((writer (sqlite-open documents-database)))
      (unwind-protect
          (progn
            (sqlite-execute writer "BEGIN IMMEDIATE")
            (should-error (documents-store-notes "book") :type 'sqlite-locked-error)
            (should-not documents-store--connection)
            (sqlite-rollback writer)
            (should (documents-store--save-places '((token ("book" "/new" 22) "Book"))))
            (should (= 22 (documents-store-page "book")))
            (sqlite-execute writer "BEGIN IMMEDIATE")
            (should-error (documents-store-add-note "book" 1 :note "locked") :type 'sqlite-locked-error))
        (sqlite-close writer)))))

(defun documents-notes-tests--history (id note)
  "Earlier versions of document ID's NOTE, oldest first, excluding NOTE.
Pass a live or deleted record from `documents-store-notes'.  Each record
has the same fields, with the author who wrote that version of the text."
  (documents-store--read-notes "deleted_notes" "document = ? AND id = ? AND version < ? ORDER BY version"
                               (list id (plist-get note :id) (plist-get note :version))))

(ert-deftest documents-notes-old-writer-cannot-erase-the-last-edit ()
  "An unversioned update and delete must not revive stale text or reuse a version."
  (documents-notes-tests--with-store
    (documents-store-know "book" "/book" nil)
    (documents-store-add-note "book" 1 :note "mine" :author "agent")
    (documents-store-delete-note "book" (car (documents-store-notes "book")))
    (documents-store-restore-note "book" (car (documents-store-notes "book" t)))
    (let ((other (sqlite-open documents-database)))
      (unwind-protect
          (progn
            (sqlite-execute other "UPDATE notes SET note='final' WHERE id=1")
            (sqlite-execute other "DELETE FROM notes WHERE id=1"))
        (sqlite-close other)))
    (let ((last (car (documents-store-notes "book" t))))
      (should (equal "final" (plist-get last :note)))
      (should-not (plist-get last :author))
      (documents-store-restore-note "book" last)
      (let ((live (car (documents-store-notes "book"))))
        (should (= 4 (plist-get live :version)))
        (should (equal '("mine" "mine" "final")
                       (mapcar (lambda (n) (plist-get n :note))
                               (documents-notes-tests--history "book" live))))))))

(ert-deftest documents-notes-old-move-keeps-earlier-text-accessible ()
  "Changing a document id from an older session must carry the edit history."
  (documents-notes-tests--with-store
    (documents-store-know "book" "/book" nil)
    (documents-store-know "moved" "/moved" nil)
    (documents-store-add-note "book" 1 :note "mine" :author "first")
    (documents-store-edit-note "book" (car (documents-store-notes "book")) "edited")
    (documents-store-add-note "book" 2 :note "another" :author "agent")
    (sqlite-execute (documents-store--database) "UPDATE notes SET document='moved' WHERE document='book'")
    (let ((live (documents-store-notes "moved")))
      (should (equal "agent" (plist-get (cadr live) :author)))
      (should (equal '(("mine" "first") ("edited" nil))
                     (mapcar (lambda (n) (list (plist-get n :note) (plist-get n :author)))
                             (documents-notes-tests--history "moved" (car live))))))))

(ert-deftest documents-notes-orphan-and-missing-path-survive-upgrade ()
  "A missing parent must not block the rebuild or cause early path backfill."
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (let ((db (sqlite-open documents-database)))
      (unwind-protect
          (progn
            (sqlite-execute db "PRAGMA foreign_keys=OFF")
            (sqlite-execute db "DELETE FROM paths WHERE file='/new'")
            (sqlite-execute db "UPDATE notes SET document='missing' WHERE id=9"))
        (sqlite-close db)))
    (let ((orphan (car (documents-store-notes "missing"))))
      (should (equal "text" (plist-get orphan :note)))
      (should (equal 1 (plist-get orphan :version))))
    (should (equal '(("book")) (sqlite-select (documents-store--database)
                                              "SELECT document FROM paths WHERE file='/new'")))))

(ert-deftest documents-notes-backup-excludes-writers ()
  "A deferred transaction lets another session write while the copy is made."
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (let ((other (sqlite-open documents-database))
          (execute (symbol-function 'sqlite-execute)) locked)
      (unwind-protect
          (cl-letf (((symbol-function 'sqlite-execute)
                     (lambda (db sql &rest args)
                       (when (string-prefix-p "VACUUM INTO" sql)
                         (condition-case nil
                             (progn (funcall execute other "BEGIN IMMEDIATE") (sqlite-rollback other))
                           (sqlite-locked-error (setq locked t))))
                       (apply execute db sql args))))
            (sqlite-pragma other "busy_timeout = 0")
            (documents-store--database)
            (should locked))
        (sqlite-close other)))))

(ert-deftest documents-notes-compare-saved-places-before-drop ()
  "A rebuild that silently changes a place must roll back even if notes match."
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (let ((execute (symbol-function 'sqlite-execute)))
      (cl-letf (((symbol-function 'sqlite-execute)
                 (lambda (db sql &rest args)
                   (prog1 (apply execute db sql args)
                     (when (string-match-p "FROM old_notes" sql)
                       (funcall execute db "UPDATE documents SET page=1"))))))
        (should (= 17 (documents-store-page "book")))
        (documents-notes-tests--check-original)))))

(ert-deftest documents-notes-reuse-only-an-unchanged-copy ()
  "A crash after publication must not duplicate a copy or discard an older one."
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (let ((db (sqlite-open documents-database))
          (old (concat documents-database ".before-old.sqlite"))
          (same (concat documents-database ".before-same.sqlite")))
      (unwind-protect
          (progn
            (sqlite-execute db "VACUUM INTO ?" (list old))
            (sqlite-execute db "UPDATE notes SET note='later' WHERE id=9")
            (sqlite-execute db "VACUUM INTO ?" (list same)))
        (sqlite-close db))
      (ert-with-message-capture notice
        (should (equal 1 (plist-get (car (documents-store-notes "book")) :version)))
        (should (string-match-p (regexp-quote same) notice))
        (should (string-match-p "documents-database" notice)))
      (should (equal (list old same) (directory-files dir t "\\.before-.*\\.sqlite\\'"))))))

(ert-deftest documents-notes-migration-rolls-back-and-retries ()
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (let* ((reader (sqlite-open documents-database))
           (before (documents-notes-tests--contents reader))
           (execute (symbol-function 'sqlite-execute)))
      (unwind-protect
          (progn
            (should
             (eq 'interrupted
                 (catch 'stop
                   (cl-letf (((symbol-function 'sqlite-execute)
                              (lambda (db sql &rest args)
                                (prog1 (apply execute db sql args)
                                  (when (string-prefix-p "DROP TABLE" sql)
                                    (throw 'stop 'interrupted))))))
                     (documents-store--database)))))
            (should-not documents-store--connection)
            (should (= 1 (length (directory-files dir nil "\\.before-.*\\.sqlite\\'"))))
            (should (equal before (documents-notes-tests--contents reader)))
            (should-not (sqlite-select reader "SELECT name FROM pragma_table_info('notes') WHERE name='version'"))
            (should (equal '(4 9) (mapcar (lambda (n) (plist-get n :id)) (documents-store-notes "book"))))
            (documents-notes-tests--close)
            (should (equal before (documents-notes-tests--contents reader)))
            (should (> (documents-store-add-note "book" 1 :note "new") 9)))
        (sqlite-close reader)))))

(ert-deftest documents-notes-reopen-during-a-write ()
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (let ((writer (documents-store--database)))
      (let (documents-store--connection)
        (unwind-protect
            (progn
              (with-sqlite-transaction writer
                (sqlite-execute writer "UPDATE notes SET note = 'edited' WHERE id = 9")
                (should (equal "text" (plist-get (cadr (documents-store-notes "book")) :note))))
              (should (equal "edited" (plist-get (cadr (documents-store-notes "book")) :note))))
          (documents-notes-tests--close))))))

(ert-deftest documents-notes-never-recycle-a-deleted-id ()
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (let ((old (cadr (documents-store-notes "book"))))
      (documents-store-delete-note "book" old)
      (documents-notes-tests--close)
      (should (> (documents-store-add-note "book" 8 :note "text") 9))
      (should-error (documents-store-delete-note "book" old) :type 'user-error)
      (should (= 2 (length (documents-store-notes "book"))))
      (documents-store--move "book" "target")
      (let ((deleted (car (documents-store-notes "target" t))))
        (should (equal (plist-get old :id) (plist-get deleted :id)))
        (documents-store-restore-note "target" deleted)
        (should (= 3 (length (documents-store-notes "target"))))))))

(ert-deftest documents-notes-failed-commit-keeps-the-typed-note ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file)) (kill-ring nil) reader)
      (unwind-protect
          (with-current-buffer buffer
            (let ((target (documents-note-target 1)))
              ;; A rollback-journal reader permits INSERT but prevents its commit.
              (sqlite-execute (documents-store--database) "PRAGMA journal_mode=DELETE")
              (setq reader (sqlite-open documents-database))
              (sqlite-execute reader "BEGIN")
              (sqlite-execute reader "SELECT * FROM notes")
              (should-error (documents-keep-note target :note "uncommitted") :type 'user-error)
              (should (equal "uncommitted" (car kill-ring)))
              (should-not (documents-store-notes documents--identity))))
        (when reader (sqlite-close reader))
        (kill-buffer buffer)))))

(ert-deftest documents-notes-chooser-follows-the-views-database ()
  (documents-tests--with-pdf file
    (let* ((original documents-database) (other (concat documents-database ".other"))
           (id (documents-store-identity file)))
      (dolist (name (list documents-database other))
        (let ((documents-database name))
          (documents-store-know id file "Test")
          (documents-store-add-note id 1 :note (if (equal name other) "second" "first"))
          (documents-store-add-note id 2 :note "elsewhere")))
      (let ((buffer (find-file-noselect file)))
        (unwind-protect
            (with-current-buffer buffer
              (should (equal "first" (plist-get (car (documents-kept-notes)) :note)))
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (_ choices &rest _)
                           (setq-local documents-database other)
                           (caar choices))))
                (should-error (documents-delete-note) :type 'user-error))
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (_ choices &rest _)
                           (should (= (length choices) 1))
                           (should (equal "second" (plist-get (cdar choices) :note)))
                           (caar choices))))
                (documents-delete-note))
              (should (equal '(2) (mapcar (lambda (n) (plist-get n :page)) (documents-kept-notes))))
              (setq-local documents-database original)
              (should (equal "first" (plist-get (car (documents-kept-notes)) :note))))
          (kill-buffer buffer))))))

(ert-deftest documents-notes-preserve-authors-and-restore-only-the-last-version ()
  "An edit must not erase the person's text or make its history restorable as a deletion."
  (documents-notes-tests--with-store
    (documents-store-know "book" "/book" nil)
    (documents-store-add-note "book" 1 :note "agent text" :author "session")
    ;; Reopen with authoring's unique id index.  Keeping it blocks the second edit.
    (sqlite-execute (documents-store--database) "CREATE UNIQUE INDEX deleted_note_id ON deleted_notes (id)")
    (sqlite-execute (documents-store--database) "DROP TRIGGER notes_legacy_update")
    (documents-notes-tests--close)
    (let ((first (car (documents-store-notes "book"))))
      (should (equal "session" (plist-get first :author)))
      (documents-store-edit-note "book" first "mine")
      (let ((second (car (documents-store-notes "book"))))
        (should-not (plist-get second :author))
        (documents-store-edit-note "book" second "mine again")
        (should-not (documents-store-notes "book" t))
        (let ((third (car (documents-store-notes "book"))))
          (should-not (plist-get third :author))
          (documents-store-delete-note "book" third)
          (documents-notes-tests--close)
          (should (equal (list third) (documents-store-notes "book" t)))
          (should (equal (list first second) (documents-notes-tests--history "book" third)))
          (should-error (documents-store-restore-note "book" second) :type 'user-error)
          (documents-store-restore-note "book" third)
          (should-error (documents-store-restore-note "book" third) :type 'user-error)
          (let ((restored (car (documents-store-notes "book"))))
            (documents-store--move "book" "target")
            (should-not (documents-store-notes "target" t))
            (should (equal (list first second third restored)
                           (documents-notes-tests--history "target" (car (documents-store-notes "target")))))))))))

(ert-deftest documents-notes-failed-edit-leaves-no-phantom-version ()
  "An aborted update must not reserve its version and prevent a retry."
  (documents-notes-tests--with-store
    (documents-store-know "book" "/book" nil)
    (documents-store-add-note "book" 1 :note "mine")
    (let ((db (documents-store--database)) (first (car (documents-store-notes "book"))))
      (sqlite-execute db "CREATE TRIGGER reject BEFORE UPDATE ON notes BEGIN SELECT RAISE(ABORT,'reject'); END")
      (should-error (documents-store-edit-note "book" first "failed"))
      (should-not (sqlite-select db "SELECT id FROM deleted_notes"))
      (sqlite-execute db "DROP TRIGGER reject")
      (documents-store-edit-note "book" first "retried")
      (should (equal (list first) (documents-notes-tests--history "book" (car (documents-store-notes "book"))))))))

(ert-deftest documents-notes-guard-owner-and-version ()
  (documents-notes-tests--with-store
    (documents-store-know "book" "/book" nil)
    (documents-store-add-note "book" 1 :note "first")
    (let ((seen (car (documents-store-notes "book"))))
      (should-error (documents-store-edit-note "other" seen "wrong") :type 'user-error)
      (should-error (documents-store-delete-note "other" seen) :type 'user-error)
      (let ((documents-store--connection nil))
        (unwind-protect (documents-store-edit-note "book" seen "second")
          (documents-notes-tests--close)))
      (should-error (documents-store-edit-note "book" seen "third") :type 'user-error)
      (should-error (documents-store-delete-note "book" seen) :type 'user-error)
      (should (equal "second" (plist-get (car (documents-store-notes "book")) :note))))))

(ert-deftest documents-notes-identical-choices-go-to-distinct-passages ()
  (documents-notes-tests--with-store
    (documents-store-know "book" "/book" nil)
    (dolist (y '(10 20))
      (documents-store-add-note "book" 2 :note "same" :quote "same" :areas (list (list 1 y 3 4))))
    (with-temp-buffer
      (setq documents--identity "book" documents--notes (documents--read-notes "book"))
      (cl-letf (((symbol-function 'completing-read) (lambda (_ choices &rest _) (caadr choices)))
                ((symbol-function 'documents-goto-page) #'list))
        (should (equal '(2 20 t) (documents-goto-note)))))))

(ert-deftest documents-notes-cancel-edit-leaves-version-intact ()
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (with-temp-buffer
      (setq documents--identity "book" documents--notes (documents--read-notes "book")
            documents--pending '(8 . 0))
      (let ((before (cdr documents--notes)))
        (cl-letf (((symbol-function 'completing-read) (lambda (_ choices &rest _) (caar choices))))
          (cl-letf (((symbol-function 'read-string)
                     (lambda (_ initial &rest _)
                       (should (equal "text" initial))
                       (signal 'quit nil))))
            (should (eq 'cancelled (condition-case nil (documents-edit-note) (quit 'cancelled)))))
          (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "   ")))
            (should-error (documents-edit-note) :type 'user-error))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_ choices &rest _) (setq documents--identity "other") (caar choices))))
            (should-error (documents-delete-note) :type 'user-error)))
        (should (equal before (documents-store-notes "book")))))))

(ert-deftest documents-notes-page-changes-reach-peers-and-survive-reopen ()
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (with-temp-buffer
      (setq documents--identity "book" documents--notes (documents--read-notes "book"))
      (let ((peer (current-buffer)) seen)
        (with-temp-buffer
          (setq documents--identity "book" documents--notes (documents--read-notes "book")
                documents--pending '(3 . 0))
          (cl-letf (((symbol-function 'completing-read) (lambda (_ choices &rest _) (caar choices)))
                    ((symbol-function 'read-string) (lambda (&rest _) "corrected")))
            (documents-edit-note)
            (should (equal "corrected" (plist-get (cadr (buffer-local-value 'documents--notes peer)) :note)))
            (setq seen (cadr documents--notes))
            (documents-delete-note)
            (should (equal 9 (plist-get (cadr (buffer-local-value 'documents--notes peer)) :id)))
            (documents-notes-tests--close)
            (should (= 1 (length (documents-store-notes "book"))))
            (documents-restore-note)
            (documents-notes-tests--close)
            (should-error (documents-store-delete-note "book" seen) :type 'user-error)
            (should (equal '((4 "book" 3 "iii" "α" "corrected" "((1 2 3 4))" nil 2.5))
                           (sqlite-select (documents-store--database)
                                          "SELECT id,document,page,label,quote,note,areas,author,created
                                             FROM notes WHERE id=4")))
            (should (equal (documents-kept-notes) (cdr (buffer-local-value 'documents--notes peer))))))))))

(ert-deftest documents-notes-unchanged-edit-preserves-the-agent-and-version ()
  (documents-notes-tests--with-store
    (documents-store-know "book" "/book" nil)
    (documents-store-add-note "book" 1 :note "unchanged" :author "agent")
    (with-temp-buffer
      (setq documents--identity "book" documents--notes (documents--read-notes "book")
            documents--pending '(1 . 0))
      (let ((before (documents-kept-notes)))
        (cl-letf (((symbol-function 'completing-read) (lambda (_ choices &rest _) (caar choices)))
                  ((symbol-function 'read-string) (lambda (_ initial &rest _) initial)))
          (documents-edit-note))
        (should (equal before (documents-store-notes "book")))))))

(ert-deftest documents-notes-chooser-edits-and-deletes-on-another-page ()
  (documents-notes-tests--with-store
    (documents-store-know "book" "/book" nil)
    (documents-store-add-note "book" 3 :note "a")
    (with-temp-buffer
      (setq documents--identity "book" documents--notes (documents--read-notes "book")
            documents--pending '(1 . 0))
      (let ((was-on romacs-complete-mode) (executing-kbd-macro t))
        (unwind-protect
            (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame))
              (romacs-complete-mode 1)
              (let ((unread-command-events (listify-key-sequence (kbd "C-c C-e b RET C-g"))))
                (documents-goto-note)
                (should (equal "ab" (plist-get (car (documents-kept-notes)) :note))))
              (let ((unread-command-events (listify-key-sequence (kbd "C-c C-d C-g"))))
                (documents-goto-note)
                (should-not (documents-kept-notes))))
          (unless was-on (romacs-complete-mode -1)))))))

(ert-deftest documents-edit-follows-the-original-note-across-a-rebuild ()
  (dolist (conflict '(nil t))
    (documents-tests--with-pdf file
      (let ((buffer (find-file-noselect file)) (kill-ring nil))
        (unwind-protect
            (with-current-buffer buffer
              (documents-keep-note 1 :note "initial")
              (let ((id documents--identity) (seen (car (documents-kept-notes))))
                (cl-letf (((symbol-function 'completing-read) (lambda (_ choices &rest _) (caar choices)))
                          ((symbol-function 'read-string)
                           (lambda (&rest _)
                             (when conflict (documents-store-edit-note id seen "other edit"))
                             (documents-tests--pdf file t)
                             (revert-buffer t t)
                             "typed edit")))
                  (if conflict
                      (progn
                        (should-error (documents-edit-note) :type 'user-error)
                        (should (equal "typed edit" (car kill-ring))))
                    (documents-edit-note))
                  (should (equal (if conflict "other edit" "typed edit")
                                 (plist-get (car (documents-store-notes id)) :note)))
                  (should-not (documents-kept-notes)))))
          (kill-buffer buffer))))))
