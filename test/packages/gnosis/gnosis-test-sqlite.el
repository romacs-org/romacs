;;; gnosis-test-sqlite.el --- Tests for gnosis-sqlite  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for the gnosis-sqlite built-in SQLite backend.
;; Verifies encoding/decoding compatibility with emacsql format,
;; expression compiler, schema compiler, and integration.

;;; Code:
(require 'ert)

(require 'gnosis-sqlite)
(require 'gnosis-logical-day)
(require 'gnosis-db)

;;; ---- Group 1: Encode/Decode round-trips ----

(ert-deftest gnosis-test-sqlite-storage-ignores-printer-settings ()
  "Persist complete nested values under hostile ambient printer settings."
  (let* ((db (sqlite-open))
         (value (list '("A" "B" "C")
                      (vector '(deep (nested data)) 1.23456789012345)
                      "λ\n\"quoted\""))
         (expected (gnosis-sqlite--encode-param value)))
    (unwind-protect
        (progn
          (sqlite-execute db "CREATE TABLE storage (value TEXT)")
          (dolist (setting '((print-length 2) (print-level 2)
                             (float-output-format "%.2f")
                             (print-quoted nil)
                             (print-escape-newlines t)
                             (print-escape-control-characters t)
                             (print-escape-multibyte t)
                             (print-integers-as-characters t)))
            (sqlite-execute db "DELETE FROM storage")
            (cl-progv (list (car setting)) (cdr setting)
              (gnosis-sqlite-execute db "INSERT INTO storage VALUES (?)"
                                     (list value)))
            (should (equal expected (caar (sqlite-select db "SELECT value FROM storage"))))
            (should (equal value (caar (gnosis-sqlite-select db "SELECT value FROM storage"))))))
      (sqlite-close db))))

;;; ---- Group 7: Integration tests ----

(ert-deftest gnosis-test-sqlite-integration-transaction-rollback ()
  "Transaction rolls back on error."
  (let* ((db-file (make-temp-file "gnosis-sqlite-test-" nil ".db"))
         (db (gnosis-sqlite-open db-file)))
    (unwind-protect
        (progn
          (gnosis-sqlite-execute db "CREATE TABLE test (id INTEGER PRIMARY KEY)")
          (condition-case nil
              (gnosis-sqlite-with-transaction db
                (gnosis-sqlite-execute db "INSERT INTO test VALUES (?)" '(1))
                (error "Deliberate error"))
            (error nil))
          (let ((rows (gnosis-sqlite-select db "SELECT * FROM test")))
            (should (equal (length rows) 0))))
      (gnosis-sqlite-close db)
      (delete-file db-file))))

(ert-deftest gnosis-test-sqlite-integration-nested-transaction ()
  "Nested transactions: only outermost issues BEGIN/COMMIT."
  (let* ((db-file (make-temp-file "gnosis-sqlite-test-" nil ".db"))
         (db (gnosis-sqlite-open db-file)))
    (unwind-protect
        (progn
          (gnosis-sqlite-execute db "CREATE TABLE test (id INTEGER PRIMARY KEY)")
          (gnosis-sqlite-with-transaction db
            (gnosis-sqlite-execute db "INSERT INTO test VALUES (?)" '(1))
            (gnosis-sqlite-with-transaction db
              (gnosis-sqlite-execute db "INSERT INTO test VALUES (?)" '(2))))
          (let ((rows (gnosis-sqlite-select db "SELECT * FROM test")))
            (should (equal (length rows) 2))))
      (gnosis-sqlite-close db)
      (delete-file db-file))))

(ert-deftest gnosis-test-sqlite-transaction-nesting-is-connection-local ()
  "An inner transaction on another connection rolls back independently."
  (let* ((file1 (make-temp-file "gnosis-sqlite-test-" nil ".db"))
         (file2 (make-temp-file "gnosis-sqlite-test-" nil ".db"))
         (db1 (gnosis-sqlite-open file1))
         (db2 (gnosis-sqlite-open file2)))
    (unwind-protect
        (progn
          (gnosis-sqlite-execute db1
                                 "CREATE TABLE test (id INTEGER PRIMARY KEY)")
          (gnosis-sqlite-execute db2
                                 "CREATE TABLE test (id INTEGER PRIMARY KEY)")
          (gnosis-sqlite-with-transaction db1
            (gnosis-sqlite-execute db1 "INSERT INTO test VALUES (?)" '(1))
            (condition-case nil
                (gnosis-sqlite-with-transaction db2
                  (gnosis-sqlite-execute db2
                                         "INSERT INTO test VALUES (?)" '(2))
                  (error "Deliberate inner error"))
              (error nil)))
          (should (= 1 (caar (gnosis-sqlite-select
                              db1 "SELECT COUNT(*) FROM test"))))
          (should (= 0 (caar (gnosis-sqlite-select
                              db2 "SELECT COUNT(*) FROM test")))))
      (gnosis-sqlite-close db1)
      (gnosis-sqlite-close db2)
      (delete-file file1)
      (delete-file file2))))

;;; ---- Group: Batch execution ----

(ert-deftest gnosis-test-sqlite-execute-batch-large ()
  "Batch execute with more IDs than batch size chunks correctly."
  (let* ((db-file (make-temp-file "gnosis-sqlite-test-" nil ".db"))
         (db (sqlite-open db-file))
         (gnosis-sqlite--max-vars 3))
    (unwind-protect
        (progn
          (sqlite-execute db "CREATE TABLE t (id INTEGER, val TEXT)")
          (dotimes (i 10)
            (sqlite-execute db "INSERT INTO t VALUES (?, ?)" (list i "a")))
          (gnosis-sqlite-execute-batch db
            "DELETE FROM t WHERE id IN (%s)" '(0 1 2 3 4 5 6))
          (should (= 3 (caar (sqlite-select db "SELECT COUNT(*) FROM t")))))
      (sqlite-close db)
      (delete-file db-file))))

(provide 'gnosis-test-sqlite)
;;; gnosis-test-sqlite.el ends here
