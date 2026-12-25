;;; gnosis-test-helpers.el --- Shared test infrastructure  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Shared macros and helper functions used across gnosis test suites.
;; Require this feature in each test file that needs `gnosis-test-with-db'
;; or `gnosis-test--add-basic-thema'.

;;; Code:

(require 'org-id)
(require 'gnosis)
(require 'library)

(defvar gnosis-test--db-file nil
  "Path to temporary test database file.")

(defvar gnosis-test--dir nil
  "Path to the temporary directory owned by the current test fixture.")

(let ((version gnosis-db-version)
      image)
  (defun gnosis-test--prepare-db (file)
    "Seed FILE before opening the test's own connection.
In batch, keep only the bytes of a closed, freshly initialized database.
Capture them before any test body can change the file."
    (let ((reuse (and noninteractive (eql version gnosis-db-version))))
      (if (and reuse image)
          (let ((coding-system-for-write 'no-conversion)
                (write-region-inhibit-fsync t))
            (write-region image nil file nil 'silent))
        (let ((gnosis-db (gnosis-sqlite-open file)))
          (unwind-protect (gnosis-db-init)
            (gnosis-sqlite-close gnosis-db)))
        (when reuse
          (setq image
                (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (insert-file-contents-literally file)
                  (buffer-string))))))))

(defmacro gnosis-test-with-db (&rest body)
  "Run BODY with an isolated temporary Gnosis environment.
Rebind the database, data directory, version-control guards and Org's ID
map, so no ID of a test leads to a real note."
  (declare (indent 0) (debug t))
  `(let* ((gnosis-test--dir (make-temp-file "gnosis-test-" t))
          (gnosis-dir (file-name-as-directory gnosis-test--dir))
          (gnosis-test--db-file (expand-file-name "gnosis.db" gnosis-dir))
          (library-database (expand-file-name "library.sqlite" gnosis-dir))
          (library--connection nil)
          (gnosis-testing t)
          (gnosis-vc-auto-push nil)
          (gnosis-db--failed-integrity (make-hash-table :test 'equal))
          (gnosis--id-cache nil)
          (org-id-locations (make-hash-table :test 'equal))
          (org-id-files nil)
          (org-id-locations-file (expand-file-name "org-ids" gnosis-dir)))
     (unwind-protect
         (progn
           (gnosis-test--prepare-db gnosis-test--db-file)
           (let ((gnosis-db (gnosis-sqlite-open gnosis-test--db-file)))
             (unwind-protect (progn ,@body)
               (gnosis-sqlite-close gnosis-db))))
       (when library--connection (sqlite-close (cdr library--connection)))
       (delete-directory gnosis-test--dir t))))

(defun gnosis-test--add-basic-thema (keimenon answer
                                     &optional tags parathema thema-id suspend)
  "Insert a basic thema into the test DB.  Return its id.
KEIMENON, ANSWER are required.
TAGS defaults to (\"test\"), PARATHEMA to \"\".
SUSPEND: 1 to suspend, 0 or nil for active."
  (let* ((id (or thema-id (gnosis-generate-id)))
         (tags (or tags '("test")))
         (parathema (or parathema ""))
         (suspend (or suspend 0))
         (today (gnosis--today-int))
         (hypothesis '(""))
         (answer (if (listp answer) answer (list answer))))
    (gnosis-sqlite-with-transaction gnosis-db
      (gnosis--insert-into 'themata `([,id "basic" ,keimenon ,hypothesis
                                           ,answer nil]))
      (gnosis-scheduler-initialize-thema id today suspend)
      (gnosis--insert-into 'extras `([,id ,parathema ""]))
      (cl-loop for tag in tags
	       do (gnosis--insert-into 'thema-tag `([,id ,tag]))))
    id))

(defun gnosis-test-safety-snapshot (file)
  "Return schema/version and all table rows of FILE without initialization."
  (let ((db (sqlite-open file)))
    (unwind-protect
        (list (sqlite-select db "PRAGMA user_version")
              (sqlite-select db "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name")
              (mapcar (lambda (row)
                        (cons (car row) (sqlite-select db (format "SELECT * FROM %s ORDER BY 1" (car row)))))
                      (sqlite-select db "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")))
      (sqlite-close db))))

(provide 'gnosis-test-helpers)
;;; gnosis-test-helpers.el ends here
