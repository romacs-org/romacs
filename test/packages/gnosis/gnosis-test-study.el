;;; gnosis-test-study.el --- Study workflow regressions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

(require 'ert)
(require 'gnosis-review)
(require 'gnosis-study)
(require 'gnosis-dashboard)
(require 'gnosis-export-import)
(require 'gnosis-test-helpers)
(require 'gnosis-test-schema-v8)

(defmacro gnosis-test-study (&rest body)
  "Run BODY with real writers and disposable buffers and database."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let ((buffers (buffer-list))
           (gnosis-review-buffer-name "*Gnosis Test Recall*")
           (gnosis-monkeytype-enable nil)
           (gnosis-center-content nil)
           (register-alist nil))
       (save-window-excursion
         (unwind-protect (progn ,@body)
           (dolist (buf (seq-difference (buffer-list) buffers))
             (when (buffer-live-p buf)
               (with-current-buffer buf (set-buffer-modified-p nil))
               (kill-buffer buf))))))))

(defun gnosis-test-study-rows (tables)
  "Return every row of TABLES."
  (mapcar (lambda (table)
            (gnosis-sqlite-select gnosis-db
              (format "SELECT * FROM %s ORDER BY 1" table)))
          tables))

(defun gnosis-test-study-snapshot ()
  "Snapshot every scheduling authority and activity row."
  (gnosis-test-study-rows
   '(scheduler_config scheduler_active scheduler_baseline scheduler_state
     review_events review_voids review_activity_baseline)))

(defun gnosis-test-study-all-evidence ()
  "Return schedules, accepted evidence, checkpoints and retained history."
  (cons (gnosis-test-study-snapshot)
        (gnosis-test-study-rows
         '(practice_events practice_voids study_session study_history))))

(defun gnosis-test-study-view-snapshot ()
  "Return content and all study evidence for collection command checks."
  (cons (gnosis-test-study-rows '(themata extras thema_tag thema_links nodes))
        (gnosis-test-study-all-evidence)))

(defun gnosis-test-study-node (id &optional title)
  "Insert node ID with TITLE into the disposable index."
  (gnosis--insert-into 'nodes `([,id "fixture.org" ,(or title "Same title") "1" nil nil nil])))

(defun gnosis-test-study-seasoned (&rest ids)
  "Give each of IDS a past of its own, so that a reset schedule shows."
  (cl-loop for id in ids for n from 2 do
           (gnosis-sqlite-execute
            gnosis-db "UPDATE scheduler_state SET stability = ?, difficulty = ?, reps = ?,
                       lapses = ?, last_reviewed_at_us = ?, last_review_day = ?
                       WHERE thema_id = ?"
            (list (+ n 0.5) (+ n 1.25) (+ n 5) n (* n 1000000) (gnosis--date-to-int (gnosis-date (- n))) id))))

(defun gnosis-test-study-state (ids mode)
  "Create a persisted session for IDS in MODE, returning its buffer."
  (let ((buf (gnosis-review--setup-buffer ids mode)))
    (with-current-buffer buf
      (setf (gnosis-review-state-persistent-p gnosis-review--state) t)
      (gnosis-review--save-session gnosis-review--state))
    buf))

(defun gnosis-test-study-summary (ids mode)
  "Accept the first of IDS in MODE and display its summary buffer."
  (with-current-buffer (gnosis-test-study-state ids mode)
    (let ((id (car ids)))
      (gnosis-review-result id t (gnosis-review-algorithm id t)))
    (gnosis-review--show-summary gnosis-review--state)
    (current-buffer)))

(defun gnosis-test-study-checkpoint ()
  "Return the stored session data."
  (gnosis-get 'data 'study-session '(= id 1)))

(defun gnosis-test-study-reopen ()
  "Close and reopen the test database."
  (gnosis-sqlite-close gnosis-db)
  (setq gnosis-db (gnosis-sqlite-open gnosis-test--db-file))
  (gnosis-db-init))

(defun gnosis-test-study-typing (answers key function)
  "Call FUNCTION, typing ANSWERS in turn and pressing KEY at each grade menu.
KEY may be a function returning the key.  An extra text prompt fails."
  (cl-letf (((symbol-function 'gnosis--read-string-with-input-method)
             (lambda (&rest _) (or (pop answers) (ert-fail "Unexpected question"))))
            ((symbol-function 'gnosis-review--read-action)
             (lambda (&rest _) (if (functionp key) (funcall key) key))))
    (prog1 (funcall function) (should-not answers))))

(defun gnosis-test-study-refused (command name &optional condition)
  "Require COMMAND, called NAME, to signal and leave its buffer alone.
CONDITION defaults to `user-error'."
  (ert-info (name :prefix "Refused: ")
    (let ((state (lambda ()
                   (list (current-buffer) (buffer-string) buffer-file-name
                         (buffer-modified-p) (point) header-line-format major-mode)))
          before)
      (setq before (funcall state))
      (should-error (call-interactively command) :type (or condition 'user-error))
      (should (equal before (funcall state))))))

(defun gnosis-test-study-quit (function)
  "Require FUNCTION to end in a quit."
  (should (eq 'quit (condition-case nil (funcall function) (quit 'quit)))))

;;; Selection and launch

(ert-deftest gnosis-study-topic-labels-hide-ids-and-preserve-identity ()
  (gnosis-test-study
    (gnosis-test-study-node "unique-id" "Καρδιολογία")
    (gnosis-test-study-node "first-id" "Same title")
    (gnosis-test-study-node "second-id" "Same title")
    (gnosis-test-study-node "literal-id" "Same title — fixture.org")
    (let ((candidates (gnosis-study-topic-candidates)))
      (should (equal "unique-id" (cdr (assoc "Καρδιολογία" candidates))))
      (should (equal "literal-id" (cdr (assoc "Same title — fixture.org" candidates))))
      (should (= 4 (length (delete-dups (mapcar #'car candidates)))))
      (should-not (seq-some (lambda (row) (string-match-p "id:" (car row))) candidates))
      (should (equal (list (rassoc "first-id" candidates))
                     (gnosis-study-topic-candidates '("first-id")))))
    (cl-letf (((symbol-function 'completing-read-multiple)
               (lambda (_ candidates &rest _)
                 (list (car (rassoc "second-id" candidates))
                       (car (rassoc "unique-id" candidates))))))
      (should (equal '("second-id" "unique-id") (gnosis-study-read-topics))))))

(ert-deftest gnosis-study-depth-prompts-default ()
  "With a prefix, RET follows links only where the prompt offers to."
  (pcase-dolist (`(,command . ,expected) '((gnosis-practice-topic 101) (gnosis-review-due-topic 101)
                                           (gnosis-review-topic 101 102)))
    (ert-info ((format "%s" command))
      (gnosis-test-study
        (cl-loop for (node . id) in '(("start" . 101) ("ahead" . 102) ("behind" . 103)) do
                 (gnosis-test-study-node node node)
                 (gnosis-test--add-basic-thema node "A" nil nil id)
                 (gnosis--insert-into 'thema-links `([,id ,node])))
        (gnosis--insert-into 'node-links '(["start" "ahead"] ["behind" "start"]))
        (let ((current-prefix-arg '(4)) launched)
          (cl-letf (((symbol-function 'read-number) (lambda (_ default &rest _) default))
                    ((symbol-function 'gnosis-study-read-topics) (lambda (&rest _) '("start")))
                    ((symbol-function 'gnosis-review--select-topic) (lambda (&rest _) "start"))
                    ((symbol-function 'y-or-n-p) #'always)
                    ((symbol-function 'gnosis-review-loop) (lambda (ids &rest _) (setq launched ids))))
            (call-interactively command))
          (should (equal expected (sort (copy-sequence launched) #'<))))))))

(ert-deftest gnosis-study-preview-counts-and-declining-writes-nothing ()
  (gnosis-test-study
    (gnosis-test-study-node "one")
    (let ((new (gnosis-test--add-basic-thema "New" "A"))
          (future (gnosis-test--add-basic-thema "Future" "A"))
          (suspended (gnosis-test--add-basic-thema "Suspended" "A" nil nil nil 1))
          prompt)
      (gnosis-update 'scheduler-state
                     `(= due-day ,(gnosis--date-to-int (gnosis-date 3))) `(= thema-id ,future))
      (gnosis--insert-into 'thema-links
                           `([,new "one"] [,future "one"] [,suspended "one"]))
      (should (equal '(:total 3 :eligible 2 :suspended 1 :new 2 :due 1 :not-due 1)
                     (gnosis-study-composition (list new future suspended new))))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (s) (setq prompt s) nil)))
        (gnosis-practice-topic '("one") 1 2))
      (should (string-match-p (rx "Same title — 2 themata (2 new, 1 not due)") prompt))
      (should (string-match-p "Link depth: 1 forward, 2 backward" prompt))
      (gnosis-practice-topic '("missing"))
      (should-error (gnosis-study-topic-ids '("one") nil -1))
      (should-not (gnosis-select '* 'practice-events))
      (should-not (gnosis-select '* 'study-session)))))

(ert-deftest gnosis-study-native-subtree-membership ()
  (gnosis-test-study
    (with-temp-buffer
      (org-mode)
      (insert "* Parent\n:PROPERTIES:\n:ID: root\n:END:\n** Child\n:PROPERTIES:\n:ID: child\n:END:\n*** ID-less\nProse\n* Outside\n:PROPERTIES:\n:ID: outside\n:END:\n")
      (goto-char (point-min))
      (search-forward "** Child")
      (let (selected)
        (cl-letf (((symbol-function 'gnosis-study--start)
                   (lambda (ids mode &rest _) (push (cons mode ids) selected))))
          (gnosis-study-subtree)
          (gnosis-study-subtree t))
        (should (equal '((due "child") (practice "child")) selected))))))

;;; Batches, grades and undo

(ert-deftest gnosis-study-real-practice-finite-tail-and-no-rescheduling ()
  (gnosis-test-study
    (let* ((a (gnosis-test--add-basic-thema "Q1" "A1"))
           (b (gnosis-test--add-basic-thema "Q2" "A2"))
           (before (progn (gnosis-test-study-seasoned a b) (gnosis-test-study-snapshot)))
           (calls 0)
           (state (gnosis-test-study-typing
                   '("wrong" "A2" "wrong") ?n
                   (lambda ()
                     (gnosis-review-loop
                      (lambda () (cl-incf calls) (list a b a)) 'practice)))))
      (should (= 1 calls))
      (should (equal before (gnosis-test-study-snapshot)))
      (should (equal `((,a 1) (,b 2) (,a 3))
                     (gnosis-select '[thema-id attempt] 'practice-events)))
      (should (equal '(:selected 2 :unique 2 :attempts 3 :first-success 1 :first-failure 1
                       :retry-success 0 :retry-failure 1 :needs-work 1 :excluded 0 :unattempted 0)
                     (gnosis-review-summary state)))
      (let ((gnosis-sqlite--max-vars 1)) ; a query for each card
        (setf (gnosis-review-state-policy state)
              (gnosis-review-practice-policy '(:max-attempts-per-thema 2)))
        (should (equal '(:target-reached 1 :attempt-limit 1 :unfinished 0 :excluded 0)
                       (gnosis-review-policy-summary state))))
      (should-not (gnosis-review-state-remaining (gnosis-review--read-session))))))

(ert-deftest gnosis-study-self-grade-reveals-on-request-and-overrides ()
  (dolist (row '((practice ?y 1) (practice ?n 3) (due ?y 1) (due ?n 3)))
    (ert-info ((format "%S" row))
      (gnosis-test-study
        (pcase-let*
            ((`(,mode ,grade ,rating) row)
             (id (gnosis-test--add-basic-thema "Explain mechanism" "Secret checklist"
                                               nil "Secret explanation"))
             (gnosis-review-basic-input 'self-grade)
             (before (gnosis-test-study-snapshot))
             (source (generate-new-buffer "*secret source*"))
             (keys (list ?\s grade ?o ?q)) (asked nil))
          (switch-to-buffer source)
          (delete-other-windows)
          (split-window-right)
          (cl-letf (((symbol-function 'gnosis-review--read-action) (lambda (&rest _) (pop keys)))
                    ((symbol-function 'read-char-choice)
                     (lambda (&rest _)
                       (should-not (get-buffer-window source))
                       (push (seq-filter (lambda (secret) (string-search secret (buffer-string)))
                                         '("Secret checklist" "Secret explanation"))
                             asked)
                       (pop keys))))
            (gnosis-review-loop (list id) mode))
          (should (equal '(("Secret checklist" "Secret explanation") nil) asked))
          (should (= 1 (gnosis-review-state-reviewed (gnosis-review--read-session))))
          (if (eq mode 'due)
              (should (equal (list rating) (gnosis-select 'rating 'review-events nil t)))
            (should (equal before (gnosis-test-study-snapshot)))
            (should (equal (list rating) (gnosis-select 'rating 'practice-events nil t)))))))))

(ert-deftest gnosis-study-cancel-before-and-after-reveal-writes-no-grade ()
  (dolist (reveal '(nil t))
    (gnosis-test-study
      (let ((id (gnosis-test--add-basic-thema "Q" "Answer"))
            (gnosis-review-basic-input 'self-grade)
            (before (gnosis-test-study-snapshot)))
        (cl-letf (((symbol-function 'read-char-choice)
                   (lambda (&rest _)
                     (if reveal (progn (setq reveal nil) ?\s) (signal 'quit nil)))))
          (gnosis-test-study-quit (lambda () (gnosis-review-loop (list id) 'practice))))
        (should (equal before (gnosis-test-study-snapshot)))
        (should-not (gnosis-select '* 'practice-events))
        (should (equal (list id)
                       (gnosis-review-state-remaining (gnosis-review--read-session))))))))

(ert-deftest gnosis-study-mid-session-removal-and-new-authoring ()
  (gnosis-test-study
    (let* ((a (gnosis-test--add-basic-thema "A" "a"))
           (b (gnosis-test--add-basic-thema "B" "b"))
           (c (gnosis-test--add-basic-thema "C" "c"))
           (state (gnosis-test-study-typing
                   '("a") (lambda ()
                            (gnosis--delete 'themata `(= id ,b))
                            (gnosis-toggle-suspend-themata (list c) 1 t)
                            (gnosis-test--add-basic-thema "New mid-batch" "d")
                            ?n)
                   (lambda () (gnosis-review-loop (list a b c) 'practice))))
           (summary (gnosis-review-summary state)))
      (should (= 1 (plist-get summary :unique)))
      (should (= 2 (plist-get summary :excluded)))
      (should (= 2 (plist-get summary :unattempted)))
      (should (equal (list a) (gnosis-select 'thema-id 'practice-events nil t))))))

(ert-deftest gnosis-study-suspended-retry-is-skipped-not-unattempted ()
  (gnosis-test-study
    (let* ((id (gnosis-test--add-basic-thema "Q" "A"))
           (state (gnosis-test-study-typing
                   '("wrong") ?q (lambda () (gnosis-review-loop (list id) 'practice)))))
      (should (equal (list id) (gnosis-review-state-remaining state)))
      (gnosis-toggle-suspend-themata (list id) 1 t)
      (gnosis-test-study-typing nil ?q #'gnosis-review-resume)
      (setq state (gnosis-review--read-session))
      (should (equal '(:selected 1 :unique 1 :attempts 1 :first-success 0 :first-failure 1
                       :retry-success 0 :retry-failure 0 :needs-work 1 :excluded 1 :unattempted 0)
                     (gnosis-review-summary state)))
      (gnosis-review--show-summary state)
      (should (string-match-p "Unattempted: 0\nSkipped items (including retries): 1\n"
                              (buffer-string))))))

(ert-deftest gnosis-study-grade-checkpoint-atomic-failure-retry-and-reopen ()
  (dolist (mode '(due practice))
    (gnosis-test-study
      (let ((id (gnosis-test--add-basic-thema "Q" "A")))
        (with-current-buffer (gnosis-test-study-state (list id) mode)
          (let ((pending (gnosis-review-algorithm id t))
                (before (gnosis-test-study-all-evidence))
                (real (symbol-function 'gnosis-review--write-result)) (calls 0))
            (cl-letf (((symbol-function 'gnosis-review--save-session)
                       (lambda (_) (error "Injected checkpoint failure"))))
              (should-error (gnosis-review-result id t pending)))
            (should (equal before (gnosis-test-study-all-evidence)))
            (cl-letf (((symbol-function 'gnosis-review--write-result)
                       (lambda (&rest args)
                         (if (= 1 (cl-incf calls)) (error "Transient write failure")
                           (apply real args))))
                      ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
              (gnosis-review--accept id t pending))
            (should (= calls 2))
            (gnosis-review-result id t pending)
            (should (= 1 (gnosis-review-state-reviewed gnosis-review--state)))
            (gnosis-test-study-reopen)
            (should-not (gnosis-review-state-remaining (gnosis-review--read-session)))
            (should (= 1 (gnosis-review-state-reviewed (gnosis-review--read-session))))))))))

(ert-deftest gnosis-study-undo-preserves-evidence-and-reanswers ()
  (dolist (mode '(practice due))
    (gnosis-test-study
      (let* ((id (gnosis-test--add-basic-thema "Q" "A"))
             (before (gnosis-test-study-snapshot)))
        (with-current-buffer (gnosis-test-study-state (list id) mode)
          (let ((pending (gnosis-review-algorithm id nil)) event correction)
            (gnosis-review-result id nil pending)
            (let ((slot (gnosis-review-state-undo gnosis-review--state)))
              (setq event (plist-get slot :event-id) correction (plist-get slot :correction-id)))
            (gnosis-toggle-suspend-themata (list id) 1 t)
            (setq gnosis-review--state (gnosis-review-undo event correction))
            (gnosis-review-undo event correction)
            (should (gnosis-suspended-p id))
            (should (= 0 (gnosis-review-state-reviewed gnosis-review--state)))
            (should-error (gnosis-review-result id nil pending))
            (should-not (equal event (gnosis-review-state-event-id gnosis-review--state)))
            (gnosis-toggle-suspend-themata (list id) 0 t)
            (gnosis-review-result id t (gnosis-review-algorithm id t))
            (should (= 1 (gnosis-review-state-reviewed gnosis-review--state)))
            (if (eq mode 'practice)
                (should (equal before (gnosis-test-study-snapshot)))
              (should (= 1 (gnosis-get 'reps 'scheduler-state `(= thema-id ,id))))
              (should (= 2 (length (gnosis-select '* 'review-events))))
              (should (= 1 (plist-get (gnosis-scheduler-replay-thema id 0) :reps))))))))))

(ert-deftest gnosis-study-undo-stale-and-checkpoint-failure ()
  (gnosis-test-study
    (let ((id (gnosis-test--add-basic-thema "Q" "A")))
      (with-current-buffer (gnosis-test-study-state (list id) 'due)
        (gnosis-review-result id t (gnosis-review-algorithm id t))
        (let ((slot (gnosis-review-state-undo gnosis-review--state))
              (before (gnosis-test-study-all-evidence)))
          (cl-letf (((symbol-function 'gnosis-review--save-session)
                     (lambda (_) (error "Undo checkpoint failed"))))
            (should-error (gnosis-review-undo)))
          (should (equal before (gnosis-test-study-all-evidence)))
          (should-error (gnosis-review-undo (gnosis-scheduler-event-id)
                                            (plist-get slot :correction-id))
                        :type 'user-error)
          (gnosis-scheduler-accept-review (gnosis-scheduler-event-id) id 'success
                                          (car (time-convert nil 1000000)) (gnosis--today-int))
          (should-error (gnosis-review-undo))
          (should-not (gnosis-select '* 'review-voids)))))))

(ert-deftest gnosis-study-undo-survives-failed-summary ()
  (gnosis-test-study
    (let* ((id (gnosis-test--add-basic-thema "Q" "A"))
           (_ (gnosis-test-study-summary (list id) 'due))
           (slot (gnosis-review-state-undo (gnosis-review--read-session)))
           (event (plist-get slot :event-id))
           (correction (plist-get slot :correction-id)))
      (cl-letf (((symbol-function 'gnosis-review--show-summary)
                 (lambda (_) (error "Summary failed after correction commit"))))
        (should-error (gnosis-review-undo event correction)))
      (let ((stored (gnosis-test-study-checkpoint))
            (restored (gnosis-review-undo event correction)))
        (should (equal stored (gnosis-review--state-data restored)))
        (should (= 0 (gnosis-review-state-reviewed restored)))
        (should (equal (list id) (gnosis-review-state-remaining restored)))
        (with-current-buffer (window-buffer (selected-window))
          (should (string-match-p "Accepted attempts: 0" (buffer-string))))))))

(ert-deftest gnosis-study-post-commit-projection-failure-retry ()
  (dolist (mode '(due practice))
    (gnosis-test-study
      (let ((id (gnosis-test--add-basic-thema "Q" "A")))
        (with-current-buffer (gnosis-test-study-state (list id) mode)
          (let ((pending (gnosis-review-algorithm id nil))
                (read-session (symbol-function 'gnosis-review--read-session))
                (calls 0) saved)
            (cl-letf (((symbol-function 'gnosis-review--read-session)
                       (lambda ()
                         (if (= (cl-incf calls) 2) (error "Reply lost after commit")
                           (funcall read-session)))))
              (should-error (gnosis-review-result id nil pending)))
            (should (= 0 (gnosis-review-state-reviewed gnosis-review--state)))
            (setq saved (gnosis-test-study-checkpoint))
            (should (= 1 (plist-get saved :reviewed)))
            ;; A retained retry ignores later configuration changes.
            (gnosis-scheduler-set-retention 0.95)
            (gnosis-review-result id nil pending)
            (should (equal saved (gnosis-test-study-checkpoint)))
            (should (equal saved (gnosis-review--state-data gnosis-review--state)))
            (should (equal (list id) (gnosis-review-state-remaining gnosis-review--state)))
            (should (= 1 (length (gnosis-select '* (if (eq mode 'due) 'review-events
                                                     'practice-events)))))))))))

(ert-deftest gnosis-study-stale-skip-preserves-authoritative-session ()
  (gnosis-test-study
    (let* ((id (gnosis-test--add-basic-thema "Q" "A"))
           (buf (gnosis-test-study-state (list id) 'due))
           (stale (gnosis-review--read-session)))
      ;; Still eligible: skipping it would lose the question.
      (should-error (gnosis-review--skip stale id) :type 'user-error)
      (with-current-buffer buf (gnosis-review-result id nil (gnosis-review-algorithm id nil)))
      (gnosis-toggle-suspend-themata (list id) 1 t)
      (let ((saved (gnosis-test-study-checkpoint)))
        (should-error (gnosis-review-session stale))
        (should-error (gnosis-review--skip stale id))
        (should (equal saved (gnosis-test-study-checkpoint)))))))

(ert-deftest gnosis-study-preview-invalidated-by-review-void ()
  (gnosis-test-study
    (let ((id (gnosis-test--add-basic-thema "Q" "A"))
          (event (gnosis-scheduler-event-id)))
      (gnosis-scheduler-accept-review event id 'success 1 20260901)
      (with-current-buffer (gnosis-test-study-state (list id) 'due)
        (let ((pending (gnosis-review--pending-result id t nil 2 20260905)))
          (gnosis-scheduler-void-review (gnosis-scheduler-event-id) event)
          (let ((before (gnosis-test-study-all-evidence)))
            (should-error (gnosis-review-result id t pending))
            (should (equal before (gnosis-test-study-all-evidence)))))))))

(ert-deftest gnosis-study-practice-identity-conflict-and-write-rollback ()
  (gnosis-test-study
    (let ((id (gnosis-test--add-basic-thema "Q" "A")))
      (with-current-buffer (gnosis-test-study-state (list id) 'practice)
        (let ((pending (gnosis-review-algorithm id t))
              (execute (symbol-function 'gnosis-sqlite-execute))
              (before (gnosis-test-study-all-evidence)))
          (cl-letf (((symbol-function 'gnosis-sqlite-execute)
                     (lambda (db sql &optional values)
                       (prog1 (funcall execute db sql values)
                         (when (string-prefix-p "INSERT INTO practice_events" sql)
                           (error "Failure after event insertion"))))))
            (should-error (gnosis-review-result id t pending)))
          (should (equal before (gnosis-test-study-all-evidence)))
          (gnosis-review-result id t pending)
          (setq before (gnosis-test-study-all-evidence))
          (should-error (gnosis-study-accept-practice
                         (plist-put (copy-sequence pending) :outcome 'failure)))
          (should-error (gnosis-review-result id nil pending))
          (gnosis-study-void-practice "correction" (plist-get pending :event-id))
          (should-error (gnosis-study-accept-practice pending))
          (should (equal (car before) (gnosis-test-study-snapshot)))
          (should (= 1 (length (gnosis-select '* 'practice-events)))))))))

(ert-deftest gnosis-study-large-identities-in-checkpoint-and-evidence ()
  (gnosis-test-study
    (let ((id (gnosis-test--add-basic-thema "Q" "A" nil nil (1+ most-positive-fixnum))))
      (with-current-buffer (gnosis-test-study-state (list id) 'practice)
        (gnosis-review-result id nil (gnosis-review-algorithm id nil))
        (setq gnosis-review--state (gnosis-review--read-session))
        (let ((decoded (car (gnosis-review-state-remaining gnosis-review--state))))
          (should (equal id decoded))
          (should-not (eq id decoded))
          (gnosis-review-result decoded t (gnosis-review-algorithm decoded t))))
      (should (equal '(:selected 1 :unique 1 :attempts 2 :first-success 0 :first-failure 1
                       :retry-success 1 :retry-failure 0 :needs-work 0 :excluded 0 :unattempted 0)
                     (gnosis-review-summary (gnosis-review--read-session)))))))

(ert-deftest gnosis-study-saved-batch-keeps-every-field ()
  "Each part of a batch survives closing the database."
  (gnosis-test-study
    (let ((data `(:version 1 :session-id "batch" :mode practice :initial 5 :total 7 :reviewed 3
                  :remaining (42 43) :requeued (45) :outcomes ((45) (46 . t)) :skipped (44)
                  :event-id "next" :undo (:event-id "undone") :last-event "last"
                  :last-correction "voided" :basic-input self-grade
                  :policy ,(gnosis-review-practice-policy '(:max-attempts-per-thema 2))
                  :selected (42 43 44 45 46) :selection (:limit 9) :cancelled-p t
                  :launch-token "launch")))
      (gnosis-sqlite-with-transaction gnosis-db
        (gnosis-review--save-session
         (apply #'gnosis-review-state-create (cddr data))))
      (gnosis-test-study-reopen)
      (should (equal data (gnosis-get 'data 'study-session '(= id 1))))
      (should (equal data (gnosis-get 'data 'study-history '(= session-id "batch"))))
      (should (equal data (gnosis-review--state-data (gnosis-review--read-session)))))))

(ert-deftest gnosis-study-resume-freezes-membership-and-input-style ()
  (gnosis-test-study
    (let* ((id (gnosis-test--add-basic-thema "Q" "A"))
           (gnosis-review-basic-input 'self-grade)
           (state (buffer-local-value 'gnosis-review--state
                                      (gnosis-test-study-state (list id) 'practice))))
      (should-error (gnosis-review-loop (lambda () (user-error "Selection cancelled")) 'practice))
      (gnosis-test--add-basic-thema "New since pause" "B")
      (gnosis-test-study-reopen)
      (let ((gnosis-review-basic-input 'typed) (keys '(?\s ?y ?n)))
        (cl-letf (((symbol-function 'read-char-choice) (lambda (&rest _) (pop keys))))
          (gnosis-test-study-typing nil (lambda () (pop keys)) #'gnosis-review-resume))
        (should-not keys))
      (should (equal (gnosis-review-state-session-id state)
                     (gnosis-review-state-session-id (gnosis-review--read-session))))
      (should (equal (list id) (gnosis-select 'thema-id 'practice-events nil t)))
      (should-not (gnosis-review-state-remaining (gnosis-review--read-session))))))

(ert-deftest gnosis-study-replacement-and-discard-races ()
  (gnosis-test-study
    (let* ((id (gnosis-test--add-basic-thema "Q" "A")) saved
           (intrude (lambda (value)
                      (gnosis-test-study-state (list id) 'practice)
                      (setq saved (gnosis-test-study-checkpoint))
                      value)))
      (should-error (gnosis-review-loop (lambda () (funcall intrude (list id))) 'practice)
                    :type 'user-error)
      (should (equal saved (gnosis-test-study-checkpoint)))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (funcall intrude t))))
        (should-error (gnosis-review-discard) :type 'user-error))
      (should (equal saved (gnosis-test-study-checkpoint))))))

(ert-deftest gnosis-study-owned-buffer-boundaries ()
  (gnosis-test-study
    (let ((buf (get-buffer-create gnosis-review-buffer-name))
          (audit (get-buffer-create "*Gnosis History Evidence*")))
      (with-current-buffer buf (insert "Unrelated draft"))
      (with-current-buffer audit (insert "Unrelated history draft"))
      (should-error (gnosis-review--setup-buffer nil))
      (gnosis-study-history-audit)
      (should (equal "Unrelated draft" (with-current-buffer buf (buffer-string))))
      (should (equal "Unrelated history draft" (with-current-buffer audit (buffer-string)))))))

;;; Retention and stored evidence

(ert-deftest gnosis-study-retention-versioning-preview-race-and-replay ()
  (gnosis-test-study
    (let* ((id (gnosis-test--add-basic-thema "Q" "A"))
           (gnosis-review--state nil)
           (pending (gnosis-review-algorithm id t))
           (before (gnosis-test-study-snapshot))
           (grade (lambda () (gnosis-review-result id t (gnosis-review-algorithm id t)))))
      (dolist (invalid '(0 1 -1 2 "0.9" 0.0e+NaN 1.0e+INF))
        (ert-info ((format "%S" invalid))
          (should-error (gnosis-scheduler-set-retention invalid))))
      (should (equal before (gnosis-test-study-snapshot)))
      (let ((new (gnosis-scheduler-set-retention 0.95)))
        (should (= new (gnosis-scheduler-set-retention 0.95)))
        (should-error (gnosis-review-result id t pending))
        (should (= 0 (gnosis-get 'reps 'scheduler-state `(= thema-id ,id))))
        (funcall grade)
        (should (= new (gnosis-get 'config-id 'review-events `(= thema-id ,id))))
        (should (= new (gnosis-get 'config-id 'scheduler-state `(= thema-id ,id)))))
      (gnosis-scheduler-set-retention 0.8)
      (funcall grade)
      (should (= 2 (plist-get (gnosis-scheduler-replay-thema id 0) :reps)))
      (should (= (gnosis-scheduler-active-config)
                 (gnosis-get 'config-id 'scheduler-state
                             `(= thema-id ,(gnosis-test--add-basic-thema "New" "Answer")))))
      (gnosis-test-study-reopen)
      (should (= 0.8 (car (gnosis-scheduler--model-config
                           gnosis-db (gnosis-scheduler-active-config))))))))

(ert-deftest gnosis-study-retention-rollback-and-immutable-configs ()
  (gnosis-test-study
    (let ((before (gnosis-test-study-snapshot))
          (real (symbol-function 'gnosis-sqlite-execute)))
      (cl-letf (((symbol-function 'gnosis-sqlite-execute)
                 (lambda (db sql &optional values)
                   (if (string-prefix-p "UPDATE scheduler_active" sql)
                       (error "Active pointer failed")
                     (funcall real db sql values)))))
        (should-error (gnosis-scheduler-set-retention 0.95)))
      (should (equal before (gnosis-test-study-snapshot)))
      (gnosis-scheduler-set-retention 0.95)
      (should (equal (caar before) (car (gnosis-select '* 'scheduler-config)))))))

(ert-deftest gnosis-study-backup-keeps-evidence-content-export-does-not ()
  (gnosis-test-study
    (let ((id (gnosis-test--add-basic-thema "Q" "A" '("needs_work")))
          (backup (expand-file-name "full.db" gnosis-dir))
          (content (expand-file-name "content.gnosis" gnosis-dir)))
      (gnosis-test-study-summary (list id) 'practice)
      (gnosis-backup-db backup)
      (should-error (gnosis-backup-db backup))
      (let ((before (gnosis-test-study-view-snapshot))
            (gnosis-db (gnosis-sqlite-open backup)))
        (unwind-protect (should (equal before (gnosis-test-study-view-snapshot)))
          (gnosis-sqlite-close gnosis-db)))
      (gnosis-export-db content nil nil t)
      (let ((copy (gnosis-sqlite-open content)))
        (unwind-protect
            (progn
              (should-not (sqlite-select copy "SELECT name FROM sqlite_master WHERE name = 'practice_events'"))
              (should (equal '(("needs_work"))
                             (gnosis-sqlite-select copy "SELECT tag FROM thema_tag"))))
          (gnosis-sqlite-close copy)))
      ;; Import returns a cleared repair flag and touches no evidence.
      (gnosis-study-flag id t)
      (let ((before (gnosis-test-study-all-evidence)))
        (gnosis-import--apply-changes content nil (list id)
                                      (gnosis-import--file-sha256 content))
        (should (equal '("needs_work") (gnosis-get-tags-for-ids (list id))))
        (should (equal before (gnosis-test-study-all-evidence)))))))

(ert-deftest gnosis-study-evidence-tables-refuse-replacement ()
  "Reject INSERT OR REPLACE by alternate key, and delete evidence with its card."
  (dolist (migrated '(nil t))
    (gnosis-test-with-old-db
      (when migrated
        (gnosis-test--create-v8-schema)
        (should (= 8 (gnosis--db-version))))
      (gnosis-db-init)
      ;; REPLACE must be rejected without depending on recursive delete triggers.
      (gnosis-sqlite-execute gnosis-db "PRAGMA recursive_triggers = OFF")
      (let ((id (gnosis-test--add-basic-thema "Q" "A"))
            (tables '(review_events review_voids practice_events practice_voids)))
        (gnosis-scheduler-accept-review (make-string 64 ?a) id 'success 100 20260907)
        (dolist (sql (list (format "INSERT INTO practice_events VALUES ('practice-old', %d, 'session', 1, 100, 3)" id)
                           "INSERT INTO practice_voids VALUES ('practice-correction', 'practice-old')"
                           "INSERT INTO review_voids SELECT 'review-correction', event_id FROM review_events"))
          (gnosis-sqlite-execute gnosis-db sql))
        (let ((before (gnosis-test-study-all-evidence)))
          (dolist (sql '("practice_events SELECT 'practice-new', thema_id, session_id, attempt, 200, 1 FROM practice_events"
                         "practice_voids VALUES ('practice-correction-new', 'practice-old')"
                         "review_voids SELECT 'review-correction-new', event_id FROM review_events"))
            (ert-info ((format "migrated %S: %s" migrated sql))
              (should-error (gnosis-sqlite-execute
                             gnosis-db (concat "INSERT OR REPLACE INTO " sql))
                            :type 'sqlite-error)
              (should (equal before (gnosis-test-study-all-evidence))))))
        (should (seq-every-p #'consp (gnosis-test-study-rows tables)))
        (gnosis--delete 'themata `(= id ,id))
        (should (seq-every-p #'null (gnosis-test-study-rows tables)))
        (should-not (gnosis-sqlite-select gnosis-db "PRAGMA foreign_key_check"))))))

(ert-deftest gnosis-study-delayed-evidence-excludes-practice-and-immediate ()
  (gnosis-test-study
    (let ((id (gnosis-test--add-basic-thema "Q" "A"))
          (once (gnosis-test--add-basic-thema "Failed once" "A")))
      (cl-loop for (card day) in `((,id 20260901) (,id 20260903) (,id 20260903) (,id 20260905)
                                   (,once 20260901) (,once 20260903))
               for time from 1
               do (gnosis-scheduler-accept-review
                   (gnosis-scheduler-event-id) card 'failure time day))
      (with-current-buffer (gnosis-test-study-state (list id) 'practice)
        (gnosis-review-result id nil (gnosis-review-algorithm id nil)))
      (should (equal (sort `((,id 2 2) (,once 1 1)) :key #'car)
                     (gnosis-study-delayed-evidence)))
      (gnosis-study-repair)
      (should (equal (list id) (mapcar #'car tabulated-list-entries)))
      (should (equal "2 / 2" (aref (cadar tabulated-list-entries) 3))))))

;;; Editing

(defun gnosis-test-study-edit-from-repair (repair editor-text keys)
  "From REPAIR press RET, insert EDITOR-TEXT for the question, then KEYS."
  (switch-to-buffer repair)
  (call-interactively (key-binding (kbd "RET")))
  (should (equal "*Gnosis Edit*" (buffer-name)))
  (delete-region (line-beginning-position) (line-end-position))
  (insert editor-text)
  ;; A second edit must not replace this draft.
  (let ((editor (current-buffer)) (draft (buffer-string))
        (register (get-register :gnosis-edit)))
    (switch-to-buffer repair)
    (gnosis-test-study-refused (key-binding (kbd "RET")) "RET over a draft")
    (should-error (gnosis-edit-thema (tabulated-list-get-id)))
    (should (equal draft (with-current-buffer editor (buffer-string))))
    (should (eq register (get-register :gnosis-edit)))
    (switch-to-buffer editor))
  (call-interactively (key-binding (kbd keys))))

(ert-deftest gnosis-study-repair-binding-save-cancel-and-draft ()
  (dolist (source-kind '(standalone unindexed linked))
    (gnosis-test-study
      (let* ((gnosis-save-hook nil)
             (gnosis-review-editing-p nil)
             (gnosis-nodes-dir gnosis-dir)
             (org-id-track-globally nil)
             (linked (eq source-kind 'linked))
             (context (if (eq source-kind 'standalone) "" "[[id:source][Source]]"))
             (id (gnosis-test--add-basic-thema "Original wording" "Answer"
                                               '("needs_work") context))
             (file (expand-file-name "source.org" gnosis-dir))
             (source-text "#+title: Source\n* Source\n:PROPERTIES:\n:ID: source\n:END:\nSource passage\n"))
        (unless (eq source-kind 'standalone)
          (gnosis--insert-into 'thema-links `([,id "source"])))
        (when linked
          (with-temp-file file (insert source-text))
          (gnosis-nodes-update-file file))
        (gnosis-test-study-summary (list id) 'due)
        (gnosis-test-study-summary (list id) 'practice)
        (gnosis-study-repair)
        (goto-char (point-min))
        (should (equal id (tabulated-list-get-id)))
        (let ((repair (current-buffer)) (evidence (gnosis-test-study-all-evidence)))
          (unless linked (gnosis-test-study-refused (key-binding (kbd "v")) "v"))
          (gnosis-test-study-edit-from-repair repair "Clearer wording" "C-c C-c")
          (let ((saved (gnosis-test-study-view-snapshot)))
            (gnosis-test-study-edit-from-repair repair "Cancelled change" "C-c C-k")
            (should-not (get-buffer "*Gnosis Edit*"))
            (should (equal saved (gnosis-test-study-view-snapshot))))
          (should (equal evidence (gnosis-test-study-all-evidence)))
          (if (not linked) (should (eq repair (current-buffer)))
            (should (equal file buffer-file-name))
            (should (equal "source" (org-entry-get nil "ID")))
            (should (equal source-text (buffer-string)))
            (should-not (buffer-modified-p))))
        (should (equal `(("Clearer wording" ("Answer") ,context))
                       (mapcar (lambda (row)
                                 (append row (gnosis-select 'parathema 'extras `(= id ,id) t)))
                               (gnosis-select '[keimenon answer] 'themata))))
        (should (equal '("needs_work") (gnosis-get-tags-for-ids (list id))))))))

;;; Summaries

(defun gnosis-test-study-summary-refused (summary name)
  "Require undo, resume and discard of SUMMARY, called NAME, to change nothing."
  (let ((before (gnosis-test-study-all-evidence)))
    (dolist (key '("u" "r" "d"))
      (with-current-buffer summary
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                  ((symbol-function 'gnosis--read-string-with-input-method)
                   (lambda (&rest _) (ert-fail "Stale summary entered input"))))
          (gnosis-test-study-refused (local-key-binding (kbd key)) (format "%s %s" name key))))
      (should (equal before (gnosis-test-study-all-evidence))))))

(ert-deftest gnosis-study-summary-rejects-newer-session ()
  (dolist (mode '(due practice))
    (gnosis-test-study
      (let* ((a (gnosis-test--add-basic-thema "A" "A"))
             (b (gnosis-test--add-basic-thema "B" "B"))
             (old (gnosis-test-study-summary (list a) mode))
             (session (gnosis-review-state-session-id (gnosis-review--read-session))))
        ;; B has both an undo slot and an unfinished queue.
        (gnosis-test-study-summary (list b a) mode)
        (gnosis-test-study-summary-refused old "replaced")
        (gnosis-review--show-summary
         (apply #'gnosis-review-state-create :persistent-p t :database gnosis-db
                (cddr (gnosis-get 'data 'study-history `(= session-id ,session)))))
        (gnosis-test-study-summary-refused (current-buffer) "historical")))))

(defun gnosis-test-study-in-copy (function)
  "Call FUNCTION with a second connection to a copy of the current database.
Require both databases to keep their evidence."
  (let ((copy (expand-file-name "other.db" gnosis-dir))
        (original gnosis-db) (before (gnosis-test-study-all-evidence)))
    (gnosis-backup-db copy)
    (let ((other (gnosis-sqlite-open copy)))
      (unwind-protect
          (progn
            (funcall function other)
            (dolist (db (list original other))
              (setq gnosis-db db)
              (should (equal before (gnosis-test-study-all-evidence)))))
        (setq gnosis-db original)
        (gnosis-sqlite-close other)))))

(ert-deftest gnosis-study-summary-rejects-identical-checkpoint-in-other-db ()
  (gnosis-test-study
    (let* ((id (gnosis-test--add-basic-thema "A" "A"))
           (summary (gnosis-test-study-summary (list id id) 'due)))
      (gnosis-test-study-in-copy
       (lambda (other)
         (setq gnosis-db other)
         (gnosis-test-study-summary-refused summary "other database"))))))

(ert-deftest gnosis-study-summary-discard-captures-owner-before-prompt ()
  (gnosis-test-study
    (let* ((id (gnosis-test--add-basic-thema "A" "A"))
           (summary (gnosis-test-study-summary (list id id) 'practice)))
      (gnosis-test-study-in-copy
       (lambda (other)
         (with-current-buffer summary
           (cl-letf (((symbol-function 'y-or-n-p)
                      (lambda (&rest _)
                        (setq gnosis-db other)
                        (set-buffer (get-buffer-create "*Different owner*"))
                        t)))
             (should-error (call-interactively (local-key-binding (kbd "d")))
                           :type 'user-error))))))))

(ert-deftest gnosis-study-summary-resume-rejects-db-change-during-input ()
  (dolist (mode '(due practice))
    (gnosis-test-study
      (let ((id (gnosis-test--add-basic-thema "A" "A")))
        (switch-to-buffer (gnosis-test-study-summary (list id id) mode))
        (gnosis-test-study-in-copy
         (lambda (other)
           (cl-letf (((symbol-function 'gnosis--read-string-with-input-method)
                      (lambda (&rest _) (setq gnosis-db other) "A"))
                     ((symbol-function 'gnosis-review--read-action) (lambda (&rest _) ?n))
                     ((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
             (should-error (call-interactively (local-key-binding (kbd "r")))
                           :type 'user-error))))))))

(ert-deftest gnosis-study-summary-owned-actions-and-public-resume ()
  (dolist (mode '(due practice))
    (gnosis-test-study
      (let* ((id (gnosis-test--add-basic-thema "A" "A"))
             (schedule (gnosis-test-study-snapshot))
             (summary (gnosis-test-study-summary (list id) mode))
             (reviewed (lambda () (gnosis-review-state-reviewed (gnosis-review--read-session)))))
        (switch-to-buffer summary)
        (call-interactively (local-key-binding (kbd "u")))
        (should (= 0 (funcall reviewed)))
        (gnosis-test-study-summary-refused summary "undone")
        (gnosis-test-study-typing
         '("A") ?n
         (lambda ()
           (gnosis-review--show-summary (gnosis-review--read-session))
           (call-interactively (local-key-binding (kbd "r")))))
        (should (= 1 (funcall reviewed)))
        ;; A fresh accepted grade in the same session still supersedes the old view.
        (gnosis-test-study-summary-refused summary "answered again")
        (gnosis-review--show-summary (gnosis-review--read-session))
        (let ((accepted (gnosis-test-study-snapshot)))
          (cl-letf (((symbol-function 'y-or-n-p)
                     (lambda (&rest _)
                       (set-buffer (get-buffer-create "*Different owner*")) t)))
            (call-interactively (local-key-binding (kbd "d"))))
          (should-not (gnosis-review--read-session))
          (should (equal accepted (gnosis-test-study-snapshot)))
          (when (eq mode 'practice) (should (equal schedule accepted))))))))

(ert-deftest gnosis-study-summary-keeps-source-database-before-render ()
  (gnosis-test-study
    (let* ((id (gnosis-test--add-basic-thema "A" "A"))
           (_ (gnosis-test-study-summary (list id) 'practice))
           (state (gnosis-review--read-session))
           (source gnosis-db)
           (copy (expand-file-name "other.db" gnosis-dir)))
      (setf (gnosis-review-state-policy state) (gnosis-review-practice-policy))
      (gnosis-review--save-session state)
      (gnosis-backup-db copy)
      ;; The other database still owns colliding IDs and accepted evidence.
      ;; Render the source's deletion, not that evidence or the old checkpoint.
      (gnosis-delete-thema id t)
      (let ((checkpoint (gnosis-review--state-data state))
            (gnosis-db (gnosis-sqlite-open copy)))
        (unwind-protect
            (progn
              (gnosis-review--show-summary state)
              (should (eq (car gnosis-review--summary-target) source))
              (should (equal checkpoint (gnosis-review--state-data state)))
              (dolist (text '("Unique attempted: 0   Accepted attempts: 0"
                              "Remaining due backlog: 0"
                              "Unfinished: 0   Excluded: 1"))
                (should (string-search text (buffer-string))))
              (gnosis-test-study-summary-refused (current-buffer) "source summary"))
          (gnosis-sqlite-close gnosis-db))))))

(ert-deftest gnosis-study-summary-resumes-legacy-checkpoint-defaults ()
  (gnosis-test-study
    (let* ((id (gnosis-test--add-basic-thema "A" "A"))
           (_ (gnosis-test-study-state (list id) 'practice))
           ;; Version 1 predates optional practice policy and launch metadata.
           (data (cl-loop for (key value) on (gnosis-test-study-checkpoint)
                          by #'cddr when value append (list key value))))
      (gnosis-sqlite-execute gnosis-db "UPDATE study_session SET data = ?" (list data))
      (gnosis-review--show-summary (gnosis-review--read-session))
      (gnosis-test-study-typing
       '("A") ?n (lambda () (call-interactively (local-key-binding (kbd "r")))))
      (should-not (gnosis-review-state-remaining (gnosis-review--read-session)))
      (should (= 1 (gnosis-review-state-reviewed (gnosis-review--read-session)))))))

(ert-deftest gnosis-study-commit-counts-this-run ()
  (gnosis-test-study
    (let ((id (gnosis-test--add-basic-thema "Q" "A" '("needs_work")))
          (other (gnosis-test--add-basic-thema "Q2" "A"))
          committed)
      (cl-letf (((symbol-function 'gnosis-review-commit) (lambda (n) (push n committed))))
        (gnosis-test-study-typing
         '("A") ?q (lambda () (gnosis-review-loop (list id other) 'practice)))
        (let ((state (progn (gnosis-test-study-typing '("A") ?n #'gnosis-review-resume)
                            (gnosis-review--read-session))))
          (should (equal '(1 1) committed))
          (gnosis-review--show-summary state)
          (should (string-search "Last-attempt failures (not manual flags): 0"
                                 (buffer-string))))))))

;;; Typing practice

(ert-deftest gnosis-study-monkeytype-types-selection-without-study-writes ()
  (gnosis-test-study
    (gnosis-test--add-basic-thema "[[id:source][Question]]" "Answer" '("chosen"))
    (gnosis-test-study-summary (list (gnosis-test--add-basic-thema "Other" "Other" '("other")))
                               'practice)
    (let ((before (gnosis-test-study-view-snapshot)) seen)
      (cl-letf (((symbol-function 'gnosis-completing-read)
                 (lambda (&rest _) "All themata of tag(s)"))
                ((symbol-function 'gnosis-tags-filter-prompt)
                 (lambda (&rest _) '(("chosen"))))
                ((symbol-function 'recursive-edit)
                 (lambda ()
                   (should (derived-mode-p 'gnosis-monkeytype-mode))
                   (push (buffer-substring-no-properties (point-min) (point-max)) seen))))
        (call-interactively #'gnosis-monkeytype-start))
      (should (equal '("Question Answer") seen))
      (cl-letf (((symbol-function 'gnosis-completing-read)
                 (lambda (&rest _) (signal 'quit nil))))
        (gnosis-test-study-quit
         (lambda () (call-interactively #'gnosis-monkeytype-start))))
      (should (equal before (gnosis-test-study-view-snapshot))))))

(ert-deftest gnosis-study-review-and-monkeytype-share-selection ()
  (gnosis-test-study
    (pcase-dolist (`(,id ,tag ,reps ,offset)
                   '((101 "chosen" 0 0) (102 "chosen" 1 -1) (103 "chosen" 0 1) (104 "other" 0 0)))
      (gnosis-test--add-basic-thema "Q" "Answer" (cons tag (and (= id 103) '("later"))) nil id)
      (gnosis-sqlite-execute gnosis-db
        "UPDATE scheduler_state SET reps = ?, due_day = ? WHERE thema_id = ?"
        (list reps (gnosis--date-to-int (gnosis-date offset)) id)))
    (let ((gnosis-new-themata-limit nil))
      (pcase-dolist (`(,choice ,key ,ids)
                     '(("Due themata" "d" (101 102 104))
                       ("Due themata of specified tag(s)" "t" (101 102))
                       ("Overdue themata" "o" (102))
                       ("Due themata (Without Overdue)" "w" (101 104))
                       ("All themata of tag(s)" "T" (101 102 103))))
        (ert-info (choice)
          (let (typing review)
            (cl-letf (((symbol-function 'gnosis-completing-read)
                       (lambda (_ offered &rest _) (should (member choice offered)) choice))
                      ((symbol-function 'completing-read-multiple)
                       (lambda (_ offered &rest _)
                         ;; Only a due review leaves out a tag with nothing due.
                         (should (equal (append '("+chosen" "+other")
                                                (and (equal key "T") '("+later")))
                                        (seq-filter (lambda (tag) (member tag offered))
                                                    '("+chosen" "+other" "+later"))))
                         '("+chosen")))
                      ((symbol-function 'gnosis-monkeytype-thema)
                       (lambda (id) (push id typing)))
                      ((symbol-function 'gnosis-review-loop)
                       (lambda (collector &rest _)
                         (setq review (if (functionp collector)
                                          (funcall collector) collector)))))
              (call-interactively #'gnosis-monkeytype-start)
              (call-interactively (keymap-lookup gnosis-review-map key)))
            (should (equal ids (sort typing #'<)))
            (should (equal ids (sort review #'<)))))))))

;;; Topic and repair collections

(defun gnosis-test-study-suspended ()
  "Return the suspended cards."
  (gnosis-select 'thema-id 'scheduler-state '(= suspended 1) t))

(defun gnosis-test-study-view-fixture (label)
  "Insert colliding row identities with distinctive LABEL content."
  (gnosis-sqlite-with-transaction gnosis-db
    (gnosis-test-study-node "topic" label)
    (gnosis-test--add-basic-thema label "Answer" '("needs_work") nil 42)
    (gnosis-test--add-basic-thema "Unrelated" "Other" '("other") nil 43)
    (gnosis--insert-into 'thema-links '([42 "topic"]))
    (gnosis-test-study-seasoned 42 43)))

(defun gnosis-test-study-open-view (kind)
  "Open KIND of collection and select its first row."
  (if (eq kind 'topic) (gnosis-study-topic "topic") (gnosis-study-repair))
  (goto-char (point-min))
  (should (= 42 (tabulated-list-get-id))))

(defun gnosis-test-study-view-successor (&optional detach)
  "Associate the current collection with a successor file, then DETACH it."
  (with-temp-file (expand-file-name "successor.txt" gnosis-dir)
    (insert "Saved successor"))
  (set-visited-file-name (expand-file-name "successor.txt" gnosis-dir) t)
  (when detach (set-visited-file-name nil t))
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert "Unsaved successor λ")))

(defun gnosis-test-study-beside-foreign (function)
  "Call FUNCTION with a function that selects a second database.
That database has the same row identities and must stay as it was."
  (let ((db gnosis-db) (dir gnosis-dir))
    (gnosis-test-with-db
      (gnosis-test-study-view-fixture "B foreign")
      (let ((other gnosis-db) (other-dir gnosis-dir)
            (before (gnosis-test-study-view-snapshot)))
        (let ((gnosis-db db) (gnosis-dir dir))
          (funcall function (lambda () (setq gnosis-db other gnosis-dir other-dir))))
        (should (equal before (gnosis-test-study-view-snapshot)))))))

(defun gnosis-test-study-change (change foreign)
  "Apply CHANGE to the current collection; FOREIGN selects another database."
  (pcase-exhaustive change
    ('database (funcall foreign))
    ('refresh (if (derived-mode-p 'gnosis-study-mode) (gnosis-study-refresh)
                (gnosis-dashboard-nodes-refresh)))
    ('file (gnosis-test-study-view-successor))
    ('detach (gnosis-test-study-view-successor t))
    ('buffer (switch-to-buffer (generate-new-buffer " *Successor*")))
    ('mode (fundamental-mode)
           (setq buffer-read-only nil)
           (erase-buffer)
           (insert "Successor draft"))))

(defun gnosis-test-study-changed-during (key changes open &optional prompt)
  "Press KEY in the view made by OPEN while each of CHANGES happens in PROMPT.
PROMPT defaults to `y-or-n-p'.  The command must be refused and write nothing."
  (dolist (change changes)
    (ert-info ((format "%s during %s" change key))
      (gnosis-test-study
        (let ((gnosis-dashboard-buffer-name " *Gnosis node ownership*") before)
          (gnosis-test-study-view-fixture "Displayed")
          (gnosis-test-study-summary '(43 42) 'practice)
          (funcall open)
          (setq before (gnosis-test-study-view-snapshot))
          (gnosis-test-study-beside-foreign
           (lambda (foreign)
             (cl-letf* (((symbol-function 'read-number) (lambda (&rest _) 0))
                        ((symbol-function 'gnosis-nodes-goto-id)
                         (lambda (&rest _) (ert-fail "Stale source visited")))
                        ((symbol-function 'gnosis-edit-thema)
                         (lambda (&rest _) (ert-fail "Stale view opened editor")))
                        ((symbol-function 'gnosis-review--run-state) (lambda (_ state) state))
                        ((symbol-function 'y-or-n-p)
                         (lambda (&rest _) (ert-fail "Retired prompt asked again")))
                        ((symbol-function (or prompt 'y-or-n-p))
                         (lambda (&rest _)
                           (gnosis-test-study-change change foreign)
                           (cond ((not prompt) t)
                                 ((eq prompt 'read-number) 0)
                                 (t "Displayed")))))
               (should-error (call-interactively (key-binding (kbd key)))
                             :type 'user-error)
               (pcase change
                 ('mode (should (equal "Successor draft" (buffer-string))))
                 ((or 'file 'detach)
                  (should (equal "Unsaved successor λ" (buffer-string)))
                  (should (buffer-modified-p)))))))
          (should (equal before (gnosis-test-study-view-snapshot))))))))

(defun gnosis-test-study-stale-keys (keys open)
  "Require KEYS in the view made by OPEN to refuse a foreign database unasked."
  (gnosis-test-study
    (let ((gnosis-dashboard-buffer-name " *Gnosis node ownership*") before)
      (gnosis-test-study-view-fixture "A displayed")
      (gnosis-test-study-summary '(43 42) 'practice)
      (funcall open)
      (setq before (gnosis-test-study-view-snapshot))
      (gnosis-test-study-beside-foreign
       (lambda (foreign)
         (funcall foreign)
         (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (ert-fail "Stale view asked")))
                   ((symbol-function 'read-number) (lambda (&rest _) (ert-fail "Stale view asked")))
                   ((symbol-function 'gnosis-nodes-goto-id)
                    (lambda (&rest _) (ert-fail "Stale view navigated")))
                   ((symbol-function 'gnosis-edit-thema)
                    (lambda (&rest _) (ert-fail "Stale view opened editor"))))
           (dolist (key keys)
             (gnosis-test-study-refused (key-binding (kbd key)) key)))))
      (should (equal before (gnosis-test-study-view-snapshot))))))

(ert-deftest gnosis-study-view-keys-reject-foreign-database ()
  (gnosis-test-study-stale-keys '("f" "s" "RET" "v" "c" "p" "d")
                                (lambda () (gnosis-test-study-open-view 'topic)))
  (gnosis-test-study-stale-keys '("f" "s" "RET" "v")
                                (lambda () (gnosis-test-study-open-view 'repair))))

(ert-deftest gnosis-study-view-prompts-recheck-owner ()
  (let ((topic (lambda () (gnosis-test-study-open-view 'topic))))
    (gnosis-test-study-changed-during "s" '(database refresh mode file detach) topic)
    (gnosis-test-study-changed-during "p" '(refresh detach) topic)
    (gnosis-test-study-changed-during "d" '(refresh detach) topic)
    (gnosis-test-study-changed-during
     "RET" '(database refresh mode)
     (lambda ()
       (gnosis-test-study-node "second" "Second source")
       (gnosis--insert-into 'thema-links '([42 "second"]))
       (gnosis-test-study-open-view 'repair))
     'completing-read)))

(ert-deftest gnosis-study-view-edit-rechecks-after-source-navigation ()
  (gnosis-test-study
    (gnosis-test-study-view-fixture "A displayed")
    ;; The topic's own source, not another source of the card.
    (gnosis-test-study-node "a-second" "Second source")
    (gnosis--insert-into 'thema-links '([42 "a-second"]))
    (gnosis-test-study-open-view 'topic)
    (let ((before (gnosis-test-study-view-snapshot)) visited)
      (gnosis-test-study-beside-foreign
       (lambda (foreign)
         (cl-letf (((symbol-function 'gnosis-nodes-goto-id)
                    (lambda (node)
                      (setq visited node)
                      (switch-to-buffer (generate-new-buffer " *Source*"))
                      (funcall foreign)))
                   ((symbol-function 'gnosis-edit-thema)
                    (lambda (&rest _) (ert-fail "Navigation retargeted edit"))))
           (should-error (call-interactively (key-binding (kbd "RET")))
                         :type 'user-error))))
      (should (equal "topic" visited))
      (should (equal before (gnosis-test-study-view-snapshot))))))

(ert-deftest gnosis-study-view-repurposed-buffer-retires-collection ()
  (dolist (kind '(topic repair))
    (dolist (change '(mode file detach))
      (gnosis-test-study
        (gnosis-test-study-view-fixture "Displayed")
        (gnosis-test-study-open-view kind)
        (let ((commands (mapcar (lambda (key) (cons key (key-binding (kbd key))))
                                (append '("g" "f" "s" "RET" "v")
                                        (when (eq kind 'topic) '("c" "p" "d")))))
              (before (gnosis-test-study-view-snapshot)))
          (gnosis-test-study-change change nil)
          (pcase-dolist (`(,key . ,command) commands)
            (gnosis-test-study-refused command (format "%s %s %s" kind change key)))
          (unless (eq change 'mode)
            (gnosis-test-study-refused (lambda () (interactive) (revert-buffer nil t)) "revert"))
          (should (equal before (gnosis-test-study-view-snapshot))))))))

(ert-deftest gnosis-study-view-owned-actions-cancel-and-fresh-refresh ()
  (dolist (kind '(topic repair))
    (gnosis-test-study
      (gnosis-test-study-view-fixture "A displayed")
      (gnosis-test-study-open-view kind)
      (let ((before (gnosis-test-study-view-snapshot)) (text (buffer-string))
            (suspend (lambda () (call-interactively (key-binding (kbd "s"))))))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
          (funcall suspend))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (signal 'quit nil))))
          (gnosis-test-study-quit suspend))
        (should (equal before (gnosis-test-study-view-snapshot)))
        (should (equal text (buffer-string)))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (funcall suspend)
          (should (equal '(42) (gnosis-test-study-suspended)))
          (should (equal "Suspended" (aref (tabulated-list-get-entry) 2)))
          (funcall suspend))
        (should (equal before (gnosis-test-study-view-snapshot))))
      (call-interactively (key-binding (kbd "f")))
      (should (equal '((43 "other")) (gnosis-select '* 'thema-tag)))
      (gnosis-test-with-db
        (gnosis-test-study-view-fixture "B deliberately refreshed")
        (call-interactively (key-binding (kbd "g")))
        (goto-char (point-min))
        (should (string-search "B deliberately refreshed" (buffer-string)))
        (call-interactively (key-binding (kbd "f")))
        (should (equal '((43 "other")) (gnosis-select '* 'thema-tag)))))))

(ert-deftest gnosis-study-topic-keys-need-a-topic ()
  (gnosis-test-study
    (gnosis-test-study-view-fixture "Displayed")
    (gnosis-test-study-open-view 'repair)
    (dolist (key '("d" "p" "c"))
      (should (memq (key-binding (kbd key)) '(nil undefined))))
    (cl-letf (((symbol-function 'completing-read)
                (lambda (_ offered &rest _) (should (assoc "Displayed" offered)) "Displayed")))
      (call-interactively (key-binding (kbd "o"))))
    (should (equal "topic" gnosis-study--topic))
    (should (equal '(gnosis-study-due gnosis-study-practice gnosis-study-create)
                   (mapcar (lambda (key) (key-binding (kbd key))) '("d" "p" "c"))))))

;;; Study from the dashboard's nodes

(defun gnosis-test-study-nodes-open ()
  "Display and mark the fixture's node in the native dashboard."
  (gnosis-dashboard-output-nodes '("topic"))
  (goto-char (point-min))
  (should (equal "topic" (tabulated-list-get-id)))
  (setq gnosis-dashboard--selected-ids (list "topic")))

(ert-deftest gnosis-study-nodes-keys-reject-foreign-database ()
  (gnosis-test-study-stale-keys '("S" "p" "r" "a" "R") #'gnosis-test-study-nodes-open))

(ert-deftest gnosis-study-nodes-prompts-recheck-owner ()
  (gnosis-test-study-changed-during "p" '(database refresh mode file detach buffer)
                                    #'gnosis-test-study-nodes-open)
  (dolist (key '("r" "a" "R"))
    (gnosis-test-study-changed-during key '(refresh buffer) #'gnosis-test-study-nodes-open))
  (gnosis-test-study-changed-during "R" '(refresh) #'gnosis-test-study-nodes-open 'read-number))

(ert-deftest gnosis-study-nodes-file-association-retires-fresh-commands ()
  (dolist (detach '(t nil))
    (gnosis-test-study
      (let ((gnosis-dashboard-buffer-name " *Gnosis node ownership*"))
        (gnosis-test-study-view-fixture "Displayed")
        (gnosis-test-study-summary '(43 42) 'practice)
        (gnosis-test-study-nodes-open)
        (let ((before (gnosis-test-study-view-snapshot)))
          (set-visited-file-name (expand-file-name "successor.txt" gnosis-dir) t)
          (when detach (set-visited-file-name nil t))
          (cl-letf (((symbol-function 'read-number) (lambda (&rest _) (ert-fail "Retired view asked")))
                    ((symbol-function 'y-or-n-p) (lambda (&rest _) (ert-fail "Retired view asked"))))
            ;; Resolve fresh bindings after both native transitions.
            (dolist (key '("p" "r" "S" "a" "R"))
              (gnosis-test-study-refused (key-binding (kbd key))
                                         (format "detached %S %s" detach key))))
          (should-not gnosis-dashboard--selected-ids)
          (should (equal before (gnosis-test-study-view-snapshot))))))))

(ert-deftest gnosis-study-nodes-launch-rechecks-after-setup-hooks ()
  (gnosis-test-study
    (let ((gnosis-dashboard-buffer-name " *Gnosis node ownership*"))
      (gnosis-test-study-view-fixture "Displayed")
      (gnosis-test-study-summary '(43 42) 'practice)
      ;; Force the replacement's normal major-mode hook to run.
      (kill-buffer gnosis-review-buffer-name)
      (gnosis-test-study-nodes-open)
      (let* ((owner (current-buffer))
             (before (gnosis-test-study-view-snapshot))
             (gnosis-mode-hook
              (list (lambda ()
                      (with-current-buffer owner (gnosis-dashboard-nodes-refresh))))))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                  ((symbol-function 'gnosis-review--run-state) (lambda (_ state) state)))
          (should-error (call-interactively (key-binding (kbd "p"))) :type 'user-error))
        (should (equal before (gnosis-test-study-view-snapshot)))))))

(ert-deftest gnosis-study-nodes-owned-launch-and-cancel ()
  (pcase-dolist (`(,key ,answer ,marks ,selected)
                 '(("p" nil ("topic")) ("p" quit ("topic"))
                   ("p" t ("topic" "second") (42 43)) ("r" t ("topic" "second") (42 43))
                   ("p" t nil (42)) ("r" t nil (42)) ; the node at point
                   ("a" t ("topic") (42)) ("R" t ("topic") (42 43))))
    (ert-info ((format "%s answered %s" key answer))
      (gnosis-test-study
        (let ((gnosis-dashboard-buffer-name " *Gnosis node ownership*")
              (original (copy-sequence marks)))
          (gnosis-test-study-view-fixture "Displayed")
          (gnosis-test-study-node "second" "Second")
          (gnosis-test-study-node "back" "Back")
          (gnosis-test--add-basic-thema "Behind" "Other" nil nil 44)
          (gnosis--insert-into 'thema-links '([43 "second"] [44 "back"]))
          (gnosis--insert-into 'node-links '(["topic" "second"] ["back" "topic"]))
          (gnosis-test-study-summary '(43 42) 'practice)
          (gnosis-test-study-nodes-open)
          (setq gnosis-dashboard--selected-ids marks)
          (let ((before (gnosis-test-study-view-snapshot))
                (old (gnosis-review-state-session-id (gnosis-review--read-session)))
                (press (lambda () (call-interactively (key-binding (kbd key))))))
            (cl-letf (((symbol-function 'read-number) (lambda (_ default &rest _) default))
                      ((symbol-function 'y-or-n-p)
                       (lambda (&rest _) (if (eq answer 'quit) (signal 'quit nil) answer)))
                      ((symbol-function 'gnosis-review--run-state) (lambda (_ state) state)))
              (if (eq answer 'quit) (gnosis-test-study-quit press) (funcall press)))
            (should (equal original marks))
            (if (not selected) (should (equal before (gnosis-test-study-view-snapshot)))
              (let ((state (gnosis-review--read-session)))
                (should (equal selected (sort (gnosis-review-state-selected state) #'<)))
                (should (eq (if (equal key "p") 'practice 'due)
                            (gnosis-review-state-mode state))))
              (should (plist-get (gnosis-get 'data 'study-history `(= session-id ,old))
                                 :cancelled-p)))))))))

(ert-deftest gnosis-study-nodes-explicit-refresh-adopts-current-database ()
  (gnosis-test-study
    (let ((gnosis-dashboard-buffer-name " *Gnosis node ownership*"))
      (gnosis-test-study-view-fixture "A displayed")
      (gnosis-test-study-nodes-open)
      (gnosis-test-with-db
        (gnosis-test-study-view-fixture "B refreshed")
        (call-interactively (key-binding (kbd "g")))
        (goto-char (point-min))
        (should (string-search "B refreshed" (buffer-string)))
        (call-interactively (key-binding (kbd "S")))
        (should (eq major-mode 'gnosis-study-mode))
        (should (string-search "B refreshed" (buffer-string)))
        (should (eq (cdr gnosis-study--owner) gnosis-db))))))

;;; Changing a card from its review

(defun gnosis-test-study-review-action (mode action act confirm)
  "Answer card 42 in MODE, then press ACTION once and quit.
Call ACT as the action is chosen and CONFIRM for the confirmation's answer.
Return (SNAPSHOT . CONDITION): the data as the action was chosen, and how
the review ended."
  (let ((gnosis-review-basic-input 'typed) before)
    (cl-letf (((symbol-function 'gnosis--read-string-with-input-method)
               (lambda (&rest _) "Answer"))
              ((symbol-function 'gnosis-review--read-action)
               (lambda (&rest _)
                 (if before (signal 'quit nil)
                   (setq before (gnosis-test-study-view-snapshot))
                   (funcall act)
                   action)))
              ((symbol-function 'y-or-n-p) (lambda (&rest _) (funcall confirm))))
      (let ((end (condition-case err (progn (gnosis-review-loop '(42) mode) nil)
                   ((error quit) (car err)))))
        (cons before end)))))

(ert-deftest gnosis-study-action-rejects-foreign-owner ()
  (pcase-dolist (`(,mode ,action ,boundary)
                 '((due ?d action) (practice ?d confirmation) (practice ?s action)
                   (due ?s confirmation) (due ?f action)))
    (ert-info ((format "%s %c at %s" mode action boundary))
      (gnosis-test-study
        (gnosis-test-study-view-fixture "A encountered")
        (gnosis-study-flag 42 t)
        (gnosis-test-study-beside-foreign
         (lambda (foreign)
           (let* ((db gnosis-db)
                  (result (gnosis-test-study-review-action
                           mode action
                           (if (eq boundary 'action) foreign #'ignore)
                           (lambda () (when (eq boundary 'confirmation) (funcall foreign)) t))))
             (should (memq (cdr result) '(user-error gnosis-review-content-changed)))
             (setq gnosis-db db)
             (should (equal (car result) (gnosis-test-study-view-snapshot))))))
        (should (equal '(42) (gnosis-review-state-remaining (gnosis-review--read-session))))))))

(ert-deftest gnosis-study-action-owned-mutations-and-cancel ()
  (pcase-dolist (`(,mode ,action ,answer)
                 '((due ?d nil) (practice ?d quit) (due ?d t) (practice ?s nil)
                   (due ?s quit) (practice ?s t) (due ?f t)))
    (ert-info ((format "%s %c answered %s" mode action answer))
      (gnosis-test-study
        (gnosis-test-study-view-fixture "Encountered")
        (gnosis-study-flag 42 t)
        (let ((before (car (gnosis-test-study-review-action
                            mode action #'ignore
                            (lambda () (if (eq answer 'quit) (signal 'quit nil) answer))))))
          (if (not (eq answer t))
              (should (equal before (gnosis-test-study-view-snapshot)))
            (should (equal (if (= action ?d) '(43) '(42 43)) (gnosis-select 'id 'themata nil t)))
            (should (equal (if (= action ?d) '(42) nil)
                           (gnosis-review-state-skipped (gnosis-review--read-session))))
            (should (equal (if (= action ?s) '(42) nil) (gnosis-test-study-suspended)))
            (should (equal (if (= action ?f) '("needs_work") nil)
                           (gnosis-get-tags-for-ids '(42))))
            (should (equal '("other") (gnosis-get-tags-for-ids '(43)))))
          (should-not (gnosis-select '* 'review-events))
          (should-not (gnosis-select '* 'practice-events)))))))

(provide 'gnosis-test-study)
;;; gnosis-test-study.el ends here
