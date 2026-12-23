;;; gnosis-test-export-import.el --- Export/import tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for SQLite export selection, import formats and native drafts.
;; Uses temporary SQLite databases so the user's real DB is untouched.

;;; Code:
(require 'ert)
(require 'gnosis)
(require 'gnosis-export-import)

(require 'gnosis-test-helpers)

(defmacro gnosis-test-export--edit (file &rest statements)
  "Execute SQL STATEMENTS on the closed database FILE."
  (declare (indent 1))
  `(let ((db (sqlite-open ,file)))
     (unwind-protect (dolist (sql (list ,@statements)) (sqlite-execute db sql))
       (sqlite-close db))))

;;; Export

(ert-deftest gnosis-test-export-selection ()
  "Export exactly the chosen themata, replacing whatever FILE held.
Suspended themata need asking for, and a filter matching nothing exports
nothing.  Selections cross a two-variable limit."
  (gnosis-test-with-db
    (let ((file (expand-file-name "export.db" gnosis-dir))
          (gnosis-sqlite--max-vars 2)
          (content '((1 "basic" "Q1" ("") ("A1") "See SICP" "")
                     (2 "basic" "Q2" ("") ("A2") "P2" "")
                     (3 "basic" "Q3" ("") ("A3") "P3" "")
                     (4 "basic" "Q4" ("") ("A4") "P4" "")))
          (tags '((1 "basic") (1 "math") (2 "geo") (3 "math") (4 "old"))))
      (with-temp-file file (insert "Previous bytes"))
      (pcase-dolist (`(,label ,include ,exclude ,suspended ,ids)
                     '((empty-database nil nil nil nil)
                       (active nil nil nil (1 2 3))
                       (everything nil nil t (1 2 3 4))
                       (included ("math" "geo") nil nil (1 2 3))
                       (excluded nil ("geo") t (1 3 4))
                       (included-and-excluded ("math") ("basic") nil (3))
                       (no-such-tag ("absent") nil t nil)
                       (only-suspended ("old") nil nil nil)))
        (ert-info ((symbol-name label))
          (gnosis-export-db file include exclude suspended)
          (let ((db (gnosis-sqlite-open file)))
            (unwind-protect
                (let ((kept (lambda (rows) (seq-filter (lambda (row) (memq (car row) ids)) rows))))
                  (should (equal (funcall kept content)
                                 (gnosis-sqlite-select
                                  db "SELECT id, type, keimenon, hypothesis, answer,
                                             parathema, review_image
                                        FROM themata LEFT JOIN extras USING (id) ORDER BY id")))
                  (should (equal (funcall kept tags)
                                 (gnosis-sqlite-select
                                  db "SELECT thema_id, tag FROM thema_tag ORDER BY 1, 2")))
                  (should (equal `(("format_version" "5")
                                   ("thema_count" ,(number-to-string (length ids))))
                                 (sqlite-select
                                  db "SELECT key, value FROM gnosis_meta
                                       WHERE key <> 'exported_at' ORDER BY key")))
                  ;; Content only: never schedules, reviews or links.
                  (should (equal '(("extras") ("gnosis_media") ("gnosis_meta")
                                   ("thema_tag") ("themata"))
                                 (sqlite-select db "SELECT name FROM sqlite_master
                                                     WHERE type = 'table' ORDER BY name"))))
              (sqlite-close db)))
          (should-not (directory-files gnosis-dir nil "\\`\\.gnosis-export-")))
        (when (eq label 'empty-database)
          (cl-loop for (id tag . more) in '((1 "math" "basic") (2 "geo") (3 "math") (4 "old"))
                   do (gnosis-test--add-basic-thema
                       (format "Q%d" id) (format "A%d" id) (cons tag more)
                       (if (= id 1) "See SICP" (format "P%d" id)) id (if (= id 4) 1 0))))))))

(ert-deftest gnosis-test-parse-filter ()
  "Parse prefixed tags in order, ignoring bare entries."
  (should (equal '(("math" "-science") . ("history" "+x"))
                 (gnosis-tags--parse-filter
                  '("bare" "+math" "-history" "+-science" "-+x"))))
  (should (equal '(nil) (gnosis-tags--parse-filter nil))))

;;; Import

(ert-deftest gnosis-test-import-format-version ()
  "Accept an export without a version; refuse unknown or doubtful metadata.
A refusal comes before anything is written, in the preview and in apply."
  (pcase-dolist
      (`(,label ,accepted . ,statements)
       '((legacy t "DELETE FROM gnosis_meta WHERE key = 'format_version'")
         (no-metadata t "DROP TABLE gnosis_meta")
         (future nil "UPDATE gnosis_meta SET value = '999' WHERE key = 'format_version'")
         (not-a-number nil "UPDATE gnosis_meta SET value = '5x' WHERE key = 'format_version'")
         (uppercase nil "DROP TABLE gnosis_meta"
                    "CREATE TABLE GNOSIS_META (key TEXT PRIMARY KEY, value TEXT)"
                    "INSERT INTO GNOSIS_META VALUES ('format_version', '999')")
         (view nil "ALTER TABLE gnosis_meta RENAME TO source"
               "CREATE VIEW gnosis_meta AS SELECT key, value FROM source")
         (no-key nil "DROP TABLE gnosis_meta" "CREATE TABLE gnosis_meta (key TEXT, value TEXT)"
                 "INSERT INTO gnosis_meta VALUES ('format_version', '5')")
         (duplicate nil "INSERT INTO gnosis_meta VALUES ('FORMAT_VERSION', '1')")))
    (ert-info ((symbol-name label))
      (gnosis-test-with-db
        (let ((file (expand-file-name "export.db" gnosis-dir)))
          (gnosis-test--add-basic-thema "Q" "A" nil nil 101)
          (gnosis-export-db file)
          (dolist (sql statements) (gnosis-test-export--edit file sql))
          (gnosis-test-with-db
            (if accepted
                (should (equal '(((101 "basic" "Q")) nil)
                               (seq-take (gnosis-import--diff file) 2)))
              (should-error (gnosis-import--diff file))
              (should-error (gnosis-import--apply-changes
                             file '(101) nil (gnosis-import--file-sha256 file)))
              (should-error (gnosis-import--apply-snapshot file '(101) nil))
              (should-not (sqlite-select gnosis-db "SELECT id FROM themata")))))))))

(ert-deftest gnosis-test-import-pins-reviewed-source ()
  "Read the preview from a private copy; refuse a source replaced since."
  (gnosis-test-with-db
    (let ((file (expand-file-name "source.db" gnosis-dir))
          (reviewed (expand-file-name "reviewed.db" gnosis-dir))
          (read (symbol-function 'gnosis-import--diff-snapshot))
          diff)
      (gnosis-test--add-basic-thema "Reviewed" "A" nil nil 101)
      (gnosis-export-db file)
      (copy-file file reviewed)
      (gnosis-test-with-db
        (cl-letf (((symbol-function 'gnosis-import--diff-snapshot)
                   (lambda (snapshot)
                     (gnosis-test-export--edit file
                       "UPDATE themata SET keimenon = '\"Replacement\"'")
                     (funcall read snapshot))))
          (setq diff (gnosis-import--diff file)))
        (should (equal '(((101 "basic" "Reviewed")) nil) (seq-take diff 2)))
        (should (equal (gnosis-import--file-sha256 reviewed) (nth 2 diff)))
        (should-error (gnosis-import--apply-changes file '(101) nil (nth 2 diff)))
        (should-not (sqlite-select gnosis-db "SELECT id FROM themata"))))))

(ert-deftest gnosis-test-import-scheduler-failure-rolls-back-content ()
  "Roll back new and changed content when scheduler initialization fails."
  (gnosis-test-with-db
    (let ((file (expand-file-name "source.db" gnosis-dir))
          (rows (lambda ()
                  (mapcar (lambda (table)
                            (sqlite-select gnosis-db (format "SELECT * FROM %s" table)))
                          '(themata extras thema_tag scheduler_baseline scheduler_state)))))
      (gnosis-test--add-basic-thema "New" "A" '("new") "P" 101)
      (gnosis-test--add-basic-thema "Changed" "B" '("changed") "R" 102)
      (gnosis-export-db file)
      (gnosis-test-with-db
        (gnosis-test--add-basic-thema "Local" "C" '("local") "S" 102)
        (sqlite-execute gnosis-db "CREATE TRIGGER refuse BEFORE INSERT ON scheduler_state
                                   BEGIN SELECT RAISE(ABORT, 'controlled failure'); END")
        (let ((before (funcall rows)))
          (should-error (gnosis-import--apply-changes
                         file '(101) '(102) (gnosis-import--file-sha256 file)))
          (should (equal before (funcall rows))))))))

;;; Native drafts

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
                (should (string-match-p "Blocked source" (error-message-string err)))
                (should (equal text (buffer-string)))
                (should (get-buffer "*Gnosis NEW*"))))
          (when (get-buffer "*Gnosis NEW*") (kill-buffer "*Gnosis NEW*")))))
    (dolist (table '(themata scheduler_baseline scheduler_state extras thema_links thema_tag))
      (ert-info ((symbol-name table))
        (should-not (sqlite-select gnosis-db (format "SELECT * FROM %s" table)))))))

(ert-deftest gnosis-test-draft-round-trip ()
  "Fields inserted one after another stay editable and parse back exactly."
  (with-temp-buffer
    (org-mode)
    (gnosis-export--insert-thema "1" "basic" "Q1" "- H1" "- A1" "P1" '("one" "two"))
    (gnosis-export--insert-thema "2" "mcq" "Q2" "- H2a\n- H2b" "- A2" "P2" '("three"))
    (gnosis-export--insert-thema "NEW" "cloze" "Q3" nil "- A3")
    (dolist (text '("Q1" "H1" "A1" "P1" "Q2"))
      (goto-char (point-min))
      (search-forward text)
      (insert "+")
      (goto-char (match-beginning 0))
      (insert "+"))
    (should (equal '(("NEW" "cloze" "Q3" nil ("A3") nil nil)
                     ("2" "mcq" "+Q2+" ("H2a" "H2b") ("A2") "P2" ("three"))
                     ("1" "basic" "+Q1+" ("+H1+") ("+A1+") "+P1+" ("one" "two")))
                   (mapcar (lambda (thema) (seq-take thema 7)) (gnosis-export-parse-themata))))
    (goto-char (point-min))
    (search-forward "GNOSIS_ID: 1")
    (should-error (delete-char -1) :type 'text-read-only)))

(ert-deftest gnosis-test-export-list-literal-hyphens ()
  "Remove list markers once, preserving negative and literal field values."
  (dolist (case '(("- -90\n- --flag\n- - literal\n- alpha-beta"
                   ("-90" "--flag" "- literal" "alpha-beta"))
                  ("-90\n- -45" ("-90" "-45"))
                  ("--flag" ("--flag"))
                  ("-" (""))
                  ("- -" ("-"))))
    (ert-info ((car case))
      (with-temp-buffer
        (org-mode)
        (gnosis-export--insert-thema "NEW" "basic" "Question" (car case) (car case))
        (let ((thema (car (gnosis-export-parse-themata))))
          (should (equal (cadr case) (nth 3 thema)))
          (should (equal (cadr case) (nth 4 thema))))))))

;;; IDs and tags

(ert-deftest gnosis-test-id-cache-generates-unique ()
  "A cached generator avoids taken IDs, records its own, and needs no DB."
  (let ((gnosis--id-cache (make-hash-table :test 'equal))
        (gnosis-db nil))
    (dolist (id '(1 2 3 4 5 6 8 9)) (puthash id t gnosis--id-cache))
    (should (= 7 (gnosis-generate-id 1)))
    (should (gethash 7 gnosis--id-cache))
    (should (= 18 (length (number-to-string (gnosis-generate-id)))))))

(provide 'gnosis-test-export-import)

;;; gnosis-test-export-import.el ends here
