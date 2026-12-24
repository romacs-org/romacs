;;; gnosis-test-practice-coaching.el --- Accepted coaching evidence -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

(require 'gnosis-test-agent)
(require 'gnosis-review-test-support)

(ert-deftest gnosis-coaching-unlimited-native-retries-and-reopen ()
  (gnosis-test-agent
    (gnosis-test--add-basic-thema "A" "a" nil nil 101)
    (gnosis-test--add-basic-thema "B" "b" nil nil 102)
    (let* ((before (gnosis-test-agent-snapshot))
           (session (gnosis-test-agent-start
                     '(101 102) '(:successes-after-failure 1 :max-attempts-per-thema nil)))
           (answers (append (make-list 12 "wrong") '("a" "b"))))
      (dotimes (_ 12) (gnosis-test-agent-grade nil))
      (should (equal [101 102] (plist-get (gnosis-agent-status session) :remaining-ids)))
      (gnosis-sqlite-close gnosis-db)
      (setq gnosis-db (gnosis-sqlite-open gnosis-test--db-file))
      (should-not (plist-get (plist-get (gnosis-agent-status session) :policy) :max-attempts-per-thema))
      (gnosis-agent-resume session)
      (cl-letf (((symbol-function 'gnosis--read-string-with-input-method)
                 (lambda (&rest _) (or (pop answers) (ert-fail "Unexpected retry"))))
                ((symbol-function 'gnosis-review--read-action) (lambda (&rest _) ?n)))
        (gnosis-agent--launch (car gnosis-agent--launches)))
      (should-not answers)
      (should (equal "completed" (plist-get (gnosis-agent-status session) :status)))
      (should (equal before (gnosis-test-agent-snapshot)))
      (should (string-match-p "\"max-attempts-per-thema\":null"
                              (json-serialize (gnosis-agent-results session)
                                              :false-object :false :null-object nil)))
      (with-current-buffer "*Gnosis Study Summary*"
        (should (string-match-p "cap: unlimited" (buffer-string)))))))

(defun gnosis-test-coaching-item (session)
  "Return the first item from exact SESSION's public result."
  (aref (plist-get (gnosis-agent-results session) :items) 0))

(ert-deftest gnosis-coaching-typed-response-context-and-corrections ()
  (gnosis-test-agent
    (gnosis-test--add-basic-thema "Question λ" "correct" nil nil 101)
    (gnosis-update 'themata '(= hypothesis '("Shown hint")) '(= id 101))
    (gnosis-update 'themata '(= accepted-aliases '("alias")) '(= id 101))
    (gnosis-update 'extras '(= parathema "Explanation [[id:synthetic][Source]]") '(= id 101))
    (let* ((session (gnosis-test-agent-start
                     '(101) '(:successes-after-failure 1 :max-attempts-per-thema nil)))
           (answers '("Wrong λ\nsecond line" "alias")))
      (cl-letf (((symbol-function 'gnosis--read-string-with-input-method)
                 (lambda (&rest _) (pop answers)))
                ((symbol-function 'gnosis-review--read-action) (lambda (&rest _) ?n)))
        (gnosis-agent--launch (car gnosis-agent--launches)))
      (let* ((item (gnosis-test-coaching-item session))
             (events (plist-get item :events))
             (encounter (plist-get (aref events 0) :encounter)))
        (should (equal "Wrong λ\nsecond line" (plist-get (plist-get encounter :response) :text)))
        (should (equal "Question λ" (plist-get encounter :prompt)))
        (should (equal ["correct"] (plist-get encounter :expected-answers)))
        (should (equal ["alias"] (plist-get encounter :accepted-aliases)))
        (should (equal ["Shown hint"] (plist-get encounter :hints-available)))
        (should (equal ["Shown hint"] (plist-get encounter :hints-shown)))
        (should (equal "Explanation [[id:synthetic][Source]]" (plist-get encounter :parathema)))
        (should-not (plist-get encounter :coaching))
        (should (equal "failure" (plist-get item :first-outcome)))
        (should (= 2 (plist-get item :attempts-to-first-correct)))
        (should (= 1 (plist-get item :retries-to-first-correct)))
        (gnosis-review-undo)
        (let ((after (gnosis-test-coaching-item session)))
          (should (= 2 (plist-get after :total-attempts)))
          (should (= 1 (plist-get after :attempts)))
          (should-not (plist-get after :attempts-to-first-correct))
          (should (equal encounter (plist-get (aref (plist-get after :events) 0) :encounter)))))
      (mapc #'gnosis-agent--release (copy-sequence gnosis-agent--launches))
      (let ((before (gnosis-agent-results session)))
        (gnosis-sqlite-close gnosis-db)
        (setq gnosis-db (gnosis-sqlite-open gnosis-test--db-file))
        (gnosis-db-init)
        (should (equal before (gnosis-agent-results session)))))))

(ert-deftest gnosis-coaching-native-edit-retains-answered-facts ()
  (dolist (final '(?n ?q))
    (gnosis-test-agent
      (gnosis-test-content--add "basic")
      (let ((session (gnosis-test-agent-start '(222))))
        (with-temp-buffer
          (gnosis-mode)
          (setq-local gnosis-review--state (gnosis-review--read-session))
          (let* ((answer (gnosis-test-content--answer "basic" nil "wrong"))
                 (original (copy-tree (plist-get (cdr answer) :encounter) t))
                 (accepted
                  (gnosis-test-content--edit-actions
                   answer '((("Keimenon" . "The new answer") ("Answer" . "new")
                             ("Parathema" . "New explanation"))) (list final))))
            (gnosis-review-result 222 (car accepted) (cdr accepted))
            (let ((encounter (plist-get
                              (aref (plist-get (gnosis-test-coaching-item session) :events) 0)
                              :encounter)))
              (should (equal original encounter))
              (should (equal "The old answer" (plist-get encounter :prompt)))
              (should (equal ["old"] (plist-get encounter :expected-answers)))
              (should (equal "wrong" (plist-get (plist-get encounter :response) :text)))
              (should (equal "Explanation" (plist-get encounter :parathema)))
              (should (equal "failure" (plist-get encounter :original-outcome)))
              (should (equal "The new answer" (gnosis-get 'keimenon 'themata '(= id 222)))))))))))

(ert-deftest gnosis-coaching-unknown-evidence-and-incomplete-policy-fail-closed ()
  (gnosis-test-agent
    (gnosis-test--add-basic-thema "A" "a" nil nil 101)
    (let ((session (gnosis-test-agent-start '(101))))
      (gnosis-test-agent-grade nil)
      (should-not (plist-get (aref (plist-get (gnosis-test-coaching-item session) :events) 0)
                            :encounter))
      (let ((event (gnosis-get 'event-id 'practice-events)))
        (gnosis-sqlite-execute gnosis-db "INSERT INTO practice_encounters VALUES (?, ?)"
                               (list event '(:version 99))))
      (should-error (gnosis-agent-results session))
      (let* ((data (gnosis-get 'data 'study-history `(= session-id ,session)))
             (policy (plist-get data :policy)))
        (setf (plist-get data :policy) (seq-take policy 6))
        (gnosis-update 'study-history `(= data ',data) `(= session-id ,session))
        (should-error (gnosis-agent-status session))))))

(provide 'gnosis-test-practice-coaching)
;;; gnosis-test-practice-coaching.el ends here
