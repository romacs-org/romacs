;;; gnosis-test-review.el --- Tests for gnosis-review.el  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Which cards are due, and how a batch's queue advances.

;;; Code:

(require 'ert)
(require 'gnosis)
(require 'gnosis-review)

(require 'gnosis-test-helpers)

(ert-deftest gnosis-test-review-reads-only-scheduler-authority ()
  "Due, overdue, new and suspended cards follow the scheduler's rows."
  (gnosis-test-with-db
    (pcase-dolist (`(,id ,reps ,offset ,suspended)
                   '((101 5 -1 0) (102 0 0 0) (103 1 1 0) (104 1 -1 1)))
      (gnosis-test--add-basic-thema "Q" "A" nil nil id suspended)
      (gnosis-sqlite-execute
       gnosis-db "UPDATE scheduler_state SET reps = ?, due_day = ? WHERE thema_id = ?"
       (list reps (gnosis--date-to-int (gnosis-date offset)) id)))
    (let ((ids '(101 102 103 104))
          (gnosis-new-themata-limit nil))
      (pcase-dolist (`(,predicate ,expected)
                     '((gnosis-review-is-due-today-p (101 102 104))
                       (gnosis-review-is-due-p (101 102))
                       (gnosis-review-is-thema-new-p (102))
                       (gnosis-suspended-p (104))))
        (ert-info ((symbol-name predicate))
          (should (equal expected (seq-filter predicate ids)))))
      (should (equal '(101) (gnosis-review-get-overdue-themata)))
      (should (= 1 (gnosis-review-count-overdue)))
      (should (equal '(102) (gnosis-get-themata-by-reviews 0)))
      (pcase-dolist (`(,new-first ,expected) '((t (102 101)) (nil (101 102))))
        (let ((gnosis-review-new-first new-first))
          (should (equal expected (gnosis-review-get-due-themata))))))))

(ert-deftest gnosis-test-review-suspension-rejects-invalid-value ()
  "Reject invalid suspension values without changing scheduler state."
  (gnosis-test-with-db
    (let ((id (gnosis-test--add-basic-thema "Q" "A"))
          (other (gnosis-test--add-basic-thema "Other" "A")))
      ;; Emacs 29 assertions can enter the debugger before a condition handler.
      (let ((debug-on-error nil))
        (should-error (gnosis-toggle-suspend-themata (list id) 2 t)))
      (should-not (gnosis-suspended-p id))
      (gnosis-toggle-suspend-themata (list id) 1 t)
      (should (gnosis-suspended-p id))
      (should-not (gnosis-suspended-p other))
      (gnosis-toggle-suspend-themata (list id) 0 t)
      (should-not (gnosis-suspended-p id)))))

(defun gnosis-test-review--queue (ids turns &optional suspended)
  "Run a batch of IDS that is not saved, answering TURNS.
Each turn is (ID SUCCESS DISPOSITION); a disposition of `quit' leaves the
review.  SUSPENDED cards are suspended during their feedback.  Return
\(SEEN REVIEWED TOTAL REMAINING REQUEUED SKIPPED)."
  (let ((state (gnosis-review-state-create
                :reviewed 0 :total (length ids) :remaining ids))
        turn seen)
    (cl-letf (((symbol-function 'gnosis-study-eligible-p) (lambda (_) t))
              ((symbol-function 'gnosis-review--display-thema)
               (lambda (id)
                 (setq turn (pop turns))
                 (should (eql id (car turn)))
                 (push id seen)
                 (list "basic" (cons (nth 1 turn) nil))))
              ((symbol-function 'gnosis-review-actions)
               (lambda (&rest _)
                 (if (eq (nth 2 turn) 'quit) (throw 'review-loop 'quit) (nth 2 turn))))
              ((symbol-function 'gnosis-suspended-p) (lambda (id) (memq id suspended)))
              ((symbol-function 'get-register) #'ignore))
      (catch 'review-loop (gnosis-review-session state)))
    (should-not turns)
    (list (nreverse seen) (gnosis-review-state-reviewed state)
          (gnosis-review-state-total state) (gnosis-review-state-remaining state)
          (gnosis-review-state-requeued state) (gnosis-review-state-skipped state))))

(ert-deftest gnosis-test-review-unsaved-queue-follows-final-ratings ()
  "Retry a card once when its final rating is a failure and it still exists."
  (pcase-dolist (`(,name ,ids ,turns ,suspended ,expected)
                 '(("failure retried once" (1 2)
                    ((1 nil (:rating 1)) (2 t (:rating 3)) (1 nil (:rating 1)))
                    nil ((1 2 1) 3 3 nil (1) nil))
                   ("overridden both ways" (1 2)
                    ((1 nil (:rating 3)) (2 t (:rating 1)) (2 t (:rating 3)))
                    nil ((1 2 2) 3 3 nil (2) nil))
                   ("quit" (1 2) ((1 nil quit)) nil ((1) 0 2 (1 2) nil nil))
                   ("deleted" (1) ((1 nil :deleted)) nil ((1) 0 1 nil nil (1)))
                   ("suspended" (1) ((1 nil (:rating 1))) (1) ((1) 1 1 nil nil nil))))
    (ert-info (name)
      (should (equal expected (gnosis-test-review--queue ids turns suspended))))))

(ert-deftest gnosis-test-review-queue-mismatch-precedes-effects ()
  "Reject an out-of-order thema before display or action effects."
  (let ((state (gnosis-review-state-create :reviewed 0 :total 1 :remaining '(1)))
        (effect (lambda (&rest _) (ert-fail "Out-of-order card reached the user"))))
    (cl-letf (((symbol-function 'gnosis-review--display-thema) effect)
              ((symbol-function 'gnosis-review-actions) effect))
      (should-error (gnosis-review-process-thema 2 state)))
    (should (equal '(1) (gnosis-review-state-remaining state)))))

(ert-deftest gnosis-test-review-advance-is-a-value-transformation ()
  "Equal explicit inputs yield equal fresh states and preserve prior snapshots."
  (dolist (policy (list nil (gnosis-review-practice-policy)))
    (dolist (eligible '(nil t))
      (let* ((state (gnosis-review-state-create
                     :mode 'practice :policy policy :remaining '(101 102)
                     :initial 2 :total 2 :event-id "before"))
             (before (copy-tree (gnosis-review--state-data state)))
             (next (gnosis-review--advance state 101 nil eligible "after"))
             (skipped (gnosis-review--advance state 101 nil nil "skip" t)))
        (should (equal next (gnosis-review--advance state 101 nil eligible "after")))
        (should (equal before (gnosis-review--state-data state)))
        (should (equal (if eligible '((102 101) ((101)) nil "after" 1 3)
                         '((102) ((101)) (101) "after" 1 2))
                       (list (gnosis-review-state-remaining next)
                             (gnosis-review-state-outcomes next)
                             (gnosis-review-state-skipped next)
                             (gnosis-review-state-event-id next)
                             (gnosis-review-state-reviewed next)
                             (gnosis-review-state-total next))))
        (should (equal '((102) nil (101) 0)
                       (list (gnosis-review-state-remaining skipped)
                             (gnosis-review-state-outcomes skipped)
                             (gnosis-review-state-skipped skipped)
                             (gnosis-review-state-reviewed skipped))))))))

(provide 'gnosis-test-review)

;;; gnosis-test-review.el ends here
