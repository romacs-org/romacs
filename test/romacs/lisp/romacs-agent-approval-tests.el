;;; romacs-agent-approval-tests.el --- Answering what a harness asks -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

;; Loading romacs-agent installs romacs-agent-tools: the endpoint's
;; registrations are left as they were.
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-claude)
  (require 'romacs-agent-ui))

;; What Claude Code 2.1.316 sent for an AskUserQuestion, with
;; --permission-prompt-tool stdio, under bypassPermissions.
(defconst romacs-agent-approval-tests--ask
  "{\"type\":\"control_request\",\"request_id\":\"q1\",\"request\":{\"subtype\":\"can_use_tool\",\"tool_name\":\"AskUserQuestion\",\"display_name\":\"AskUserQuestion\",\"input\":{\"questions\":[{\"question\":\"Which colour do you prefer?\",\"header\":\"Colour\",\"options\":[{\"label\":\"Red\",\"description\":\"Choose red.\"},{\"label\":\"Blue\",\"description\":\"Choose blue.\"}],\"multiSelect\":false}]},\"tool_use_id\":\"toolu_1\",\"requires_user_interaction\":true}}")

(defconst romacs-agent-approval-tests--bash
  "{\"type\":\"control_request\",\"request_id\":\"b1\",\"request\":{\"subtype\":\"can_use_tool\",\"tool_name\":\"Bash\",\"input\":{\"command\":\"make\"},\"permission_suggestions\":[{\"type\":\"addRules\",\"rules\":[{\"toolName\":\"Bash\",\"ruleContent\":\"make:*\"}],\"behavior\":\"allow\",\"destination\":\"localSettings\"}]}}")

(defun romacs-agent-approval-tests--session ()
  (romacs-agent--make :id "s" :harness 'claude :tools (make-hash-table :test #'equal)
                      :streamed (make-hash-table :test #'equal)))

(defun romacs-agent-approval-tests--response (object)
  (gethash "response" (gethash "response" object)))

(ert-deftest romacs-agent-approval-question-is-asked ()
  (let* ((session (romacs-agent-approval-tests--session))
         (line (json-parse-string romacs-agent-approval-tests--ask))
         (event (car (romacs-agent--decode-driver-record session 'out line)))
         (romacs-agent-event-functions
          (list (lambda (_session observed)
                  (should (gethash "q1" (romacs-agent-approvals session)))
                  (should-not (plist-member observed :approval-wire))))))
    (should (eq (plist-get event :type) 'approval))
    (should-not (gethash "q1" (romacs-agent-approvals session)))
    (romacs-agent--record session (romacs-mcp--object "seq" 1 "out" line))
    (should (equal (plist-get event :questions)
                   '(("Which colour do you prefer?" :header "Colour" :options ("Red" "Blue")
                      :notes (("Red" . "Choose red.") ("Blue" . "Choose blue.")) :multi nil))))
    ;; Answered: the input as asked, the answers beside it.
    (let* ((response (romacs-agent-approval-tests--response
                      (romacs-agent--claude-respond session "q1" '(:answers (("Which colour do you prefer?" . "Blue"))) nil)))
           (input (gethash "updatedInput" response)))
      (should (equal (gethash "behavior" response) "allow"))
      (should (equal (gethash "Which colour do you prefer?" (gethash "answers" input)) "Blue"))
      (should (= (length (gethash "questions" input)) 1))
      ;; The request's own input is untouched.
      (should-not (gethash "answers" (gethash "input" (gethash "q1" (romacs-agent-approvals session))))))))

(ert-deftest romacs-agent-approval-for-the-session ()
  (let ((session (romacs-agent-approval-tests--session)))
    (romacs-agent--record
     session (romacs-mcp--object "seq" 1 "out" (json-parse-string romacs-agent-approval-tests--bash)))
    (should-not (plist-get (car (romacs-agent--decode-driver-record session 'out (json-parse-string romacs-agent-approval-tests--bash)))
                           :questions))
    (let* ((response (romacs-agent-approval-tests--response (romacs-agent--claude-respond session "b1" '(:always t) nil)))
           (update (aref (gethash "updatedPermissions" response) 0)))
      ;; Claude Code's suggestion, kept to the session.
      (should (equal (gethash "destination" update) "session"))
      (should (equal (gethash "ruleContent" (aref (gethash "rules" update) 0)) "make:*")))
    ;; As asked; denied.
    (should-not (gethash "updatedPermissions" (romacs-agent-approval-tests--response
                                               (romacs-agent--claude-respond session "b1" t nil))))
    (should (equal (gethash "behavior" (romacs-agent-approval-tests--response
                                        (romacs-agent--claude-respond session "b1" nil "no")))
                   "deny"))
    ;; No suggestion: the tool itself.
    (puthash "b1" (romacs-mcp--object "tool_name" "Edit" "input" (romacs-mcp--object)) (romacs-agent-approvals session))
    (let ((rule (aref (gethash "rules" (aref (gethash "updatedPermissions"
                                                      (romacs-agent-approval-tests--response
                                                       (romacs-agent--claude-respond session "b1" '(:always t) nil)))
                                             0))
                      0)))
      (should (equal (gethash "toolName" rule) "Edit")))))

(ert-deftest romacs-agent-approval-service-can-retry-refused-scope ()
  (require 'romacs-agent-service-commands)
  (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
         (rpc (romacs-agent-rpc-make nil (romacs-agent-service--peer-make)))
         (driver (list :respond (lambda (_session _id allow _reason)
                                  (when (consp allow) (user-error "Only once"))
                                  "allowed")))
         (session (romacs-agent--make :id "s" :driver driver))
         (params (romacs-agent-rpc-object "id" "s" "handle" (romacs-agent-wire-handle 0 "r")
                                          "decision" "allow" "scope" "session"))
         written)
    (puthash "s" session romacs-agent--sessions)
    (puthash "r" t (romacs-agent-approvals session))
    (cl-letf (((symbol-function 'romacs-agent-service--command)
               (lambda (_rpc _method _params run) (funcall run)))
              ((symbol-function 'romacs-agent--note) #'ignore)
              ((symbol-function 'romacs-agent--line) (lambda (_session line) (push line written))))
      (cl-flet ((answer () (romacs-agent-service--answer-request rpc params)))
        (should (equal (should-error (answer) :type 'romacs-agent-service-error)
                       '(romacs-agent-service-error -32602 "bad-params" "Only once" nil)))
        (should-not written)
        (puthash "scope" "once" params)
        (should (equal (gethash "state" (answer)) "written"))
        ;; The harness has not echoed the answer yet, but it is claimed.
        (should (equal (nth 2 (should-error (answer) :type 'romacs-agent-service-error)) "request-gone"))
        (should (equal written '("allowed")))))))

(ert-deftest romacs-agent-approval-plan-is-registered-before-observers ()
  (let* ((session (romacs-agent-approval-tests--session))
         (request (romacs-mcp--object "subtype" "can_use_tool" "tool_name" "ExitPlanMode"
                                      "input" (romacs-mcp--object "plan" "Make a plan.")))
         (seen nil)
         (romacs-agent-event-functions
          (list (lambda (observed event)
                  (should (eq request (gethash "plan" (romacs-agent-approvals observed))))
                  (push (list (plist-get event :type) (plist-get event :last)) seen)))))
    (romacs-agent--record
     session (romacs-mcp--object "seq" 1 "out"
                                 (romacs-mcp--object "type" "control_request" "request_id" "plan" "request" request)))
    (should (equal (nreverse seen) '((plan nil) (approval t))))
    (setq seen nil)
    (romacs-agent--record
     session (romacs-mcp--object "seq" 2 "out"
                                 (romacs-mcp--object "type" "control_response"
                                                     "response" (romacs-mcp--object "request_id" "plan" "subtype" "error"))))
    (should-not (gethash "plan" (romacs-agent-approvals session)))
    (should-not seen)))

(defun romacs-agent-approval-tests--request (harness id)
  (pcase harness
    ('claude (let ((request (json-parse-string romacs-agent-approval-tests--bash)))
               (puthash "request_id" id request)
               request))
    ('codex (romacs-mcp--object "id" id "method" "item/commandExecution/requestApproval"
                                "params" (romacs-mcp--object "command" "make")))
    ('agy (romacs-mcp--object "id" id "method" "session/request_permission"
                              "params" (romacs-mcp--object "toolCall" (romacs-mcp--object "name" "run_command"))))))

(defun romacs-agent-approval-tests--end (harness prompt)
  (pcase harness
    ('claude (romacs-mcp--object "type" "result" "subtype" "success" "result" "ok"))
    ('codex (romacs-mcp--object "method" "turn/completed"
                                "params" (romacs-mcp--object "turn" (romacs-mcp--object "status" "completed"))))
    ('agy (romacs-mcp--object "id" (gethash "id" prompt) "result" (romacs-mcp--object "stopReason" "end_turn")))))

(defun romacs-agent-approval-tests--turn (harness)
  (let* ((romacs-agent-approval-policy 'ask)
         (romacs-agent-event-functions nil)
         (session (romacs-agent--make :id "s" :state 'idle :harness harness :provider (symbol-name harness) :harness-session "s"))
         (prompt (funcall (romacs-agent--harness-get session :input) session "work" 1))
         (seq 0))
    (cl-labels ((feed (key line)
                  (romacs-agent--record session (romacs-mcp--object "seq" (cl-incf seq) key line)))
                (ask (id)
                  (feed "out" (romacs-agent-approval-tests--request harness id))
                  (should (eq (romacs-agent-state session) 'waiting-approval))
                  (car (romacs-agent-asks session)))
                (answer (id)
                  (feed "in" (funcall (romacs-agent--harness-get session :respond) session id t nil))
                  (should-not (gethash id (romacs-agent-approvals session)))))
      (feed "in" prompt)
      (should (> (romacs-agent-input-seq session) 0))
      (answer (ask "open"))
      (should (eq (romacs-agent-state session) 'running))
      (feed "out" (romacs-agent-approval-tests--end harness prompt))
      (should (eq (romacs-agent-state session) 'idle))
      (let ((first (ask "late")))
        (answer (ask "other"))
        (should (eq (romacs-agent-state session) 'waiting-approval))
        (answer first))
      (should (eq (romacs-agent-state session) 'idle))
      (cl-letf (((symbol-function 'romacs-agent--line) (lambda (_ wire &optional _journal) (should wire))))
        (romacs-agent--input session "next"))
      (should (<= (romacs-agent-input-seq session) (romacs-agent-completed-seq session)))
      (answer (ask "before-echo"))
      (should (eq (romacs-agent-state session) 'running))
      (feed "exit" 0)
      (let ((ended (romacs-agent-state session)))
        (romacs-agent--apply-event session '(:type answered :request-id "late"))
        (should (eq (romacs-agent-state session) ended))))))

(ert-deftest romacs-agent-approval-new-run-forgets-the-last-runs-requests ()
  (dolist (harness '(codex agy claude))
    (let* ((romacs-agent-approval-policy 'ask)
           (romacs-agent-event-functions nil)
           (session (romacs-agent--make :id "s" :state 'idle :harness harness :provider (symbol-name harness)
                                        :harness-session "s" :caught-up t :driver-state (list :run 1 :ready t)))
           (seq 1) (sent nil)
           (prompt (funcall (romacs-agent--harness-get session :input) session "work" 1)))
      (cl-flet ((feed (key line)
                  (romacs-agent--record session (romacs-mcp--object "seq" (cl-incf seq) key line))))
        (feed "in" prompt)
        (feed "out" (romacs-agent-approval-tests--end harness prompt))
        (feed "out" (romacs-agent-approval-tests--wake harness))
        (feed "out" (romacs-agent-approval-tests--request harness "42"))
        (let ((old (car (romacs-agent-asks session))))
          (should (gethash old (romacs-agent-approvals session)))
          ;; Stop without an exit record.  Resume replaces the driver's state.
          (setf (romacs-agent-state session) 'starting
                (romacs-agent-driver-state session) (romacs-agent--driver-anew session))
          (feed "note" (romacs-mcp--object "type" "run" "harness" (symbol-name harness)))
          (should-not (romacs-agent-interrupted session))
          (feed "out" (romacs-agent-approval-tests--request harness (if (eq harness 'claude) "new" "42")))
          (cl-letf (((symbol-function 'romacs-agent--line) (lambda (_ object) (push object sent))))
            (should-error (romacs-agent-respond session old t) :type 'user-error)
            (should-not sent)
            (should (= (hash-table-count (romacs-agent-approvals session)) 1))
            (romacs-agent-respond session (car (romacs-agent-asks session)) t)
            (should (= (length sent) 1))))))))

(ert-deftest romacs-agent-approval-run-retires-chat-requests ()
  (dolist (harness '(claude codex agy))
    (with-temp-buffer
      (romacs-agent-log-mode)
      (let* ((romacs-agent-approval-policy 'ask)
             (session (romacs-agent--make :id "s" :state 'idle :harness harness :provider (symbol-name harness)
                                          :harness-session "s" :caught-up t :driver-state (list :run 1 :ready t)))
             (romacs-agent-event-functions
              (list (lambda (s e) (romacs-agent-log-draw s e) (romacs-agent-log--separator)))))
        (setq romacs-agent-log--session session romacs-agent-log--end (point-min-marker)
              romacs-agent-log--input (point-min-marker))
        (set-marker-insertion-type romacs-agent-log--end t)
        (romacs-agent-log--separator t)
        (romacs-agent--record session (romacs-mcp--object "seq" 2 "out"
                                                        (romacs-agent-approval-tests--request harness "old")))
        (should (= (romacs-agent-log--waiting-count) 1))
        (should (text-property-any (point-min) (point-max) 'romacs-agent-log-keys t))
        (romacs-agent--record session (romacs-mcp--object "seq" 3 "note" (romacs-mcp--object "type" "run")))
        (should (zerop (romacs-agent-log--waiting-count)))
        (should-not (text-property-any (point-min) (point-max) 'romacs-agent-log-keys t))))))

(ert-deftest romacs-agent-approval-claude-turn ()
  (romacs-agent-approval-tests--turn 'claude))

(ert-deftest romacs-agent-approval-codex-turn ()
  (romacs-agent-approval-tests--turn 'codex))

(ert-deftest romacs-agent-approval-agy-turn ()
  (romacs-agent-approval-tests--turn 'agy))

(defun romacs-agent-approval-tests--wake (harness &optional end)
  (pcase harness
    ('claude (romacs-mcp--object "type" "system" "subtype" "init" "session_id" "s"))
    ('codex (romacs-mcp--object "method" "turn/started" "params"
                                (romacs-mcp--object "threadId" "s" "turn" (romacs-mcp--object "id" "t2"))))
    ('agy (romacs-mcp--object
           "method" "session/update" "params"
           (romacs-mcp--object "sessionId" "s" "update"
                               (if end (romacs-mcp--object "sessionUpdate" "usage_update")
                                 (romacs-mcp--object "sessionUpdate" "agent_message_chunk" "content"
                                                     (romacs-mcp--object "type" "text" "text" "awake"))))))))

(defun romacs-agent-approval-tests--reattach (session seq &optional status)
  (cl-letf (((symbol-function 'process-put) #'ignore)
            ((symbol-function 'romacs-agent--kept) #'ignore)
            ((symbol-function 'romacs-agent--send-held) #'ignore))
    (let ((romacs-agent-caught-up-functions nil) (romacs-agent--advance-function (and status #'romacs-agent--advance)))
      (romacs-agent--supervisor-attached
       session 'proc (unless (eq (romacs-agent-harness session) 'agy)
                       (romacs-mcp--object "ring" t "state" (or status "ask") "seq" seq))))))

(defun romacs-agent-approval-tests--reply (session)
  (let ((romacs-agent--sessions (make-hash-table :test #'equal))
        (id (car (hash-table-keys (romacs-agent-approvals session))))
        (reply nil))
    (puthash "s" session romacs-agent--sessions)
    (cl-letf (((symbol-function 'romacs-agent--line) (lambda (_ object) (setq reply object)))
              ((symbol-function 'romacs-agent--note) #'ignore))
      (if (eq romacs-agent-approval-policy 'allow)
          (romacs-agent--allow-tool-calls session)
        (romacs-agent-respond session id t))
      (should reply))))

(defun romacs-agent-approval-tests--own-turn (harness)
  (dolist (reattach '(t nil))
    (dolist (romacs-agent-approval-policy '(ask allow))
      (let* ((romacs-agent-event-functions nil)
             (session (romacs-agent--make :id "s" :state 'idle :harness harness :provider (symbol-name harness)
                                          :harness-session "s" :caught-up t :driver-state (list :ready t)))
             (prompt (funcall (romacs-agent--harness-get session :input) session "work" 1))
             (seq 0))
        (cl-flet ((feed (key line)
                    (romacs-agent--record session (romacs-mcp--object "seq" (cl-incf seq) key line))))
          (feed "in" prompt)
          (feed "out" (romacs-agent-approval-tests--end harness prompt))
          (feed "out" (romacs-agent-approval-tests--wake harness))
          (when reattach
            (cl-letf (((symbol-function 'romacs-agent--reattach-later) #'ignore))
              (romacs-agent--connection-closed session))
            (setf (romacs-agent-caught-up session) nil))
          (feed "out" (romacs-agent-approval-tests--request harness "own"))
          (when reattach (romacs-agent-approval-tests--reattach session seq))
          (should (eq (null (romacs-agent-asks session)) (eq romacs-agent-approval-policy 'allow)))
          (feed "in" (romacs-agent-approval-tests--reply session))
          (should (zerop (hash-table-count (romacs-agent-approvals session))))
          ;; Agy can emit detached text with no further update or open prompt.
          (let ((next (romacs-agent-item "queued" :kind 'next)))
            (if (eq harness 'agy)
                (progn (should (eq (romacs-agent-state session) 'idle))
                       (should (romacs-agent--goes-p session next)))
              (should (eq (romacs-agent-state session) 'running))
              (should-not (romacs-agent--goes-p session next))))
          (feed "out" (if (eq harness 'agy) (romacs-agent-approval-tests--wake harness t)
                        (romacs-agent-approval-tests--end harness prompt)))
          (romacs-agent--apply-event session '(:type answered :request-id "own"))
          (should (eq (romacs-agent-state session) 'idle)))))))

(ert-deftest romacs-agent-approval-claude-own-turn ()
  (romacs-agent-approval-tests--own-turn 'claude))

(ert-deftest romacs-agent-approval-codex-own-turn ()
  (romacs-agent-approval-tests--own-turn 'codex))

(ert-deftest romacs-agent-approval-agy-own-turn ()
  (romacs-agent-approval-tests--own-turn 'agy))

(ert-deftest romacs-agent-approval-claude-init-before-first-prompt ()
  (dolist (ready-first '(nil t))
    (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
           (romacs-agent-event-functions nil)
           (session (romacs-agent--make :id "s" :state 'starting :harness 'claude :provider "claude"
                                        :harness-session "s" :connection 'proc :caught-up t))
           (sent nil))
      (puthash "s" session romacs-agent--sessions)
      (cl-letf (((symbol-function 'process-live-p) (lambda (_) t))
                ((symbol-function 'romacs-agent--line) (lambda (_ object &optional _journal) (push object sent))))
        (romacs-agent--step session)
        (let* ((request (pop sent))
               (init (romacs-agent-approval-tests--wake 'claude))
               (answer (romacs-mcp--object "type" "control_response" "response"
                                           (romacs-mcp--object "subtype" "success" "request_id" (gethash "request_id" request)
                                                               "response" (romacs-mcp--object)))))
          (romacs-agent--record session (romacs-mcp--object "seq" 1 "in" request))
          (romacs-agent--record session (romacs-mcp--object "seq" 2 "out" (if ready-first answer init)))
          (romacs-agent--record session (romacs-mcp--object "seq" 3 "out" (if ready-first init answer))))
        (should (romacs-agent--ready-p session))
        (should (eq (romacs-agent-state session) 'idle))
        (romacs-agent-send-later session "first")
        (should (equal (gethash "content" (gethash "message" (car sent))) "first"))
        (should-not (romacs-agent-queue session))))))

(defun romacs-agent-approval-tests--resume-unrecorded (session)
  "Resume SESSION after losing its host without an exit record."
  (let ((romacs-agent--resuming (make-hash-table :test #'equal)))
    (cl-letf (((symbol-function 'romacs-agent--check-resume) #'ignore)
              ((symbol-function 'romacs-agent--launch-attempt) #'ignore))
      (romacs-agent--resume-now session nil))))

(defun romacs-agent-approval-tests--initialize (session feed refused)
  "FEED SESSION's initialization and its reply, possibly REFUSED."
  (funcall feed "in" (romacs-agent--claude-request "start" "initialize"))
  (when refused (romacs-agent-send-later session "next"))
  (funcall feed "out"
           (if refused
               (romacs-mcp--object "type" "result" "subtype" "error_during_execution"
                                   "is_error" t "errors" ["No conversation found"])
             (romacs-mcp--object "type" "control_response" "response"
                                 (romacs-mcp--object "request_id" "start" "subtype" "success"
                                                     "response" (romacs-mcp--object)))))
  (when (romacs-agent-caught-up session) (romacs-agent--step session))
  (when refused (funcall feed "exit" 1)))

(defun romacs-agent-approval-tests--init-order (session order ask)
  "Replay ORDER for SESSION, with a pending request when ASK.
A resume takes up a cut turn.  A message resumes to send a new prompt."
  (let ((seq 0)
        (prompt (romacs-agent--claude-user session "work" 1))
        (replay (memq 'replay order))
        (romacs-agent--advance-function nil))
    (cl-flet ((feed (key line)
                (romacs-agent--record session (romacs-mcp--object "seq" (cl-incf seq) key line))))
      (dolist (step order)
        (pcase step
          ('replay (setf (romacs-agent-caught-up session) nil (romacs-agent-state session) 'detached))
          ('attach
           (romacs-agent-approval-tests--reattach session seq "idle")
           (setq replay nil))
          ('prompt (feed "in" prompt))
          ('done (feed "out" (romacs-agent-approval-tests--end 'claude prompt)))
          ((or 'resume 'message)
           (feed "exit" 1)
           (setf (romacs-agent-state session) 'starting)
           (romacs-agent--raise session (list :type 'run :seq (cl-incf seq) :for-message (eq step 'message))))
          ('init (feed "out" (romacs-agent-approval-tests--wake 'claude)))
          ('stop (setf (romacs-agent-state session) 'ended))
          ('clear (romacs-agent--raise session (list :type 'renewed :seq (cl-incf seq) :why "clear" :to "s")))
          ('switch
           (feed "exit" 1)
           (should (romacs-agent-interrupted session))
           (romacs-agent--raise session (list :type 'renewed :seq (cl-incf seq) :switch t :to "s"))
           (setf (romacs-agent-state session) 'starting))
          ('lost
           (romacs-agent-approval-tests--resume-unrecorded session)
           (feed "note" (romacs-mcp--object "type" "run")))
          ('ask (feed "out" (romacs-agent-approval-tests--request 'claude "old")))
          ('run (feed "note" (romacs-mcp--object "type" "run")))
          ((or 'ready 'refused)
           (romacs-agent-approval-tests--initialize session #'feed (eq step 'refused)))))
      (when ask (feed "out" (romacs-agent-approval-tests--request 'claude "own")))
      (when replay (romacs-agent-approval-tests--reattach session seq (if ask "ask" "running")))
      (when ask
        (should (eq (romacs-agent-state session) 'waiting-approval))
        (should-not (romacs-agent--goes-p session (romacs-agent-item "next" :kind 'next)))
        (feed "in" (romacs-agent-approval-tests--reply session))))))

(defun romacs-agent-approval-tests--check-init (order ask expected)
  "Check ORDER with ASK against EXPECTED at the launch deadline."
  (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent--attempts (make-hash-table :test #'eq))
         (romacs-agent-approval-policy 'ask)
         (romacs-agent-event-functions '(romacs-agent--attempt-ended))
         (session (romacs-agent--make :id "s" :state 'starting :harness 'claude :provider "claude"
                                      :harness-session "s" :connection 'proc :caught-up t))
         (token (romacs-agent--attempt session))
         (sent nil))
    (puthash "s" session romacs-agent--sessions)
    (cl-letf (((symbol-function 'process-live-p) (lambda (_) t))
              ((symbol-function 'romacs-agent--line) (lambda (_ object &optional _journal) (push object sent))))
      (romacs-agent-approval-tests--init-order session order ask)
      (unless (eq expected 'ended) (should (romacs-agent--ready-p session)))
      (romacs-agent--attempt-due session token)
      (should (eq (romacs-agent-state session) expected))
      (unless (eq expected 'ended) (romacs-agent-send-later session "next"))
      (if (memq expected '(running ended))
          (progn
            (should-not sent)
            (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-queue session)) '("next"))))
        (should (equal (gethash "content" (gethash "message" (car sent))) "next"))
        (should-not (romacs-agent-queue session))))))

(ert-deftest romacs-agent-approval-claude-init-orders ()
  (dolist (row '((idle init ready)
                 (idle ready init)
                 (running ready prompt init)
                 (idle prompt message init ready)
                 (idle prompt message ready init)
                 (idle prompt done message init ready)
                 (idle prompt done message ready init)
                 (running prompt message ready prompt init)
                 (running prompt resume ready init)
                 (running prompt resume init ready)
                 (idle prompt done resume ready init)
                 (idle prompt done resume init ready)
                 (running ready prompt done init)
                 (running replay ready prompt init)
                 (running replay ready prompt done init)
                 (running replay ready done attach init)
                 (running replay ready done init)
                 (running replay prompt resume ready init)
                 (idle replay prompt done resume ready init)
                 (ended prompt done message refused)
                 (running ready prompt done init resume ready init)
                 (running ready prompt done init lost ready init)
                 (idle ready prompt done init stop clear lost init ready)
                 (idle ready prompt stop clear lost init ready)
                 (idle ready prompt done clear init resume init ready)
                 (running ready prompt done init resume resume ready init)
                 (idle ready prompt done init switch run ready init)
                 (running replay ready done init run ready init)
                 (idle replay ready done init ask run ready)))
    (dolist (ask (if (eq (car row) 'ended) '(nil) '(nil t)))
      (ert-info ((format "Claude %S, approval %S" (cdr row) ask))
        (romacs-agent-approval-tests--check-init (cdr row) ask (car row))))))

(defun romacs-agent-approval-tests--restart (harness ask)
  (let* ((romacs-agent-approval-policy 'ask)
         (romacs-agent-event-functions nil)
         (session (romacs-agent--make :id "s" :state 'detached :harness harness :provider (symbol-name harness)
                                      :harness-session "s" :connection 'proc
                                      :driver-state (if (eq harness 'codex) (list :thread "s") (list :initialized t))))
         (prompt (funcall (romacs-agent--harness-get session :input) session "work" 1))
         (seq 0))
    (cl-flet ((feed (key line)
                (romacs-agent--record session (romacs-mcp--object "seq" (cl-incf seq) key line))))
      (feed "in" prompt)
      (feed "out" (romacs-agent-approval-tests--end harness prompt))
      (feed "out" (romacs-agent-approval-tests--wake harness))
      (when ask (feed "out" (romacs-agent-approval-tests--request harness "own")))
      (should-not (romacs-agent--ready-p session))
      (let ((romacs-agent--sessions (make-hash-table :test #'equal)))
        (puthash "s" session romacs-agent--sessions)
        (cl-letf (((symbol-function 'process-live-p) (lambda (_) t)))
          (romacs-agent-approval-tests--reattach session seq (if ask "ask" "running"))))
      (should (romacs-agent--ready-p session))
      (when ask (feed "in" (romacs-agent-approval-tests--reply session)))
      (should (eq (romacs-agent-state session) 'running))
      (should-not (romacs-agent-tools--idle-p session))
      (should-not (romacs-agent--goes-p session (romacs-agent-item "queued" :kind 'next)))
      ;; Only a new harness run discards the replayed turn.
      (romacs-agent--apply-event session (list :type 'run :seq (1+ seq)))
      (should-not (romacs-agent--ready-p session))
      (romacs-agent--mark-ready session)
      (should (eq (romacs-agent-state session) 'idle)))))

(ert-deftest romacs-agent-approval-restart-claude ()
  (romacs-agent-approval-tests--restart 'claude t))

(ert-deftest romacs-agent-approval-restart-codex ()
  (romacs-agent-approval-tests--restart 'codex t))

(ert-deftest romacs-agent-approval-restart-without-ask ()
  (dolist (harness '(claude codex))
    (romacs-agent-approval-tests--restart harness nil)))

(ert-deftest romacs-agent-approval-steer-before-echo ()
  (let ((session (romacs-agent-approval-tests--session))
        (romacs-agent-approval-policy 'ask))
    (setf (romacs-agent-state session) 'idle)
    (romacs-agent--record session (romacs-mcp--object "seq" 1 "out" (json-parse-string romacs-agent-approval-tests--bash)))
    (cl-letf (((symbol-function 'romacs-agent--line) (lambda (_ wire &optional _journal) (should wire))))
      (romacs-agent--input session "steer"))
    (romacs-agent--apply-record-event session '(:type approval-withdrawn :request-id "b1"))
    (should (eq (romacs-agent-state session) 'running))))

(provide 'romacs-agent-approval-tests)
;;; romacs-agent-approval-tests.el ends here
