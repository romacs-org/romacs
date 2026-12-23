;;; gnosis-test-export-import.el --- Export/import tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for SQLite export/import functionality.
;; Uses temporary SQLite databases so the user's real DB is untouched.

;;; Code:
(require 'ert)
(require 'gnosis)
(require 'gnosis-export-import)

(require 'gnosis-test-helpers)

(ert-deftest gnosis-test-export-list-literal-hyphens ()
  "Remove list markers once, preserving negative and literal field values."
  (dolist (case '(("- -90\n- --flag\n- - literal\n- alpha-beta"
                   ("-90" "--flag" "- literal" "alpha-beta"))
                  ("-90\n- -45" ("-90" "-45"))
                  ("--flag" ("--flag"))
                  ("-" (""))
                  ("- -" ("-"))
                  ("- ordinary\n- second" ("ordinary" "second"))))
    (with-temp-buffer
      (org-mode)
      (gnosis-export--insert-thema "NEW" "basic" "Question"
                                   (car case) (car case))
      (let ((thema (car (gnosis-export-parse-themata))))
        (should (equal (cadr case) (nth 3 thema)))
        (should (equal (cadr case) (nth 4 thema)))))))

;; ---- Group 1: SQLite export ----

(ert-deftest gnosis-test-export-basic ()
  "Export themata to SQLite database and verify contents."
  (gnosis-test-with-db
    (let* ((id1 (gnosis-test--add-basic-thema "What is 2+2?" "4"
                                              '("math" "basic")))
           (id2 (gnosis-test--add-basic-thema "Capital of Greece?" "Athens"
                                              '("geo")))
           (export-file (concat (make-temp-file "gnosis-export-") ".db")))
      (unwind-protect
          (progn
            (gnosis-export-db export-file)
            (should (file-exists-p export-file))
            (let ((edb (gnosis-sqlite-open export-file)))
              (unwind-protect
                  (progn
                    (should (= 2 (caar (gnosis-sqlite-select edb
                                         "SELECT COUNT(*) FROM themata"))))
                    ;; Tags in junction table
                    (let ((tags (mapcar #'car
                                  (gnosis-sqlite-select edb
                                    "SELECT tag FROM thema_tag WHERE thema_id = ?"
                                    (list id1)))))
                      (should (member "math" tags))
                      (should (member "basic" tags)))
                    ;; Metadata (plain text, not emacsql-encoded)
                    (should (sqlite-select edb
                              "SELECT value FROM gnosis_meta WHERE key = 'exported_at'")))
                    (should (equal "5" (caar (sqlite-select
                                               edb
                                               "SELECT value FROM gnosis_meta WHERE key = 'format_version'"))))
                    (should
                     (equal '(("extras") ("gnosis_media") ("gnosis_meta")
                              ("thema_tag") ("themata"))
                            (sqlite-select
                             edb "SELECT name FROM sqlite_master
                                   WHERE type = 'table' ORDER BY name")))
                (gnosis-sqlite-close edb))))
        (when (file-exists-p export-file) (delete-file export-file))))))

(ert-deftest gnosis-test-export-excludes-suspended ()
  "Export without include-suspended skips suspended themata."
  (gnosis-test-with-db
    (let ((active (gnosis-test--add-basic-thema "Active" "A1" '("a")))
          (suspended (gnosis-test--add-basic-thema
                      "Suspended" "A2" '("s") nil nil 1))
          (export-file (concat (make-temp-file "gnosis-export-susp-") ".db")))
      (unwind-protect
          (progn
            (gnosis-export-db export-file nil nil nil)
            (let ((edb (gnosis-sqlite-open export-file)))
              (unwind-protect
                  (should (equal (list (list active))
                                 (gnosis-sqlite-select
                                  edb "SELECT id FROM themata")))
                (gnosis-sqlite-close edb))))
        (when (file-exists-p export-file) (delete-file export-file))))))

(ert-deftest gnosis-test-export-includes-suspended ()
  "Export with include-suspended includes all themata."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Active" "A1" '("a"))
    (gnosis-test--add-basic-thema "Suspended" "A2" '("s") nil nil 1)
    (let ((export-file (concat (make-temp-file "gnosis-export-susp2-") ".db")))
      (unwind-protect
          (progn
            (gnosis-export-db export-file nil nil t)
            (let ((edb (gnosis-sqlite-open export-file)))
              (unwind-protect
                  (should (= 2 (caar (gnosis-sqlite-select edb
                                       "SELECT COUNT(*) FROM themata"))))
                (gnosis-sqlite-close edb))))
        (when (file-exists-p export-file) (delete-file export-file))))))

(ert-deftest gnosis-test-export-extras ()
  "Export preserves parathema in extras table."
  (gnosis-test-with-db
    (let* ((id1 (gnosis-test--add-basic-thema "Q" "A" '("t") "See SICP"))
           (export-file (concat (make-temp-file "gnosis-export-extras-") ".db")))
      (unwind-protect
          (progn
            (gnosis-export-db export-file)
            (let ((edb (gnosis-sqlite-open export-file)))
              (unwind-protect
                  (let ((parathema (caar (gnosis-sqlite-select edb
                                          "SELECT parathema FROM extras WHERE id = ?"
                                          (list id1)))))
                    (should (string-search "See SICP" parathema)))
                (gnosis-sqlite-close edb))))
        (when (file-exists-p export-file) (delete-file export-file))))))

(ert-deftest gnosis-test-save-rolls-back-all-fields-on-link-error ()
  "A failed save leaves no partially inserted thema rows."
  (gnosis-test-with-db
    (let ((gnosis-save-hook nil))
      (save-window-excursion
        (unwind-protect
            (progn
              (sqlite-execute
               gnosis-db
               "CREATE TEMP TRIGGER refuse_link BEFORE INSERT ON thema_links
                WHEN NEW.dest = '\"node-y\"'
                BEGIN SELECT RAISE(ABORT, 'Blocked source'); END")
              (gnosis-add-thema "basic" "Q [[id:node-x][X]] [[id:node-y][Y]]"
                                "hint" "A" nil '("probe"))
              (let ((text (buffer-string))
                    (err (should-error
                          (call-interactively (key-binding (kbd "C-c C-c")))
                          :type 'user-error)))
                (should (string-match-p "Blocked source"
                                        (error-message-string err)))
                (should (equal text (buffer-string)))
                (should (get-buffer "*Gnosis NEW*"))))
          (when (get-buffer "*Gnosis NEW*") (kill-buffer "*Gnosis NEW*")))))
    (dolist (table '(themata scheduler-baseline scheduler-state
                     extras thema-links thema-tag))
      (should (= 0 (caar (gnosis-sqlite-select
                          gnosis-db
                          (format "SELECT COUNT(*) FROM %s"
                                  (gnosis-sqlite--ident table)))))))))

;; ---- Group 2: Import diff ----

;; ---- Group 3: Import apply ----

(ert-deftest gnosis-test-import-apply-new ()
  "Apply import inserts new themata with review state."
  (gnosis-test-with-db
    (let* ((id1 (gnosis-test--add-basic-thema "Q1" "A1" '("emacs" "editor")))
           (id2 (gnosis-test--add-basic-thema "Q2" "A2" '("lisp") "See SICP"))
           (export-file (concat (make-temp-file "gnosis-apply-new-") ".db")))
      (unwind-protect
          (progn
            (gnosis-export-db export-file)
            ;; Apply into a fresh DB
            (let* ((db-file2 (make-temp-file "gnosis-test2-" nil ".db"))
                   (gnosis-db (gnosis-sqlite-open db-file2))
                   (gnosis--id-cache nil))
              (unwind-protect
                  (progn
                    (gnosis-db-init)
                    (let ((execute (symbol-function 'sqlite-execute))
                          (gnosis-sqlite--max-vars 10))
                      (cl-letf
                          (((symbol-function 'sqlite-execute)
                            (lambda (db sql &optional params)
                              (when (> (length params) 10)
                                (error "Controlled bind-variable limit"))
                              (funcall execute db sql params))))
                        (gnosis-import--apply-changes
                         export-file (list id1 id2) nil
                         (gnosis-import--file-sha256 export-file))))
                    ;; Themata created
                    (should (= 2 (length (gnosis-select 'id 'themata nil t))))
                    ;; Tags preserved
                    (let ((tags (gnosis-select 'tag 'thema-tag
                                              `(= thema-id ,id1) t)))
                      (should (member "emacs" tags))
                      (should (member "editor" tags)))
                    ;; Extras preserved
                    (let ((p (gnosis-get 'parathema 'extras `(= id ,id2))))
                      (should (string-search "See SICP" p)))
                    (let ((today (gnosis--date-to-int
                                  (gnosis-date)))
                          (sorted-ids (sort (list id1 id2) #'<)))
                      (should
                       (equal (mapcar (lambda (id) (list id today 0 0))
                                      sorted-ids)
                              (gnosis-sqlite-select
                               gnosis-db "SELECT * FROM scheduler_baseline
                                           ORDER BY thema_id")))
                      (should
                       (equal (mapcar
                               (lambda (id)
                                 (list id 1 nil nil nil nil today 0 0 0))
                               sorted-ids)
                              (gnosis-sqlite-select
                               gnosis-db "SELECT * FROM scheduler_state
                                           ORDER BY thema_id")))))
                (gnosis-sqlite-close gnosis-db)
                (delete-file db-file2))))
        (when (file-exists-p export-file) (delete-file export-file))))))

(ert-deftest gnosis-test-import-rejects-future-version-before-mutation ()
  "Reject future content formats before changing the destination DB."
  (gnosis-test-with-db
    (let* ((id (gnosis-test--add-basic-thema "Q" "A" '("test")))
           (export-file (concat (make-temp-file "gnosis-future-") ".db")))
      (unwind-protect
          (progn
            (gnosis-export-db export-file)
            (let ((edb (sqlite-open export-file)))
              (sqlite-execute edb
                              "UPDATE gnosis_meta SET value = '999'
                                WHERE key = 'format_version'")
              (sqlite-close edb))
            (let* ((db-file2 (make-temp-file "gnosis-future-dst-" nil ".db"))
                   (gnosis-db (gnosis-sqlite-open db-file2)))
              (unwind-protect
                  (progn
                    (gnosis-db-init)
                    (should-error
                     (gnosis-import--apply-changes
                      export-file (list id) nil
                      (gnosis-import--file-sha256 export-file)))
                    (should-error
                     (gnosis-import--apply-snapshot
                      export-file (list id) nil))
                    (should (= 0 (caar (gnosis-sqlite-select
                                        gnosis-db
                                        "SELECT COUNT(*) FROM themata")))))
                (gnosis-sqlite-close gnosis-db)
                (delete-file db-file2))))
        (when (file-exists-p export-file) (delete-file export-file))))))

(ert-deftest gnosis-test-import-rejects-source-replaced-after-diff ()
  "Reject a valid-v2 source replaced after the reviewed diff."
  (gnosis-test-with-db
    (let* ((id (gnosis-test--add-basic-thema "Reviewed" "A" '("test")))
           (source (concat (make-temp-file "gnosis-reviewed-") ".db"))
           (replacement (concat (make-temp-file "gnosis-replaced-") ".db")))
      (unwind-protect
          (progn
            (gnosis-export-db source)
            (let* ((diff (gnosis-import--diff source))
                   (source-id (nth 2 diff)))
              (should (stringp source-id))
              (copy-file source replacement t)
              (let ((db (sqlite-open replacement)))
                (sqlite-execute
                 db "UPDATE themata SET keimenon = '\"Replacement\"'")
                (sqlite-close db))
              (rename-file replacement source t)
              (let* ((db-file2 (make-temp-file "gnosis-replaced-dst-" nil ".db"))
                     (gnosis-db (gnosis-sqlite-open db-file2)))
                (unwind-protect
                    (progn
                      (gnosis-db-init)
                      (should-error
                       (gnosis-import--apply-changes
                        source (list id) nil source-id))
                      (should (= 0 (caar (gnosis-sqlite-select
                                          gnosis-db
                                          "SELECT COUNT(*) FROM themata")))))
                  (gnosis-sqlite-close gnosis-db)
                  (delete-file db-file2)))))
        (when (file-exists-p source) (delete-file source))
        (when (file-exists-p replacement) (delete-file replacement))))))

(ert-deftest gnosis-test-import-scheduler-failure-rolls-back-content ()
  "Roll back imported content when scheduler initialization fails."
  (gnosis-test-with-db
    (let* ((id (gnosis-test--add-basic-thema "Q" "A" '("test")))
           (export-file (concat (make-temp-file "gnosis-rollback-") ".db")))
      (unwind-protect
          (progn
            (gnosis-export-db export-file)
            (let* ((db-file2 (make-temp-file "gnosis-rollback-dst-" nil ".db"))
                   (gnosis-db (gnosis-sqlite-open db-file2)))
              (unwind-protect
                  (progn
                    (gnosis-db-init)
                    (gnosis-sqlite-execute
                     gnosis-db
                     "CREATE TRIGGER controlled_import_scheduler_failure
                        BEFORE INSERT ON scheduler_state
                        BEGIN SELECT RAISE(ABORT, 'controlled failure'); END")
                    (should-error
                     (gnosis-import--apply-changes
                      export-file (list id) nil
                      (gnosis-import--file-sha256 export-file)))
                    (dolist (table '(themata scheduler-baseline scheduler-state))
                      (should (= 0 (caar (gnosis-sqlite-select
                                          gnosis-db
                                          (format "SELECT COUNT(*) FROM %s"
                                                  (gnosis-sqlite--ident
                                                   table))))))))
                (gnosis-sqlite-close gnosis-db)
                (delete-file db-file2))))
        (when (file-exists-p export-file) (delete-file export-file))))))

(ert-deftest gnosis-test-import-apply-changed ()
  "Apply import updates changed themata content."
  (gnosis-test-with-db
    (let* ((id1 (gnosis-test--add-basic-thema "Old question" "Old answer" '("old")))
           (id2 (gnosis-test--add-basic-thema "New question" "New answer" '("new")))
           (export-file (concat (make-temp-file "gnosis-apply-change-") ".db")))
      (unwind-protect
          (progn
            (gnosis-export-db export-file)
            ;; Modify keimenon in export DB
            (let ((edb (sqlite-open export-file)))
              (sqlite-execute edb
                (format "UPDATE themata SET keimenon = '\"New question\"' WHERE id = %d" id1))
              (sqlite-close edb))
            (gnosis-sqlite-execute
             gnosis-db "DELETE FROM themata WHERE id = ?" (list id2))
            (gnosis-sqlite-execute
             gnosis-db "UPDATE scheduler_state SET stability = 2.5,
                         difficulty = 3.5, last_reviewed_at_us = 1000000,
                         last_review_day = 20260830, due_day = 20990101,
                         reps = 7, lapses = 2, suspended = 1
                         WHERE thema_id = ?" (list id1))
            (let ((expected-state
                   (car (gnosis-sqlite-select
                         gnosis-db "SELECT * FROM scheduler_state
                                    WHERE thema_id = ?" (list id1)))))
            ;; Apply as changed
              (gnosis-import--apply-changes
               export-file (list id2) (list id1)
               (gnosis-import--file-sha256 export-file))
            ;; Verify
              (should (= 2 (length (gnosis-select 'id 'themata nil t))))
              (should (equal "New question"
                             (gnosis-get 'keimenon 'themata `(= id ,id1))))
              (should (equal expected-state
                             (car (gnosis-sqlite-select
                                   gnosis-db "SELECT * FROM scheduler_state
                                              WHERE thema_id = ?"
                                   (list id1)))))
              (should (gnosis-select 'thema-id 'scheduler-baseline
                                     `(= thema-id ,id2) t)))
        (when (file-exists-p export-file) (delete-file export-file)))))))

;; ---- Group 4: Edit mode support (unchanged) ----

;; ---- Group 5: Tag filter tests ----

;; ---- Group 6: ID cache tests ----

;; ---- Group 7: Tag operations ----

(ert-deftest gnosis-test-tag-delete ()
  "Deleting a tag removes it from the junction table."
  (gnosis-test-with-db
    (let ((id1 (gnosis-test--add-basic-thema "Q1" "A1" '("doomed" "safe"))))
      (gnosis--delete 'thema-tag '(= tag "doomed"))
      (let ((tags (gnosis-select 'tag 'thema-tag `(= thema-id ,id1) t)))
        (should-not (member "doomed" tags))
        (should (member "safe" tags))))))

(provide 'gnosis-test-export-import)

;;; gnosis-test-export-import.el ends here
