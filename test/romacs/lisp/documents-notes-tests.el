;;; documents-notes-tests.el --- Correcting kept notes  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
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
      (setq documents--identity "book" documents--notes (documents-store-notes "book"))
      (cl-letf (((symbol-function 'completing-read) (lambda (_ choices &rest _) (caadr choices)))
                ((symbol-function 'documents-goto-page) #'list))
        (should (equal '(2 20 t) (documents-goto-note)))))))

(ert-deftest documents-notes-cancel-edit-leaves-version-intact ()
  (documents-notes-tests--with-store
    (documents-notes-tests--legacy)
    (with-temp-buffer
      (setq documents--identity "book" documents--notes (documents-store-notes "book")
            documents--pending '(8 . 0))
      (let ((before documents--notes))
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
      (setq documents--identity "book" documents--notes (documents-store-notes "book"))
      (let ((peer (current-buffer)) seen)
        (with-temp-buffer
          (setq documents--identity "book" documents--notes (documents-store-notes "book")
                documents--pending '(3 . 0))
          (cl-letf (((symbol-function 'completing-read) (lambda (_ choices &rest _) (caar choices)))
                    ((symbol-function 'read-string) (lambda (&rest _) "corrected")))
            (documents-edit-note)
            (should (equal "corrected" (plist-get (car (buffer-local-value 'documents--notes peer)) :note)))
            (setq seen (car documents--notes))
            (documents-delete-note)
            (should (equal 9 (plist-get (car (buffer-local-value 'documents--notes peer)) :id)))
            (documents-notes-tests--close)
            (should (= 1 (length (documents-store-notes "book"))))
            (documents-restore-note)
            (documents-notes-tests--close)
            (should-error (documents-store-delete-note "book" seen) :type 'user-error)
            (should (equal '((4 "book" 3 "iii" "α" "corrected" "((1 2 3 4))" "agent" 2.5))
                           (sqlite-select (documents-store--database)
                                          "SELECT id,document,page,label,quote,note,areas,author,created
                                             FROM notes WHERE id=4")))
            (should (equal (documents-kept-notes) (buffer-local-value 'documents--notes peer)))))))))

(ert-deftest documents-notes-chooser-edits-and-deletes-on-another-page ()
  (documents-notes-tests--with-store
    (documents-store-know "book" "/book" nil)
    (documents-store-add-note "book" 3 :note "a")
    (with-temp-buffer
      (setq documents--identity "book" documents--notes (documents-store-notes "book")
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
