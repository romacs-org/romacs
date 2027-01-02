;;; romacs-agent-codex-tools.el --- Codex tool and worker events -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Translate Codex tool calls and worker updates into chat events.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-core)
(require 'romacs-agent-drivers)
(require 'romacs-agent-record)
(require 'romacs-agent-shell)
(require 'romacs-rpc)

(defun romacs-agent--codex-reads (actions)
  "Describe ACTIONS together when every action reads a named file."
  (when (and (vectorp actions) (> (length actions) 1))
    (let ((paths (cl-loop for action across actions
                          for path = (and (hash-table-p action) (equal (gethash "type" action) "read")
                                          (gethash "path" action))
                          unless (and (stringp path) (not (string-blank-p path))) return nil
                          collect path)))
      (when paths
        (vconcat (delete-dups paths))))))

(defun romacs-agent--codex-shell-input (item)
  "Keep ITEM's command intact and describe recognized actions."
  (let* ((actions (gethash "commandActions" item))
         (action (and (vectorp actions) (= 1 (length actions)) (aref actions 0)))
         (input (romacs-rpc-object "command" (gethash "command" item))))
    (when-let* ((paths (romacs-agent--codex-reads actions)))
      (puthash "read_paths" paths input))
    (when-let* ((cwd (romacs-agent--value (gethash "cwd" item)))) (puthash "cwd" cwd input))
    (when (hash-table-p action)
      (cl-flet ((field (key)
                  (let ((value (gethash key action)))
                    (and (stringp value) (not (string-blank-p value)) value))))
        (let ((path (field "path")))
          (pcase (field "type")
            ("read" (when-let* ((file (or path (field "name"))))
                      (puthash "file_path" file input)))
            ("listFiles" (puthash "directory" (or path ".") input))
            ("search" (when-let* ((query (field "query")))
                        (puthash "pattern" query input)
                        (when path (puthash "path" path input))))))))
    input))

(defun romacs-agent--codex-tool (item)
  "An item's tool name and input, for the tool block."
  (pcase (gethash "type" item)
    ("commandExecution" (list "Bash" (romacs-agent--codex-shell-input item)))
    ("mcpToolCall" (list (format "mcp__%s__%s" (gethash "server" item) (gethash "tool" item))
                         (gethash "arguments" item)))
    ("imageView" (list "imageView" (romacs-rpc-object "file_path" (gethash "path" item))))
    ("imageGeneration"
     (let ((input (romacs-rpc-object)))
       (when-let* ((path (romacs-agent--value (gethash "savedPath" item)))) (puthash "file_path" path input))
       (when-let* ((prompt (romacs-agent--value (gethash "revisedPrompt" item)))) (puthash "prompt" prompt input))
       (list "imageGeneration" input)))
    ("dynamicToolCall" (list (or (romacs-agent--required-field item "tool" 'codex) "dynamicToolCall")
                             (gethash "arguments" item)))
    ("fileChange" (list "Edit" (romacs-rpc-object "changes" (gethash "changes" item))))
    ("webSearch" (list "WebSearch" (romacs-rpc-object "query" (gethash "query" item))))
    ("collabAgentToolCall"
     (list (pcase (gethash "tool" item)
             ("spawnAgent" "Start subagent") ("sendInput" "Message subagent")
             ("resumeAgent" "Resume subagent") ("wait" "Wait for subagents")
             ("closeAgent" "Close subagent") (_ "Subagent action"))
           (romacs-rpc-object "prompt" (gethash "prompt" item :null)
                               "receivers" (gethash "receiverThreadIds" item []))))
    (_ (list (or (romacs-agent--required-field item "type" 'codex) "tool") nil))))

(defun romacs-agent--codex-output (item)
  (let ((output (if (equal (gethash "type" item) "imageGeneration")
                    (or (romacs-agent--value (gethash "failure" item))
                        (romacs-agent--value (gethash "savedPath" item))
                        (romacs-agent--value (gethash "fileId" item)) "")
                  (or (romacs-agent--value (gethash "aggregatedOutput" item))
                      (romacs-agent--value (gethash "result" item))
                      (romacs-agent--value (gethash "contentItems" item))
                      (romacs-agent--value (gethash "error" item)) ""))))
    (cond ((stringp output) output)
          ((vectorp output) (romacs-agent--text-of output))
          ((and (hash-table-p output) (gethash "content" output)) (romacs-agent--text-of (gethash "content" output)))
          ((romacs-agent--string-field output "message"))
          (t (romacs-agent--json output)))))

(defun romacs-agent--codex-tool-events (id item completed shown)
  "Decode tool ITEM by ID, whose start is already SHOWN and whose end is COMPLETED."
  (let* ((tool (romacs-agent--codex-tool item))
         (started (unless shown
                    (list (list :type 'tool :state 'started :id id :name (car tool) :input (cadr tool)))))
         (failed (or (member (gethash "status" item) '("failed" "declined"))
                     (eq (gethash "success" item) :false)
                     (let ((exit (gethash "exitCode" item))) (and (integerp exit) (/= 0 exit))))))
    (append started
            (when completed
              (list (list :type 'tool :state (if failed 'failed 'completed) :id id
                          ;; Its input as it ended: some items fill theirs in
                          ;; only then (a web search's query).
                          :input (cadr tool)
                          :output (romacs-agent--codex-output item)))))))

(defun romacs-agent--codex-agent-event (id state &optional title activity)
  "A worker with ID in STATE, with TITLE and ACTIVITY when supplied."
  (when (and (stringp id) state)
    (list :type 'task :id id :task id :state state :subagent t :background t
          :title title :activity activity)))

(defun romacs-agent--codex-collab-events (item)
  "Worker state snapshots from a completed collaboration ITEM."
  (let ((states (romacs-agent--required-field item "agentsStates" 'codex #'hash-table-p))
        (tool (gethash "tool" item))
        (title (and (equal (gethash "tool" item) "spawnAgent")
                    (romacs-agent--value (gethash "prompt" item)))))
    (when states
      (cl-loop for id in (sort (hash-table-keys states) #'string<)
               for snapshot = (gethash id states)
               for state = (and (hash-table-p snapshot)
                                (pcase (gethash "status" snapshot)
                                  ((or "pendingInit" "running")
                                   (when (member tool '("spawnAgent" "resumeAgent" "sendInput")) 'started))
                                  ("completed" 'completed)
                                  ((or "errored" "notFound") 'failed)
                                  ((or "interrupted" "shutdown") 'stopped)))
               for event = (romacs-agent--codex-agent-event id state title)
               when event collect event))))

(defun romacs-agent--codex-activity-events (item kind)
  "Worker lifecycle events of an app-server activity ITEM of KIND, if known."
  (let* ((id (gethash "agentThreadId" item))
         (path (romacs-agent--value (gethash "agentPath" item)))
         (title (and (stringp path) (file-name-nondirectory path))))
    (pcase kind
      ("started" (when-let* ((event (romacs-agent--codex-agent-event id 'started title)))
                   (list event)))
      ("interacted" (when-let* ((start (romacs-agent--codex-agent-event id 'started title))
                                (progress (romacs-agent--codex-agent-event id 'progress title "Message sent")))
                      (list start (append progress '(:sent t)))))
      ((or "interrupted" "completed")
       (when-let* ((event (romacs-agent--codex-agent-event id (if (equal kind "interrupted") 'stopped 'completed) title)))
         (list (plist-put event :summary path)))))))

(defun romacs-agent--codex-child-status (thread params)
  "Lifecycle event for child THREAD's `thread/status/changed' PARAMS."
  (when-let* ((status (gethash "status" params))
              ((hash-table-p status))
              (state (pcase (gethash "type" status)
                       ("idle" 'completed)
                       ("notLoaded" 'stopped)
                       ("systemError" 'failed)))
              (event (romacs-agent--codex-agent-event thread state)))
    (list event)))

(defun romacs-agent--codex-child-progress (thread method params)
  "Progress or lifecycle events for worker THREAD's METHOD and PARAMS."
  (pcase method
    ("thread/status/changed" (romacs-agent--codex-child-status thread params))
    ("item/started"
     (when-let* ((item (gethash "item" params))
                 ((hash-table-p item))
                 (kind (gethash "type" item)))
       (let* ((tool (and (member kind '("commandExecution" "fileChange" "webSearch" "mcpToolCall" "dynamicToolCall"))
                         (romacs-agent--codex-tool item)))
              (activity (pcase kind
                          ("commandExecution" (romacs-agent-shell-title (cadr tool)))
                          ("reasoning" "Thinking")
                          ("agentMessage" "Writing a reply")
                          (_ (car tool)))))
         (when activity
           (list (append (romacs-agent--codex-agent-event thread 'progress nil activity)
                         (when tool (list :name (car tool) :input (cadr tool)))))))))))

(defun romacs-agent--codex-error (object)
  "Return the error reason in Codex OBJECT, ignoring a blank string."
  (let ((err (romacs-agent--value (gethash "error" object))))
    (cond ((hash-table-p err)
           (let ((msg (and (gethash "message" err) (romacs-agent--required-field err "message" 'codex)))
                 (info (or (romacs-agent--value (gethash "codexErrorInfo" err))
                           (romacs-agent--value (gethash "codex_error_info" err)))))
             (cond ((and (stringp msg) (not (string-blank-p msg))) msg)
                   ((and (stringp info) (not (string-blank-p info))) info)
                   (t "error"))))
          ((stringp err) (unless (string-blank-p err) err))
          (err (romacs-agent--unread 'codex "error") "error"))))

(defun romacs-agent--codex-rpc-error (reply)
  "Return the failure of RPC REPLY, even when its error string is blank.
Unlike a turn with its own status, an RPC fails by the error field alone."
  (when (romacs-agent--value (gethash "error" reply))
    (or (romacs-agent--codex-error reply) "error")))

(provide 'romacs-agent-codex-tools)
;;; romacs-agent-codex-tools.el ends here
