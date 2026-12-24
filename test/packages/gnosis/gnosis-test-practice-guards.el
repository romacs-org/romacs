;;; gnosis-test-practice-guards.el --- Batches and weak cards stay true -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; A batch is not half ended or undone under its open question, and undone,
;; discarded and suspended answers do not make a card weak.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-review-test-support)
(require 'gnosis-agent)
(require 'gnosis-headless)
(require 'gnosis-weak)

(defmacro gnosis-test-practice--with-cards (&rest body)
  "Run BODY with cards 101 to 103 of topic \"heart\", each answered \"a\"."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let ((gnosis-review-buffer-name (generate-new-buffer-name "*Gnosis Practice Test*"))
           (gnosis-headless--sessions (make-hash-table :test #'equal))
           (gnosis-review--running nil) (gnosis-agent--launches nil)
           (gnosis-monkeytype-enable nil) (gnosis-center-content nil)
           (gnosis-review-feedback-menu-style 'on-demand) (register-alist nil))
       (gnosis--insert-into 'nodes '(["heart" "heart.org" "Heart" "0" nil nil nil]))
       (dolist (id '(101 102 103))
         (gnosis-test--add-basic-thema (format "Question %d" id) "a" nil nil id)
         (gnosis--insert-into 'thema-links `([,id "heart"])))
       (save-window-excursion
         (unwind-protect
             (cl-letf (((symbol-function 'run-with-timer) #'ignore)) ,@body)
           (gnosis-test-practice--kill-views))))))

(defun gnosis-test-practice--kill-views ()
  "Kill this test's review buffer and the summaries of its database."
  (dolist (buffer (buffer-list))
    (when (or (equal gnosis-review-buffer-name (buffer-name buffer))
              (eq gnosis-db (car-safe (buffer-local-value 'gnosis-review--summary-target buffer))))
      (kill-buffer buffer))))

(defun gnosis-test-practice--refuses (type message action)
  "Require ACTION to signal TYPE with MESSAGE and leave batch and answers alone."
  (let ((before (gnosis-test-content--evidence)))
    (should (string-search message (error-message-string
                                    (should-error (funcall action) :type type))))
    (should (equal before (gnosis-test-content--evidence)))))

(ert-deftest gnosis-practice-discard-that-fails-keeps-the-batch-open ()
  (gnosis-test-practice--with-cards
    (gnosis-agent-start-practice :thema-ids '(101 102) :limit 2)
    (sqlite-execute gnosis-db "CREATE TRIGGER disk_full BEFORE DELETE ON study_session
                               BEGIN SELECT RAISE(ABORT, 'disk full'); END")
    (cl-letf (((symbol-function 'y-or-n-p) #'always))
      (gnosis-test-practice--refuses 'sqlite-error "disk full" #'gnosis-review-discard))))

(ert-deftest gnosis-practice-undo-waits-for-the-open-question ()
  (gnosis-test-practice--with-cards
    (gnosis-agent-start-practice :thema-ids '(101 102) :limit 2)
    (let ((read-answer
           (lambda (&rest _)
             (when (gnosis-select '* 'practice-events)
               (gnosis-test-practice--refuses 'user-error "Quit the active review before undo"
                                              #'gnosis-review-undo))
             "a")))
      (gnosis-test-drive nil '("n" "n")
                         (lambda ()
                           (cl-letf (((symbol-function 'gnosis--read-string-with-input-method)
                                      read-answer))
                             (gnosis-review-resume)))))
    (should (equal '((101 3) (102 3))
                   (sqlite-select gnosis-db "SELECT thema_id, rating FROM practice_events
                                             ORDER BY thema_id")))))

(ert-deftest gnosis-practice-scheduled-review-is-not-given-as-practice ()
  (gnosis-test-practice--with-cards
    (gnosis-agent-start-review-groups :thema-groups '((101)) :limit 1)
    (should-not (gnosis-agent-current-practice))
    (let ((session (plist-get (gnosis-agent-start-practice :thema-ids '(102) :limit 1)
                              :session-id)))
      (should (equal session (plist-get (gnosis-agent-current-practice) :session-id))))))

(ert-deftest gnosis-practice-undone-discarded-and-suspended-answers-do-not-count ()
  (gnosis-test-practice--with-cards
    (cl-flet ((wrong (id)
                (let ((turn (gnosis-headless-start :thema-ids (list id))))
                  (should (equal "pending" (plist-get (gnosis-headless-answer
                                                       (plist-get turn :token) "wrong")
                                                      :status)))
                  turn))
              (weak () (gnosis-headless--select nil nil t nil nil))
              (practised () (plist-get (car (gnosis-topic-mastery-nodes '("heart"))) :practised)))
      (gnosis-headless-accept (plist-get (wrong 101) :token))
      (should (equal '(101) (weak)))
      (should (= 1 (practised)))
      (gnosis-review-undo)
      (gnosis-headless-end (plist-get (gnosis-agent-current-practice) :session-id) :cancel t)
      ;; Stopping with an unconfirmed answer drops it when asked to.
      (gnosis-headless-end (plist-get (wrong 102) :session-id) :cancel t :discard-pending t)
      (should-not (weak))
      (should (= 0 (practised)))
      ;; A suspended card is no weak spot of its topic, however often missed.
      (gnosis-scheduler-accept-review (make-string 64 ?a) 103 'failure 1000000 20260901)
      (should (gnosis-weak-nodes '("heart") 0.0))
      (gnosis-update 'scheduler-state '(= suspended 1) '(= thema-id 103))
      (should-not (gnosis-weak-nodes '("heart") 0.0)))))

(provide 'gnosis-test-practice-guards)
;;; gnosis-test-practice-guards.el ends here
