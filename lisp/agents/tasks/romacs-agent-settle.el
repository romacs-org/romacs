;;; romacs-agent-settle.el --- Retire completed agent work  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Retire a completed session after its reply has been delivered.
;; Keep sessions with pending work or undelivered results active.

;;; Code:

(require 'romacs-agent-core)
(require 'romacs-agent-delivery)
(require 'romacs-agent-relay)
(require 'romacs-agent-pools)
(require 'romacs-agent-status)
(require 'subr-x)

(declare-function romacs-agent-tools--wanted-p "romacs-agent-summary" (session seq &optional summary))
(declare-function romacs-agent-tools--moving-p "romacs-agent-reap" (session))
(declare-function romacs-agent-live-subagent-p "romacs-agent-reap" (session))
(declare-function romacs-agent-settle "romacs-agent-queue" (session &optional undo))
(declare-function romacs-agent-log-settle-recorded "romacs-agent-log" (id &optional undo))

(defvar romacs-agent-echo-functions)

(defvar romacs-agent-settle--grants (make-hash-table :test #'eq :weakness 'key)
  "Live root session to its user's permission or the input seq that used it.")

(defvar romacs-agent-settle--waiting (make-hash-table :test #'eq :weakness 'key)
  "Session waiting for an echoed harness request before settling: (SEQ . PARENT).")

(defun romacs-agent-settle--written (session item)
  "Take permission only from a user ITEM written to SESSION's harness."
  (when (eq (romacs-agent-item-held item) 'written)
    (cond ((romacs-agent-item-user item)
           (if (and (not (plist-get (romacs-agent-options session) :parent))
                    (not (romacs-agent-item-messages item))
                    (let ((case-fold-search nil))
                      (string-match-p "^/settle[[:space:]]*\\'" (romacs-agent-item-text item))))
               (puthash session 'allowed romacs-agent-settle--grants)
             (remhash session romacs-agent-settle--grants)))
          ((integerp (gethash session romacs-agent-settle--grants))
           (remhash session romacs-agent-settle--grants)))))

(defun romacs-agent-settle--undelivered-p (session)
  "Whether SESSION still owes its parent a result."
  (or (romacs-agent--partial-ends-p session)
      (cl-some (lambda (end) (romacs-agent-tools--wanted-p session (car end))) (romacs-agent-ends session))))

(defun romacs-agent-settle--work-p (session)
  "Whether SESSION still has queued work, asks, timers or active children."
  (or (romacs-agent-queue session)
      (> (hash-table-count (romacs-agent-approvals session)) 0)
      (romacs-agent-asks session) (romacs-agent-questions session)
      (romacs-agent-plan-offer-waits session) (romacs-agent-pending-selection session)
      (romacs-agent--held-p session) (romacs-agent-watch-active-p session)
      (romacs-agent-resume-time session) (romacs-agent-tools--moving-p session)
      ;; Rows include background commands and stored children, but a
      ;; harness subagent can start before the next batch of rows.
      (romacs-agent-ui--workers-live-p session)
      (romacs-agent-live-subagent-p session)
      (cl-some (lambda (child)
                 (or (memq (romacs-agent-state child) '(starting running waiting-approval))
                     (romacs-agent-settle--undelivered-p child)
                     (romacs-agent-settle--work-p child)))
               (romacs-agent-children session))))

(defun romacs-agent-settle--pending-requests-p (session)
  "Whether SESSION or any loaded child has an un-echoed harness request."
  (or (> (romacs-agent-requests session) (romacs-agent-inputs session))
      (cl-some #'romacs-agent-settle--pending-requests-p (romacs-agent-children session))))

(defun romacs-agent-settle-request (caller)
  "Schedule CALLER's own settlement after its current successful reply."
  (let* ((session (and caller (romacs-agent-loaded caller)))
         (seq (and session (romacs-agent-input-seq session))))
    (unless (and seq (romacs-agent--live-p session) (romacs-agent--goes-on-p session)
                 (eq (romacs-agent-state session) 'running) (> seq (romacs-agent-done-seq session))
                 (not (plist-get (romacs-agent-options session) :parent)))
      (user-error "Only a running root session can settle itself"))
    (unless (memq (gethash session romacs-agent-settle--grants) (list 'allowed seq))
      (user-error "Only the user can authorize settlement with /settle on its own final line"))
    (when (romacs-agent-settle--work-p session)
      (user-error "Work, messages or requests are still pending"))
    (puthash session seq romacs-agent-settle--grants)
    (romacs-mcp--object "scheduled" t "after" "a successful final reply with no pending work")))

(defun romacs-agent-settle--ready-p (session seq parent)
  "Whether SESSION's completed turn at SEQ under PARENT can still settle."
  (and (romacs-agent--read-through-p session)
       (equal parent (plist-get (romacs-agent-options session) :parent))
       (romacs-agent--goes-on-p session)
       (eq (romacs-agent-state session) 'idle)
       (eql seq (romacs-agent-completed-seq session))
       (eql seq (romacs-agent-done-seq session))
       (not (or (romacs-agent-failed session) (romacs-agent-limited session)
                (romacs-agent-interrupted session)
                (string-blank-p (or (romacs-agent-reply session) ""))
                (romacs-agent-settle--work-p session)
                (romacs-agent-settle--undelivered-p session)))))

(defun romacs-agent-settle--finish (session seq parent)
  "Settle SESSION only if its successful end SEQ is still current under PARENT.
Wait for an un-echoed harness request (such as auto-titling) before deciding,
so a concurrent prompt still cancels settlement once journaled."
  (when (equal (gethash session romacs-agent-settle--waiting) (cons seq parent))
    (remhash session romacs-agent-settle--waiting))
  (when (romacs-agent-settle--ready-p session seq parent)
    (if (romacs-agent-settle--pending-requests-p session)
        (puthash session (cons seq parent) romacs-agent-settle--waiting)
      (if (featurep 'romacs-agent-log)
          (romacs-agent-log-settle-recorded (romacs-agent-id session))
        (romacs-agent-settle session)))))

(defun romacs-agent-settle--recheck-one (session)
  "Retry deferred settlement for SESSION when its requests have echoed."
  (when-let* ((pending (gethash session romacs-agent-settle--waiting))
              ((romacs-agent--read-through-p session))
              ((not (romacs-agent-settle--pending-requests-p session))))
    (remhash session romacs-agent-settle--waiting)
    (run-at-time 0 nil #'romacs-agent-settle--finish session (car pending) (cdr pending))))

(defun romacs-agent-settle--recheck (session)
  "Retry deferred settlement for SESSION and any waiting loaded ancestors."
  (let ((cur session))
    (while cur
      (romacs-agent-settle--recheck-one cur)
      (let ((parent (plist-get (romacs-agent-options cur) :parent)))
        (setq cur (and parent (romacs-agent-loaded parent)))))))

(defun romacs-agent-settle-delivered (session seq parent)
  "Check SESSION after PARENT received its result at SEQ, outside dispatch."
  (when parent
    (run-at-time 0 nil #'romacs-agent-settle--finish session seq parent)))

(defun romacs-agent-settle--event (session event)
  "Consume SESSION's one-shot permission when EVENT ends its turn."
  (when (and (gethash session romacs-agent-settle--waiting)
             (memq (plist-get event :type) '(input settled exit reparented unstarted rolled-back renewed)))
    (remhash session romacs-agent-settle--waiting))
  (when-let* ((grant (gethash session romacs-agent-settle--grants)))
    (pcase (plist-get event :type)
      ('done
       (when (or (integerp grant) (romacs-agent-failed session)
                 (not (romacs-agent-settle--work-p session)))
         (remhash session romacs-agent-settle--grants))
       (when (and (integerp grant) (eql grant (romacs-agent-input-seq session))
                  (romacs-agent--live-p session) (not (romacs-agent-settle--work-p session)))
         (run-at-time 0 nil #'romacs-agent-settle--finish session (plist-get event :seq) nil)))
      ('input (when (integerp grant) (remhash session romacs-agent-settle--grants)))
      ('settled (when (romacs-agent-settled-p session) (remhash session romacs-agent-settle--grants)))
      ((or 'exit 'reparented 'unstarted) (remhash session romacs-agent-settle--grants)))))

(add-hook 'romacs-agent-event-functions #'romacs-agent-settle--event)
(add-hook 'romacs-agent-echo-functions #'romacs-agent-settle--recheck)
(add-hook 'romacs-agent-caught-up-functions #'romacs-agent-settle--recheck)

(defun romacs-agent-tools--settle (arguments)
  "Request settlement for the relay calling with ARGUMENTS."
  (romacs-mcp-check-instance arguments)
  (romacs-agent-settle-request (romacs-agent-tools--caller)))

(provide 'romacs-agent-settle)
;;; romacs-agent-settle.el ends here
