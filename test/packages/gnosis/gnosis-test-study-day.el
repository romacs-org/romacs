;;; gnosis-test-study-day.el --- Read-only study-day view tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

(require 'ert)
(require 'gnosis-study)
(require 'gnosis-test-helpers)

(defmacro gnosis-test-study-day (&rest body)
  "Run BODY with disposable data and study-day buffers."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let ((buffers (buffer-list))
           (gnosis-study-day-buffer-name " *Gnosis Study Day Test*"))
       (save-window-excursion
         (unwind-protect (progn ,@body)
           (dolist (buffer (seq-difference (buffer-list) buffers))
             (when (buffer-live-p buffer)
               (with-current-buffer buffer (set-buffer-modified-p nil))
               (kill-buffer buffer))))))))

(defun gnosis-test-study-day-snapshot ()
  "Return retained study and source rows."
  (mapcar (lambda (table) (gnosis-select '* table))
          '(scheduler-config scheduler-active scheduler-baseline scheduler-state
            review-events review-voids review-activity-baseline
            practice-events practice-voids study-history themata extras
            thema-links nodes)))

(defun gnosis-test-study-day-event (id session attempt time)
  "Accept practice ID in SESSION at ATTEMPT and TIME."
  (gnosis-study-accept-practice
   (list :mode 'practice :thema-id id :session-id session
         :attempt attempt :event-id (gnosis-scheduler-event-id)
         :reviewed-at-us time :outcome 'success)))

(defun gnosis-test-study-day-seed ()
  "Accept one scheduled and one practice attempt; return their logical day."
  (let ((id (gnosis-test--add-basic-thema "Ownership Q" "A"))
        (today (gnosis--today-int))
        (now (car (time-convert nil 1000000))))
    (gnosis-scheduler-accept-review (gnosis-scheduler-event-id) id 'success now today)
    (gnosis-test-study-day-event id "ownership" 1 now)
    today))

(defun gnosis-test-study-day-state (buffer)
  "Return BUFFER's draft and view state, including text properties."
  (with-current-buffer buffer
    (list (buffer-string) (buffer-modified-p) buffer-file-name major-mode
          buffer-read-only header-line-format gnosis-study--day
          gnosis-study--day-owner)))

(defun gnosis-test-study-day-refused (day)
  "Require refreshing and opening DAY to leave the current buffer as it is."
  (let ((before (gnosis-test-study-day-state (current-buffer))))
    (should-error (call-interactively #'gnosis-study-day-refresh) :type 'user-error)
    (should-error (gnosis-study-day day) :type 'user-error)
    (should (equal before (gnosis-test-study-day-state (current-buffer))))))

(ert-deftest gnosis-study-day-single-read-exact-projection ()
  "Show counts, sources, cutoffs and voids exactly, from one practice read."
  (gnosis-test-study-day
    (let ((old-zone (getenv "TZ"))
          (gnosis-day-start-hour 3))
      (unwind-protect
          (progn
            (set-time-zone-rule "Europe/Athens")
            (dolist (id '(101 102 103 104 105))
              (gnosis-test--add-basic-thema "Q" "A" nil nil id)
              (gnosis--insert-into 'nodes `([,(number-to-string id) "fixture.org"
                                             ,(format "Topic %d" id) "1" nil nil nil]))
              (gnosis--insert-into 'thema-links `([,id ,(number-to-string id)])))
            ;; A shared source must appear once despite retries and both modes.
            (gnosis--insert-into 'thema-links '([102 "101"]))
            (gnosis-sqlite-execute
             gnosis-db "INSERT INTO review_activity_baseline VALUES (20261025, 10, 2)")
            (gnosis-scheduler-accept-review
             (gnosis-scheduler-event-id) 101 'success 1000000 20261025)
            (let ((event (gnosis-scheduler-event-id)))
              (gnosis-scheduler-accept-review event 104 'success 2000000 20261025)
              (gnosis-scheduler-void-review (gnosis-scheduler-event-id) event))
            ;; Before cutoff, both repeated 03:30s, then an event to void.
            (cl-loop for (id stamp) in
                     '((103 "2026-10-24T23:59:59Z")
                       (102 "2026-10-25T00:30:00Z")
                       (102 "2026-10-25T01:30:00Z")
                       (105 "2026-10-25T02:00:00Z"))
                     for attempt from 1 do
                     (gnosis-test-study-day-event
                      id "calendar-projection" attempt
                      (car (time-convert (date-to-time stamp) 1000000))))
            (gnosis-study-void-practice
             "practice-correction" (gnosis-get 'event-id 'practice-events '(= attempt 4)))
            (gnosis-test-study-day--check-projection))
        (set-time-zone-rule old-zone)))))

(defun gnosis-test-study-day--check-projection ()
  "Check the seeded day, its refresh and an empty day, counting reads."
  (let ((evidence (gnosis-test-study-day-snapshot))
        (select (symbol-function 'sqlite-select))
        (reads 0)
        (full "Accepted attempts: 13\nScheduled: 11 (New: 3)\nPractice: 2\n")
        (empty "Accepted attempts: 0\nScheduled: 0 (New: 0)\nPractice: 0\n"))
    (cl-letf (((symbol-function 'sqlite-select)
               (lambda (db sql &rest args)
                 (when (string-search "FROM practice_events" sql) (cl-incf reads))
                 (apply select db sql args))))
      (pcase-dolist (`(,open ,date ,counts ,sources ,legacy)
                     `((,(lambda () (gnosis-study-day 20261025)) "2026-10-25" ,full
                        "Sources\n  Topic 101\n  Topic 102\n\n" t)
                       (,(lambda () (call-interactively (key-binding (kbd "g"))))
                        "2026-10-25" ,full "Sources\n  Topic 101\n  Topic 102\n\n" t)
                       (,(lambda () (gnosis-study-day 19990101)) "1999-01-01" ,empty
                        "No indexed source nodes" nil)))
        (setq reads 0)
        (funcall open)
        (should (= 1 reads))
        (dolist (text (list date counts sources))
          (should (string-search text (buffer-string))))
        (should (eq legacy (and (string-search "include legacy aggregates" (buffer-string)) t)))
        (should (derived-mode-p 'special-mode))
        (should-error (insert "x") :type 'buffer-read-only)))
    (goto-char (point-min))
    (should-not (next-button (point)))
    (should (equal evidence (gnosis-test-study-day-snapshot)))))

(ert-deftest gnosis-study-day-invalid-date-preserves-journal ()
  "Reject unreal dates before touching journal contents or the named view."
  (gnosis-test-study-day
    (with-temp-buffer
      (insert "* 2026-02-31\nJournal draft")
      (let* ((typed "2026-02-31")
             (open (lambda () (call-interactively #'gnosis-study-day)))
             (before (gnosis-test-study-day-state (current-buffer))))
        (cl-letf (((symbol-function 'org-read-date) (lambda (&rest _) typed)))
          (dolist (date '(20260231 20261301 0 -1 "2026-10-25" typed))
            (ert-info ((format "%S" date))
              (should-error (if (eq date 'typed) (funcall open) (gnosis-study-day date))
                            :type 'user-error)
              (should (equal before (gnosis-test-study-day-state (current-buffer))))
              (should-not (get-buffer gnosis-study-day-buffer-name))))
          (setq typed "2026-10-25")
          (funcall open)
          (should (= gnosis-study--day 20261025)))))))

(ert-deftest gnosis-study-day-source-buttons-are-owner-qualified ()
  "Retained source buttons cannot follow a later date or database."
  (gnosis-test-study-day
    (let ((id (gnosis-test--add-basic-thema "Q" "A"))
          (today (gnosis--today-int))
          visited)
      (gnosis--insert-into 'nodes '(["topic-id" "fixture.org" "Cardiology" "1" nil nil nil]))
      (gnosis--insert-into 'thema-links `([,id "topic-id"]))
      (gnosis-test-study-day-event id "linked" 1 (car (time-convert nil 1000000)))
      (gnosis-study-day today)
      (goto-char (point-min))
      (let* ((button (next-button (point)))
             (owner (button-get button 'gnosis-day-owner))
             (stale (lambda (name)
                      (ert-info (name)
                        (should-error (gnosis-study-day-visit-source "topic-id" owner today)
                                      :type 'user-error)
                        (should-not visited)))))
        (cl-letf (((symbol-function 'gnosis-nodes-goto-id)
                   (lambda (node) (setq visited node))))
          (funcall (button-get button 'action) button)
          (should (equal "topic-id" visited))
          (setq visited nil)
          (gnosis-test-with-db (funcall stale "database"))
          (gnosis-study-day 19990101)
          (funcall stale "date")
          (gnosis-study-day today)
          (funcall stale "same date again")
          (text-mode)
          (funcall stale "mode"))))))

(ert-deftest gnosis-study-day-owned-reopen-date-rename-and-refresh ()
  "Keep benign hooks, date changes and explicit database adoption usable."
  (gnosis-test-study-day
    (let* ((today (gnosis-test-study-day-seed))
           (evidence (gnosis-test-study-day-snapshot))
           (calls nil)
           (named (lambda (tag)
                    (lambda ()
                      (when (equal (buffer-name) gnosis-study-day-buffer-name)
                        (push tag calls)
                        (with-temp-buffer (text-mode)))
                      t)))
           (change-major-mode-hook (list (funcall named 'first) (funcall named 'second)))
           (gnosis-study-day-mode-hook (list (funcall named 'mode)))
           (shows (lambda (count)
                    (should (string-search (format "Accepted attempts: %d\n" count)
                                           (buffer-string))))))
      (gnosis-study-day today)
      (let ((view (current-buffer)))
        (funcall shows 2)
        (should-not (buffer-modified-p))
        (gnosis-study-day 19990101)
        (funcall shows 0)
        (gnosis-study-day today)
        (should (eq view (current-buffer)))
        (should (equal '(mode second first) calls))
        (cl-letf (((symbol-function 'gnosis-review-activity)
                   (lambda (&rest _) (error "Query failed")))
                  (before (gnosis-test-study-day-state view)))
          (should-error (call-interactively (key-binding (kbd "g"))))
          (should-error (gnosis-study-day today))
          (should (equal before (gnosis-test-study-day-state view))))
        (rename-buffer " *Renamed owned day*")
        (with-current-buffer (get-buffer-create gnosis-study-day-buffer-name)
          (insert "Unrelated named draft")
          (gnosis-test-study-day-refused today))
        (call-interactively (key-binding (kbd "g")))
        (funcall shows 2)
        (gnosis-test-with-db
          (gnosis-test-study-day-seed)
          ;; Distinguish the two nonempty databases' projected counts.
          (gnosis-sqlite-execute
           gnosis-db "INSERT INTO review_activity_baseline VALUES (?, 4, 0)" (list today))
          (should-error (gnosis-study-day--check-owner) :type 'user-error)
          (call-interactively (key-binding (kbd "g")))
          (should (eq gnosis-db (cdr gnosis-study--day-owner)))
          (funcall shows 6))
        (should (equal evidence (gnosis-test-study-day-snapshot)))))))

(ert-deftest gnosis-study-day-retired-name-reuse-preserves-draft ()
  "Native file association retires the view even after detachment and rename."
  (dolist (detach '(nil t))
    (gnosis-test-study-day
      (let* ((today (gnosis-test-study-day-seed))
             (file (expand-file-name "successor.org" gnosis-dir)))
        (gnosis-study-day today)
        (let ((view (current-buffer)))
          (set-visited-file-name file t)
          (when detach (set-visited-file-name nil t))
          (rename-buffer gnosis-study-day-buffer-name)
          (read-only-mode -1)
          (erase-buffer)
          (insert "Unsaved successor λ\n")
          (gnosis-test-study-day-refused today)
          ;; Giving the successor a distinct name allows a genuinely new view.
          (rename-buffer " *Retired study-day draft*")
          (let ((before (gnosis-test-study-day-state view)))
            (gnosis-study-day today)
            (should-not (eq view (current-buffer)))
            (should (string-search "Accepted attempts: 2" (buffer-string)))
            (should (equal before (gnosis-test-study-day-state view)))))))))

(defun gnosis-test-study-day-transition (transition)
  "Repurpose the current buffer by TRANSITION and leave a draft in it."
  (let ((file (expand-file-name "hook-successor.org" gnosis-dir))
        (gnosis-study-day-mode-hook nil))
    (pcase-exhaustive transition
      ('file (set-visited-file-name file t))
      ('file-roundtrip (set-visited-file-name file t) (set-visited-file-name nil t))
      ('mode (text-mode))
      ('mode-roundtrip (text-mode) (gnosis-study-day-mode))
      ('setup (gnosis-study-day 19990101)))
    (unless (eq transition 'setup)
      (read-only-mode -1)
      (erase-buffer)
      (insert "Hook successor draft λ\n")
      (setq-local header-line-format "Successor header"))))

(ert-deftest gnosis-study-day-hooks-cannot-revive-interrupted-setup ()
  "Keep a successor that a hook made while the view was being set up."
  (pcase-dolist (`(,hook . ,transition)
                 '((gnosis-study-day-mode-hook . file)
                   (gnosis-study-day-mode-hook . file-roundtrip)
                   (gnosis-study-day-mode-hook . mode)
                   (gnosis-study-day-mode-hook . mode-roundtrip)
                   (gnosis-study-day-mode-hook . setup)
                   (change-major-mode-hook . file-roundtrip)
                   (change-major-mode-hook . mode)
                   (change-major-mode-hook . mode-roundtrip)))
    (ert-info ((format "%s in %s" transition hook))
      (gnosis-test-study-day
        (let ((today (gnosis-test-study-day-seed)) view before)
          (cl-progv (list hook)
              (list (list (lambda ()
                            (when (and (not view)
                                       (equal (buffer-name) gnosis-study-day-buffer-name))
                              (setq view (current-buffer))
                              (gnosis-test-study-day-transition transition)
                              (setq before (gnosis-test-study-day-state view))))))
            (should-error (gnosis-study-day today) :type 'user-error))
          (should before)
          (should (equal before (gnosis-test-study-day-state view))))))))

(ert-deftest gnosis-study-day-hook-selecting-a-draft-leaves-it-alone ()
  "A hook that selects another buffer cannot redirect setup or rendering."
  (dolist (hook '(gnosis-study-day-mode-hook change-major-mode-hook))
    (ert-info ((symbol-name hook))
      (gnosis-test-study-day
        (let ((today (gnosis-test-study-day-seed))
              (draft (generate-new-buffer " *Unrelated draft*"))
              view before)
          (with-current-buffer draft
            (text-mode)
            (insert "Unrelated draft λ\n")
            (setq-local header-line-format "Unrelated draft header"))
          (setq before (gnosis-test-study-day-state draft))
          (cl-progv (list hook)
              (list (list (lambda ()
                            (when (and (not view)
                                       (equal (buffer-name) gnosis-study-day-buffer-name))
                              (setq view (current-buffer))
                              (switch-to-buffer draft)))))
            (if (eq hook 'change-major-mode-hook)
                (should-error (gnosis-study-day today) :type 'user-error)
              (gnosis-study-day today)
              (should (eq view (current-buffer)))
              (should (string-search "Accepted attempts: 2" (buffer-string)))))
          (should view)
          (should (equal before (gnosis-test-study-day-state draft))))))))

(provide 'gnosis-test-study-day)
;;; gnosis-test-study-day.el ends here
