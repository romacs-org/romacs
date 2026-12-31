;;; romacs-agent-fallback-tests.el --- Going on past a cybersecurity filter -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-renew-tests)
(require 'romacs-agent-agy)
(require 'romacs-agent-board-now)
(require 'romacs-agent-workers)

(defun romacs-agent-fallback-tests--codex (method &rest params)
  (list 'out (romacs-mcp--object "method" method "params" (apply #'romacs-mcp--object "threadId" "th" params))))

(defun romacs-agent-fallback-tests--codex-stop (info)
  "Codex's end of a turn refused for INFO, as its app-server 0.180 writes it."
  (romacs-agent-fallback-tests--codex
   "turn/completed"
   "turn" (romacs-mcp--object
           "id" "t1" "status" "failed" "durationMs" 125006
           "error" (romacs-mcp--object
                    "additionalDetails" :null "codexErrorInfo" info "misalignment" :null
                    "message" "This content was flagged for possible cybersecurity risk."))))

(defconst romacs-agent-fallback-tests--claude-result
  (list 'out (romacs-mcp--object "type" "result" "subtype" "success" "is_error" :false "result" ""))
  "A result line that says nothing of the refusal before it.")

(defun romacs-agent-fallback-tests--claude (subtype &rest fields)
  (list 'out (apply #'romacs-mcp--object "type" "system" "subtype" subtype "original_model" "a" fields)))

(defun romacs-agent-fallback-tests--events (session lines)
  "The events of LINES, each (DIRECTION OBJECT), folded into SESSION."
  (let* ((events nil)
         (romacs-agent-event-functions (list (lambda (_ event) (push event events)))))
    (pcase-dolist (`(,direction ,object) lines)
      (romacs-agent--record session (romacs-mcp--object "seq" (1+ (romacs-agent-seq session)) "t" 1.0
                                                        (symbol-name direction) object)))
    (nreverse events)))

(defun romacs-agent-fallback-tests--of (type events)
  (cl-find type events :key (lambda (event) (plist-get event :type))))

(defun romacs-agent-fallback-tests--codex-journal (session)
  "Give SESSION the records of a Codex turn that said something."
  (romacs-agent-renew-tests--journal
   session
   (romacs-mcp--object "in" (romacs-mcp--object
                             "id" "turn/start:3" "method" "turn/start" "romacsRequest" 3
                             "params" (romacs-mcp--object "threadId" "th" "input" (vector (romacs-mcp--object "type" "text" "text" "review it")))))
   (romacs-mcp--object "out" (cadr (romacs-agent-fallback-tests--codex
                                    "item/completed" "turnId" "t0"
                                    "item" (romacs-mcp--object "type" "agentMessage" "id" "i" "text" "half reviewed"))))))

(defmacro romacs-agent-fallback-tests--with (harness &rest body)
  "BODY with `session', a live task of HARNESS answering message m1 of
its running parent, its stop events delivered, a claude, a codex and an agy
instance beside it; `told' has what its parent is told."
  (declare (indent 1))
  ;; The fixture's timers go with it: a refresh queued here would never run,
  ;; and hold back the session's own.
  `(let ((romacs-agent-ui--children-timer nil)
         (romacs-agent-ui--children-changed (make-hash-table :test #'eq))
         (romacs-agent--summaries (make-hash-table :test #'equal))
         (romacs-agent--going-on (make-hash-table :test #'eq :weakness 'key)))
     (romacs-agent-renew-tests--with ,harness
       (let* ((romacs-agent-providers (mapcar (lambda (name) (let ((dir (expand-file-name name root)))
                                                               (make-directory dir t)
                                                               (cons name dir)))
                                              '("claude" "codex" "agy")))
              (romacs-agent--room (make-hash-table :test #'equal)) (romacs-agent--room-loaded t)
              (romacs-agent-tools--pending (make-hash-table :test #'equal))
              (parent (romacs-agent--make :id "lead" :harness 'claude :state 'running :caught-up t))
              (told nil))
         (puthash "lead" parent romacs-agent--sessions)
         (puthash (romacs-agent-id session) session romacs-agent--sessions)
         (setf (romacs-agent-options session) (list :parent "lead" :wake "end" :model "first")
               (romacs-agent-model session) "first"
               (romacs-agent-caught-up session) t
               (romacs-agent-harness-session session) "th"
               (romacs-agent-answering session) "m1")
         (when (eq (romacs-agent-harness session) 'codex) (romacs-agent-fallback-tests--codex-journal session))
         (romacs-agent--manifest session nil)
         (cl-letf (((symbol-function 'romacs-agent-tools--deliver)
                    (lambda (to text &rest _) (push (cons (romacs-agent-id to) text) told))))
           ,@body)))))

(defun romacs-agent-fallback-tests--stop (session)
  "End SESSION's turn at a cybersecurity filter."
  (romacs-agent--raise session (list :type 'done :error t :failure 'cyber :reason "flagged"
                                     :seq (cl-incf (romacs-agent-seq session)))))

(defun romacs-agent-fallback-tests--until (done)
  (let ((end (+ (float-time) 4)))
    (while (and (not (funcall done)) (< (float-time) end)) (accept-process-output nil 0.05))
    (should (funcall done))))

(defun romacs-agent-fallback-tests--switch (session)
  "Stop SESSION's turn at a filter and wait for its switch to be journaled,
its old run gone and its new one not begun."
  (let ((from (romacs-agent-harness session)))
    (romacs-agent-fallback-tests--stop session)
    (romacs-agent-fallback-tests--until (lambda () (not (eq (romacs-agent-harness session) from)))))
  (setf (romacs-agent-state session) 'detached)
  (romacs-agent--summary-stale (romacs-agent-id session)))

(defun romacs-agent-fallback-tests--begin (session)
  "A turn of SESSION begins under its new harness, with what waits first."
  (let ((item (car (romacs-agent-queue session))))
    (romacs-agent--dequeue session item)
    (romacs-agent--raise session (list :type 'run :seq (cl-incf (romacs-agent-seq session))))
    (romacs-agent--raise session (list :type 'input :text (romacs-agent-item-text item) :own (romacs-agent-item-own item)
                                       :seq (cl-incf (romacs-agent-seq session))))))

(defun romacs-agent-fallback-tests--given-back (session stopped)
  "SESSION's turn end STOPPED reaches its parent, once, as any failure does."
  (romacs-agent-fallback-tests--until (lambda () (gethash "lead" romacs-agent-tools--pending)))
  (should (equal (mapcar #'cadr (gethash "lead" romacs-agent-tools--pending)) (list stopped)))
  (should-not (gethash session romacs-agent--going-on))
  (should-not (romacs-agent-queue session))
  (should-not (equal (romacs-agent-fallback-tests--status session) "running")))

(defun romacs-agent-fallback-tests--status (session)
  (romacs-agent-tools--status (romacs-agent-summary (romacs-agent-id session))))

(ert-deftest romacs-agent-fallback-each-harness-says-a-filter-stopped-it ()
  (cl-flet ((failure (harness &rest lines)
              (let ((session (romacs-agent--make :id "s" :harness harness :state 'running :seq 0 :harness-session "th"
                                                 :driver-state (and (eq harness 'codex) (list :turn "t1")))))
                (let ((done (romacs-agent-fallback-tests--of 'done (romacs-agent-fallback-tests--events session lines))))
                  (should done)
                  (list (plist-get done :failure) (and (plist-get done :error) t))))))
    (should (equal (failure 'codex (romacs-agent-fallback-tests--codex-stop "cyberPolicy")) '(cyber t)))
    ;; Another policy's stop is no false alarm to go round.
    (should (equal (failure 'codex (romacs-agent-fallback-tests--codex-stop "misalignmentPolicyViolation")) '(nil t)))
    (should (equal (failure 'claude (romacs-agent-fallback-tests--claude "model_refusal_no_fallback" "api_refusal_category" "cyber")
                            romacs-agent-fallback-tests--claude-result)
                   '(cyber t)))
    ;; A subagent's refusal is not its session's.
    (should (equal (failure 'claude (romacs-agent-fallback-tests--claude "model_refusal_no_fallback" "api_refusal_category" "cyber"
                                                                         "parent_tool_use_id" "tool")
                            romacs-agent-fallback-tests--claude-result)
                   '(nil nil)))
    ;; Antigravity names no filter: its failure stays an ordinary one.
    (should (plist-get (romacs-agent--agy-parse-error-step "Error 400, Message: blocked, Status: INVALID_ARGUMENT") :error))))

(ert-deftest romacs-agent-fallback-a-stopped-task-goes-on-elsewhere ()
  (dolist (case '((codex claude "claude-opus-5-6") (claude agy "gemini-4-neon")))
    (pcase-let ((`(,from ,to ,model) case))
      (romacs-agent-fallback-tests--with from
        ;; Codex's turn is stopped with agy out of room, so the next is taken.
        (when (eq from 'codex)
          (puthash "agy" (list :status 'rejected :resets (+ (float-time) 600)) romacs-agent--room))
        ;; A message that waits already goes after the work it was sent to.
        (romacs-agent--enqueue session (romacs-agent-item "And the docs" :kind 'next))
        (romacs-agent--mark-owed session)
        (romacs-agent-fallback-tests--stop session)
        ;; Meanwhile neither a wait nor a list finds it failed, and its end
        ;; is owed still, for a restart to find.
        (should (equal (romacs-agent-fallback-tests--status session) "running"))
        (romacs-agent-fallback-tests--until (lambda () (= relaunched 1)))
        ;; Its old run goes, as the relaunch stops it.
        (should (eq (romacs-agent-state session) 'idle))
        (romacs-agent--raise session (list :type 'exit :status "terminated" :time (float-time)
                                           :seq (cl-incf (romacs-agent-seq session))))
        (romacs-agent--connection-closed session)
        (accept-process-output nil 0.7)
        (should (equal (romacs-agent-fallback-tests--status session) "running"))
        (should-not told)
        (should-not (gethash "lead" romacs-agent-tools--pending))
        (should (romacs-agent-tools--any-wanted-p session))
        (should (romacs-agent--owed-p session))
        (should (equal (mapcar #'romacs-agent-item-own (romacs-agent-queue session)) (list romacs-agent--fallback-continue nil)))
        (romacs-agent-fallback-tests--begin session)
        (should (eq (romacs-agent-harness session) to))
        (should (equal (plist-get (romacs-agent-options session) :model) model))
        (should (string-match-p (if (eq from 'codex) "half reviewed" "its tests pass") (romacs-agent-brief-text session)))
        ;; Its parent has one message, of the switch, and no failed end.
        (accept-process-output nil 0.7)
        (should (= (length told) 1))
        (should (equal (caar told) "lead"))
        (should (string-match-p (format "\\[model switched\\].*\n.*with first on %s.* goes on with %s on %s" from model to) (cdar told)))
        (should-not (gethash "lead" romacs-agent-tools--pending))
        (should-not (romacs-agent-tools--any-wanted-p session))
        ;; The turn that goes on is work, and answers what the stopped one did.
        (let ((own (gethash "romacsOwn" (car (romacs-agent-renew-tests--notes session)))))
          (should (romacs-agent--work-turn-p own))
          (should (equal (romacs-agent--turn-answers own nil "m1") "m1")))))))

(ert-deftest romacs-agent-fallback-a-switch-cut-short-gives-the-parent-its-end ()
  ;; At once when stopped or settled; when its old run never went, or its new
  ;; one never began, at the deadline.
  (pcase-dolist (`(,cut . ,deadline) '((romacs-agent-stop . 60) (romacs-agent-settle . 60) (ignore . 1.5)))
    (romacs-agent-fallback-tests--with 'codex
      (let ((romacs-agent-start-deadline deadline))
        (romacs-agent-fallback-tests--switch session)
        (should (gethash session romacs-agent--going-on))
        (let ((stopped (romacs-agent-done-seq session)))
          (funcall cut session)
          (romacs-agent-fallback-tests--given-back session stopped))
        (should-not told)
        ;; Its parent told it failed, a late start does not go on with it.
        (when (eq cut 'ignore) (should-not (plist-get (romacs-agent-driver-state session) :renew-continuation)))))))

(ert-deftest romacs-agent-fallback-a-new-harness-that-dies-is-one-failure ()
  (dolist (event '((:type exit :status "the harness exited (1)") (:type unstarted :text "no such program")))
    (romacs-agent-fallback-tests--with 'codex
      (romacs-agent-fallback-tests--switch session)
      (when (eq (plist-get event :type) 'exit)
        (romacs-agent--raise session (list :type 'run :seq (cl-incf (romacs-agent-seq session)))))
      (romacs-agent--raise session (append event (list :seq (cl-incf (romacs-agent-seq session)))))
      (romacs-agent-fallback-tests--given-back session (romacs-agent-seq session)))))

(ert-deftest romacs-agent-fallback-a-turn-the-old-harness-takes-meanwhile-is-held-too ()
  (romacs-agent-fallback-tests--with 'claude
    (let ((from (romacs-agent-harness session)))
      (romacs-agent-fallback-tests--stop session)
      ;; Woken by itself, as by a background task, before the switch is journaled.
      (romacs-agent--raise session (list :type 'input :text "woken" :seq (cl-incf (romacs-agent-seq session))))
      (romacs-agent-fallback-tests--stop session)
      (should (equal (romacs-agent-fallback-tests--status session) "running"))
      (romacs-agent-fallback-tests--until (lambda () (not (eq (romacs-agent-harness session) from)))))
    (should-not told)
    (romacs-agent-fallback-tests--begin session)
    (accept-process-output nil 1.2)
    (should (= (length told) 1))
    (should-not (gethash "lead" romacs-agent-tools--pending))
    (should-not (romacs-agent-tools--any-wanted-p session))))

(ert-deftest romacs-agent-fallback-a-coordinator-s-older-end-stays-held ()
  (romacs-agent-fallback-tests--with 'codex
    (puthash session (list (romacs-agent-done-seq session) "interim" nil "m1") romacs-agent-tools--held)
    (romacs-agent-fallback-tests--switch session)
    (romacs-agent-tools--release-held session)
    (should-not (gethash "lead" romacs-agent-tools--pending))))

;; Its failed end unseen, as its user leaves a delegated task's.
(defun romacs-agent-fallback-tests--said (session)
  "What a caller and the active threads say of SESSION: its status, state
key and failure reason, whether the chat above lists it as open, and
whether its board row is active."
  (let ((task (romacs-agent-tools--task (romacs-agent-summary (romacs-agent-id session))))
        (row (romacs-agent-ui--child-row session)))
    (list (gethash "status" task) (gethash "stateKey" task) (gethash "failureReason" task)
          (and (romacs-agent-log-threads-open-p row) t) (and (romacs-agent-board-active-p row) t))))

(ert-deftest romacs-agent-fallback-a-task-that-goes-on-is-working ()
  (dolist (from '(codex claude))
    (romacs-agent-fallback-tests--with from
      (setf (romacs-agent-seen-seq session) 0)
      (romacs-agent-fallback-tests--switch session)
      ;; No turn has begun under the new harness yet.
      (should (equal (romacs-agent-fallback-tests--said session) '("running" "working" nil t t)))
      (romacs-agent-fallback-tests--begin session)
      (romacs-agent--raise session (list :type 'tool :state 'started :id "a" :name "Bash" :seq (cl-incf (romacs-agent-seq session))))
      (should (equal (romacs-agent-fallback-tests--said session) '("running" "working" nil t t))))))

(ert-deftest romacs-agent-fallback-a-user-s-own-session-that-goes-on-is-working ()
  ;; It has no parent to hold its stopped turn's end from.
  (romacs-agent-fallback-tests--with 'codex
    (cl-flet ((said ()
                (let ((task (romacs-agent-tools--task (romacs-agent-summary (romacs-agent-id session)))))
                  (append (mapcar (lambda (key) (gethash key task)) '("status" "stateKey" "activity" "failureReason"))
                          (list (with-temp-buffer
                                  (setq-local romacs-agent-log--session session)
                                  (car (romacs-agent-log--doing session))))))))
      (setf (romacs-agent-options session) '(:model "first") (romacs-agent-seen-seq session) 0)
      (romacs-agent-fallback-tests--stop session)
      (should (equal (said) '("running" "working" "working" nil working)))
      (romacs-agent-fallback-tests--until (lambda () (= relaunched 1)))
      (should (equal (said) '("running" "working" "working" nil working)))
      ;; Its old run gone, and its new one not up.
      (setf (romacs-agent-state session) 'detached)
      (romacs-agent--summary-stale (romacs-agent-id session))
      (should (equal (said) '("running" "working" "working" nil working)))
      (setf (romacs-agent-state session) 'idle)
      (romacs-agent-fallback--failed session "it did not start in time")
      (should (equal (said) '("failed" "failed" "failed" "flagged" failed))))))

(ert-deftest romacs-agent-fallback-a-new-turn-forgets-the-last-ones-failure ()
  ;; Folded from its records too, as a restart in the middle of the turn does.
  (pcase-dolist (`(,own ,parent) `((,romacs-agent--fallback-continue nil) (,romacs-agent--limit-continue nil) (nil "lead")))
    (let ((session (romacs-agent--make :id "s" :harness 'claude :state 'running :seq 0 :seen-seq 0
                                       :options (and parent (list :parent parent)))))
      (romacs-agent--apply-event session (list :type 'done :error t :failure 'cyber :reason "flagged" :seq 1))
      (should (eq (romacs-agent-ui--state-key session) 'failed))
      (romacs-agent--apply-event session (list :type 'input :text "Go on" :own own :seq 2))
      (should (eq (romacs-agent-ui--state-key session) 'working))
      (should-not (romacs-agent-failed session))
      ;; Its own failure is news again.
      (romacs-agent--apply-event session (list :type 'done :error t :reason "broke" :seq 3))
      (should (equal (romacs-agent-failed session) "broke"))
      (should (eq (romacs-agent-ui--state-key session) 'failed)))))

(ert-deftest romacs-agent-fallback-a-task-that-cannot-go-on-stays-failed ()
  (let ((failed '("failed" "failed" "flagged" nil nil)))
    ;; Nowhere to go on.
    (romacs-agent-fallback-tests--with 'codex
      (let ((romacs-agent-cyber-fallbacks nil))
        (setf (romacs-agent-seen-seq session) 0)
        (romacs-agent-fallback-tests--stop session)
        (should (equal (romacs-agent-fallback-tests--said session) failed))))
    ;; Switched, its new harness did not start in time, or at all.
    (romacs-agent-fallback-tests--with 'codex
      (setf (romacs-agent-seen-seq session) 0)
      (romacs-agent-fallback-tests--switch session)
      (romacs-agent-fallback--failed session "it did not start in time")
      (should (equal (cdr (romacs-agent-fallback-tests--said session)) (cdr failed))))
    (romacs-agent-fallback-tests--with 'codex
      (setf (romacs-agent-seen-seq session) 0)
      (romacs-agent-fallback-tests--switch session)
      (romacs-agent--raise session (list :type 'unstarted :text "no such program" :seq (cl-incf (romacs-agent-seq session))))
      (should (equal (romacs-agent-fallback-tests--said session) '("failed" "failed" "no such program" nil nil))))))

(ert-deftest romacs-agent-fallback-a-restart-keeps-a-switch-under-way ()
  (romacs-agent-fallback-tests--with 'codex
    ;; An earlier result its parent has yet to take.
    (push (list 1 "an earlier result" nil "m0") (romacs-agent-ends session))
    (romacs-agent-fallback-tests--switch session)
    (let ((stopped (romacs-agent-done-seq session)))
      (should (equal (mapcar #'romacs-agent-item-own (romacs-agent-store-queued (romacs-agent-id session)))
                     (list romacs-agent--fallback-continue)))
      ;; What memory alone held is gone; its queue and its ends are read back.
      (cancel-timer (plist-get (gethash session romacs-agent--going-on) :timer))
      (clrhash romacs-agent--going-on)
      (romacs-agent-fallback--loaded session nil)
      (romacs-agent-tools--wake-missed)
      (should-not (gethash "lead" romacs-agent-tools--pending))
      (should (equal (romacs-agent-fallback-tests--status session) "running"))
      (romacs-agent-fallback-tests--begin session)
      (should (= (length told) 1))
      (should (gethash stopped (romacs-agent-tools--answered-table session)))
      (should (equal (mapcar #'car (romacs-agent-ends session)) '(1)))
      (should (romacs-agent-tools--any-wanted-p session)))))

(ert-deftest romacs-agent-fallback-a-switch-that-fails-gives-the-parent-its-end ()
  (romacs-agent-fallback-tests--with 'codex
    (cl-letf (((symbol-function 'romacs-agent-renew--journal) (lambda (&rest _) (error "Disk full"))))
      (romacs-agent-fallback-tests--stop session)
      (romacs-agent-fallback-tests--until (lambda () (gethash "lead" romacs-agent-tools--pending))))
    (should (eq (romacs-agent-harness session) 'codex))
    (should (equal (romacs-agent-fallback-tests--status session) "failed"))
    (should (= (length (gethash "lead" romacs-agent-tools--pending)) 1))))

(ert-deftest romacs-agent-fallback-stops-when-none-is-left ()
  (let ((chain '((agy agy . "n") (claude claude . "o"))))
    (should (equal (mapcar #'car (romacs-agent-fallback--rest chain 'codex nil)) '(agy claude)))
    (should (equal (mapcar #'car (romacs-agent-fallback--rest chain 'agy t)) '(claude)))
    (should-not (romacs-agent-fallback--rest chain 'claude t))
    ;; A chain that names every harness ends too.
    (should-not (romacs-agent-fallback--rest (append chain '((codex codex))) 'codex t)))
  (romacs-agent-fallback-tests--with 'claude
    (setf (romacs-agent-own-turn session) romacs-agent--fallback-continue)
    (romacs-agent-fallback-tests--stop session)
    (romacs-agent-fallback-tests--until (lambda () (gethash "lead" romacs-agent-tools--pending)))
    (should (eq (romacs-agent-harness session) 'claude))
    (should-not told)))

(ert-deftest romacs-agent-fallback-a-harness-s-own-switch-is-told-once ()
  (dolist (case (list (list 'codex (romacs-agent-fallback-tests--codex "model/rerouted" "turnId" "t1" "fromModel" "a" "toModel" "b"
                                                                       "reason" "highRiskCyberActivity"))
                      (list 'claude (romacs-agent-fallback-tests--claude "model_refusal_fallback" "fallback_model" "b"
                                                                         "api_refusal_category" "cyber"))))
    (pcase-let ((`(,harness ,line) case))
      (romacs-agent-fallback-tests--with harness
        (dolist (event (append (romacs-agent-fallback-tests--events session (list line))
                               (romacs-agent-fallback-tests--events session (list line))))
          (romacs-agent-fallback--on-event session event))
        (should (= (length told) 1))
        (should (string-match-p "switched the model from a to b" (cdar told))))))
  ;; A side question's leaves the session's model as it was.
  (let ((session (romacs-agent--make :id "s" :harness 'claude :state 'running :seq 0)))
    (should-not (romacs-agent-fallback-tests--of
                 'status (romacs-agent-fallback-tests--events
                          session (list (romacs-agent-fallback-tests--claude "model_refusal_fallback" "fallback_model" "b"
                                                                             "scope" "local")))))))

(provide 'romacs-agent-fallback-tests)
;;; romacs-agent-fallback-tests.el ends here
