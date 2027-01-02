;;; romacs-agent-codex-history.el --- Read Codex rollouts -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Discover Codex rollouts and decode their recorded conversations.

;;; Code:

(require 'cl-lib)
(require 'xdg)
(require 'romacs-agent-transcript)
(require 'romacs-agent-record)
(require 'romacs-agent-drivers)
(require 'romacs-agent-incoming)
(require 'romacs-agent-codex-tools)

(defconst romacs-agent-codex-history--tools
  '(("CommandExecution" . "commandExecution") ("McpToolCall" . "mcpToolCall") ("FileChange" . "fileChange")))

(defun romacs-agent-codex-history--field (object &rest keys)
  "OBJECT's value at KEYS, each a key of the object the last one gave."
  (while (and keys (hash-table-p object)) (setq object (gethash (pop keys) object)))
  (and (null keys) object))

(defun romacs-agent-codex-history--summary (payload)
  "Return the public summary parts of a Codex reasoning PAYLOAD."
  (let ((parts (gethash "summary" payload)))
    (when (vectorp parts)
      (cl-loop for part across parts
               for text = (romacs-agent-codex-history--field part "text")
               when (and (stringp text) (not (string-blank-p text))
                         (equal (gethash "type" part) "summary_text"))
               collect text))))

(defun romacs-agent-codex-history--keep (object)
  "Whether Codex's rollout line OBJECT is one its history reads."
  (pcase (gethash "type" object)
    ((or "session_meta" "turn_context") t)
    ("response_item"
     (pcase (romacs-agent-codex-history--field object "payload" "type")
       ("reasoning" (romacs-agent-codex-history--summary (gethash "payload" object)))
       ((or "message" "function_call" "function_call_output" "custom_tool_call" "custom_tool_call_output"
            "local_shell_call" "web_search_call") t)))
    ("event_msg"
     (pcase (romacs-agent-codex-history--field object "payload" "type")
       ((or "user_message" "task_complete" "turn_aborted" "token_count") t)
       ("item_completed"
        (let ((type (romacs-agent-codex-history--field object "payload" "item" "type")))
          (or (member type '("UserMessage" "AgentMessage" "ContextCompaction"))
              (assoc type romacs-agent-codex-history--tools))))))))

(defconst romacs-agent-codex-history--compressed ".zst")

(defun romacs-agent-codex-history--plain (path)
  "The path Codex writes when continuing PATH."
  (string-remove-suffix romacs-agent-codex-history--compressed path))

(defun romacs-agent-codex-history--rollouts (dir id &optional day compressed)
  "Return rollout files of ID in DIR, optionally just those of DAY.
With COMPRESSED, look only for compressed files."
  (let ((pattern (concat "rollout-*-" id ".jsonl"
                         (when compressed romacs-agent-codex-history--compressed))))
    (cl-loop for folder in (if day (list (concat "sessions/" day)) '("sessions/*/*/*" "archived_sessions"))
             append (file-expand-wildcards (expand-file-name (concat folder "/" pattern) dir)))))

(defun romacs-agent-codex-history--files (dir id &optional day)
  "The rollouts of ID under DIR, optionally just for DAY. Prefer plain files."
  (or (romacs-agent-codex-history--rollouts dir id day)
      (romacs-agent-codex-history--rollouts dir id day t)))

(defun romacs-agent-codex-history--unpack (source)
  "Wait for a private copy of SOURCE. Quit or closing the reader stops the worker."
  (let* ((dir (expand-file-name "romacs/rollouts/" (xdg-cache-home)))
         (default-directory (file-name-directory source))
         (host (romacs-agent--program "romacs-agent-host"))
         (command (list host "--unpack-rollout" source dir))
         (reader (current-buffer))
         (output (generate-new-buffer " *rollout*"))
         worker
         (stop (lambda () (when (and worker (process-live-p worker)) (delete-process worker)))))
    (unwind-protect
        (progn
          (message "Opening compressed history…")
          (add-hook 'kill-buffer-hook stop nil t)
          (let ((inhibit-quit t))
            (setq worker (make-process :name "rollout" :buffer output :command command
                                       :connection-type 'pipe :coding 'utf-8-unix :noquery t :sentinel #'ignore)))
          (unless (buffer-live-p reader) (signal 'quit nil))
          (while (process-live-p worker) (accept-process-output worker 0.1))
          (unless (buffer-live-p reader) (signal 'quit nil))
          (let ((name (with-current-buffer output (string-trim (buffer-string)))))
            (unless (and (eq (process-status worker) 'exit) (zerop (process-exit-status worker))
                         (string-prefix-p "v1-" name) (equal (file-name-nondirectory name) name))
              (signal 'romacs-agent-history-unreadable (list name)))
            (expand-file-name name dir)))
      (let ((inhibit-quit t))
        (funcall stop)
        (when (buffer-live-p reader)
          (with-current-buffer reader (remove-hook 'kill-buffer-hook stop t)))
        (kill-buffer output)
        (when (equal (current-message) "Opening compressed history…") (message nil))))))

(put 'romacs-agent-codex-history--unpack 'romacs-lint-cost '(wait . "waits for the rollout worker"))

(defun romacs-agent-codex-history--import-paths (path)
  "Both names a saved import of PATH may have, plain first."
  (let ((plain (romacs-agent-codex-history--plain path)))
    (list plain (concat plain romacs-agent-codex-history--compressed))))

(defun romacs-agent-codex-history--source (path)
  "Codex's current file for PATH, including a sibling created on resume."
  (or (cl-find-if #'file-exists-p (romacs-agent-codex-history--import-paths path)) path))

(defun romacs-agent-codex-history--read-path (source)
  "Prepare the selected SOURCE for an immediate read."
  (let ((plain (romacs-agent-codex-history--plain source)))
    (if (equal plain source) plain
      ;; Resume can publish a newer plain file while the worker unpacks.
      (let ((copy (romacs-agent-codex-history--unpack source)))
        (if (file-exists-p plain) plain copy)))))

(defun romacs-agent-codex-history--day (id)
  "The folder of the day thread ID, a version 7 UUID, was made; else nil."
  (when (string-match "\\`\\([[:xdigit:]]\\{8\\}\\)-\\([[:xdigit:]]\\{4\\}\\)-7" id)
    (let ((ms (string-to-number (concat (match-string 1 id) (match-string 2 id)) 16)))
      (format-time-string "%Y/%m/%d" (/ ms 1000.0)))))

(defun romacs-agent-codex-history--find (dir id)
  "Codex's rollout of thread ID under DIR, whatever day it began, or nil.
Its id tells its day: the others' folders are read only when it is not
there."
  (let ((day (romacs-agent-codex-history--day id)))
    (car (or (and day (romacs-agent-codex-history--files dir id day))
             (romacs-agent-codex-history--files dir id)))))

(defun romacs-agent-codex-history--prompt (payload)
  "The user's typed text in a Codex event PAYLOAD, or nil."
  (pcase (gethash "type" payload)
    ("user_message"
     (when-let* ((text (gethash "message" payload)) ((stringp text)))
       (let ((images (gethash "images" payload)) (local (gethash "local_images" payload)))
         (romacs-agent-transcript-with-images
          text (+ (if (vectorp images) (length images) 0) (if (vectorp local) (length local) 0))))))
    ("item_completed"
     (when (equal (romacs-agent-codex-history--field payload "item" "type") "UserMessage")
       (romacs-agent-transcript-body (gethash "content" (gethash "item" payload)))))))

(defun romacs-agent-codex-history--input (payload)
  (let ((arguments (gethash "arguments" payload)) (input (gethash "input" payload)))
    (cond ((stringp arguments)
           (let ((object (ignore-errors (json-parse-string arguments :object-type 'hash-table
                                                           :null-object :null :false-object :false))))
             (if (hash-table-p object)
                 (progn (when (and (gethash "cmd" object) (not (gethash "command" object)))
                          (puthash "command" (gethash "cmd" object) object))
                        object)
               (romacs-rpc-object "code" arguments))))
          ((stringp input) (romacs-rpc-object "code" input))
          (t nil))))

(defun romacs-agent-codex-history--output (output)
  (if (hash-table-p output)
      (or (romacs-agent--string-field output "output") (romacs-agent--text-of (gethash "content" output)))
    (romacs-agent--text-of output)))

(defun romacs-agent--codex-message-end (id item)
  "End assistant message ID with the phase of a live or saved Codex ITEM."
  (append (list :type 'message-end :message id)
          (pcase (gethash "phase" item)
            ("commentary" '(:commentary t))
            ("final_answer" '(:final t)))))

(defun romacs-agent-codex-history--response (type payload message)
  "Events of TYPE and PAYLOAD at MESSAGE, a rollout coordinate or ordinal."
  (pcase type
    ("ContextCompaction" (list (list :type 'compacted)))
    ("reasoning"
     (when-let* ((parts (romacs-agent-codex-history--summary payload)))
       (list (list :type 'thinking :text (mapconcat #'identity parts "\n\n"))
             (list :type 'message-end))))
    ((or "message" "AgentMessage")
     (when (or (equal type "AgentMessage") (equal (gethash "role" payload) "assistant"))
       (let ((id (if (consp message) (format "history:%d:%d" (car message) (cdr message))
                   (format "history:%d" message)))
             (text (romacs-agent--text-of (gethash "content" payload))))
         (unless (string-blank-p text)
           (if (and (equal type "AgentMessage") (romacs-agent--value (gethash "delivery" payload)))
               (list (list :type 'status :text text))
             (list (list :type 'delta :text (concat text "\n") :message id)
                   (romacs-agent--codex-message-end id payload)))))))
    ((or "function_call" "custom_tool_call")
     (when-let* ((name (romacs-agent--string-field payload "name")))
       (list (list :type 'tool :state 'started :id (gethash "call_id" payload)
                   :name (if (member name '("exec_command" "shell")) "Bash" name)
                   :input (romacs-agent-codex-history--input payload)))))
    ((or "function_call_output" "custom_tool_call_output")
     (list (list :type 'tool :state 'completed :id (gethash "call_id" payload)
                 :output (romacs-agent-codex-history--output (gethash "output" payload)))))
    (_ (let ((id (or (romacs-agent--value (gethash "call_id" payload))
                     (romacs-agent--value (gethash "id" payload)))))
         (list (list :type 'tool :state 'started :id id :name type :input nil)
               (list :type 'tool :state 'completed :id id :output ""))))))

(defun romacs-agent-codex-history--usage (payload)
  "What the token usage in PAYLOAD says about the conversation, or nil."
  (let* ((info (gethash "info" payload))
         (usage (and (hash-table-p info) (gethash "last_token_usage" info))))
    (when (hash-table-p usage)
      (list :type 'meta :context-used (gethash "input_tokens" usage)
            :context-window (romacs-agent--value (gethash "model_context_window" info))))))

(defun romacs-agent-codex-history--turn-start (payload stamp)
  "Events beginning a turn from PAYLOAD at STAMP, or nil."
  (when-let* ((prompt (romacs-agent-codex-history--prompt payload)) ((stringp prompt)))
    (let ((uuid (romacs-agent-codex-history--field payload "item" "client_id"))
          (time (romacs-agent-transcript-time stamp)))
      (or (romacs-agent-transcript-arrivals (romacs-agent-incoming-of prompt) prompt uuid time)
          (list (list :type 'input :text prompt :time time :uuid uuid))))))

(defun romacs-agent-codex-history--tag (event at)
  "Attach transcript coordinate AT to EVENT when AT is non-nil."
  (if at (append event (list :at at)) event))

(defun romacs-agent-codex-history--tool (payload direct)
  "Decode a completed tool in PAYLOAD unless DIRECT already covers its ID."
  (when-let* ((item (gethash "item" payload))
              ((hash-table-p item))
              (type (cdr (assoc (gethash "type" item) romacs-agent-codex-history--tools)))
              (id (gethash "id" item))
              ((and (stringp id) (not (gethash id direct)))))
    (let ((live (copy-hash-table item)))
      (puthash "type" type live)
      (pcase-dolist (`(,saved . ,key) '(("aggregated_output" . "aggregatedOutput")
                                      ("parsed_cmd" . "commandActions") ("exit_code" . "exitCode")))
        (when-let* ((value (gethash saved item))) (puthash key value live)))
      (romacs-agent--codex-tool-events id live t nil))))

(defun romacs-agent-codex-history--unwrap (events payload)
  "Replace an exec wrapper by its represented tool in reversed EVENTS.
Only consume a complete pair on this page enclosing the same result.
Keep distinct output, older calls and multi-command wrappers.  A page
boundary can leave a wrapper or a direct call on one page and its item
on another.  Draw both in that case to avoid losing a distinct result."
  (let ((id (gethash "call_id" payload)))
    (pcase events
      (`(,end ,start ,wrapper . ,rest)
       (when (and (stringp id) (equal (plist-get wrapper :id) id)
                  (equal (plist-get wrapper :name) "exec")
                  (eq (plist-get wrapper :state) 'started)
                  (equal (plist-get end :output)
                         (romacs-agent-codex-history--output (gethash "output" payload))))
         (cons end (cons start rest)))))))

(defun romacs-agent-codex-history--line (entry direct)
  "Normalize ENTRY for projection and index its direct tool ID in DIRECT."
  (let* ((tagged (and (consp entry) (hash-table-p (cdr entry))))
         (line (if tagged (cdr entry) entry))
         (at (and tagged (car entry)))
         (payload (and (hash-table-p line) (gethash "payload" line)))
         (type (romacs-agent-codex-history--field payload "type"))
         (kind (and (hash-table-p payload) (gethash "type" line)))
         (time (and kind (gethash "timestamp" line))))
    (when (and (equal kind "response_item")
               (member type '("function_call" "function_call_output" "local_shell_call" "custom_tool_call")))
      (let ((id (or (romacs-agent--value (gethash "call_id" payload))
                    (and (equal type "local_shell_call") (gethash "id" payload)))))
        (when (stringp id) (puthash id t direct))))
    (if-let* (((and (equal kind "event_msg") (equal type "item_completed")))
              (item (romacs-agent-codex-history--field payload "item" "type"))
              ((member item '("AgentMessage" "ContextCompaction"))))
        (list at line (gethash "item" payload) "response_item" item time)
      (list at line payload kind type time))))

(defun romacs-agent-codex-history--complete (payload at)
  "Return failure flags for a `task_complete' PAYLOAD at AT, or nil."
  (when-let* ((reason (romacs-agent--codex-error payload)))
    (romacs-agent-codex-history--tag (list :error t :reason reason) at)))

(defun romacs-agent-codex-history--open-p (turn events)
  "Whether TURN needs a closing rule after drawing EVENTS on this page."
  (if (eq turn 'above)
      (cl-some (lambda (ev) (not (eq (plist-get ev :type) 'meta))) events)
    turn))

(defun romacs-agent-codex-history--events (objects &optional above below _requests)
  "Read OBJECTS, possibly tagged with (SEGMENT . OFFSET), as chat events.
ABOVE and BELOW indicate earlier and later pages.  A turn still open
at the end of the last page closes provisionally."
  (let* ((direct (make-hash-table :test #'equal))
         (lines (mapcar (lambda (entry) (romacs-agent-codex-history--line entry direct)) objects))
         (events nil) (turn (and above 'above)) last model completed (messages 0))
    (cl-flet ((close (&optional flags)
                (when (or (plist-get flags :interrupted) (romacs-agent-codex-history--open-p turn events))
                  (push (append (list :type 'done :duration (romacs-agent-transcript-duration turn last)) flags) events))
                (setq turn nil))
              (emit (batch at)
                (dolist (ev batch) (push (romacs-agent-codex-history--tag ev at) events))))
      (romacs-agent--each-record 'codex (`(,at ,line ,payload ,kind ,type ,time) lines)
        (setq last (or time last))
        (pcase kind
          ("turn_context"
           (when-let* ((name (gethash "model" payload)) ((and (stringp name) (not (equal name model)))))
             (push (list :type 'meta :model (setq model name)) events)))
          ("event_msg"
           (pcase type
             ("task_complete" (close (romacs-agent-codex-history--complete payload at)))
             ("turn_aborted" (close (romacs-agent-codex-history--tag
                                     '(:error t :interrupted t :reason "Interrupted") at)))
             ("token_count" (when-let* ((u (romacs-agent-codex-history--usage payload))) (push u events)))
             (_ (if-let* ((tool (romacs-agent-codex-history--tool payload direct)))
                    (progn (emit tool at) (setq completed events))
                  (if-let* ((begun (romacs-agent-codex-history--turn-start payload time)))
                      (progn (close) (setq turn time) (emit begun at))
                    (let ((name (or (romacs-agent-codex-history--field payload "item" "type") type)))
                      (unless (and (assoc name romacs-agent-codex-history--tools)
                                   (gethash (romacs-agent-codex-history--field payload "item" "id") direct))
                        (romacs-agent--unread 'codex name))))))))
          ("response_item"
           (when (member type '("message" "AgentMessage")) (cl-incf messages))
           (if-let* ((unwrapped (and (eq events completed) (equal type "custom_tool_call_output")
                                     (romacs-agent-codex-history--unwrap events payload))))
               (setq events unwrapped)
             (emit (or (romacs-agent-codex-history--response type payload (or at messages))
                       (romacs-agent--unread 'codex type)) at)))
          (_ (unless (hash-table-p line) (push line events)))))
      (unless below (close '(:provisional t))))
    (nreverse events)))

(defun romacs-agent-codex-history--page-records (items)
  "The send ids and records of Codex page ITEMS."
  (let* ((records (romacs-agent-transcript-page items))
         (ids (cl-loop for entry in records
                       for id = (romacs-agent-codex-history--field (cdr entry) "payload" "item" "client_id")
                       when (stringp id) collect id)))
    (cons ids records)))

(provide 'romacs-agent-codex-history)
;;; romacs-agent-codex-history.el ends here
