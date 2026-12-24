;;; gnosis-test-storage-guards.el --- Interrupted and repeated writes -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; A write that fails halfway leaves the database as it was, an answer sent
;; twice counts once, and undo takes back only the latest review.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-review-test-support)
(require 'gnosis-fixture-schema-v9)
(require 'gnosis-test-schema-v8)
(require 'gnosis-exam)
(require 'gnosis-study)
(require 'gnosis-export-import)
(require 'gnosis-assets)

(defun gnosis-test-storage--refuses (message type action)
  "Require ACTION to signal TYPE with MESSAGE and change no stored row."
  (let ((before (gnosis-test-safety-snapshot gnosis-test--db-file)))
    (should (string-search message (error-message-string
                                    (should-error (funcall action) :type type))))
    (should (equal before (gnosis-test-safety-snapshot gnosis-test--db-file)))))

(defun gnosis-test-storage--full (event action)
  "Require ACTION to change nothing when the disk is full at SQL EVENT."
  (sqlite-execute gnosis-db (format "CREATE TRIGGER disk_full BEFORE %s
    BEGIN SELECT RAISE(ABORT, 'disk full'); END" event))
  (gnosis-test-storage--refuses "disk full" 'sqlite-error action)
  (sqlite-execute gnosis-db "DROP TRIGGER disk_full"))

;;; Migrations

(ert-deftest gnosis-storage-damage-found-after-migration-keeps-the-old-database ()
  (gnosis-test-with-old-db
    (gnosis-fixture-create-v9)
    (gnosis-db--migrate-v10)
    (gnosis-db--migrate-v11)
    (gnosis-fixture-add-basic 101 "Question")
    (gnosis-update 'themata '(= type "agent-eval") '(= id 101))
    (gnosis-update 'themata '(= rubric "Names both causes") '(= id 101))
    (let ((gnosis-db--failed-integrity (make-hash-table :test #'equal))
          (select (symbol-function 'sqlite-select)))
      (cl-letf (((symbol-function 'sqlite-select)
                 (lambda (db sql &rest args)
                   (if (and (equal sql "PRAGMA quick_check")
                            (= gnosis-db-version (gnosis--db-version)))
                       '(("row 1 missing from index"))
                     (apply select db sql args)))))
        (gnosis-test-storage--refuses "integrity check failed" 'error #'gnosis-db-init))
      (gnosis-db-init)
      (should (= gnosis-db-version (gnosis--db-version)))
      (should (equal "Names both causes" (gnosis-get 'rubric 'themata '(= id 101)))))))

;;; Reviews

(defun gnosis-test-storage--review (event time)
  "Accept a successful review of card 101 as EVENT, TIME seconds in."
  (gnosis-scheduler-accept-review (make-string 64 event) 101 'success
                                  (* time 1000000) 20260913))

(ert-deftest gnosis-storage-undo-takes-back-only-the-latest-review ()
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Question" "a" nil nil 101)
    (gnosis-test-storage--review ?a 10)
    (let ((first (gnosis-select '* 'scheduler-state)))
      (gnosis-test-storage--review ?b 20)
      (cl-flet ((undo (correction event)
                  (gnosis-scheduler-void-review (make-string 64 correction)
                                                (make-string 64 event))))
        (gnosis-test-storage--refuses "Only the latest" 'user-error (lambda () (undo ?c ?a)))
        (gnosis-test-storage--full "INSERT ON scheduler_state" (lambda () (undo ?c ?b)))
        (undo ?c ?b)
        (should (equal first (gnosis-select '* 'scheduler-state)))
        ;; The undone answer arrives again, then the clock steps back.
        (gnosis-test-storage--refuses "was voided" 'error
                                      (lambda () (gnosis-test-storage--review ?b 20)))
        (gnosis-test-storage--refuses "precedes retained history" 'error
                                      (lambda () (gnosis-test-storage--review ?d 15)))))))

(ert-deftest gnosis-storage-practice-answer-is-kept-once-as-first-given ()
  (gnosis-test-with-db
    (gnosis-test-content--add "basic")
    (with-temp-buffer
      (gnosis-mode)
      (gnosis-test-content--state 'practice)
      (pcase-let* ((`(,ok . ,first) (gnosis-test-content--answer "basic" nil "old"))
                   (`(,also-ok . ,other) (gnosis-test-content--answer "basic" nil "Old"))
                   ;; The same attempt sent again with another accepted spelling.
                   (again (plist-put (copy-sequence first) :encounter (plist-get other :encounter))))
        (should (and ok also-ok))
        (gnosis-study-accept-practice first)
        (gnosis-test-storage--refuses "Practice identity conflict" 'error
                                      (lambda () (gnosis-study-accept-practice again)))
        (gnosis-study-accept-practice first)
        (should (equal '((:kind "text" :text "old"))
                       (mapcar (lambda (data) (plist-get data :response))
                               (gnosis-select 'data 'practice-encounters nil t))))))))

;;; Exam plans

(ert-deftest gnosis-storage-exam-and-its-topics-are-saved-together ()
  (gnosis-test-with-db
    (gnosis-exam-save "Anatomy" 20261030 '(("heart")) 0.9 nil '("node-1"))
    (gnosis-test-storage--full
     "INSERT ON exam_nodes"
     (lambda () (gnosis-exam-save "Anatomy" 20261130 '(("lung")) 0.9 nil '("node-2"))))
    (gnosis-test-storage--full
     "INSERT ON exam_nodes"
     (lambda () (gnosis-exam-set-nodes '("node-2") (car (gnosis-exam-list)))))
    (gnosis-exam-set-nodes '("node-2") (car (gnosis-exam-list)))
    (should (equal '("node-2") (plist-get (car (gnosis-exam-list)) :nodes)))))

;;; Import

(ert-deftest gnosis-storage-imported-card-keeps-aliases-and-explanation-links ()
  (gnosis-test-with-db
    (let ((file (expand-file-name "export.db" gnosis-dir)))
      (gnosis-test--add-basic-thema "Question" "a" nil "See [[id:heart][Heart]]." 101)
      (gnosis-update 'themata '(= accepted-aliases ("alpha")) '(= id 101))
      (gnosis-export-db file)
      (gnosis--delete 'themata '(= id 101))
      (gnosis-import--apply-changes file '(101) nil (gnosis-import--file-sha256 file))
      (should (equal '(("alpha")) (gnosis-select 'accepted-aliases 'themata nil t)))
      (should (equal '((101 "heart")) (gnosis-select '* 'thema-links))))))

(ert-deftest gnosis-storage-image-rewritten-while-copied-is-not-imported ()
  (gnosis-test-with-db
    (let* ((file (expand-file-name "heart.png" gnosis-dir))
           (copy (symbol-function 'copy-file)))
      (write-region "whole image" nil file nil 'silent)
      (cl-letf (((symbol-function 'copy-file)
                 (lambda (from &rest args)
                   (when (equal from file) (write-region "half" nil from nil 'silent))
                   (apply copy from args))))
        (should (equal '(user-error "Asset changed during import")
                       (should-error (gnosis-assets-import gnosis-dir '("heart.png"))))))
      (should-not (directory-files (gnosis-assets-root) nil
                                   directory-files-no-dot-files-regexp)))))

(provide 'gnosis-test-storage-guards)
;;; gnosis-test-storage-guards.el ends here
