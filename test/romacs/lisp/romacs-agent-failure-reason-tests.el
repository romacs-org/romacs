;;; romacs-agent-failure-reason-tests.el --- Provider failure reasons across wake, status and board -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-board)
(require 'romacs-agent-service-list)
(require 'romacs-agent-test-stored)

(defconst romacs-agent-failure-reason-tests--cyber-message
  "This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request. If you’re doing authorized security work that requires more cyber permissive safeguards, apply for Daybreak access via https://platform.openai.com/settings/organization/status-and-access before retrying.")

(defconst romacs-agent-failure-reason-tests--first-sentence
  "I’ll read the brief and use the candidate-review skill to check the library against its stated contracts. I’ll write findings to the requested report as I go.")

(defmacro romacs-agent-failure-reason-tests--with (spec &rest body)
  "Run BODY with an isolated session configured by SPEC plist."
  (declare (indent 1))
  `(let* ((tmp (make-temp-file "romacs-fail-reason-" t))
          (process-environment (cons (concat "XDG_STATE_HOME=" tmp) process-environment))
          (romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--summaries (make-hash-table :test #'equal))
          (romacs-agent--children (make-hash-table :test #'equal))
          (romacs-agent--room (make-hash-table :test #'equal))
          (romacs-agent-event-functions nil)
          (id ,(or (plist-get spec :id) "11111111-2222-4333-8444-555555555555"))
          (parent ,(or (plist-get spec :parent) "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"))
          (dir (expand-file-name id (romacs-agent--state-root)))
          (session (romacs-agent--make
                    :id id :harness ,(or (plist-get spec :harness) ''codex)
                    :provider ,(or (plist-get spec :provider) "codex")
                    :title ,(or (plist-get spec :title) "Review core")
                    :cwd "/tmp/romacs" :dir dir :state 'running :seen-seq 0
                    :options (list :parent parent)
                    :driver-state ,(plist-get spec :driver-state))))
     (make-directory dir t)
     (puthash id session romacs-agent--sessions)
     (unwind-protect (progn ,@body)
       (delete-directory tmp t))))

(defun romacs-agent-failure-reason-tests--board-row (summary &optional width)
  "Render SUMMARY as a board thread row of WIDTH columns."
  (romacs-agent-board--line
   (list :kind 'thread :id (romacs-agent-summary-id summary) :summary summary
         :key (romacs-agent-summary-state-key summary) :project "romacs" :age "1m")
   (or width 72)))

(ert-deftest romacs-agent-failure-reason-is-stored-the-same-on-every-display ()
  (let ((text (propertize (concat " refused\n\n" (make-string 250 ?a)) 'face 'bold)) (truncate-string-ellipsis "..."))
    (should (equal-including-properties (romacs-agent--failure-reason text)
                                        (concat "refused " (make-string 191 ?a) "…"))))
  (should-not (romacs-agent--host-failure-reason " Interrupted\n")))

(ert-deftest romacs-agent-failure-reason-codex-surfaces ()
  (romacs-agent-failure-reason-tests--with (:harness 'codex :driver-state '(:turn "t1"))
    (romacs-agent--record
     session (romacs-mcp--object
              "seq" 1 "t" 100.0
              "out" (romacs-mcp--object
                     "method" "item/completed"
                     "params" (romacs-mcp--object
                               "threadId" "th"
                               "item" (romacs-mcp--object "type" "agentMessage" "id" "m1"
                                                          "text" romacs-agent-failure-reason-tests--first-sentence)))))
    (romacs-agent--record
     session (romacs-mcp--object
              "seq" 2 "t" 101.0
              "out" (romacs-mcp--object
                     "method" "turn/completed"
                     "params" (romacs-mcp--object
                               "threadId" "th"
                               "turn" (romacs-mcp--object
                                       "id" "t1" "status" "failed"
                                       "error" (romacs-mcp--object
                                                "message" romacs-agent-failure-reason-tests--cyber-message
                                                "codexErrorInfo" "cyber_policy"))))))
    (let* ((summary (romacs-agent-summary id))
           (reason (romacs-agent-summary-failure-reason summary))
           (wake (romacs-agent-tools--wake-text summary (car (romacs-agent-ends session))))
           (parsed (romacs-agent-tools--wake-parse wake))
           (task (romacs-agent-tools--task summary))
           (list-row (romacs-agent-tools--row summary))
           (ack (romacs-agent-tools--ack session))
           (board (romacs-agent-failure-reason-tests--board-row summary))
           (board-plain (substring-no-properties board))
           (note-pos (string-search "This content was flagged" board-plain)))
      ;; Short, normalized provider words from the single owner.
      (should (string-prefix-p "This content was flagged for possible cybersecurity risk." reason))
      (should (<= (string-width reason) romacs-agent--failure-reason-limit))
      (should (string-suffix-p "…" reason))
      ;; Place 1: wake carries the reason at the top and still parses cleanly.
      (should parsed)
      (should (equal (plist-get parsed :state) "failed"))
      (should (string-prefix-p (format "[Failed: %s]\n" reason) (plist-get parsed :result)))
      (should (string-search romacs-agent-failure-reason-tests--first-sentence (plist-get parsed :result)))
      ;; Place 2: romacs_task_status, romacs_task_list and ack carry failureReason.
      (should (equal (gethash "status" task) "failed"))
      (should (equal (gethash "failureReason" task) reason))
      (should (eq (gethash "limit" task) :null))
      (should (equal (gethash "failureReason" list-row) reason))
      (should (equal (gethash "failureReason" ack) reason))
      ;; Place 3: board row replaces the stale chat text with the reason and keeps full text in help-echo.
      (should note-pos)
      (should-not (string-search "I’ll read the brief" board-plain))
      (should (equal (get-text-property note-pos 'help-echo board) reason)))
    ;; A later turn that succeeds clears the failure reason.
    (romacs-agent--record
     session (romacs-mcp--object
              "seq" 3 "t" 102.0
              "out" (romacs-mcp--object "method" "turn/started"
                                        "params" (romacs-mcp--object "threadId" "th"
                                                                     "turn" (romacs-mcp--object "id" "t2")))))
    (romacs-agent--record
     session (romacs-mcp--object
              "seq" 4 "t" 103.0
              "out" (romacs-mcp--object "method" "turn/completed"
                                        "params" (romacs-mcp--object "threadId" "th"
                                                                     "turn" (romacs-mcp--object "id" "t2" "status" "completed")))))
    (let ((task (romacs-agent-tools--task (romacs-agent-summary id))))
      (should (equal (gethash "status" task) "completed"))
      (should-not (gethash "failureReason" task)))))

(ert-deftest romacs-agent-failure-reason-codex-fallbacks-and-rollout ()
  ;; Empty error.message falls back to codexErrorInfo; exec turn.failed sets :reason.
  (let* ((done (romacs-agent--codex-done
                (romacs-mcp--object "id" "t1" "status" "failed"
                                    "error" (romacs-mcp--object "message" "" "codexErrorInfo" "cyber_policy"))
                "first line" nil))
         (exec-done (car (romacs-agent--codex-exec-events
                          nil (romacs-mcp--object "type" "turn.failed"
                                                  "error" (romacs-mcp--object "message" "exec policy block"))))))
    (should (equal (plist-get done :reason) "cyber_policy"))
    (should (equal (plist-get exec-done :reason) "exec policy block")))
  ;; Codex rollout task_complete with error decodes :error and :reason.
  (let* ((events (romacs-agent-codex-history--events
                  (list (romacs-mcp--object "type" "event_msg" "timestamp" "2026-12-24T09:08:50.000Z"
                                            "payload" (romacs-mcp--object "type" "user_message" "message" "Review core"))
                        (romacs-mcp--object "type" "event_msg" "timestamp" "2026-12-24T09:10:36.102Z"
                                            "payload" (romacs-mcp--object
                                                       "type" "task_complete"
                                                       "error" (romacs-mcp--object
                                                                "message" romacs-agent-failure-reason-tests--cyber-message
                                                                "codex_error_info" "cyber_policy"))))))
         (done (cl-find 'done events :key (lambda (e) (plist-get e :type)))))
    (should done)
    (should (plist-get done :error))
    (should (equal (plist-get done :reason) romacs-agent-failure-reason-tests--cyber-message))))

(ert-deftest romacs-agent-failure-reason-claude-surfaces ()
  (romacs-agent-failure-reason-tests--with (:harness 'claude :provider "claude")
    ;; Errors array distinct from partial result text.
    (romacs-agent--record
     session (romacs-mcp--object
              "seq" 1 "t" 100.0
              "out" (romacs-mcp--object "type" "result" "is_error" t
                                        "result" romacs-agent-failure-reason-tests--first-sentence
                                        "errors" ["API Error: 529 Overloaded"])))
    (let* ((summary (romacs-agent-summary id))
           (wake (romacs-agent-tools--wake-text summary (car (romacs-agent-ends session))))
           (parsed (romacs-agent-tools--wake-parse wake))
           (task (romacs-agent-tools--task summary))
           (board (substring-no-properties (romacs-agent-failure-reason-tests--board-row summary))))
      (should (string-prefix-p "[Failed: API Error: 529 Overloaded]\n" (plist-get parsed :result)))
      (should (equal (gethash "failureReason" task) "API Error: 529 Overloaded"))
      (should (string-search "API Error: 529 Overloaded" board))
      (should-not (string-search "I’ll read the brief" board)))
    ;; When result already IS the error text, wake does not duplicate it.
    (romacs-agent--record
     session (romacs-mcp--object
              "seq" 2 "t" 101.0
              "out" (romacs-mcp--object "type" "result" "is_error" t "result" "Prompt is too long")))
    (let* ((summary (romacs-agent-summary id))
           (wake (romacs-agent-tools--wake-text summary (car (romacs-agent-ends session))))
           (parsed (romacs-agent-tools--wake-parse wake))
           (task (romacs-agent-tools--task summary)))
      (should (equal (plist-get parsed :result) "Prompt is too long"))
      (should (equal (gethash "failureReason" task) "Prompt is too long")))
    ;; Fallback to assistant api_error / subtype when errors and result are blank.
    (romacs-agent--record
     session (romacs-mcp--object
              "seq" 3 "t" 102.0
              "out" (romacs-mcp--object "type" "assistant" "error" "server_error"
                                        "message" (romacs-mcp--object "id" "m2" "content" []))))
    (romacs-agent--record
     session (romacs-mcp--object
              "seq" 4 "t" 103.0
              "out" (romacs-mcp--object "type" "result" "is_error" t "result" "")))
    (should (equal (gethash "failureReason" (romacs-agent-tools--task (romacs-agent-summary id)))
                   "server_error"))))

(ert-deftest romacs-agent-failure-reason-agy-surfaces ()
  (romacs-agent-failure-reason-tests--with (:harness 'agy :provider "agy"
                                            :driver-state '(:session "s1" :prompt "session/prompt:1"))
    ;; Streamed first sentence followed by JSON-RPC prompt error.
    (romacs-agent--record
     session (romacs-mcp--object
              "seq" 1 "t" 100.0
              "out" (romacs-mcp--object
                     "jsonrpc" "2.0" "method" "session/update"
                     "params" (romacs-mcp--object
                               "update" (romacs-mcp--object
                                         "sessionUpdate" "agent_message_chunk"
                                         "content" (romacs-mcp--object
                                                    "type" "text"
                                                    "text" romacs-agent-failure-reason-tests--first-sentence))))))
    (romacs-agent--record
     session (romacs-mcp--object
              "seq" 2 "t" 101.0
              "out" (romacs-mcp--object
                     "jsonrpc" "2.0" "id" "session/prompt:1"
                     "error" (romacs-mcp--object "code" -32603 "message" "Safety filter blocked response"))))
    (let* ((summary (romacs-agent-summary id))
           (wake (romacs-agent-tools--wake-text summary (car (romacs-agent-ends session))))
           (parsed (romacs-agent-tools--wake-parse wake))
           (task (romacs-agent-tools--task summary))
           (board (substring-no-properties (romacs-agent-failure-reason-tests--board-row summary))))
      (should (string-prefix-p "[Failed: Safety filter blocked response]\n" (plist-get parsed :result)))
      (should (equal (gethash "failureReason" task) "Safety filter blocked response"))
      (should (string-search "Safety filter blocked response" board))
      (should-not (string-search "I’ll read the brief" board))))
  ;; SQLite ERROR_MESSAGE step behind end_turn also flows to all three places.
  (let* ((events (romacs-agent--agy-answer
                  (list :state '(:prompt "session/prompt:2")
                        :reply romacs-agent-failure-reason-tests--first-sentence
                        :error-step "Error 400, Message: Request payload too large, Status: INVALID_ARGUMENT")
                  "session/prompt:2"
                  (romacs-mcp--object "jsonrpc" "2.0" "id" "session/prompt:2"
                                      "result" (romacs-mcp--object "stopReason" "end_turn"))))
         (done (cl-find 'done events :key (lambda (e) (plist-get e :type)))))
    (should (plist-get done :error))
    (should (equal (plist-get done :reason) "Request payload too large"))))

(ert-deftest romacs-agent-failure-reason-usage-limits-do-not-repeat ()
  ;; Usage limits already have limit + limit-note; failureReason must stay null and wake must not add [Failed: ...].
  (dolist (spec `((codex "codex" (:turn "t1")
                   ,(romacs-mcp--object
                     "method" "turn/completed"
                     "params" (romacs-mcp--object
                               "threadId" "th"
                               "turn" (romacs-mcp--object
                                       "id" "t1" "status" "failed"
                                       "error" (romacs-mcp--object "message" "Usage limit reached"
                                                                   "codexErrorInfo" "usageLimitExceeded")))))
                  (claude "claude" nil
                   ,(romacs-mcp--object "type" "result" "is_error" t "api_error" "usage_limit_reached"
                                        "result" "You've hit your weekly limit"))
                  (agy "agy" (:session "s1" :prompt "session/prompt:1")
                   ,(romacs-mcp--object "jsonrpc" "2.0" "id" "session/prompt:1"
                                        "error" (romacs-mcp--object "code" 429 "message" "Individual quota reached. Resets in 15m.")))))
    (pcase-let ((`(,harness ,provider ,dstate ,out) spec))
      (romacs-agent-failure-reason-tests--with (:harness harness :provider provider :driver-state dstate)
        (romacs-agent--record session (romacs-mcp--object "seq" 1 "t" 100.0 "out" out))
        (let* ((summary (romacs-agent-summary id))
               (task (romacs-agent-tools--task summary))
               (wake (romacs-agent-tools--wake-text summary (car (romacs-agent-ends session)))))
          (should (equal (gethash "status" task) "limited"))
          (should (hash-table-p (gethash "limit" task)))
          (should-not (gethash "failureReason" task))
          (should (eq (romacs-agent-summary-state-key summary) 'limited))
          (should (string-search "[Usage limit" wake))
          (should-not (string-search "[Failed:" wake)))))))

(ert-deftest romacs-agent-failure-reason-unstarted-large-reply-and-unloaded-row ()
  ;; Unstarted session shows its launch error on the board and in romacs_task_status without duplicating wake.
  (romacs-agent-failure-reason-tests--with (:harness 'codex :state 'starting)
    (romacs-agent--raise session '(:type unstarted :seq 1 :text "Codex could not start: no rollout"))
    (let* ((summary (romacs-agent-summary id))
           (task (romacs-agent-tools--task summary))
           (wake (romacs-agent-tools--wake-text summary (car (romacs-agent-ends session))))
           (board (substring-no-properties (romacs-agent-failure-reason-tests--board-row summary))))
      (should (equal (gethash "failureReason" task) "Codex could not start: no rollout"))
      (should (string-search "Codex could not start: no rollout" board))
      (should-not (string-search "[Failed:" wake)))
    ;; Large partial reply is cut at wake-limit while keeping [Failed: ...] at the top.
    (let* ((big (make-string (+ romacs-agent-tools--wake-limit 500) ?x))
           (summary (romacs-agent-summary id))
           (wake (romacs-agent-tools--wake-text summary (list 9 big "Policy violation")))
           (parsed (romacs-agent-tools--wake-parse wake)))
      (should parsed)
      (should (string-prefix-p "[Failed: Policy violation]\n" (plist-get parsed :result)))
      (should (string-search "[Result cut at" (plist-get parsed :result)))))
  ;; Unloaded failed row does zero status.json I/O when building its row, and
  ;; reads status.json on demand only when asked for its failure reason.
  (romacs-agent-test-with-store
    (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
           (romacs-agent--summaries (make-hash-table :test #'equal))
           (id "22222222-3333-4444-8555-666666666666")
           (dir (expand-file-name id (romacs-agent--state-root)))
           (s (romacs-agent--make :id id :harness 'codex :provider "codex" :title "Unloaded fail"
                                  :cwd "/tmp/romacs" :dir dir :state 'idle :done-seq 2 :seen-seq 0
                                  :failed "Backend overloaded"))
           (reads 0)
           (orig (symbol-function 'romacs-agent--dir-status)))
      (romacs-agent-test-write-row s)
      (let* ((file (expand-file-name "status.json" dir))
             (status (romacs-agent--read-json file)))
        (puthash "failed" "Backend overloaded" status)
        (romacs-agent--write-json file status))
      (cl-letf (((symbol-function 'romacs-agent--dir-status)
                 (lambda (d) (cl-incf reads) (funcall orig d))))
        (let ((summary (romacs-agent-summary id)))
          (should-not (gethash id romacs-agent--sessions))
          (should (eq (romacs-agent-summary-failed summary) 'stored))
          (should (= reads 0))
          (should (equal (romacs-agent-summary-failure-reason summary) "Backend overloaded"))
          (should (= reads 1))
          (should (string-search "Backend overloaded"
                                 (substring-no-properties (romacs-agent-failure-reason-tests--board-row summary)))))))))

(ert-deftest romacs-agent-failure-reason-string-failed-consumers ()
  ;; String `failed' keeps boolean wire values and truthy consumers working.
  (romacs-agent-failure-reason-tests--with (:harness 'codex :driver-state '(:turn "t1"))
    (romacs-agent--record
     session (romacs-mcp--object
              "seq" 1 "t" 100.0
              "out" (romacs-mcp--object
                     "method" "turn/completed"
                     "params" (romacs-mcp--object
                               "threadId" "th"
                               "turn" (romacs-mcp--object
                                       "id" "t1" "status" "failed"
                                       "error" (romacs-mcp--object "message" "Policy blocked"))))))
    (let* ((summary (romacs-agent-summary id))
           (end (car (romacs-agent-ends session)))
           (service-row (romacs-agent-service-row summary)))
      (should (equal (romacs-agent-failed session) "Policy blocked"))
      (should (eq (gethash "failed" service-row) t))
      (should (eq (romacs-agent-ui--state-key session) 'failed))
      (should (eq (romacs-agent-doing session) 'failed))
      (should (romacs-agent-tools--wakes-p session end))
      (should (equal (romacs-agent-tools--end-state summary end) "failed")))))

(ert-deftest romacs-agent-failure-reason-interrupted-not-provider-failure ()
  ;; Interrupted turns (Codex interrupted, Agy cancelled, resumed cut, or stopped)
  ;; must not read as a provider failure in parent wakes or romacs_task_status.
  (dolist (spec `((codex "codex" (:turn "t1")
                   ,(romacs-mcp--object
                     "method" "turn/completed"
                     "params" (romacs-mcp--object
                               "threadId" "th"
                               "turn" (romacs-mcp--object "id" "t1" "status" "interrupted"))))
                  (agy "agy" (:session "s1" :prompt "session/prompt:1")
                   ,(romacs-mcp--object
                     "jsonrpc" "2.0" "id" "session/prompt:1"
                     "result" (romacs-mcp--object "stopReason" "cancelled")))))
    (pcase-let ((`(,harness ,provider ,dstate ,out) spec))
      (romacs-agent-failure-reason-tests--with (:harness harness :provider provider :driver-state dstate)
        (romacs-agent--record session (romacs-mcp--object "seq" 1 "t" 100.0 "out" out))
        (let* ((summary (romacs-agent-summary id))
               (wake (romacs-agent-tools--wake-text summary (car (romacs-agent-ends session))))
               (parsed (romacs-agent-tools--wake-parse wake))
               (task (romacs-agent-tools--task summary)))
          (should (eq (romacs-agent-failed session) t))
          (should (equal (plist-get parsed :state) "failed"))
          (should-not (string-search "[Failed:" wake))
          (should-not (string-search "Interrupted" wake))
          (should-not (gethash "failureReason" task))))))
  ;; User-stopped ended session with partial reply reports no provider failureReason.
  (romacs-agent-failure-reason-tests--with (:harness 'codex :state 'running)
    (setf (romacs-agent-reply session) romacs-agent-failure-reason-tests--first-sentence)
    (romacs-agent--raise session '(:type exit :seq 2 :status 0))
    (setf (romacs-agent-state session) 'ended (romacs-agent-failed session) t)
    (romacs-agent--summary-stale id)
    (should-not (gethash "failureReason" (romacs-agent-tools--task (romacs-agent-summary id)))))
  ;; Host status.json with "interrupted" / "Interrupted" also yields nil reason.
  (should-not (romacs-agent--host-failure-reason "interrupted"))
  (should-not (romacs-agent--host-failure-reason "Interrupted"))
  (should-not (romacs-agent--host-failure-reason "cancelled"))
  (should (equal (romacs-agent--host-failure-reason "Backend overloaded") "Backend overloaded")))

(ert-deftest romacs-agent-failure-reason-board-help-echo-only-when-truncated ()
  ;; Short toned notes omit redundant help-echo; truncated notes attach full ask.
  (romacs-agent-failure-reason-tests--with (:harness 'codex :driver-state '(:turn "t1"))
    (romacs-agent--record
     session (romacs-mcp--object
              "seq" 1 "t" 100.0
              "out" (romacs-mcp--object
                     "method" "turn/completed"
                     "params" (romacs-mcp--object
                               "threadId" "th"
                               "turn" (romacs-mcp--object
                                       "id" "t1" "status" "failed"
                                       "error" (romacs-mcp--object "message" "Short error"))))))
    (let* ((summary (romacs-agent-summary id))
           (wide (romacs-agent-failure-reason-tests--board-row summary 80))
           (wide-pos (string-search "Short error" (substring-no-properties wide)))
           (narrow (romacs-agent-failure-reason-tests--board-row summary 18))
           (narrow-pos (string-search "Short" (substring-no-properties narrow))))
      (should wide-pos)
      (should-not (get-text-property wide-pos 'help-echo wide))
      (should narrow-pos)
      (should (equal (get-text-property narrow-pos 'help-echo narrow) "Short error")))))

(provide 'romacs-agent-failure-reason-tests)
;;; romacs-agent-failure-reason-tests.el ends here
