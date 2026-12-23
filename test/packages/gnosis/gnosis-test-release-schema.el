;;; gnosis-test-release-schema.el --- Public release boundary -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

(require 'ert)
(require 'gnosis-db)
(require 'gnosis-test-schema-v8)
(require 'gnosis-fixture-schema-v9)
(require 'gnosis-test-db-safety)
(require 'gnosis-test-helpers)

(ert-deftest gnosis-release-schema-migrated-practice-deletion-preserves-unrelated ()
  "Create, accept and delete after migration, including retained layout variants."
  (dolist (retained-layout '(nil t))
    (gnosis-test-with-old-db
      (let ((gnosis-fixture-v9-ddl
             (if (not retained-layout) gnosis-fixture-v9-ddl
               (mapcar
                (lambda (sql)
                  (cond
                   ((string-prefix-p "CREATE TABLE themata " sql)
                    (string-replace "accepted_aliases TEXT"
                                    "archived_at_us INTEGER, accepted_aliases TEXT" sql))
                   ((string-prefix-p "CREATE TABLE thema_tag " sql)
                    (string-replace "UNIQUE (thema_id, tag)"
                                    "PRIMARY KEY (thema_id, tag)" sql))
                   ((string-prefix-p "CREATE TABLE thema_links " sql)
                    (string-replace "source INTEGER" "source TEXT" sql))
                   (t sql)))
                gnosis-fixture-v9-ddl))))
        (gnosis-fixture-create-v9))
      (gnosis-fixture-add-basic 101 "Keep")
      (gnosis--insert-into 'practice-events '(["legacy" 101 "old" 1 1000000 1]))
      (let ((before (nth 2 (gnosis-test-safety-snapshot gnosis-test--db-file)))
            (asset (expand-file-name "assets/shared/fixture.bin" gnosis-dir)))
        (make-directory (file-name-directory asset) t)
        (with-temp-file asset (insert "Shared fixture bytes"))
        (gnosis-db-init)
        (should (= gnosis-db-version (gnosis--db-version)))
        (should (equal before
                       (assoc-delete-all
                        "practice_encounters"
                        (gnosis-test-safety-without-rubric
                         (nth 2 (gnosis-test-safety-snapshot gnosis-test--db-file))))))
        (should-not (gnosis-select '* 'practice-encounters))
        (gnosis-study-accept-practice
         (gnosis-review--encounter
          '(:mode practice :event-id "keep" :thema-id 101 :session-id "new"
            :attempt 1 :reviewed-at-us 2000000 :outcome success)
          '("basic" "Keep" ("Hint") ("Answer") nil "Context" nil)
          '(:kind "text" :text "Answer") '("Hint") 0))
        (let ((before-delete (gnosis-test-safety-snapshot gnosis-test--db-file)))
          (gnosis-add-thema-fields "basic" "Delete" '("Hint") '("Answer")
                                   "Context" '("test") 0 nil nil 102)
          (gnosis-study-accept-practice
           (gnosis-review--encounter
            '(:mode practice :event-id "delete" :thema-id 102 :session-id "new"
              :attempt 2 :reviewed-at-us 3000000 :outcome success)
            '("basic" "Delete" ("Hint") ("Answer") nil "Context" nil)
            '(:kind "text" :text "Answer") '("Hint") 0))
          (should (= 2 (length (gnosis-select '* 'practice-encounters))))
          (gnosis-sqlite-close gnosis-db)
          (setq gnosis-db (gnosis-sqlite-open gnosis-test--db-file))
          (gnosis-db-init)
          (should (gnosis-delete-thema 102 t))
          (should (equal before-delete
                         (gnosis-test-safety-snapshot gnosis-test--db-file))))
        (should (equal "Shared fixture bytes"
                       (with-temp-buffer
                         (insert-file-contents-literally asset)
                         (buffer-string))))
        (should-not (sqlite-select gnosis-db "PRAGMA foreign_key_check"))))))

(ert-deftest gnosis-release-schema-nine-upgrades-without-fabricated-encounters ()
  (let (fresh)
    (gnosis-test-with-old-db
      (gnosis-db-init)
      (setq fresh (sqlite-select gnosis-db
                   "SELECT type, name, sql FROM sqlite_master ORDER BY type, name")))
    (gnosis-test-with-old-db
      (gnosis-fixture-create-v9)
      (sqlite-execute gnosis-db
        "INSERT INTO themata VALUES (101, 'basic', 'Question', '(nil)', '(answer)', NULL, NULL)")
      (sqlite-execute gnosis-db
        "INSERT INTO practice_events VALUES ('legacy', 101, 'batch', 1, 1000000, 1)")
      (let ((rows (sqlite-select gnosis-db "SELECT * FROM practice_events")))
        (gnosis-db-init)
        (should (= gnosis-db-version (gnosis--db-version)))
        (should (equal rows (sqlite-select gnosis-db "SELECT * FROM practice_events")))
        (should-not (sqlite-select gnosis-db "SELECT * FROM practice_encounters"))
        (should (equal fresh (sqlite-select gnosis-db
                              "SELECT type, name, sql FROM sqlite_master ORDER BY type, name")))))))

(ert-deftest gnosis-release-schema-upgrade-chain-rolls-back-error-and-quit ()
  (dolist (version '(8 9))
    (dolist (failure '(error quit))
      (gnosis-test-with-old-db
        (if (= version 8) (gnosis-test--create-v8-schema) (gnosis-fixture-create-v9))
        (let ((before (sqlite-select gnosis-db
                        "SELECT type, name, sql FROM sqlite_master ORDER BY type, name"))
              caught)
          (cl-letf (((symbol-function 'gnosis-db--create-encounter-guards)
                     (lambda (_) (signal failure '("Fixture migration fault")))))
            (condition-case nil (gnosis-db-init)
              ((error quit) (setq caught t))))
          (should caught)
          (should (= version (gnosis--db-version)))
          (should (equal before (sqlite-select gnosis-db
                                 "SELECT type, name, sql FROM sqlite_master ORDER BY type, name"))))))))

(provide 'gnosis-test-release-schema)
