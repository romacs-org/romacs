;;; gnosis-test-exchange-hardening.el --- Safe content exchange -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:

;; Exercise file replacement and reviewed import boundaries on disposable data.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-export-import)

(defun gnosis-test-exchange--rows (&rest tables)
  "Return every row of TABLES in the current database."
  (mapcar (lambda (table) (sqlite-select gnosis-db (format "SELECT * FROM %s" table)))
          tables))

(defun gnosis-test-exchange--file (name)
  "Return NAME inside the disposable Gnosis directory."
  (expand-file-name name gnosis-dir))

(defun gnosis-test-exchange--edit (file sql &rest params)
  "Execute SQL with PARAMS on the closed database FILE."
  (let ((db (gnosis-sqlite-open file)))
    (unwind-protect (gnosis-sqlite-execute db sql params)
      (sqlite-close db))))

(defun gnosis-test-exchange--set (id column value)
  "Set local COLUMN of thema ID to VALUE."
  (gnosis-sqlite-execute
   gnosis-db (format "UPDATE %s SET %s = ? WHERE id = ?"
                     (if (member column '("parathema" "review_image")) "extras" "themata")
                     column)
   (list value id)))

;;; Export destinations

(defun gnosis-test-exchange--refuse-export (file signal &optional added)
  "Require exporting to FILE to SIGNAL, adding only the file names ADDED.
Every file already in the Gnosis directory keeps its bytes."
  (let* ((state (lambda (files)
                  (mapcar (lambda (name)
                            (let ((path (gnosis-test-exchange--file name)))
                              (list name (file-symlink-p path)
                                    (and (file-exists-p path)
                                         (gnosis-import--file-sha256 path)))))
                          files)))
         (files (directory-files gnosis-dir nil directory-files-no-dot-files-regexp))
         (before (funcall state files)))
    (should (eq signal (condition-case err (gnosis-export-db file)
                         ((error quit) (car err)))))
    (should (equal before (funcall state files)))
    (should (equal added (seq-difference
                          (directory-files gnosis-dir nil directory-files-no-dot-files-regexp)
                          files)))
    (should-not (assoc 2 (sqlite-select gnosis-db "PRAGMA database_list")))))

(ert-deftest gnosis-exchange-export-rejects-active-files ()
  "Refuse the active database and its companions under every name they have."
  (dolist (suffix '("" "-wal" "-shm" "-journal"))
    (dolist (kind '(direct symlink hardlink))
      (ert-info ((format "%s %s" kind suffix))
        (gnosis-test-with-db
          (sqlite-execute gnosis-db (format "PRAGMA journal_mode=%s"
                                            (if (equal suffix "-journal") "PERSIST" "WAL")))
          (gnosis-scheduler-accept-review
           (make-string 64 ?a) (gnosis-test--add-basic-thema "Question" "Answer")
           'success 1000000 (gnosis--today-int))
          (let* ((active (concat gnosis-test--db-file suffix))
                 (file (if (eq kind 'direct) active (gnosis-test-exchange--file "alias.db")))
                 (tables '(themata scheduler_state review_events))
                 (before (apply #'gnosis-test-exchange--rows tables))
                 (other (sqlite-open gnosis-test--db-file)))
            (unwind-protect
                (progn
                  ;; The second connection has to see the companions as in use.
                  (should (equal before (let ((gnosis-db other))
                                          (apply #'gnosis-test-exchange--rows tables))))
                  (should (file-exists-p active))
                  (pcase kind
                    ('symlink (make-symbolic-link active file))
                    ('hardlink (add-name-to-file active file)))
                  (gnosis-test-exchange--refuse-export file 'user-error)
                  (should (file-equal-p active file))
                  (dolist (gnosis-db (list gnosis-db other))
                    (should (equal before (apply #'gnosis-test-exchange--rows tables)))))
              (sqlite-close other))))))))

(ert-deftest gnosis-exchange-export-rejects-absent-active-companions ()
  "Reserve active companion names even before SQLite creates those files."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Question" "Answer")
    (dolist (suffix '("-wal" "-shm" "-journal"))
      (ert-info (suffix)
        (let ((file (concat gnosis-test--db-file suffix))
              (alias (gnosis-test-exchange--file (concat "alias" suffix ".db"))))
          (should-not (file-exists-p file))
          (make-symbolic-link file alias)
          (gnosis-test-exchange--refuse-export file 'user-error)
          (gnosis-test-exchange--refuse-export alias 'user-error))))))

(ert-deftest gnosis-exchange-export-failure-preserves-previous-output ()
  "An error, a quit or an invalid result leaves the old file and no scratch DB."
  (dolist (failure '(error quit miscounted))
    (ert-info ((symbol-name failure))
      (gnosis-test-with-db
        (gnosis-test--add-basic-thema "Question" "Answer")
        (let ((file (gnosis-test-exchange--file "previous.db"))
              (execute (symbol-function 'sqlite-execute))
              injected)
          (with-temp-file file (insert "Previous export bytes\n"))
          (cl-letf (((symbol-function 'sqlite-execute)
                     (lambda (db sql &optional params)
                       (when (equal (car-safe params) "thema_count")
                         (setq injected t)
                         (if (eq failure 'miscounted)
                             (setq params '("thema_count" "999"))
                           (signal failure '("Controlled interrupted export"))))
                       (funcall execute db sql params))))
            (gnosis-test-exchange--refuse-export file (if (eq failure 'quit) 'quit 'error)))
          (should injected))))))

(ert-deftest gnosis-exchange-export-rejects-destination-companions ()
  "Never replace an export whose SQLite companions belong to somebody else.
They may hold a crashed writer's committed rows, dangle, or appear just
before replacement, and may stand beside the target of a symlink."
  (dolist (row '((crashed "-wal") (dangling "-wal") (dangling "-shm")
                 (dangling "-journal") (late "-journal") (behind-link "-wal")))
    (pcase-let ((`(,kind ,suffix) row))
      (ert-info ((format "%S" row))
        (gnosis-test-with-db
          (gnosis-test--add-basic-thema "Question" "Answer")
          (let* ((file (gnosis-test-exchange--file "previous.db"))
                 (companion (concat file suffix))
                 (link (gnosis-test-exchange--file "link.db"))
                 (validate (symbol-function 'gnosis-export--validate)))
            (gnosis-export-db file)
            (pcase kind
              ('crashed
               ;; Copy a live writer's files, which is what its crash leaves.
               (let* ((live (gnosis-test-exchange--file "live.db")) db)
                 (copy-file file live)
                 (setq db (sqlite-open live))
                 (unwind-protect
                     (progn
                       (sqlite-execute db "PRAGMA journal_mode=WAL")
                       (sqlite-execute db "UPDATE themata SET keimenon = ?" '("\"Only in WAL\""))
                       (copy-file live file t)
                       (copy-file (concat live "-wal") companion))
                   (sqlite-close db))))
              ((or 'dangling 'behind-link) (make-symbolic-link "absent" companion)))
            (when (eq kind 'behind-link) (make-symbolic-link file link))
            (cl-letf (((symbol-function 'gnosis-export--validate)
                       (lambda (&rest args)
                         (should (eq kind 'late))
                         (apply validate args)
                         (make-symbolic-link "absent" companion))))
              (gnosis-test-exchange--refuse-export
               (if (eq kind 'behind-link) link file) 'user-error
               (and (eq kind 'late) (list (file-name-nondirectory companion)))))
            (when (eq kind 'crashed)
              (let ((db (gnosis-sqlite-open file)))
                (unwind-protect
                    (should (equal '(("Only in WAL"))
                                   (gnosis-sqlite-select db "SELECT keimenon FROM themata")))
                  (sqlite-close db))))))))))

;;; Reviewed import

(defmacro gnosis-test-exchange--with-buffers (&rest body)
  "Run BODY, then kill the buffers it created and restore the windows."
  (declare (indent 0) (debug t))
  `(let ((buffers (buffer-list)))
     (save-window-excursion
       (unwind-protect (progn ,@body)
         (mapc #'kill-buffer (seq-difference (buffer-list) buffers))))))

(defun gnosis-test-exchange--preview (file)
  "Return the review buffer the import command displays for FILE."
  (gnosis-import-db file)
  (current-buffer))

(defun gnosis-test-exchange--detail (buffer id)
  "Return detail text for ID using the public RET binding in BUFFER."
  (with-current-buffer buffer
    (goto-char (point-min))
    (while (and (not (eobp)) (not (equal id (tabulated-list-get-id))))
      (forward-line 1))
    (should (equal id (tabulated-list-get-id)))
    (save-window-excursion (call-interactively (key-binding (kbd "RET"))))
    (with-current-buffer gnosis-import--detail-buffer
      (buffer-substring-no-properties (point-min) (point-max)))))

(defun gnosis-test-exchange--apply (buffer)
  "Accept the reviewed import in BUFFER."
  (with-current-buffer buffer
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (call-interactively (key-binding (kbd "a"))))))

(ert-deftest gnosis-exchange-import-journey ()
  "Export, review and apply: new and changed content arrives, study stays.
Eleven new themata cross a ten-variable limit in every batch.  Edits of
other themata and reviews made while the preview is open are kept, and
so is every number in the schedule of a changed, suspended, failed thema."
  (gnosis-test-with-db
    (gnosis-test-exchange--with-buffers
      (let* ((file (gnosis-test-exchange--file "source.db"))
             (today (gnosis--today-int))
             (new-ids (number-sequence 201 211))
             (sql "SELECT t.id, type, keimenon, hypothesis, answer, accepted_aliases,
                          parathema, review_image
                     FROM themata t LEFT JOIN extras e USING (id) ORDER BY t.id")
             source-rows)
        (gnosis-test--add-basic-thema "Incoming [[id:n-new][N]]" "Paris" '("b" "a")
                                      "Passage [[id:n-para][P]]" 101)
        (gnosis-test--add-basic-thema "Same" "Equal" '("same") "" 102)
        (dolist (id new-ids)
          (gnosis-test--add-basic-thema (format "New %d" id) (format "A%d" id)
                                        (list (format "t%d" id)) (format "P%d" id) id))
        (gnosis-test-exchange--set 101 "hypothesis" '("Hint"))
        (gnosis-test-exchange--set 101 "accepted_aliases" '("Lutetia"))
        (gnosis-test-exchange--set 101 "review_image" "new.png")
        (gnosis-test-exchange--set 211 "hypothesis" '("H211"))
        (gnosis-export-db file)
        (setq source-rows (gnosis-sqlite-select gnosis-db sql))
        (gnosis-test-with-db
          (gnosis-test--add-basic-thema "Local [[id:n-old][O]]" "Lyon" '("a" "old") "Mine" 101)
          (gnosis-test-exchange--set 101 "review_image" "old.png")
          (gnosis-sqlite-execute gnosis-db "INSERT INTO thema_links VALUES (101, ?)" '("n-old"))
          (gnosis-test--add-basic-thema "Same" "Equal" '("same") "" 102)
          (gnosis-test--add-basic-thema "Private" "Mine" '("private") "Kept" 103)
          (let ((preview (gnosis-test-exchange--preview file))
                (gnosis-sqlite--max-vars 10)
                (execute (symbol-function 'sqlite-execute))
                history)
            (should (equal
                     `((101 "CHANGED" "101" "basic" "Incoming [[id:n-new][N]]"
                            "keimenon, hypothesis, answer, parathema, review_image, tags, accepted_aliases")
                       ,@(mapcar (lambda (id) (list id "NEW" (number-to-string id) "basic"
                                                    (format "New %d" id) ""))
                                 new-ids))
                     (sort (mapcar (lambda (entry) (cons (car entry) (append (cadr entry) nil)))
                                   (buffer-local-value 'tabulated-list-entries preview))
                           (lambda (a b) (< (car a) (car b))))))
            (let ((detail (gnosis-test-exchange--detail preview 101)))
              (dolist (change '(("Local [[id:n-old][O]]" "Incoming [[id:n-new][N]]")
                                ("()" "(Hint)") ("(Lyon)" "(Paris)")
                                ("Mine" "Passage [[id:n-para][P]]") ("old.png" "new.png")
                                ("(a old)" "(a b)") ("nil" "(Lutetia)")))
                (should (string-search (format "  - %s\n  + %s\n" (car change) (cadr change))
                                       detail))))
            (gnosis-test-exchange--set 103 "keimenon" "Private edit")
            (gnosis-scheduler-accept-review (make-string 64 ?b) 101 'success 1000000 today)
            (sqlite-execute gnosis-db "INSERT INTO scheduler_config
                                       SELECT 2, algorithm, model, implementation, 0.8, parameters
                                         FROM scheduler_config WHERE id = 1")
            (sqlite-execute gnosis-db "UPDATE scheduler_state SET config_id = 2, suspended = 1,
                                              lapses = 3, reps = 7 WHERE thema_id = 101")
            (setq history (gnosis-test-exchange--rows 'scheduler_state 'scheduler_baseline
                                                      'review_events 'scheduler_config))
            ;; No value here may look like a fresh schedule.
            (let ((row (assq 101 (car history))))
              (should-not (or (memq nil row) (memq 0 row)))
              (should (equal row (seq-uniq row))))
            (cl-letf (((symbol-function 'sqlite-execute)
                       (lambda (db sql &optional params)
                         (when (> (length params) 10) (error "Too many variables: %s" sql))
                         (funcall execute db sql params))))
              (gnosis-test-exchange--apply preview))
            (should (equal (append (seq-take source-rows 2)
                                   '((103 "basic" "Private edit" ("") ("Mine") nil "Kept" ""))
                                   (seq-drop source-rows 2))
                           (gnosis-sqlite-select gnosis-db sql)))
            (should (equal `((101 "a") (101 "b") (102 "same") (103 "private")
                             ,@(mapcar (lambda (id) (list id (format "t%d" id))) new-ids))
                           (gnosis-sqlite-select
                            gnosis-db "SELECT thema_id, tag FROM thema_tag ORDER BY 1, 2")))
            (should (equal '((101 "n-new") (101 "n-para"))
                           (gnosis-sqlite-select
                            gnosis-db "SELECT source, dest FROM thema_links ORDER BY 2")))
            (pcase-let ((`(,state ,baseline . ,rest) history))
              (should (equal
                       `(,(append state (mapcar (lambda (id) (list id 1 nil nil nil nil today 0 0 0))
                                                new-ids))
                         ,(append baseline (mapcar (lambda (id) (list id today 0 0)) new-ids))
                         ,@rest)
                       (gnosis-test-exchange--rows 'scheduler_state 'scheduler_baseline
                                                   'review_events 'scheduler_config))))
            ;; Everything arrived, so there is nothing left to review.
            (should (equal '(nil nil) (seq-take (gnosis-import--diff file) 2)))))))))

(ert-deftest gnosis-exchange-import-notices-each-field-alone ()
  "A change of any single field is shown under its name and applied."
  (gnosis-test-with-db
    (gnosis-test-exchange--with-buffers
      (let ((file (gnosis-test-exchange--file "source.db"))
            (tables '(themata extras thema_tag))
            (fields '((1 "type" "cloze") (2 "keimenon" "Local") (3 "hypothesis" ("Local"))
                      (4 "answer" ("Local")) (5 "parathema" "Local") (6 "review_image" "local.png")
                      (7 "tags" "local") (8 "accepted_aliases" ("Local")) (9 "rubric" "Local")))
            source)
        (dolist (field fields)
          (gnosis-test--add-basic-thema "Question" "Answer" '("tag") "Note" (car field))
          (gnosis-test-exchange--set (car field) "review_image" "source.png"))
        (gnosis-test-exchange--set 9 "type" "agent-eval")
        (gnosis-test-exchange--set 9 "rubric" "Require it.")
        (gnosis-export-db file)
        (setq source (apply #'gnosis-test-exchange--rows tables))
        (pcase-dolist (`(,id ,field ,value) fields)
          (if (equal field "tags")
              (gnosis-sqlite-execute gnosis-db "UPDATE thema_tag SET tag = ? WHERE thema_id = 7"
                                     (list value))
            (gnosis-test-exchange--set id field value)))
        (let ((preview (gnosis-test-exchange--preview file)))
          (should (equal (mapcar (lambda (field) (seq-take field 2)) fields)
                         (sort (mapcar (lambda (entry) (list (car entry) (aref (cadr entry) 4)))
                                       (buffer-local-value 'tabulated-list-entries preview))
                               (lambda (a b) (< (car a) (car b))))))
          (gnosis-test-exchange--apply preview))
        (should (equal (mapcar (lambda (rows) (sort rows #'value<)) source)
                       (mapcar (lambda (rows) (sort rows #'value<))
                               (apply #'gnosis-test-exchange--rows tables))))))))

(ert-deftest gnosis-exchange-import-stale-local-edit-is-atomic ()
  "Reject stale reviewed content before inserting any of the new themata."
  (dolist (field '(keimenon tags image deleted))
    (ert-info ((symbol-name field))
      (gnosis-test-with-db
        (gnosis-test-exchange--with-buffers
          (let ((file (gnosis-test-exchange--file "source.db"))
                (tables '(themata extras thema_tag scheduler_state)))
            (gnosis-test--add-basic-thema "Reviewed" "Answer" nil nil 101)
            (gnosis-test--add-basic-thema "New" "Answer" nil nil 102)
            (gnosis-export-db file)
            (gnosis-sqlite-execute gnosis-db "DELETE FROM themata WHERE id = 102")
            (gnosis-test-exchange--set 101 "keimenon" "Before review")
            (let ((preview (gnosis-test-exchange--preview file)) before)
              (pcase field
                ('keimenon (gnosis-test-exchange--set 101 "keimenon" "New local edit"))
                ('tags (gnosis-sqlite-execute gnosis-db "INSERT INTO thema_tag VALUES (101, ?)"
                                              '("local-tag")))
                ('image (gnosis-test-exchange--set 101 "review_image" "local.png"))
                ('deleted (gnosis-sqlite-execute gnosis-db "DELETE FROM themata WHERE id = 101")))
              (setq before (apply #'gnosis-test-exchange--rows tables))
              (should-error (gnosis-test-exchange--apply preview) :type 'user-error)
              (should (equal before (apply #'gnosis-test-exchange--rows tables)))
              (should-not (assoc 2 (sqlite-select gnosis-db "PRAGMA database_list"))))))))))

(ert-deftest gnosis-exchange-import-checks-after-write-lock-acquisition ()
  "Catch content changed after file validation but before the write lock."
  (gnosis-test-with-db
    (gnosis-test-exchange--with-buffers
      (let ((file (gnosis-test-exchange--file "source.db"))
            (execute (symbol-function 'sqlite-execute))
            preview injected)
        (gnosis-test--add-basic-thema "Imported" "Answer" nil nil 101)
        (gnosis-export-db file)
        (gnosis-test-exchange--set 101 "keimenon" "Reviewed local")
        (setq preview (gnosis-test-exchange--preview file))
        (cl-letf (((symbol-function 'sqlite-execute)
                   (lambda (db sql &optional params)
                     (when (and (equal sql "BEGIN IMMEDIATE") (not injected))
                       (setq injected t)
                       (funcall execute db "UPDATE themata SET keimenon = ?"
                                '("\"Last local edit\"")))
                     (funcall execute db sql params))))
          (should-error (gnosis-test-exchange--apply preview) :type 'user-error))
        (should injected)
        (should (equal "Last local edit" (gnosis-get 'keimenon 'themata '(= id 101))))))))

(ert-deftest gnosis-exchange-import-keeps-absent-and-empty-extras-apart ()
  "Show and import NULL, empty and missing optional content as they are."
  (pcase-dolist (`(,label ,source ,local ,shown)
                 '((null-over-empty nil "" "  - \"\"\n  + nil\n")
                   (empty-over-null "" nil "  - nil\n  + \"\"\n")
                   (value-over-missing-row "Passage" missing "  - nil\n  + Passage\n")))
    (ert-info ((symbol-name label))
      (gnosis-test-with-db
        (gnosis-test-exchange--with-buffers
          (let ((file (gnosis-test-exchange--file "source.db"))
                ;; Raw empty SQL text is a supported legacy representation too.
                (set (lambda (value)
                       (gnosis-sqlite-execute
                        gnosis-db "DELETE FROM extras")
                       (unless (eq value 'missing)
                         (sqlite-execute gnosis-db "INSERT INTO extras VALUES (101, ?, ?)"
                                         (list value value))))))
            (gnosis-test--add-basic-thema "Question" "Answer" nil nil 101)
            (when (equal source "Passage") (setq source "\"Passage\""))
            (funcall set source)
            (gnosis-export-db file)
            (funcall set local)
            (let ((preview (gnosis-test-exchange--preview file)))
              (should (equal "parathema, review_image"
                             (aref (cadar (buffer-local-value 'tabulated-list-entries preview)) 4)))
              (should (string-search shown (gnosis-test-exchange--detail preview 101)))
              (gnosis-test-exchange--apply preview)
              (should (equal (list (list 101 source source))
                             (sqlite-select gnosis-db "SELECT * FROM extras"))))))))))

(ert-deftest gnosis-exchange-change-plan-keeps-old-and-new-values ()
  (should (equal '(((2 "basic" "New"))
                   ((1 "basic" "Question"
                       (("parathema" nil "") ("review_image" "old.png" "new.png")
                        ("tags" ("a") ("a" "b"))))))
                 (gnosis-import--change-plan
                  '((1 "basic" "Question" ("") ("Answer") "" "new.png" ("a" "b"))
                    (2 "basic" "New" ("") ("Answer") nil nil nil)
                    (3 "basic" "Same" ("") ("Answer") nil nil nil))
                  '((1 "basic" "Question" ("") ("Answer") nil "old.png" ("a"))
                    (3 "basic" "Same" ("") ("Answer") nil nil nil)
                    (4 "basic" "Only here" ("") ("Answer") nil nil nil))))))

(ert-deftest gnosis-exchange-import-detail-keeps-reviewed-values ()
  "RET keeps showing what was reviewed after either database changes.
An apply aimed at another database owner is refused."
  (gnosis-test-with-db
    (gnosis-test-exchange--with-buffers
      (let ((file (gnosis-test-exchange--file "source.db"))
            preview changed new)
        (gnosis-test--add-basic-thema "Changed" "Incoming answer" nil nil 101)
        (gnosis-test--add-basic-thema "Added" "New answer" nil nil 102)
        (gnosis-export-db file)
        (gnosis-test-exchange--set 101 "answer" '("Reviewed local"))
        (gnosis-sqlite-execute gnosis-db "DELETE FROM themata WHERE id = 102")
        (setq preview (gnosis-test-exchange--preview file))
        (gnosis-test-exchange--edit file "UPDATE themata SET answer = ?" '("Replaced source"))
        (gnosis-test-exchange--set 101 "answer" '("Later local"))
        (setq changed (gnosis-test-exchange--detail preview 101)
              new (gnosis-test-exchange--detail preview 102))
        (should (string-search "  - (Reviewed local)\n  + (Incoming answer)\n" changed))
        (should (string-search "Answer:\n  (New answer)\n" new))
        (gnosis-test-with-db
          (gnosis-test--add-basic-thema "Other owner" "Other answer" nil nil 101)
          (should (equal changed (gnosis-test-exchange--detail preview 101)))
          (should-error (gnosis-test-exchange--apply preview) :type 'user-error)
          (should (equal '("Other answer") (gnosis-get 'answer 'themata '(= id 101)))))))))

(provide 'gnosis-test-exchange-hardening)
;;; gnosis-test-exchange-hardening.el ends here
