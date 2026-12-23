;;; gnosis-test-scheduler-config-batch.el --- Bulk initialization tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Verify bounded configuration reads without changing initialization facts.

;;; Code:

(require 'ert)
(require 'gnosis-scheduler)
(require 'gnosis-test-helpers)

(defun gnosis-test-scheduler-config-batch--content (rows)
  "Insert unscheduled themata for ROWS in the current test database."
  (dolist (row rows)
    (gnosis-sqlite-execute
     gnosis-db
     "INSERT INTO themata (id,type,keimenon,hypothesis,answer) VALUES (?,?,?,?,?)"
     (list (car row) "basic" "Question" '("") '("Answer")))))

(ert-deftest gnosis-test-scheduler-config-batch-projection-and-read-count ()
  "Read one current configuration for a multi-chunk batch; retain row facts."
  (gnosis-test-with-db
    (let* ((rows (cl-loop for id from 1 to 128
                          collect (list id (+ 20260901 (% id 20)) (% id 2))))
           (before (copy-tree rows))
           (config (gnosis-scheduler-set-retention 0.95))
           (reader (symbol-function 'gnosis-scheduler-active-config))
           (calls 0)
           ;; Seven state rows per chunk, regardless of the SQLite build.
           (gnosis-sqlite--max-vars 70))
      (gnosis-test-scheduler-config-batch--content rows)
      (cl-letf (((symbol-function 'gnosis-scheduler-active-config)
                 (lambda (&optional db)
                   (should (memq db gnosis-sqlite--transaction-dbs))
                   (cl-incf calls)
                   (funcall reader db))))
        (should-not (gnosis-scheduler-initialize-themata rows gnosis-db)))
      (should (equal before rows))
      (should
       (equal (mapcar (lambda (row) (list (car row) (cadr row) 0 0)) rows)
              (gnosis-sqlite-select
               gnosis-db "SELECT * FROM scheduler_baseline ORDER BY thema_id")))
      (should
       (equal (mapcar (lambda (row)
                        (list (car row) config nil nil nil nil (cadr row)
                              0 0 (nth 2 row)))
                      rows)
              (gnosis-sqlite-select
               gnosis-db "SELECT * FROM scheduler_state ORDER BY thema_id")))
      (should-not (gnosis-select '* 'review-events))
      (message "Bulk initialization: %d cards / %d active-config reads"
               (length rows) calls)
      (should (= calls 1))
      ;; A later call observes the newly selected configuration, not a cache.
      (let ((next (gnosis-scheduler-set-retention 0.8)))
        (gnosis-test-scheduler-config-batch--content '((129 20260921 1)))
        (should (= next (plist-get (gnosis-scheduler-initialize-thema
                                   129 20260921 1 gnosis-db)
                                  :config-id)))
        (should (= next (gnosis-get 'config-id 'scheduler-state
                                    '(= thema-id 129))))))))

(provide 'gnosis-test-scheduler-config-batch)
;;; gnosis-test-scheduler-config-batch.el ends here
