;;; gnosis-test-scheduler-storage.el --- Scheduler storage tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>
;; Keywords: extensions
;; URL: https://git.thanosapollo.org/gnosis
;; Version: 0.0.1

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Verify the SQLite authority used by the FSRS scheduler.

;;; Code:

(require 'ert)
(require 'gnosis)
(require 'gnosis-fsrs)

(defmacro gnosis-test-scheduler--with-fresh-db (&rest body)
  "Run BODY against a freshly initialized temporary Gnosis database."
  (declare (indent 0) (debug t))
  `(let* ((dir (make-temp-file "gnosis-scheduler-" t))
          (gnosis-dir (file-name-as-directory dir))
          (gnosis-db nil)
          (gnosis-testing t))
     (unwind-protect
         (progn (gnosis--ensure-db) ,@body)
       (when gnosis-db (gnosis-sqlite-close gnosis-db))
       (delete-directory dir t))))

(ert-deftest gnosis-test-scheduler-config-is-immutable ()
  "Reject replacement, update, and deletion of scheduler configuration."
  (gnosis-test-scheduler--with-fresh-db
    (should-error
     (gnosis-sqlite-execute
      gnosis-db
      "INSERT OR REPLACE INTO scheduler_config
         SELECT * FROM scheduler_config WHERE id = 1"))
    (should-error
     (gnosis-sqlite-execute
      gnosis-db "UPDATE scheduler_config SET desired_retention = 0.8"))
    (should-error
     (gnosis-sqlite-execute gnosis-db "DELETE FROM scheduler_config"))
    (should (= 1 (caar (gnosis-sqlite-select
                        gnosis-db "SELECT COUNT(*) FROM scheduler_config"))))))

(defun gnosis-test-scheduler--insert-event-fixture
    (db &optional rating elapsed config-id event-id thema-id review-day)
  "Insert one event into DB, optionally overriding fixture fields."
  (gnosis-sqlite-execute
   db
   "INSERT INTO review_events
      (event_id, thema_id, config_id, reviewed_at_us, review_day,
       rating, elapsed_days, prior_stability, prior_difficulty,
       stability, difficulty, raw_interval_days, calendar_interval_days,
       due_day, reps_before, reps_after, lapses_before, lapses_after, new_p)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
   (list (or event-id "event-1") (or thema-id 1) (or config-id 1)
         1000000 (or review-day 20260830)
         (or rating 3) (or elapsed 0)
         nil nil 2.3065 2.118104 2.3065 2 20260901 0 1 0 0 1)))

(ert-deftest gnosis-test-review-events-reject-direct-mutation ()
  "Reject direct update and deletion of immutable event evidence."
  (gnosis-test-scheduler--with-fresh-db
    (gnosis-sqlite-execute
     gnosis-db "INSERT INTO themata (id, type, keimenon, hypothesis, answer, source_guid) VALUES (?, ?, ?, ?, ?, ?)"
     '(1 "basic" "Question" ("") ("Answer") nil))
    (gnosis-sqlite-execute
     gnosis-db "INSERT INTO scheduler_baseline VALUES (?, ?, ?, ?)"
     '(1 20260830 0 0))
    (gnosis-test-scheduler--insert-event-fixture gnosis-db)
    (should-error
     (gnosis-sqlite-execute
      gnosis-db "UPDATE scheduler_baseline SET due_day = ? WHERE thema_id = ?"
      '(20260831 1)))
    (should-error
     (gnosis-sqlite-execute
      gnosis-db
      "INSERT OR REPLACE INTO scheduler_baseline
         SELECT thema_id, due_day + 1, reps, lapses
           FROM scheduler_baseline WHERE thema_id = ?"
      '(1)))
    (should-error
     (gnosis-sqlite-execute
      gnosis-db
      "INSERT OR REPLACE INTO review_events
         SELECT * FROM review_events WHERE event_id = ?"
      '("event-1")))
    (should-error
     (gnosis-sqlite-execute
      gnosis-db "DELETE FROM scheduler_baseline WHERE thema_id = ?" '(1)))
    (should-error
     (gnosis-sqlite-execute
      gnosis-db "UPDATE review_events SET due_day = ? WHERE event_id = ?"
      '(20260902 "event-1")))
    (should-error
     (gnosis-sqlite-execute
      gnosis-db "DELETE FROM review_events WHERE event_id = ?" '("event-1")))
    (should (= 20260830
               (caar (gnosis-sqlite-select
                      gnosis-db "SELECT due_day FROM scheduler_baseline"))))
    (should (= 1 (caar (gnosis-sqlite-select
                        gnosis-db "SELECT COUNT(*) FROM review_events"))))))

(ert-deftest gnosis-test-review-events-delete-only-with-hard-thema-delete ()
  "Cascade event deletion only when its owning thema is hard deleted."
  (gnosis-test-scheduler--with-fresh-db
    (gnosis-sqlite-execute
     gnosis-db "INSERT INTO themata (id, type, keimenon, hypothesis, answer, source_guid) VALUES (?, ?, ?, ?, ?, ?)"
     '(1 "basic" "Question" ("") ("Answer") nil))
    (gnosis-sqlite-execute
     gnosis-db "INSERT INTO scheduler_baseline VALUES (?, ?, ?, ?)"
     '(1 20260830 0 0))
    (gnosis-test-scheduler--insert-event-fixture gnosis-db)
    (gnosis-sqlite-execute gnosis-db "DELETE FROM themata WHERE id = ?" '(1))
    (should (= 0 (caar (gnosis-sqlite-select
                        gnosis-db "SELECT COUNT(*) FROM review_events"))))))

(ert-deftest gnosis-test-review-activity-baseline-is-immutable ()
  "Reject replacement, update, and deletion of preserved activity."
  (gnosis-test-scheduler--with-fresh-db
    (gnosis-sqlite-execute
     gnosis-db "INSERT INTO review_activity_baseline VALUES (?, ?, ?)"
     '(20260830 10 2))
    (should-error
     (gnosis-sqlite-execute
      gnosis-db "INSERT OR REPLACE INTO review_activity_baseline VALUES (?, ?, ?)"
      '(20260830 11 3)))
    (should-error
     (gnosis-sqlite-execute
      gnosis-db "UPDATE review_activity_baseline SET reviewed_total = 11"))
    (should-error
     (gnosis-sqlite-execute gnosis-db "DELETE FROM review_activity_baseline"))
    (should
     (equal '((20260830 10 2))
            (gnosis-sqlite-select
             gnosis-db "SELECT * FROM review_activity_baseline")))))

(provide 'gnosis-test-scheduler-storage)
;;; gnosis-test-scheduler-storage.el ends here
