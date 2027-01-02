;;; romacs-agent-codex-decode.el --- Decode Codex journal records -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Turn app-server records and old exec journals into events using the
;; snapshot supplied by `romacs-agent--codex-decode-context'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'romacs-agent-driver)
(require 'romacs-agent-drivers)
(require 'romacs-agent-record)
(require 'romacs-agent-usage)
(require 'romacs-agent-codex-tools)
(require 'romacs-agent-codex-history)

(defconst romacs-agent--codex-maintenance-phases '(probe sample checkpoint stage)
  "Renewal RPC purposes recognized in both live and replayed journals.")

(defun romacs-agent--codex-maintenance-events (direction line state id)
  "Decode renewal RPC ID on LINE in DIRECTION with prior driver STATE."
  (pcase-let* ((`(,_ ,phase ,method ,_) (split-string id ":"))
               (purpose (and phase (intern-soft phase)))
               (request (eq direction 'in))
               (result (romacs-agent--value (gethash "result" line)))
               (event (list :type 'maintenance :purpose purpose :id id :method method :direction direction)))
    (cons (if request (append event (list :params (gethash "params" line)))
            (append event (list :result result :error (romacs-agent--codex-rpc-error line))))
          (when (and (eq purpose 'stage) (equal method "thread/start")
                     (or request (equal id (plist-get state :codex-starting))))
            (let* ((thread (and (hash-table-p result) (gethash "thread" result)))
                   (candidate (and (hash-table-p thread) (gethash "id" thread))))
              (list (list :type 'handshake :state
                          (if request (list :codex-starting id)
                            (list :codex-starting nil :codex-candidate candidate)))))))))

(defun romacs-agent--codex-decode (direction line context)
  "Decode Codex LINE in DIRECTION using CONTEXT."
  (let ((method (gethash "method" line)) (id (gethash "id" line))
        (params (gethash "params" line)) (state (plist-get context :state)))
    (cond ((and (stringp id) (string-prefix-p "renew:" id)
                (if (eq direction 'in) method (not method)))
           (romacs-agent--codex-maintenance-events direction line state id))
          ((eq direction 'in) (romacs-agent--codex-decode-input line context))
          ((gethash "type" line) (romacs-agent--codex-exec-events context line))
          ((and (not method) (equal (romacs-agent-driver-rpc-method id) "account/rateLimits/read"))
           (romacs-agent--codex-usage-answer context id line))
          ((not method)
           (romacs-agent--codex-answer state (plist-get context :model) (plist-get context :interrupted)
                                       id line (plist-get context :mode) context))
          (id (romacs-agent--codex-asked state id method params (plist-get context :cwd)))
          ((romacs-agent--codex-other-thread-p (plist-get context :thread) method params)
           (when-let* ((thread (gethash "threadId" params))
                       ((not (equal thread (plist-get context :candidate)))))
             (romacs-agent--codex-child-progress thread method params)))
          (t (romacs-agent--codex-notified context method params)))))

(defun romacs-agent--codex-decode-input (object context)
  "Decode OBJECT written to Codex, using the prior CONTEXT."
  (let ((method (gethash "method" object))
        (id (gethash "id" object))
        (state (plist-get context :state)))
    (pcase method
      ((or "turn/start" "turn/steer")
       (append (romacs-agent--codex-message state object (plist-get context :sender-fields))
               (when (and (eq (plist-get state :naming) 'new)
                          (or (gethash "romacsBrief" object) (gethash "romacsMessages" object)
                              (romacs-agent--value (gethash "romacsNotice" object))))
                 (romacs-agent--codex-title-state nil))
               ;; An override may change the sandbox before settings are reported.
               (and (plist-get state :sandbox) (not (gethash "romacsCompact" object))
                    (gethash "sandboxPolicy" (gethash "params" object))
                    '((:type handshake :state (:sandbox nil))))))
      ("thread/sample"
       (romacs-agent--codex-title-state (list 'pending id (gethash "expectedTurnId" (gethash "params" object)))))
      ("thread/name/set" (romacs-agent--codex-title-state nil))
      ((or "initialize" "initialized" "thread/start" "thread/resume" "thread/fork")
       (let ((sent (if (string-prefix-p "thread/" method) "thread" method))
             (extra (pcase method
                      ("thread/start" (and (plist-get state :experimental) '(:naming new)))
                      ("initialize"
                       (let ((capabilities (gethash "capabilities" (gethash "params" object))))
                         (and (eq (gethash "experimentalApi" capabilities) t) (list :experimental t)))))))
         (list (list :type 'handshake :state (cl-list* :sent sent extra)))))
      ('nil
       (if-let* ((request (plist-get context :request)))
           (romacs-agent--codex-answered (romacs-agent-driver-approval-id (plist-get state :run) id)
                                        (nth 2 request) (gethash "result" object))
         (romacs-agent-driver-paid (plist-get state :owed)
                                  (lambda (owed) (and (eq (car owed) :reply) (equal (cadr owed) id)))))))))

(defun romacs-agent--codex-other-thread-p (own method params)
  "Whether METHOD's PARAMS are of a thread other than the session's OWN.
A request settled is the session's, whichever thread asked: its user is
asked for a subagent too."
  (let ((thread (and (hash-table-p params)
                     (or (gethash "threadId" params)
                         (when-let* ((nested (gethash "thread" params)) ((hash-table-p nested)))
                           (gethash "id" nested))))))
    (and own (stringp thread) (not (equal own thread))
         (not (equal method "serverRequest/resolved")))))

;;; Messages and approvals

(defun romacs-agent--codex-message (state object sender-fields)
  "Decode an input OBJECT using STATE and SENDER-FIELDS.
A retry carries the original steer's id, text and sender."
  (let* ((params (gethash "params" object))
         (steering (equal (gethash "method" object) "turn/steer"))
         (client (romacs-agent--value (gethash "clientUserMessageId" params)))
         (retry (and client (not steering) (lambda (entry) (and (eq (car entry) :turn) (equal (cadr entry) client)))))
         (owed (and retry (cl-find-if retry (plist-get state :owed))))
         (text (if owed (nth 2 owed) (romacs-agent--text-of (gethash "input" params))))
         (images (if-let* ((files (gethash "images" object))) (append files nil)
                   (cl-loop for item across (gethash "input" params)
                            when (equal (gethash "type" item) "localImage") collect (gethash "path" item))))
         (input (list :type 'input :text text :images images)))
    (cond (steering
           (romacs-agent--codex-steer state (gethash "id" object) client input
                                      (romacs-agent--record-input-context object t sender-fields)
                                      (gethash "expectedTurnId" params)))
          (owed (cons (append input (list :messages (nth 4 owed) :arrivals (nth 5 owed)))
                      (romacs-agent-driver-paid (plist-get state :owed) retry)))
          ((eq (gethash "romacsCompact" object) t)
           (list input (list :type 'handshake :state (list :compact-turn (gethash "id" object)))))
          (t (list input)))))

(defun romacs-agent--codex-steer (state id client input context turn)
  "Track ID for retry and CLIENT for placement of INPUT in TURN.
Old journals lack CLIENT.  They keep their input at write time."
  (let* ((entry (list id (plist-get input :text) (plist-get input :images) (plist-get context :messages) (plist-get context :arrivals)))
         (patch (list :steers (cons entry (plist-get state :steers)))))
    (if client
        (let ((event (append input context (list :client-id client :native-turn turn))))
          (setq patch (plist-put patch :deferred-steers (append (plist-get state :deferred-steers) (list event))))
          (list (list :type 'handshake :state patch :echoed-request (plist-get context :request))))
      (list input (list :type 'handshake :state patch)))))

(defun romacs-agent--codex-pending-steer (state client)
  "The input waiting for CLIENT in STATE, if still pending."
  (and (stringp client)
       (cl-find client (plist-get state :deferred-steers) :key (lambda (e) (plist-get e :client-id)) :test #'equal)))

(defun romacs-agent--codex-taken (state client)
  "Release the steer CLIENT at its first userMessage in STATE."
  (when-let* ((event (romacs-agent--codex-pending-steer state client)))
    (list (list :type 'handshake :state (list :deferred-steers (remq event (plist-get state :deferred-steers)))) event)))

(defun romacs-agent--codex-steered (state id error)
  "Resolve RPC ID in STATE.  Only an explicit ERROR warrants retry.
A success after turn end lacks evidence the steer reached the model."
  (let* ((steer (assoc id (plist-get state :steers)))
         (patch (list :steers (remove steer (plist-get state :steers))))
         (event (romacs-agent--codex-pending-steer state id))
         (late (and event (member (plist-get event :native-turn) (plist-get state :ended)))))
    (when (and event (or error late))
      (setq patch (plist-put patch :deferred-steers (remq event (plist-get state :deferred-steers)))))
    (when (and error steer)
      (setq patch (plist-put patch :owed (append (plist-get state :owed) (list (cons :turn steer))))))
    (append (cond ((and error steer)
                   (list (list :type 'status :text (format "Not steered (%s): queued to be sent as a new turn" error))))
                  (late (romacs-agent--unconfirmed-steers (list event))))
            (list (list :type 'handshake :state patch)))))

(defun romacs-agent--codex-asked (state id method params cwd)
  "The events of request ID, METHOD with PARAMS, Codex asks of Romacs:
An approval or questions go to the user.  STATE holds the run and its
owed lines."
  (let* ((wire (list id method params))
         (handle (romacs-agent-driver-approval-id (plist-get state :run) id))
         ;; Answers are journaled and shown.
         (secret (and (equal method "item/tool/requestUserInput")
                      (cl-some (lambda (q) (eq (gethash "isSecret" q) t)) (gethash "questions" params))))
         (event (unless secret (romacs-agent--codex-request-event handle wire cwd))))
    (if event
        (append (when-let* ((turn (gethash "turnId" params))
                            ((stringp turn)) ((not (member turn (plist-get state :ended))))
                            ((not (romacs-agent--codex-other-thread-p (plist-get state :thread) method params))))
                  (list '(:type handshake :state (:turn-open t))))
                (list (append event (list :approval-wire wire))))
      (append (cond (secret
                     (list (list :type 'status :text "Codex asked for a secret: answer it in Codex's own client")))
                    ((equal method "mcpServer/elicitation/request")
                     (list (list :type 'status :text "Declined MCP request. Romacs supports only tool approvals."))))
              (list (list :type 'handshake
                          :state (list :owed (append (plist-get state :owed)
                                                     (list (list :reply id method))))))))))

(defun romacs-agent--codex-mcp-approval (params)
  "Recognize Codex's empty tool approval form.
Codex forwards server metadata unchanged, so a server can label its
own empty question as a tool approval under allow.  It gets no content."
  (when-let* (((hash-table-p params))
              ((equal (gethash "mode" params) "form"))
              (meta (gethash "_meta" params)) ((hash-table-p meta))
              ((equal (gethash "codex_approval_kind" meta) "mcp_tool_call"))
              ((not (eq (gethash "codex_requires_user_input" meta) t)))
              (schema (gethash "requestedSchema" params)) ((hash-table-p schema))
              ((equal (gethash "type" schema) "object"))
              (fields (gethash "properties" schema)) ((hash-table-p fields))
              ((zerop (hash-table-count fields)))
              ((equal (gethash "required" schema []) []))
              (server (gethash "serverName" params)) ((stringp server)) ((not (string-blank-p server)))
              (tool (gethash "tool_name" meta)) ((stringp tool)) ((not (string-blank-p tool)))
              (message (gethash "message" params)) ((stringp message)))
    (list (format "mcp__%s__%s" server tool)
          (or (romacs-agent--value (gethash "tool_params" meta)) (romacs-rpc-object))
          (format "%s — %s" server message))))

(defun romacs-agent--codex-request-event (id request &optional cwd)
  "Describe Codex REQUEST with handle ID, or nil if unsupported."
  (pcase-let* ((`(,_ ,method ,params) request)
               (user (equal method "item/tool/requestUserInput"))
               (`(,tool ,input ,description ,whole)
                (pcase method
                  ("mcpServer/elicitation/request" (romacs-agent--codex-mcp-approval params))
                  ("item/commandExecution/requestApproval"
                   ;; A plain accept grants neither of the proposed policy amendments.
                   (let ((input (romacs-rpc-object))
                         (envelope '("threadId" "turnId" "itemId" "startedAtMs" "approvalId" "reason"
                                     "commandActions" "availableDecisions" "proposedExecpolicyAmendment"
                                     "proposedNetworkPolicyAmendments" "timeout")))
                     (when (equal (gethash "kind" params) "command") (push "kind" envelope))
                     (when (equal (gethash "environmentId" params) "local") (push "environmentId" envelope))
                     (maphash (lambda (key value)
                                (unless (or (memq value '(nil :null)) (member key envelope))
                                  (puthash key value input)))
                              params)
                     (list "Bash" input nil
                           (romacs-agent-driver-whole-command-p
                            (gethash "command" params) (gethash "cwd" params) cwd
                            (cons params (append '("command" "cwd" "description") envelope))))))
                  ("item/fileChange/requestApproval"
                   (list "Edit" (romacs-rpc-object "grantRoot" (or (romacs-agent--value (gethash "grantRoot" params))
                                                                   :null))))
                  ("item/permissions/requestApproval" (list "Permissions" (gethash "permissions" params)))
                  ("item/tool/requestUserInput" (list "Question" params)))))
    (when tool
      (list :type 'approval :request-id id :tool tool :input input
            :whole-command whole
            :questions (and user (romacs-agent--codex-questions params))
            :user user :description (or description (romacs-agent--value (gethash "reason" params)))))))

(defun romacs-agent--codex-questions (params)
  "`item/tool/requestUserInput''s PARAMS as an `approval' event's
:questions (`romacs-agent--claude-questions''s shape).  Each takes words
of the user's own too: Codex marks every one isOther."
  (cl-loop for q across (gethash "questions" params)
           for options = (cl-loop for o across (or (romacs-agent--value (gethash "options" q)) [])
                                  collect (cons (gethash "label" o) (romacs-agent--value (gethash "description" o))))
           collect (list (gethash "question" q)
                         :header (romacs-agent--value (gethash "header" q))
                         :options (mapcar #'car options)
                         :notes (cl-remove-if (lambda (note) (member (cdr note) '(nil ""))) options)
                         :multi nil)))

(defun romacs-agent--codex-answered (id asked result)
  "Decode reply RESULT to approval ID with the ASKED input."
  (list (list :type 'answered :request-id id
              :answers (romacs-agent--codex-given-answers asked result)
              :behavior (if (and (hash-table-p result)
                                 (or (equal (gethash "action" result) "accept")
                                     (member (gethash "decision" result) '("accept" "acceptForSession"))
                                     (cl-some (lambda (key)
                                                (let ((given (gethash key result)))
                                                  (and (hash-table-p given) (> (hash-table-count given) 0))))
                                              '("permissions" "answers"))))
                            "allow" "deny"))))

(defun romacs-agent--codex-given-answers (params result)
  "The answers RESULT gives `requestUserInput''s PARAMS, as Claude's are:
a table from each question to its answers' labels, joined; nil when it
gives none."
  (let ((given (and (hash-table-p result) (gethash "answers" result))) (object (romacs-rpc-object)))
    (when (and (hash-table-p given) (hash-table-p params) (vectorp (gethash "questions" params)))
      (cl-loop for q across (gethash "questions" params)
               for answer = (gethash (gethash "id" q) given)
               for labels = (and (hash-table-p answer) (gethash "answers" answer))
               when (and (stringp (gethash "question" q)) (vectorp labels))
               do (puthash (gethash "question" q) (mapconcat (lambda (l) (format "%s" l)) labels ", ") object))
      (and (> (hash-table-count object) 0) object))))

;;; App-server replies and thread names

(defun romacs-agent--codex-answer (state model interrupted id object &optional mode context)
  "Decode the answer OBJECT for request ID, with driver STATE.
MODEL is the configured fallback.  INTERRUPTED says a prior turn was cut.
MODE overrides the thread mode.  CONTEXT supplies liveness and options."
  (let ((result (romacs-agent--value (gethash "result" object)))
        (error (romacs-agent--codex-rpc-error object))
        (method (romacs-agent-driver-rpc-method id)))
    (pcase method
      ((or "initialize" "thread/start" "thread/resume" "thread/fork")
       (cond (error (list (list :type 'unstarted :text (format "Codex could not start: %s" error))))
             ((equal method "initialize") (list (list :type 'handshake :state (list :initialized t))))
             (t (romacs-agent--codex-thread-events result model mode interrupted (equal method "thread/resume") context))))
      ("turn/start"
       (if error
           (append (when (equal id (plist-get state :compact-turn))
                     '((:type handshake :state (:compact-turn nil :turn nil))))
                   (list (list :type 'done :error t :text error :reason error)))
         (romacs-agent--codex-turn-ack context result)))
      ("feedback/upload"
       (let ((thread (and (hash-table-p result) (gethash "threadId" result))))
         (list (list :type 'status :text
                     (cond (error (format "Codex feedback failed: %s" error))
                           ((stringp thread) (format "Feedback sent to OpenAI for thread %s" thread))
                           (t "Codex did not confirm feedback delivery"))))))
      ("thread/sample" (romacs-agent--codex-title-answer state id result error))
      ("thread/read" (and (hash-table-p result) (romacs-agent--codex-title-events result)))
      ("turn/steer" (romacs-agent--codex-steered state id error))
      ((or "thread/name/set" "turn/interrupt") nil)
      ("thread/revert" (if error
                           (list (list :type 'error :text (format "Codex could not roll back: %s" error))
                                 (list :type 'reverted :error error))
                         (list (list :type 'reverted))))
      (_ (and error (list (list :type 'error :text error)))))))

(defun romacs-agent--codex-thread-events (result model mode interrupted resume context)
  "Open the thread in RESULT with fallback MODEL and configured MODE.
Finish any prior turn cut short when INTERRUPTED.  On RESUME Codex
can report the last turn's effort.  Respect a reset in CONTEXT."
  (let* ((thread (gethash "thread" result))
         (id (gethash "id" thread))
         (title (gethash "name" thread))
         (selected (or (romacs-agent--value (gethash "model" result)) model))
         (effort (unless (and resume (plist-get context :stale-effort)) (gethash "reasoningEffort" result)))
         (pair (and (stringp effort) (cons selected effort)))
         (reported (or mode (romacs-agent--codex-mode result)))
         (patch (append (list :thread id) (romacs-agent--codex-speed-patch result)
                        (romacs-agent--codex-sandbox-patch (gethash "sandbox" result) (plist-get context :live))
                        (and pair (list :reported-effort pair))
                        (and pair (not resume) (list :configured-effort pair)))))
    (append (list (list :type 'handshake :state patch)
                  (append (list :type 'session :harness-session id :model selected)
                          (and reported (list :permission-mode reported))))
            (and (stringp title) (list (list :type 'title :title title)))
            (and interrupted (list (list :type 'done :error t :interrupted t :reason "Cut short when Codex stopped"))))))

(defun romacs-agent--codex-mode (result)
  "The permission mode a thread's start RESULT says, as Codex puts it:
its approval policy, sandbox and approvals reviewer, one word each, or
nil when it says no policy."
  (let ((approval (romacs-agent--value (gethash "approvalPolicy" result)))
        (sandbox (romacs-agent--value (gethash "sandbox" result))))
    (when approval
      (string-join (list (if (stringp approval) approval "granular")
                         (or (and (hash-table-p sandbox) (romacs-agent--value (gethash "type" sandbox))) "?")
                         (or (romacs-agent--value (gethash "approvalsReviewer" result)) "user"))
                   " "))))

(defun romacs-agent--codex-sandbox-patch (policy live)
  "Remember only the sandbox type of a LIVE report of POLICY.
Replay can omit later changes, and dispatch can precede the catch-up hooks."
  (when policy (list :sandbox (and live (hash-table-p policy) (gethash "type" policy)))))

(defun romacs-agent--codex-settings-patch (settings context)
  "Track SETTINGS, ignoring the old effort during a reset in CONTEXT."
  (when (hash-table-p settings)
    (let ((model (gethash "model" settings)) (live (plist-get context :live))
          (effort (gethash "effort" settings)))
      (append (romacs-agent--codex-speed-patch settings)
              (romacs-agent--codex-sandbox-patch (gethash "sandboxPolicy" settings) live)
              (and effort (not (plist-get context :stale-effort))
                   (list :reported-effort (and (stringp model) (stringp effort) (cons model effort))))))))

(defun romacs-agent--codex-speed-patch (settings)
  "Report a speed only when SETTINGS names a tier, clearing an unknown one."
  (when (and (hash-table-p settings) (gethash "serviceTier" settings))
    (list :speed (pcase (gethash "serviceTier" settings)
                   ((or "priority" "fast") "fast")
                   ("ultrafast" "ultrafast")
                   ("default" "standard")))))

(defun romacs-agent--codex-title-state (phase)
  "Record naming PHASE in the driver, advanced by journal echoes."
  (list (list :type 'handshake :state (list :naming phase))))

(defun romacs-agent--codex-title-answer (state id result error)
  "Accept a single-line title for the pending sample ID in STATE.
A failed RESULT or ERROR leaves the turn and its prompt title alone."
  (pcase (plist-get state :naming)
    (`(pending ,request ,turn)
     (when (equal request id)
       (let* ((text (and (not error) (hash-table-p result)
                         (equal turn (gethash "sourceTurnId" result)) (gethash "text" result)))
              (name (and (stringp text) (string-trim text))))
         (romacs-agent--codex-title-state
          (and name (not (string-empty-p name)) (<= (length name) 60)
               (not (string-match-p "[[:cntrl:]]" name)) (list 'set name))))))))

(defun romacs-agent--codex-title-events (params)
  "Decode a thread start or name update from PARAMS."
  (let* ((thread (romacs-agent--value (gethash "thread" params)))
         (name (or (romacs-agent--value (gethash "threadName" params))
                   (and (hash-table-p thread) (romacs-agent--value (gethash "name" thread))))))
    (and (stringp name) (list (list :type 'title :title name)))))

;;; Notifications

(defconst romacs-agent--codex-ignored-notifications
  '("thread/status/changed" "thread/readState/changed" "item/reasoning/summaryPartAdded"
    "remoteControl/status/changed" "turn/diff/updated"
    "item/fileChange/outputDelta" "item/fileChange/patchUpdated" "item/reasoning/textDelta" "item/plan/delta"
    "hook/started" "hook/completed" "turn/moderationMetadata"
    "item/autoApprovalReview/started" "thread/reverted")
  "Notifications on the session's thread that produce no events.")

(defun romacs-agent--codex-review (params)
  "Report a failed automatic review even when its unstable details are missing."
  (let* ((review (and (hash-table-p params) (gethash "review" params)))
         (status (and (hash-table-p review) (gethash "status" review)))
         (reason (and (hash-table-p review) (gethash "rationale" review))))
    (unless (member status '("approved" "inProgress"))
      (list (list :type 'status
                  :text (concat (pcase status
                                  ("denied" "Codex denied the action")
                                  ("timedOut" "Codex review timed out")
                                  ("aborted" "Codex review aborted")
                                  (_ "Codex review outcome unavailable"))
                                (and (stringp reason) (not (string-blank-p reason)) (concat " — " reason))))))))

(defun romacs-agent--codex-notified (context method params)
  "Decode notification METHOD with PARAMS and prior CONTEXT."
  (let ((state (plist-get context :state)))
    (pcase method
      ("turn/started" (cons '(:type record-state :state (:reply nil)) (romacs-agent--codex-turn-ack context params)))
      ("turn/completed" (romacs-agent--codex-turn-completed-events state (plist-get context :reply) params))
      ((or "item/started" "item/completed")
       (let ((item (gethash "item" params)) (completed (equal method "item/completed")))
         (if (equal (gethash "type" item) "userMessage")
             (append (romacs-agent--codex-taken state (gethash "clientId" item))
                     (when (and completed (eq (plist-get state :naming) 'new))
                       (romacs-agent--codex-title-state (list 'sample (gethash "turnId" params)))))
           (romacs-agent--codex-item-events context item completed))))
      ("item/agentMessage/delta" (romacs-agent--codex-delta params 'message))
      ("item/commandExecution/outputDelta" (romacs-agent--codex-delta params 'tool))
      ("item/reasoning/summaryTextDelta" (romacs-agent--codex-summary-delta params (plist-get context :shown)))
      ("item/mcpToolCall/progress"
       (when-let* ((message (romacs-agent--required-field params "message" 'codex)))
         (list (list :type 'tool-output :id (gethash "itemId" params) :text (concat message "\n")))))
      ("turn/plan/updated" (romacs-agent-driver-steps 'codex params "plan" "step" (gethash "explanation" params)))
      ("skills/changed" '((:type skills-changed)))
      ("account/updated" '((:type record-state :state (:driver-state (:usage-read nil :usage-account nil)))))
      ("account/rateLimits/updated"
       (when-let* ((events (romacs-agent--codex-rate-limits-events params)))
         (if (plist-get state :usage-read)
             (cons '(:type record-state :state (:driver-state (:usage-read nil))) events)
           events)))
      ("thread/tokenUsage/updated" (romacs-agent--codex-token-usage-events state params))
      ((or "thread/name/updated" "thread/started") (romacs-agent--codex-title-events params))
      ((and (or "thread/goal/updated" "thread/goal/cleared") (guard (hash-table-p params)))
       (romacs-agent--codex-goal-events method params))
      ("error"
       (let ((text (or (romacs-agent--codex-error params) "error")))
         (if (eq (gethash "willRetry" params) t) (list (list :type 'status :text (format "Retrying: %s" text)))
           (list (list :type 'error :text text)))))
      (_ (romacs-agent--codex-notice context method params)))))

(defun romacs-agent--codex-notice (context method params)
  "Decode Codex settings, approvals and warnings outside the turn stream."
  (pcase method
    ("serverRequest/resolved"
     (when-let* ((id (plist-get context :resolved))) (list (list :type 'answered :request-id id :how 'harness))))
    ("model/rerouted"
     (let ((from (gethash "fromModel" params)) (to (gethash "toModel" params)))
       (list (list :type 'status :switched (cons from to)
                   :text (format "Codex switched the model from %s to %s: %s" from to (gethash "reason" params))))))
    ("mcpServer/startupStatus/updated"
     (when (equal (gethash "status" params) "failed")
       (let ((why (or (romacs-agent--value (gethash "error" params))
                      (romacs-agent--value (gethash "failureReason" params)))))
         (list (list :type 'status :text (concat "MCP server " (gethash "name" params) " failed to start"
                                                (and (stringp why) (concat " — " why))))))))
    ("item/autoApprovalReview/completed" (romacs-agent--codex-review params))
    ((or "warning" "configWarning" "deprecationNotice" "guardianWarning")
     (when-let* ((text (romacs-agent--required-field params (if (gethash "message" params) "message" "summary") 'codex)))
       (list (list :type 'status :text text))))
    ("thread/settings/updated"
     (when-let* ((patch (romacs-agent--codex-settings-patch (gethash "threadSettings" params) context)))
       (list (list :type 'handshake :state patch))))
    ("thread/compacted" (romacs-agent--compaction-events nil))
    ((and "item/commandExecution/terminalInteraction" (guard (equal (gethash "stdin" params) ""))) nil)
    ((guard (or (string-prefix-p "account/" method) (member method romacs-agent--codex-ignored-notifications))) nil)
    (_ (list (list :type 'unknown :raw params :method method)))))

(defun romacs-agent--codex-turn-ack (context params)
  "Accept a turn ID from PARAMS unless CONTEXT saw it end.
Only an ordinary turn carries a change of effort."
  (when-let* ((turn (gethash "turn" params))
              (id (gethash "id" turn)))
    (let ((state (plist-get context :state)))
      (unless (member id (plist-get state :ended))
        (list (append (list :type 'handshake :state (list :turn id :turn-open t))
                      (unless (plist-get state :compact-turn)
                        (list :turn-effort (and (plist-get context :effort) t)))))))))

(defun romacs-agent--codex-turn-completed-events (state reply params)
  "Decode completed turn PARAMS with driver STATE and last REPLY."
  (let* ((turn (gethash "turn" params)) (id (gethash "id" turn))
         (active (plist-get state :turn)) (ended (plist-get state :ended)))
    ;; A turn may finish before its start is acknowledged.
    (unless (or (and id (member id ended)) (and active id (not (equal id active))))
      (let* ((split (romacs-agent--codex-split-steers state)) (pending (car split)) (unconfirmed (cdr split)))
        (nconc (romacs-agent--unconfirmed-steers unconfirmed)
               (list '(:type record-state :state (:message nil))
                     (list :type 'handshake
                           :state (append (list :turn nil :ended (seq-take (cons id ended) 8) :thinking nil)
                                          (and (plist-get state :deferred-steers) (list :deferred-steers pending))
                                          (and (plist-get state :compact-turn) '(:compact-turn nil))))
                     (romacs-agent--codex-done turn reply (plist-get state :window) (plist-get state :reply-msg))))))))

(defun romacs-agent--codex-split-steers (state)
  "Split STATE's held steers into unanswered RPCs and unconfirmed inputs.
A refusal can arrive after completion.  Its new turn owns the prompt."
  (when-let* ((waiting (plist-get state :deferred-steers)))
    (let ((requests (make-hash-table :test #'equal)) pending unconfirmed)
      (dolist (entry (plist-get state :steers)) (puthash (car entry) t requests))
      (dolist (event waiting)
        (if (gethash (plist-get event :client-id) requests)
            (push event pending)
          (push event unconfirmed)))
      (cons (nreverse pending) (nreverse unconfirmed)))))

(defun romacs-agent--codex-done (turn reply window &optional message)
  "Decode the end of TURN with REPLY from MESSAGE and context WINDOW."
  (let* ((status (gethash "status" turn))
         (error (romacs-agent--value (gethash "error" turn)))
         (interrupted (and (equal status "interrupted") (not error)))
         (info (and (hash-table-p error) (gethash "codexErrorInfo" error)))
         (reason (or (romacs-agent--codex-error turn) (and interrupted "Interrupted")))
         (ms (gethash "durationMs" turn)))
    (list :type 'done :native-turn (gethash "id" turn) :message (and reply message) :text reply :error (not (equal status "completed"))
          :interrupted interrupted :reason reason :duration (and (numberp ms) (/ ms 1000.0))
          :limit (equal info "usageLimitExceeded")
          :failure (pcase info ("unauthorized" 'authentication) ("cyberPolicy" 'cyber))
          :context-window window)))

(defun romacs-agent--codex-goal-events (method params)
  "Decode Codex's goal notification METHOD with PARAMS."
  (let* ((thread (gethash "threadId" params))
         (goal (gethash "goal" params))
         (status (and (hash-table-p goal) (gethash "status" goal))))
    (when (and (stringp thread) (or (stringp status) (equal method "thread/goal/cleared")))
      (list (list :type 'handshake
                  :state (list :renew-block
                               (when (and status (not (equal status "complete")))
                                 (cons thread "Codex keeps the unfinished goal on this thread"))))))))

(defun romacs-agent--codex-token-usage-events (state params)
  "Decode context usage PARAMS with the previous window in STATE."
  (let* ((usage (gethash "tokenUsage" params))
         (window (romacs-agent--value (gethash "modelContextWindow" usage))))
    (append (list (list :type 'usage :context-used (gethash "totalTokens" (gethash "last" usage))))
            (when (and window (not (eql window (plist-get state :window))))
              (list (list :type 'handshake :state (list :window window)))))))

(defun romacs-agent--codex-usage-answer (context id line)
  "Decode LINE only for the pending read ID on the same thread and account."
  (let* ((state (plist-get context :state))
         (result (gethash "result" line))
         (account (and (hash-table-p result) (romacs-agent--value (gethash "accountId" result))))
         (known (plist-get state :usage-account)))
    (when (equal (plist-get state :usage-read)
                 (list id (plist-get context :provider) (plist-get context :thread)))
      (let* ((error (or (romacs-agent--codex-rpc-error line)
                        (and known (not (equal account known)) "Codex usage account changed")))
             (allowed (and (hash-table-p result) (gethash "ordinaryUsageAllowed" result)))
             (report (and (not error) (hash-table-p result) (car (romacs-agent--codex-rate-limits-events result)))))
        (list (list :type 'record-state
                    :state (list :driver-state (list :usage-read nil :usage-account (or known account))))
              (cond ((and report (eq allowed t)) (append report '(:snapshot t)))
                    ;; A refusal can supply a missing reset, but cannot reopen the account.
                    ((and report (eq allowed :false)
                          (eq (plist-get (romacs-agent-usage-summary report (plist-get context :now)) :status) 'rejected))
                     report)
                    (t (list :type 'rate-limit :paused (or error (if (eq allowed t) "No Codex usage windows"
                                                                  "Codex did not confirm ordinary usage"))))))))))

(defun romacs-agent--codex-rate-limits-events (params)
  "Decode Codex account usage PARAMS into a `rate-limit' patch of its
account's limits (`romacs-agent-usage'): its main allowance's windows,
not a model's own."
  (when-let* ((limits (gethash "rateLimits" params))
              ((hash-table-p limits))
              ((member (romacs-agent--value (gethash "limitId" limits)) '(nil "codex"))))
    (let* ((plan (gethash "planType" limits))
           (monthly (member plan '("free" "go")))
           (windows (cl-loop for place in '("primary" "secondary")
                             for window = (romacs-agent--codex-window (gethash place limits) place monthly)
                             when window collect window)))
      (when windows
        (list (append (list :type 'rate-limit :windows windows) (and (stringp plan) (list :plan plan))))))))

(defun romacs-agent--codex-window (window place monthly)
  "A limit WINDOW Codex reports at PLACE (primary, secondary), as a usage
window (`romacs-agent-usage'), or nil: named by its length (five_hour,
seven_day, N_minutes), one that says none as its place's on Codex's
plans, MONTHLY the plans whose first is a month."
  (when (and (hash-table-p window) (numberp (gethash "usedPercent" window)))
    (let ((mins (or (romacs-agent--value (gethash "windowDurationMins" window))
                    (pcase place ("primary" (if monthly 43200 300)) (_ 10080))))
          (resets (romacs-agent--value (gethash "resetsAt" window))))
      (romacs-agent-usage-window (romacs-agent--codex-window-name mins place) (/ (gethash "usedPercent" window) 100.0)
                                 (and (numberp resets) resets) :minutes mins))))

(defun romacs-agent--codex-window-name (mins place)
  "A window MINS long, at PLACE: five_hour, seven_day, N_minutes, else PLACE."
  (pcase mins (300 "five_hour") (10080 "seven_day") ((pred numberp) (format "%d_minutes" mins)) (_ place)))

;;; Streamed and completed items

(defun romacs-agent--codex-item-events (context item completed)
  "Decode an ITEM with its COMPLETED flag, updating CONTEXT's reasoning activity."
  (let ((type (gethash "type" item)) (id (gethash "id" item)))
    (append (when (and (equal type "reasoning")
                       (or (not completed) (equal id (plist-get (plist-get context :state) :thinking))))
              (list (list :type 'handshake :state (list :thinking (unless completed id)))))
            (romacs-agent--codex-decode-item type id item completed (plist-get context :shown)))))

(defun romacs-agent--codex-decode-item (type id item completed shown)
  "Decode ITEM of TYPE by ID, given whether COMPLETED and what was SHOWN."
  (pcase type
    ("agentMessage" (when completed (romacs-agent--codex-completed-message id item shown)))
    ("reasoning" (when completed (romacs-agent--codex-summary-end id item shown)))
    ("contextCompaction" (romacs-agent--compaction-events (not completed) completed))
    ;; A plan proposed (plan mode): the completed item is the plan, no
    ;; request; proceeding with it is leaving plan mode (:proceed).
    ("plan" (when-let* ((text (and completed (romacs-agent--required-field item "text" 'codex))))
              (list (list :type 'plan :text text :proceed t))))
    ("subAgentActivity"
     (when-let* ((kind (romacs-agent--required-field item "kind" 'codex))
                 ((or completed (equal kind "started"))))
       (romacs-agent--codex-activity-events item kind)))
    ("collabAgentToolCall"
     (append (romacs-agent--codex-tool-events id item completed shown)
             (and completed (romacs-agent--codex-collab-events item))))
    ((or "userMessage" "hookPrompt" "todo_list" "error") nil)
    (_ (romacs-agent--codex-tool-events id item completed shown))))

(defun romacs-agent--codex-delivery-p (item)
  "Whether ITEM reports a separate delivery to the user."
  (romacs-agent--value (gethash "delivery" item)))

(defun romacs-agent--codex-delta (params kind)
  "Read a message or tool delta of KIND from PARAMS."
  (when-let* ((text (romacs-agent--required-field params "delta" 'codex)))
    (let ((id (gethash "itemId" params)))
      (pcase kind
        ('tool (list (list :type 'tool-output :id id :text text)))
        ('message
         (list (list :type 'record-state :state (list :streamed id))
               (list :type 'delta :text text :message id)))))))

(defun romacs-agent--codex-completed-message (id item shown)
  "Finish ITEM under ID, leaving the text already SHOWN in place."
  (let ((text (romacs-agent--required-field item "text" 'codex))
        (delivery (romacs-agent--codex-delivery-p item)))
    (cond ((and delivery shown) (list (list :type 'message-end :message id :commentary t :delivery t)))
          ((not text) (when shown (list (romacs-agent--codex-message-end id item))))
          (delivery (list (list :type 'status :text text)))
          (t (list (list :type 'record-state :state (list :reply text :driver-state (list :reply-msg id)))
                   (list :type 'delta :text (if shown "\n" (concat text "\n")) :message id)
                   (romacs-agent--codex-message-end id item))))))

(defun romacs-agent--codex-summary-delta (params stream)
  "Emit the public summary delta in PARAMS.  STREAM is (ID PART . CHUNKS),
with the chunks newest first until completion."
  (when-let* ((delta (romacs-agent--required-field params "delta" 'codex))
              ((not (string-empty-p delta))))
    (let* ((part (gethash "summaryIndex" params 0))
           (text (if (and stream (not (equal part (cadr stream)))) (concat "\n\n" delta) delta))
           (next (cl-list* (gethash "itemId" params) part text (cddr stream))))
      (list (list :type 'record-state :state (list :message next))
            (list :type 'thinking :text text)))))

(defun romacs-agent--codex-summary-end (id item stream)
  "Finish ITEM's public summary under ID, adding only what STREAM lacks."
  (let* ((summary (gethash "summary" item []))
         (parts (and (vectorp summary) (seq-filter #'stringp summary)))
         (full (string-join (seq-remove #'string-empty-p parts) "\n\n"))
         (seen (apply #'concat (reverse (cddr stream)))))
    (unless (and (vectorp summary) (= (length summary) (length parts)))
      (romacs-agent--unread 'codex "summary"))
    (append (when stream '((:type record-state :state (:message nil))))
            (when (and (> (length full) (length seen)) (string-prefix-p seen full))
              (list (list :type 'thinking :text (substring full (length seen)))))
            (when (or stream (not (string-empty-p full)))
              (list (list :type 'message-end :message id))))))

;;; Earlier `codex exec --json' journals

(defun romacs-agent--codex-exec-events (context line)
  "Decode a journaled `codex exec --json' LINE with prior CONTEXT."
  (let ((type (gethash "type" line)))
    (pcase type
      ("thread.started" (list (list :type 'session :harness-session (gethash "thread_id" line)
                                    :model (plist-get context :model))))
      ("turn.started" '((:type record-state :state (:reply nil))))
      ((or "item.started" "item.completed")
       (let ((item (romacs-agent--codex-exec-item (gethash "item" line))))
         (romacs-agent--codex-decode-item (gethash "type" item) (plist-get context :id) item
                                         (equal type "item.completed") (plist-get context :shown))))
      ("item.updated" nil)
      ("turn.completed" (list (list :type 'done :text (plist-get context :reply))))
      ("turn.failed"
       (let ((reason (or (romacs-agent--codex-error line) "turn failed")))
         (list (list :type 'done :error t :text reason :reason reason))))
      ("error" (list (list :type 'error :text (or (romacs-agent--required-field line "message" 'codex) "error"))))
      (_ (list (list :type 'unknown :raw line))))))

(defun romacs-agent--codex-exec-item (item)
  "An exec run's ITEM in the app-server's words."
  (let ((item (copy-hash-table item)))
    (pcase-dolist (`(,old . ,new) '(("aggregated_output" . "aggregatedOutput") ("exit_code" . "exitCode")))
      (when-let* ((value (gethash old item))) (puthash new value item)))
    (puthash "type" (romacs-agent--codex-exec-item-type item) item)
    item))

(defun romacs-agent--codex-exec-item-type (item)
  "Return an exec ITEM's type in app-server's words."
  (pcase (gethash "type" item)
    ("agent_message" "agentMessage") ("command_execution" "commandExecution")
    ("mcp_tool_call" "mcpToolCall") ("file_change" "fileChange") ("web_search" "webSearch")
    (type type)))

(provide 'romacs-agent-codex-decode)
;;; romacs-agent-codex-decode.el ends here
