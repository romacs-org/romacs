;;; gnosis-test-leech.el --- Leech detection and tutor rework -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; The pure leech rule, the agent query with recent wrong answers, the
;; feedback note and `w' request through the native review loop, request
;; stubs in the inbox, tutor proposals (split, replace, annotate) and the
;; batch report/propose entry points.

;;; Code:

(require 'ert)
(require 'json)
(require 'gnosis-review-test-support)
(require 'gnosis-inbox)
(require 'gnosis-leech)

(defun gnosis-test-leech--day (days-ago)
  "Return the YYYYMMDD day DAYS-AGO days before today."
  (let ((time (time-subtract nil (days-to-time days-ago))))
    (string-to-number (format-time-string "%Y%m%d" time))))

(defun gnosis-test-leech--at-us (days-ago &optional offset)
  "Return microseconds at local noon DAYS-AGO days before today, plus OFFSET."
  (+ (car (time-convert (gnosis-scheduler--day-time (gnosis-test-leech--day days-ago))
                        1000000))
     (or offset 0)))

(defun gnosis-test-leech--fail (id days-ago &optional success)
  "Accept a scheduled failure (or SUCCESS) of ID DAYS-AGO days ago.
Return the event ID."
  (let ((event (gnosis-scheduler-event-id)))
    (gnosis-scheduler-accept-review event id (if success 'success 'failure)
                                    (gnosis-test-leech--at-us days-ago)
                                    (gnosis-test-leech--day days-ago))
    event))

(defun gnosis-test-leech--card (id keimenon answer failures &optional parathema)
  "Add basic card ID with KEIMENON and ANSWER and FAILURES past lapses.
PARATHEMA is its explanation."
  (gnosis-test--add-basic-thema keimenon answer '("anatomy") parathema id)
  (cl-loop for i from 0 below failures
           collect (gnosis-test-leech--fail id (- 40 (* i 6)))))

(defun gnosis-test-leech--practice (id text days-ago &optional success)
  "Record a practice answer TEXT for ID DAYS-AGO days ago; return event ID."
  (let ((event (gnosis-scheduler-event-id))
        (answer (gnosis-get 'answer 'themata `(= id ,id))))
    (gnosis-study-accept-practice
     (list :mode 'practice :event-id event :thema-id id
           :session-id (gnosis-scheduler-event-id) :attempt 1
           :reviewed-at-us (gnosis-test-leech--at-us days-ago 7)
           :outcome (if success 'success 'failure)
           :encounter (list :version 1 :kind "basic" :prompt "Q"
                            :hypothesis [] :expected-answers (vconcat answer)
                            :accepted-aliases [] :hints-available [] :hints-shown []
                            :original-outcome (if success "success" "failure")
                            :response (list :kind "text" :text text)
                            :coaching nil :parathema nil :review-image nil
                            :match-rule (list :kind "exact"))))
    event))

(defmacro gnosis-test-leech (&rest body)
  "Run BODY with isolated data and owned buffers."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let ((buffers (buffer-list))
           (gnosis-review-buffer-name "*Gnosis Leech Test*")
           (gnosis-review--running nil)
           (gnosis-new-themata-limit nil)
           (gnosis-center-content nil)
           (gnosis-monkeytype-enable nil)
           (register-alist nil))
       (save-window-excursion
         (unwind-protect (progn ,@body)
           (dolist (buffer (seq-difference (buffer-list) buffers))
             (when (buffer-live-p buffer) (kill-buffer buffer))))))))

(defun gnosis-test-leech--entries ()
  "Return parsed inbox entries."
  (gnosis-inbox-parse (gnosis-inbox--read (gnosis-inbox-file))))

(defun gnosis-test-leech--statuses (results)
  "Return the status symbols of RESULTS."
  (mapcar (lambda (result) (plist-get result :status)) results))

(defun gnosis-test-leech--requested ()
  "Return the targets of open rework requests."
  (mapcar (lambda (request) (plist-get request :target)) (gnosis-leech-requests)))

(ert-deftest gnosis-test-leech-rule ()
  "Lapses, hard lapses and stuck stability each make a leech."
  (pcase-dolist (`(,reasons . ,state)
                 '((nil)
                   (nil :lapses 0 :reps 0)
                   (nil :lapses 3 :difficulty 7.9 :reps 7 :stability 1.0)
                   (nil :lapses 2 :difficulty 9.0 :reps 8 :stability 2.0)
                   ((lapses) :lapses 4 :difficulty 5.0 :reps 6 :stability 9.0)
                   ((difficulty) :lapses 3 :difficulty 8.0 :reps 5 :stability 9.0)
                   ((stability) :lapses 2 :difficulty 6.0 :reps 8 :stability 1.5)
                   ((lapses difficulty stability)
                    :lapses 6 :difficulty 9.1 :reps 9 :stability 0.5)))
    (ert-info ((format "%S" state))
      (should (equal reasons (gnosis-leech-reasons state)))))
  (let ((gnosis-leech-lapses 2))
    (should (gnosis-leech-p '(:lapses 2 :difficulty 3.0 :reps 3 :stability 5.0)))))

;;; Agent query

(ert-deftest gnosis-test-leech-query ()
  "Leeches come with content, evidence, revision and recent wrong answers."
  (gnosis-test-leech
    (let ((ids (lambda (&rest args)
                 (mapcar (lambda (l) (plist-get l :id)) (apply #'gnosis-leeches args))))
          (wrong (lambda ()
                   (mapcar (lambda (w) (list (plist-get w :source) (plist-get w :response)))
                           (plist-get (car (gnosis-leeches)) :recent-wrong))))
          (events (gnosis-test-leech--card 101 "Which nerve supplies the deltoid?" "axillary" 4
                                           "C5-C6 via the posterior cord.")))
      (gnosis-test-leech--card 102 "Which artery runs in the spiral groove?" "profunda brachii" 1)
      (gnosis-test-leech--card 103 "Suspended leech" "x" 5)
      (gnosis-toggle-suspend-themata '(103) 1 t)
      (gnosis-test-leech--practice 101 "musculocutaneous" 3)
      (gnosis-test-leech--practice 101 "radial" 2)
      (gnosis-test-leech--practice 101 "axillary" 2 t)
      (gnosis-study-void-practice (gnosis-scheduler-event-id)
                                  (gnosis-test-leech--practice 101 "ulnar" 1))
      (should (equal '(101) (funcall ids)))
      (should (equal '(103 101) (funcall ids :include-suspended t)))
      (should (equal '(102) (funcall ids :ids '(102) :all t)))
      (let ((leech (car (gnosis-leeches))))
        (should (equal (list "basic" "Which nerve supplies the deltoid?" '("axillary")
                             "C5-C6 via the posterior cord." '("anatomy") 4
                             (gnosis-inbox--revision 101) nil 0 nil)
                       (mapcar (lambda (key) (plist-get leech key))
                               '(:type :keimenon :answer :parathema :tags :lapses
                                 :revision :request :proposals :rejected))))
        (should (memq 'lapses (plist-get leech :reasons)))
        (should (stringp (plist-get leech :draft))))
      ;; Newest first, without correct and voided answers.
      (should (equal '((practice "radial") (practice "musculocutaneous")) (funcall wrong)))
      ;; Scheduled answers are read only once their optional table exists.
      (gnosis-sqlite-execute
       gnosis-db "CREATE TABLE review_encounters (event_id TEXT PRIMARY KEY NOT NULL,
                                                  data TEXT NOT NULL)")
      (gnosis-sqlite-execute
       gnosis-db "INSERT INTO review_encounters VALUES (?, ?)"
       (list (car (last events))
             (list :version 1 :kind "basic" :hypothesis [] :expected-answers ["axillary"]
                   :response (list :kind "text" :text "long thoracic"))))
      (should (equal '((practice "radial") (practice "musculocutaneous")
                       (scheduled "long thoracic"))
                     (funcall wrong)))
      (let ((gnosis-leech-recent-limit 1))
        (should (equal '((practice "radial")) (funcall wrong))))
      ;; A card that cannot be written as Org keeps its place and evidence.
      (gnosis-sqlite-execute gnosis-db "INSERT INTO thema_tag VALUES (101, 'upper-limb')")
      (let ((leech (car (gnosis-leeches))))
        (should (= 101 (plist-get leech :id)))
        (should-not (plist-get leech :draft))
        (should (string-match-p "upper-limb" (plist-get leech :draft-error)))))))

;;; Requests and proposals

(defun gnosis-test-leech--split-drafts ()
  "Return two split drafts for card #101 at its current revision."
  (cl-loop for (keimenon answer) in '(("Which cord gives rise to the axillary nerve?"
                                       "posterior cord")
                                      ("Which muscle does it supply besides teres minor?"
                                       "deltoid"))
           collect (list :type "basic" :keimenon keimenon :answer (list answer)
                         :tags '("anatomy") :target-revision (gnosis-inbox--revision 101))))

(ert-deftest gnosis-test-leech-request-to-approved-split ()
  "A request is a content-free stub that a proposal closes."
  (gnosis-test-leech
    (gnosis-test-leech--card 101 "Deltoid nerve?" "axillary" 4)
    (let ((rows (gnosis-test-content--evidence)))
      (should (eq 'added (plist-get (gnosis-leech-request 101 "4 lapses") :status)))
      (should (eq 'exists (plist-get (gnosis-leech-request 101 "4 lapses") :status)))
      (should-error (gnosis-leech-request 999) :type 'user-error)
      (should (equal rows (gnosis-test-content--evidence))))
    (should (equal '((requested 101 "4 lapses"))
                   (mapcar (lambda (e) (list (plist-get e :state) (plist-get e :target)
                                             (plist-get e :reason)))
                           (gnosis-test-leech--entries))))
    (should-not (string-match-p "Deltoid\\|axillary" (gnosis-inbox--read (gnosis-inbox-file))))
    (should (= 0 (gnosis-inbox-count)))
    (should (equal '(101) (gnosis-test-leech--requested)))
    (should (eq 'requested (plist-get (plist-get (car (gnosis-leeches)) :request) :state)))
    (should (equal '(added added)
                   (gnosis-test-leech--statuses
                    (gnosis-leech-propose 101 (gnosis-test-leech--split-drafts)
                                          :kind "rework-split" :agent "claude/tutor"
                                          :reason "two facts in one card"))))
    (should-not (gnosis-leech-requests))
    (let ((leech (car (gnosis-leeches))))
      (should-not (plist-get leech :request))
      (should (= 2 (plist-get leech :proposals))))
    (gnosis-inbox)
    (gnosis-inbox-reject "trivial")
    (should (equal '((:kind "rework-split" :reason "trivial"))
                   (plist-get (car (gnosis-leeches)) :rejected)))
    (should-not (gnosis-suspended-p 101))
    (gnosis-inbox-accept)
    (should (gnosis-suspended-p 101))
    (should (equal '(proposed rejected applied)
                   (mapcar (lambda (e) (plist-get e :state)) (gnosis-test-leech--entries))))))

(ert-deftest gnosis-test-leech-propose-refuses-stale-revision ()
  "A rework written against an older revision, or none, changes nothing."
  (gnosis-test-leech
    (gnosis-test-leech--card 101 "Deltoid nerve?" "axillary" 4)
    (gnosis-leech-request 101)
    (let ((stale (gnosis-test-leech--split-drafts)))
      (gnosis-update 'themata '(= keimenon "Deltoid and teres minor nerve?") '(= id 101))
      (let ((inbox (gnosis-inbox--read (gnosis-inbox-file)))
            (rows (gnosis-test-content--evidence)))
        (pcase-dolist (`(,propose ,kind ,drafts)
                       `((gnosis-leech-propose "rework-replace" ,(list (car stale)))
                         (gnosis-leech-propose "rework-split" ,stale)
                         (gnosis-inbox-propose-rework "rework-replace" ,(list (car stale)))
                         (gnosis-leech-propose
                          "rework-replace" ((:type "basic" :keimenon "Q?" :answer ("a"))))))
          (ert-info ((format "%s %s %S" propose kind drafts))
            (should-error (funcall propose 101 drafts :kind kind :agent "a" :reason "r")
                          :type 'user-error)
            (should (equal inbox (gnosis-inbox--read (gnosis-inbox-file))))
            (should (equal rows (gnosis-test-content--evidence)))))))))

(ert-deftest gnosis-test-leech-revision-covers-each-field ()
  "A change of any single content field makes an earlier rework stale."
  (pcase-dolist (`(,table ,column ,value)
                 '((themata "type" "cloze") (themata "keimenon" "Other")
                   (themata "hypothesis" ("Other")) (themata "answer" ("Other"))
                   (themata "accepted_aliases" ("Other")) (themata "rubric" "Other")
                   (extras "parathema" "Other") (extras "review_image" "other.png")
                   (thema_tag "tag" "other")))
    (ert-info (column)
      (gnosis-test-leech
        (gnosis-test--add-basic-thema "Deltoid nerve?" "axillary" '("anatomy") "C5-C6." 101)
        (let ((stale (gnosis-test-leech--split-drafts)))
          (gnosis-sqlite-execute gnosis-db (format "UPDATE %s SET %s = ?" table column)
                                 (list value))
          (should-error (gnosis-leech-propose 101 stale :kind "rework-split" :agent "a" :reason "r")
                        :type 'user-error)
          (should-not (file-exists-p (gnosis-inbox-file))))))))

(ert-deftest gnosis-test-leech-propose-distinct-repairs ()
  "Distinct additions are distinct proposals; history does not close requests."
  (gnosis-test-leech
    (gnosis-test--add-basic-thema "Question?" "answer" '("test") "Original." 101)
    (let ((propose (lambda (addition)
                     (gnosis-test-leech--statuses
                      (gnosis-leech-propose 101 (list (gnosis-leech-annotation-draft 101 addition))
                                            :kind "rework-annotate"
                                            :agent "claude/tutor" :reason "x")))))
      (should (equal '((added) (added) (duplicate))
                     (mapcar propose '("Mnemonic A." "Prerequisite B." "Mnemonic A."))))
      (gnosis-inbox)
      (gnosis-inbox-reject "not useful")
      (gnosis-inbox-reject "not useful")
      ;; Repeating a rejected draft keeps the request; a new repair closes it.
      (gnosis-leech-request 101 "try another")
      (should (equal '(duplicate) (funcall propose "Prerequisite B.")))
      (should (equal '(101) (gnosis-test-leech--requested)))
      (should (equal '(added) (funcall propose "Contrast C.")))
      (should-not (gnosis-leech-requests)))))

(ert-deftest gnosis-test-leech-annotate-accept ()
  "Accepting adds to the target's explanation once and keeps its schedule.
Another card already holds the annotated text and is never taken for it."
  (dolist (before '(nothing committed target-edited))
    (ert-info ((symbol-name before))
      (gnosis-test-leech
        (gnosis-test-leech--card 101 "Deltoid nerve?" "axillary" 4 "C5-C6.")
        (gnosis-test-leech--practice 101 "radial" 1)
        (gnosis-test--add-basic-thema "Deltoid nerve?" "axillary" '("anatomy")
                                      "C5-C6.\n\nMnemonic." 102)
        (gnosis-leech-propose 101 (list (gnosis-leech-annotation-draft 101 "Mnemonic."))
                              :kind "rework-annotate" :agent "claude/tutor" :reason "more")
        (let* ((entry (car (gnosis-test-leech--entries)))
               (state (lambda ()
                        (list (gnosis-select '* 'scheduler-state)
                              (sqlite-select gnosis-db "SELECT * FROM review_events")
                              (gnosis-select '* 'themata))))
               (schedule (funcall state)))
          (pcase before
            ;; The database commit succeeded but inbox settlement did not.
            ('committed
             (gnosis-inbox--commit entry (list (gnosis-inbox--effective-thema entry))))
            ('target-edited (gnosis-update 'extras '(= parathema "Edited.") '(= id 101))))
          (gnosis-inbox)
          (when (eq before 'nothing)
            (dolist (shown '("adds to #101" "schedule kept" "4 lapses" "radial" "Mnemonic"))
              (should (string-match-p shown (buffer-string)))))
          (if (eq before 'target-edited)
              (should-error (gnosis-inbox-accept) :type 'user-error)
            (gnosis-inbox-accept))
          (should (equal schedule (funcall state)))
          (should (equal (if (eq before 'target-edited)
                             '("Edited." (pending 101 nil))
                           '("C5-C6.\n\nMnemonic." (applied 101 (101))))
                         (cons (gnosis-get 'parathema 'extras '(= id 101))
                               (mapcar (lambda (e) (list (plist-get e :state) (plist-get e :target)
                                                         (plist-get e :themata)))
                                       (gnosis-test-leech--entries)))))
          (should (equal "C5-C6.\n\nMnemonic." (gnosis-get 'parathema 'extras '(= id 102)))))))))

(ert-deftest gnosis-test-leech-annotate-refuses-body-changes ()
  "An annotate draft may only append to the explanation."
  (gnosis-test-leech
    (gnosis-test-leech--card 101 "Deltoid nerve?" "axillary" 4 "C5-C6.")
    (let ((rows (gnosis-test-content--evidence))
          (changes '((:keimenon "Changed?") (:answer ("radial")) (:tags ("other"))
                     (:aliases ("circumflex")) (:parathema "Gone.") (:parathema "C5-C6."))))
      (should (equal (mapcar (lambda (_) 'added) changes)
                     (gnosis-test-leech--statuses
                      (gnosis-leech-propose
                       101 (mapcar (lambda (change)
                                     (plist-put (append (list :span (format "%S" change))
                                                        (gnosis-leech-annotation-draft 101 "More."))
                                                (car change) (cadr change)))
                                   changes)
                       :kind "rework-annotate" :agent "claude/tutor" :reason "x"))))
      (cl-loop for entry in (gnosis-test-leech--entries) for change in changes
               do (ert-info ((format "%S" change))
                    (should-error (gnosis-inbox-apply entry) :type 'user-error)))
      (should (equal rows (gnosis-test-content--evidence))))))

;;; Feedback note and the `w' key

(ert-deftest gnosis-test-leech-note ()
  "The note appears for a wrong answer whose projected state is a leech."
  (gnosis-test-leech
    (gnosis-test-leech--card 101 "Deltoid nerve?" "axillary" 3)
    (gnosis-test-leech--card 102 "Deltoid nerve?" "axillary" 1)
    (let ((leech '(:preview (:lapses-after 4 :reps-after 5 :difficulty 6.0 :stability 1.0)))
          (plain '(:preview (:lapses-after 2 :reps-after 5 :difficulty 6.0 :stability 3.0))))
      (should (string-match-p "leech · 4 lapses" (gnosis-leech-note 101 leech)))
      (should-not (gnosis-leech-note 101 plain))
      (should-not (gnosis-leech-note 101 (append '(:local-owner t) leech)))
      ;; Practice results read the stored state: three real failures make
      ;; FSRS difficulty high enough for the hard-lapses rule.
      (should (string-match-p "3 lapses · difficulty"
                              (gnosis-leech-note 101 '(:mode practice))))
      (should-not (gnosis-leech-note 102 '(:mode practice))))))

(ert-deftest gnosis-test-leech-feedback-request ()
  "A wrong due answer that makes a leech offers w, which only requests."
  (dolist (failures '(3 1))
    (ert-info ((format "%d earlier lapses" failures))
      (gnosis-test-leech
        (gnosis-test-leech--card 101 "Which nerve supplies the deltoid?" "axillary" failures)
        (let ((leech (= failures 3)) rows notes)
          ;; The failed card returns later in the batch and is then answered.
          (gnosis-test-drive
           '("radial" "axillary")
           (list (lambda () (push (buffer-string) notes)
                   (setq rows (gnosis-test-content--evidence))
                   (if leech (call-interactively (key-binding "w"))
                     (should-error (call-interactively #'gnosis-leech-request-rework)
                                   :type 'user-error))
                   (push (buffer-string) notes)
                   (should (equal rows (gnosis-test-content--evidence))))
                 "n"
                 (lambda () (should-not (string-match-p "leech" (buffer-string))))
                 "n")
           (lambda ()
             (cl-letf (((symbol-function 'gnosis-review--feedback-show) #'ignore))
               (gnosis-review-loop '(101) 'due))))
          (should (equal (if leech '("rework requested" "w ask tutor to rework") '(nil nil))
                         (mapcar (lambda (text)
                                   (and (string-match "⚑ leech · 4 lapses · .*?\\(rework requested\\|w ask tutor to rework\\)" text)
                                        (match-string 1 text)))
                                 notes)))
          (should (equal (and leech '(101)) (gnosis-test-leech--requested)))
          ;; The wrong answer was accepted as usual, then the retry.
          (should (equal (append (make-list (1+ failures) '(1)) '((3)))
                         (sqlite-select gnosis-db "SELECT rating FROM review_events
                                                    ORDER BY reviewed_at_us"))))))))

;;; Batch entry points

(defun gnosis-test-leech--batch (function dir &rest args)
  "Run batch FUNCTION here with GNOSIS_DIR DIR and ARGS; return (EXIT . JSON)."
  (let* ((process-environment (cons (concat "GNOSIS_DIR=" dir) process-environment))
         (command-line-args-left args)
         exit
         (output (with-output-to-string
                   (cl-letf (((symbol-function 'kill-emacs)
                              (lambda (&optional code) (throw 'exit code))))
                     (setq exit (catch 'exit (funcall function)))))))
    (cons exit (json-parse-string output :object-type 'plist :array-type 'list))))

(defun gnosis-test-leech--write-draft (draft addition)
  "Write report DRAFT with ADDITION to its explanation; return the file."
  (let ((file (expand-file-name "drafts.org" gnosis-dir)))
    (with-temp-file file
      (insert (string-replace "C5-C6." (concat "C5-C6." addition) draft))
      (goto-char (point-min))
      (re-search-forward "^:END:")
      (beginning-of-line)
      (insert ":GNOSIS_AGENT: claude/tutor\n:GNOSIS_REASON: mnemonic\n"))
    file))

(ert-deftest gnosis-test-leech-batch-process-reports ()
  "A fresh batch process reads the requests without changing anything."
  (gnosis-test-leech
    (gnosis-test-leech--card 101 "Deltoid nerve?" "axillary" 4 "C5-C6.")
    (gnosis-test-leech--practice 101 "radial" 1)
    (gnosis-leech-request 101 "4 lapses")
    (let ((state (lambda () (list (gnosis-test-content--evidence)
                                  (sqlite-select gnosis-db "PRAGMA user_version")
                                  (gnosis-inbox--read (gnosis-inbox-file)))))
          (process-environment (cons (concat "GNOSIS_DIR=" gnosis-dir) process-environment))
          before)
      (setq before (funcall state))
      (with-temp-buffer
        (should (= 0 (call-process
                      (expand-file-name invocation-name invocation-directory)
                      nil (list t nil) nil "-Q" "--batch"
                      "-L" (file-name-directory (locate-library "gnosis"))
                      "-L" (file-name-directory (locate-library "keymap-popup"))
                      "-l" "gnosis-leech" "-f" "gnosis-leech-batch-report")))
        (let* ((json (json-parse-string (buffer-string) :object-type 'plist :array-type 'list))
               (request (car (plist-get json :requests))))
          (should (stringp (plist-get json :instructions)))
          (should (equal (list 101 "Deltoid nerve?" (gnosis-inbox--revision 101)
                               (plist-get (car (gnosis-leeches)) :draft))
                         (mapcar (lambda (key) (plist-get request key))
                                 '(:id :keimenon :revision :draft))))
          (should (equal '("radial") (mapcar (lambda (w) (plist-get w :response))
                                             (plist-get request :recent-wrong))))))
      (should (equal before (funcall state))))))

(ert-deftest gnosis-test-leech-batch-propose ()
  "The tutor's edited drafts queue once and close the request.
A missing directory or database is refused, as is a changed card."
  (gnosis-test-leech
    (should (= 2 (car (gnosis-test-leech--batch #'gnosis-leech-batch-report nil))))
    (let ((empty (expand-file-name "empty/" gnosis-dir)))
      (make-directory empty)
      (should (= 2 (car (gnosis-test-leech--batch #'gnosis-leech-batch-report empty))))
      (should-not (directory-files empty nil directory-files-no-dot-files-regexp)))
    (should (= 2 (car (gnosis-test-leech--batch #'gnosis-leech-batch-propose gnosis-dir))))
    (gnosis-test-leech--card 101 "Deltoid nerve?" "axillary" 4 "C5-C6.")
    (gnosis-leech-request 101 "4 lapses")
    (let* ((rows (gnosis-test-content--evidence))
           (draft (plist-get (car (gnosis-leeches)) :draft))
           (propose (lambda (addition)
                      (let ((run (gnosis-test-leech--batch
                                  #'gnosis-leech-batch-propose gnosis-dir
                                  (gnosis-test-leech--write-draft draft addition))))
                        (cons (car run) (gnosis-test-leech--statuses
                                         (plist-get (cdr run) :results)))))))
      (should (equal '(0 "added") (funcall propose "\n\nMnemonic: wraps the surgical neck.")))
      (should (equal '(0 "duplicate") (funcall propose "\n\nMnemonic: wraps the surgical neck.")))
      (should (equal rows (gnosis-test-content--evidence)))
      (should-not (gnosis-leech-requests))
      ;; The card changes after the report.
      (gnosis-update 'extras '(= parathema "Edited.") '(= id 101))
      (should (equal '(1 "invalid") (funcall propose "\n\nAnother.")))
      (should (= 1 (gnosis-inbox-count))))))

(provide 'gnosis-test-leech)
;;; gnosis-test-leech.el ends here
