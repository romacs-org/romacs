;;; romacs-agent-codex-history.el --- Read Codex rollouts -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Discover Codex rollouts and decode their recorded conversations.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-transcript)
(require 'romacs-agent-record)
(require 'romacs-agent-transport)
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
          (or (equal type "UserMessage") (assoc type romacs-agent-codex-history--tools))))))))

(defun romacs-agent-codex-history--rollouts (dir id &optional day)
  "Return all rollout files for thread ID under DIR, or those of DAY,
its folder under `sessions'."
  (file-expand-wildcards (expand-file-name (format "sessions/%s/rollout-*-%s.jsonl" (or day "*/*/*") id) dir)))

(defun romacs-agent-codex-history--files (dir id)
  "The files under DIR that hold thread ID's rollout, as Codex reads it:
the .jsonl.zst it made of one it had not written for a while only when
no plain one is there."
  (or (romacs-agent-codex-history--rollouts dir id)
      (file-expand-wildcards (expand-file-name (format "sessions/*/*/*/rollout-*-%s.jsonl.zst" id) dir))))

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
    (car (or (and day (romacs-agent-codex-history--rollouts dir id day))
             (romacs-agent-codex-history--rollouts dir id)))))

(defun romacs-agent-codex-history--prompt (payload)
  "The user's typed text in a Codex event PAYLOAD, or nil."
  (pcase (gethash "type" payload)
    ("user_message" (romacs-agent--value (gethash "message" payload)))
    ("item_completed"
     (when (equal (romacs-agent-codex-history--field payload "item" "type") "UserMessage")
       (romacs-agent--text-of (gethash "content" (gethash "item" payload)))))))

(defun romacs-agent-codex-history--input (payload)
  (let ((arguments (gethash "arguments" payload)) (input (gethash "input" payload)))
    (cond ((stringp arguments)
           (let ((object (ignore-errors (json-parse-string arguments :object-type 'hash-table
                                                           :null-object :null :false-object :false))))
             (if (hash-table-p object)
                 (progn (when (and (gethash "cmd" object) (not (gethash "command" object)))
                          (puthash "command" (gethash "cmd" object) object))
                        object)
               (romacs-mcp--object "code" arguments))))
          ((stringp input) (romacs-mcp--object "code" input))
          (t nil))))

(defun romacs-agent-codex-history--output (output)
  (cond ((stringp output) output)
        ((vectorp output) (romacs-agent--text-of output))
        ((hash-table-p output) (or (gethash "output" output) (romacs-agent--text-of (or (gethash "content" output) ""))))
        (t "")))

(defun romacs-agent-codex-history--response (type payload message)
  "Events of a Codex response of TYPE, PAYLOAD and assistant MESSAGE number."
  (pcase type
    ("reasoning"
     (when-let* ((parts (romacs-agent-codex-history--summary payload)))
       (list (list :type 'thinking :text (mapconcat #'identity parts "\n\n"))
             (list :type 'message-end))))
    ("message"
     (when (equal (gethash "role" payload) "assistant")
       (let ((id (format "history:%d" message))
             (text (romacs-agent--text-of (gethash "content" payload))))
         (unless (string-empty-p text)
           (list (list :type 'delta :text (concat text "\n") :message id)
                 (list :type 'message-end :message id))))))
    ((or "function_call" "custom_tool_call")
     (let ((name (gethash "name" payload)))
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
  (when-let* ((prompt (romacs-agent-codex-history--prompt payload)))
    (if-let* ((incoming (romacs-agent-incoming-of prompt)))
        (mapcar (lambda (note) (append (list :type 'arrival) note)) incoming)
      (when (romacs-agent-transcript-title prompt)
        (list (list :type 'input :text prompt :time (romacs-agent-transcript-time stamp)))))))

(defun romacs-agent-codex-history--tag (event at)
  "Attach transcript coordinate AT to EVENT when AT is non-nil."
  (if at (append event (list :at at)) event))

(defun romacs-agent-codex-history--tool (payload)
  "Decode a completed tool in PAYLOAD with the live Codex decoder."
  (when-let* ((item (gethash "item" payload))
              ((hash-table-p item))
              (type (cdr (assoc (gethash "type" item) romacs-agent-codex-history--tools)))
              (id (gethash "id" item))
              ((stringp id)))
    (let ((live (copy-hash-table item)))
      (puthash "type" type live)
      (pcase-dolist (`(,saved . ,key) '(("aggregated_output" . "aggregatedOutput")
                                      ("parsed_cmd" . "commandActions") ("exit_code" . "exitCode")))
        (when-let* ((value (gethash saved item))) (puthash key value live)))
      (romacs-agent--codex-tool-events id live t nil))))

(defun romacs-agent-codex-history--direct-calls (lines)
  "Index matching payloads in LINES by identity, regardless of record order.
Draw the completed item once at the direct call's coordinate."
  (let ((calls (make-hash-table :test #'equal))
        (outputs (make-hash-table :test #'equal))
        (matched (make-hash-table :test #'eq))
        items)
    (pcase-dolist (`(,_ ,_ ,payload ,kind ,type ,_) lines)
      (pcase kind
        ("response_item"
         (let ((id (or (romacs-agent--value (gethash "call_id" payload)) (gethash "id" payload))))
           (pcase type
             ((or "function_call" "local_shell_call") (puthash id payload calls))
             ("function_call_output" (puthash id payload outputs)))))
        ("event_msg" (when (equal type "item_completed") (push payload items)))))
    (dolist (item items matched)
      (when-let* ((id (romacs-agent-codex-history--field item "item" "id"))
                  (call (gethash id calls))
                  (tool (romacs-agent-codex-history--tool item)))
        (when-let* ((result (gethash id outputs)))
          (let* ((end (cadr tool))
                 (saved (or (plist-get end :output) ""))
                 (output (romacs-agent-codex-history--output (gethash "output" result)))
                 (body (string-trim saved))
                 (reply (string-trim output)))
            ;; Codex often repeats the command output under a process header.
            (cond ((string-empty-p reply))
                  ((string-empty-p body) (plist-put end :output output))
                  ((or (string-search body reply) (string-search reply body)))
                  (t (plist-put end :output (concat saved "\n" output)))))
          (puthash result 'skip matched))
        (puthash call tool matched)
        (puthash item 'skip matched)))))

(defun romacs-agent-codex-history--unwrap (events payload)
  "Replace an exec wrapper by its represented tool in reversed EVENTS.
Only consume a complete pair on this page enclosing the same result.
Keep distinct output, older calls, and wrappers with several commands
or split across pages.  A partial match could hide a distinct result."
  (let ((id (gethash "call_id" payload)))
    (pcase events
      (`(,end ,start ,wrapper . ,rest)
       (when (and (stringp id) (equal (plist-get wrapper :id) id)
                  (equal (plist-get wrapper :name) "exec")
                  (eq (plist-get wrapper :state) 'started)
                  (equal (plist-get end :output)
                         (romacs-agent-codex-history--output (gethash "output" payload))))
         (cons end (cons start rest)))))))

(defun romacs-agent-codex-history--line (entry)
  "Return (AT LINE PAYLOAD KIND TYPE TIME) for a saved ENTRY."
  (let* ((tagged (and (consp entry) (hash-table-p (cdr entry))))
         (line (if tagged (cdr entry) entry))
         (payload (and (hash-table-p line) (gethash "payload" line))))
    (if (hash-table-p payload)
        (list (and tagged (car entry)) line payload (gethash "type" line)
              (gethash "type" payload) (gethash "timestamp" line))
      (list nil line nil nil nil nil))))

(defun romacs-agent-codex-history--model (payload previous)
  "Return the new model in PAYLOAD if it differs from PREVIOUS."
  (let ((name (gethash "model" payload)))
    (and (stringp name) (not (equal name previous)) name)))

(defun romacs-agent-codex-history--open-p (turn events)
  "Whether TURN needs a closing rule after drawing EVENTS on this page."
  (if (eq turn 'above)
      (cl-some (lambda (ev) (not (eq (plist-get ev :type) 'meta))) events)
    turn))

(defun romacs-agent-codex-history--events (objects &optional above below)
  "Read OBJECTS, possibly tagged with (SEGMENT . OFFSET), as chat events.
ABOVE and BELOW indicate earlier and later pages.  A turn still open
at the end of the last page closes provisionally."
  (let* ((lines (mapcar #'romacs-agent-codex-history--line objects))
         (direct (romacs-agent-codex-history--direct-calls lines))
         (events nil) (turn (and above 'above)) last model completed (messages 0))
    (cl-flet ((close (&optional flags)
                (when (or (plist-get flags :interrupted) (romacs-agent-codex-history--open-p turn events))
                  (push (append (list :type 'done :duration (romacs-agent-transcript-duration turn last)) flags) events))
                (setq turn nil))
              (emit (batch at)
                (dolist (ev batch) (push (romacs-agent-codex-history--tag ev at) events))))
      (pcase-dolist (`(,at ,line ,payload ,kind ,type ,time) lines)
        (setq last (or time last))
        (pcase (gethash payload direct kind)
          ('skip)
          ((and batch (pred consp)) (emit batch at))
          ("turn_context"
           (when-let* ((name (romacs-agent-codex-history--model payload model)))
             (push (list :type 'meta :model (setq model name)) events)))
          ("event_msg"
           (pcase type
             ("task_complete" (close))
             ("turn_aborted" (close (romacs-agent-codex-history--tag
                                     '(:error t :interrupted t :reason "Interrupted") at)))
             ("token_count" (when-let* ((u (romacs-agent-codex-history--usage payload))) (push u events)))
             (_ (if-let* ((tool (romacs-agent-codex-history--tool payload)))
                    (progn (emit tool at) (setq completed events))
                  (when-let* ((begun (romacs-agent-codex-history--turn-start payload time)))
                    (close)
                    (setq turn time)
                    (emit begun at))))))
          ("response_item"
           (when (and (equal type "message") (equal (gethash "role" payload) "assistant")) (cl-incf messages))
           (if-let* ((unwrapped (and (eq events completed) (equal type "custom_tool_call_output")
                                     (romacs-agent-codex-history--unwrap events payload))))
               (setq events unwrapped)
             (emit (romacs-agent-codex-history--response type payload messages) at)))
          (_ (unless (hash-table-p line) (push line events)))))
      (unless below (close '(:provisional t))))
    (nreverse events)))

(defun romacs-agent-codex-history--page-events (items above below)
  "Convert a Rust page's ITEMS from a Codex rollout into chat events.
ABOVE and BELOW indicate unread content before or after this page."
  (romacs-agent-codex-history--events
   (delq nil (mapcar (lambda (item)
                       (pcase item
                         (`(line ,seg ,off ,text)
                          (when-let* ((table (romacs-agent-transcript-parse text)))
                            (cons (cons seg off) table)))
                         (`(large ,seg ,off ,bytes)
                          (list :type 'large :bytes bytes :at (cons seg off)))))
                     items))
   above below))

(provide 'romacs-agent-codex-history)
;;; romacs-agent-codex-history.el ends here
