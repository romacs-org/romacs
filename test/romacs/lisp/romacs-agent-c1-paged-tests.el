;;; romacs-agent-c1-paged-tests.el --- Codex rollout, journal tail paging, and ring mode -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'romacs-agent)
(require 'romacs-agent-claude)
(require 'romacs-agent-codex)
(require 'romacs-agent-agy)
(require 'romacs-agent-history)
(require 'romacs-agent-kept)
(require 'romacs-agent-log)
(require 'romacs-agent-tools)

(defun romacs-agent-c1-tests--pages (harness file budget)
  "Read all of FILE as HARNESS in pages of BUDGET, keeping the event order."
  (pcase-let ((`(,events . ,handle) (romacs-agent-history-open-logs harness (list file) budget)))
    (when handle
      (unwind-protect
          (let ((more t))
            (while more
              (let ((page (romacs-agent-history-page harness handle budget t)))
                (setq events (append (car page) events) more (cdr page)))))
        (romacs-agent-history-close handle)))
    events))

(ert-deftest romacs-agent-c1-codex-saved-failure-and-interruption ()
  (let ((file (make-temp-file "rollout")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-20T10:00:00Z\",\"payload\":{\"type\":\"user_message\",\"message\":\"test\"}}\n"
                    "{\"type\":\"response_item\",\"payload\":{\"type\":\"custom_tool_call\",\"name\":\"exec\",\"call_id\":\"a\",\"input\":\"text(42)\"}}\n"
                    "{\"type\":\"response_item\",\"payload\":{\"type\":\"custom_tool_call_output\",\"call_id\":\"a\",\"output\":\"42\"}}\n"
                    "{\"type\":\"response_item\",\"payload\":{\"type\":\"custom_tool_call\",\"name\":\"exec\",\"call_id\":\"b\",\"input\":\"text((await tools.exec_command({cmd:'make check'})).output)\"}}\n"
                    "{\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"item\":{\"type\":\"CommandExecution\",\"id\":\"c\",\"command\":[\"/bin/bash\",\"-lc\",\"make check\"],\"exit_code\":2,\"aggregated_output\":\"failed\"}}}\n"
                    "{\"type\":\"response_item\",\"payload\":{\"type\":\"custom_tool_call_output\",\"call_id\":\"b\",\"output\":[{\"type\":\"input_text\",\"text\":\"failed\"}]}}\n"
                    "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-20T10:00:04Z\",\"payload\":{\"type\":\"turn_aborted\",\"reason\":\"interrupted\"}}\n"))
          (dolist (budget '(nil (1 128 4096)))
            (let* ((events (romacs-agent-c1-tests--pages 'codex file budget))
                   (done (car (last events))))
              (should (equal (mapcar (lambda (ev) (plist-get ev :id)) events) '(nil "a" "a" "c" "c" nil)))
              (let ((text (romacs-agent-c1-tests--draw events)))
                (should (string-search "✗ make check" text))
                (should (= (romacs-agent-c1-tests--count "make check" text) 1)))
              (should (plist-get (nth 3 events) :at))
              (should (plist-get done :interrupted))
              (should-not (plist-get done :provisional))))
          (let* ((events (romacs-agent-codex-history--events
                          (romacs-agent-transcript-read file 0 4096 #'romacs-agent-codex-history--keep)))
                 (live (romacs-agent--codex-tool-events
                        "c" (romacs-mcp--object "type" "commandExecution" "command" ["/bin/bash" "-lc" "make check"]
                                                "exitCode" 2 "aggregatedOutput" "failed") t nil)))
            (cl-mapc (lambda (saved expected)
                       (should (equal (gethash "command" (plist-get saved :input))
                                      (gethash "command" (plist-get expected :input))))
                       (should (equal (plist-put (copy-sequence saved) :input nil)
                                      (plist-put (copy-sequence expected) :input nil))))
                     (seq-subseq events 3 5) live)
            (should (= (plist-get (car (last events)) :duration) 4))))
      (delete-file file))))

(ert-deftest romacs-agent-c1-codex-keeps-distinct-wrapper-output ()
  (let ((file (make-temp-file "rollout")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"type\":\"response_item\",\"payload\":{\"type\":\"custom_tool_call\",\"name\":\"exec\",\"call_id\":\"a\",\"input\":\"text(await tools.lookup())\"}}\n"
                    "{\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"item\":{\"type\":\"McpToolCall\",\"id\":\"b\",\"server\":\"s\",\"tool\":\"lookup\",\"status\":\"failed\",\"error\":{\"message\":\"lost\"}}}}\n"
                    "{\"type\":\"response_item\",\"payload\":{\"type\":\"custom_tool_call_output\",\"call_id\":\"a\",\"output\":\"alternative\"}}\n"
                    "{\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"item\":{\"type\":\"FileChange\",\"id\":\"c\",\"changes\":[],\"status\":\"declined\"}}}\n"))
          (let ((events (romacs-agent-c1-tests--pages 'codex file '(1 128 4096))))
            (should (equal (mapcar (lambda (e) (plist-get e :name)) events)
                           '("exec" "mcp__s__lookup" nil nil "Edit" nil)))
            (should (equal (plist-get (nth 2 events) :output) "lost"))
            (should (equal (plist-get (nth 3 events) :output) "alternative"))
            (should (eq (plist-get (nth 5 events) :state) 'failed))))
      (delete-file file))))

(ert-deftest romacs-agent-c1-claude-interruptions-end-the-current-turn ()
  (let ((file (make-temp-file "interrupt")))
    (unwind-protect
        (dolist (marker '("[Request interrupted by user]" "[Request interrupted by user for tool use]"))
          (with-temp-file file
            (insert "{\"type\":\"user\",\"timestamp\":\"2026-12-20T10:00:00Z\",\"message\":{\"content\":\"run\"}}\n"
                    "{\"type\":\"user\",\"timestamp\":\"2026-12-20T10:00:01Z\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"" marker "\"}]}}\n"
                    "{\"type\":\"user\",\"timestamp\":\"2026-12-20T10:00:02Z\",\"promptId\":\"u\",\"message\":{\"content\":\"" marker "\"}}\n"))
          (dolist (budget '(nil (1 64 4096)))
            (let* ((events (romacs-agent-c1-tests--pages 'claude file budget))
                   (inputs (cl-remove-if-not (lambda (e) (eq (plist-get e :type) 'input)) events)))
              (should (equal (mapcar (lambda (e) (plist-get e :text)) inputs) (list "run" marker)))
              (let ((end (cl-find 'done events :key (lambda (e) (plist-get e :type)))))
                (should (plist-get end :interrupted))
                (should (equal (plist-get end :reason) marker))))))
      (delete-file file))))

(defun romacs-agent-c1-tests--external (root harness n day mtime)
  "Write transcript N of HARNESS in ROOT under DAY, modified at MTIME."
  (let* ((id (format "%08x-2222-4333-8444-555566667777" n))
         (path (expand-file-name (if (eq harness 'codex)
                                     (format "sessions/2026/12/%02d/rollout-x-%s.jsonl" day id)
                                   (format "projects/-p/%s.jsonl" id)) root)))
    (make-directory (file-name-directory path) t)
    (with-temp-file path
      (if (eq harness 'codex)
          (insert "{\"type\":\"session_meta\",\"payload\":{\"id\":\"" id "\",\"cwd\":\"/p\"}}\n"
                  "{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"hello\"}}\n")
        (insert "{\"type\":\"user\",\"cwd\":\"/p\",\"message\":{\"content\":\"hello\"}}\n")))
    (set-file-times path (seconds-to-time (+ 1796200000 mtime)))
    (cons path id)))

(ert-deftest romacs-agent-c1-external-history-refills-after-continuations ()
  (let* ((root (make-temp-file "external" t))
         (process-environment (cons (concat "XDG_STATE_HOME=" root "/state") process-environment))
         (romacs-agent-history-limit 1)
         (describe (symbol-function 'romacs-agent-history--native-items))
         (passes 0)
         (romacs-agent-history--descriptions (make-hash-table :test #'equal))
         (romacs-agent-history--listing nil))
    (unwind-protect
        (dolist (h '(claude codex))
          (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
                 (other (expand-file-name "other" root))
                 (first (romacs-agent-c1-tests--external root h 1 1 1))
                 (loaded (romacs-agent-c1-tests--external root h 2 2 2))
                 (import (romacs-agent-c1-tests--external root h 3 2 3))
                 (distinct (romacs-agent-c1-tests--external other h 2 2 4))
                 (sid "00000001-1111-4111-8111-000000000001")
                 (dir (expand-file-name sid (romacs-agent--state-root))))
            (puthash "s" (romacs-agent--make :id "s" :harness h :config-dir root :harness-session (cdr loaded))
                     romacs-agent--sessions)
            (make-directory dir t)
            (romacs-agent--write-json (expand-file-name "manifest.json" dir)
                                      (romacs-mcp--object "id" sid "harness" (symbol-name h)
                                                          "imported" (romacs-mcp--object "path" (car import))))
            (cl-letf (((symbol-function 'romacs-agent-history--places)
                       (lambda () (list (list root h "home" root) (list other h "away" other))))
                      ((symbol-function 'romacs-agent-history--native-items)
                       (lambda (&rest args) (cl-incf passes) (apply describe args))))
              (dotimes (_ 2)
                (setq passes 0)
                (romacs-agent-history-list)
                ;; One scan for both homes and one refill for the two continuations.
                (should (= passes 2))
                (should (equal (mapcar (lambda (item) (plist-get item :path)) (romacs-agent-history-items))
                               (list (car distinct) (car first))))))))
      (delete-directory root t))))

(ert-deftest romacs-agent-c1-external-history-finds-unclaimed-below-many-claimed ()
  (let* ((root (make-temp-file "claimed" t))
         (process-environment (cons (concat "XDG_STATE_HOME=" root "/state") process-environment))
         (romacs-agent-history-limit 2)
         (scan (symbol-function 'romacs--agent-transcripts-scan)))
    (unwind-protect
        (dolist (h '(claude codex))
          (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
                 (romacs-agent-history--descriptions (make-hash-table :test #'equal))
                 (romacs-agent-history--listing nil)
                 (other (expand-file-name "other" root))
                 (scans nil)
                 (paths (lambda (dir first)
                          (mapcar (lambda (n) (car (romacs-agent-c1-tests--external dir h (+ first n) 1 (+ first n))))
                                  '(4 3 2 1))))
                 (deep (funcall paths root 0))
                 (free (funcall paths other 200)))
            ;; Claimed: the newest 20 of ROOT, past its first two scans.
            (dotimes (n 20)
              (let ((id (format "s%d" n)))
                (puthash id (romacs-agent--make
                             :id id :harness h :config-dir root
                             :harness-session (cdr (romacs-agent-c1-tests--external root h (+ n 100) 1 (+ n 100))))
                         romacs-agent--sessions)))
            (cl-letf (((symbol-function 'romacs-agent-history--places)
                       (lambda () (list (list root h "home" root) (list other h "away" other))))
                      ((symbol-function 'romacs--agent-transcripts-scan)
                       (lambda (places limit cache)
                         (push (cons limit (mapcar #'car places)) scans)
                         (funcall scan places limit cache))))
              (romacs-agent-history-list)
              (should (equal (mapcar (lambda (item) (plist-get item :path)) (romacs-agent-history-items))
                             (append (seq-take free 2) (seq-take deep 2))))
              ;; Both homes at once, then only the one left short.
              (should (equal (nreverse scans) (list (list 2 root other) (list 16 root) (list 128 root)))))))
      (delete-directory root t))))

(ert-deftest romacs-agent-c1-codex-history-orders-by-update ()
  (let* ((root (make-temp-file "resumed" t))
         (latest (romacs-agent-c1-tests--external root 'codex 1 1 100)))
    (unwind-protect
        (progn
          (dotimes (n 64) (romacs-agent-c1-tests--external root 'codex (+ n 2) 2 n))
          (dolist (limit '(1 8 50))
            (let ((entries (romacs--agent-transcripts-scan (list (list root 'codex "home" root)) limit nil)))
              (should (= (length entries) limit))
              (should (equal (plist-get (car entries) :path) (car latest))))))
      (delete-directory root t))))

(defun romacs-agent-c1-tests--host ()
  "Return the path to the sibling `romacs-agent-host' binary, or nil."
  (let ((path (expand-file-name "romacs-agent-host" invocation-directory)))
    (and (file-executable-p path) path)))

(defun romacs-agent-c1-tests--wait (pred &optional timeout)
  "Poll PRED up to TIMEOUT seconds, processing output."
  (let ((end (+ (float-time) (or timeout 5.0))))
    (while (and (not (funcall pred)) (< (float-time) end))
      (accept-process-output nil 0.02))
    (funcall pred)))

(defun romacs-agent-c1-tests--session (segments &rest args)
  "Construct a test `romacs-agent' with ARGS and attach SEGMENTS."
  (let ((s (apply #'romacs-agent--make args)))
    (when segments (romacs-agent--set-segments s segments))
    s))

(defun romacs-agent-c1-tests--chat-text (buf)
  "Return the transcript text above the composer in chat BUF."
  (with-current-buffer buf
    (buffer-substring-no-properties (point-min) romacs-agent-log--end)))

(defun romacs-agent-c1-tests--count (needle haystack)
  "Count non-overlapping occurrences of NEEDLE in HAYSTACK."
  (let ((n 0) (pos 0))
    (while (setq pos (string-search needle haystack pos))
      (setq n (1+ n) pos (1+ pos)))
    n))

(defun romacs-agent-c1-tests--draw (events)
  "Draw Codex EVENTS in a chat and return its transcript."
  (with-temp-buffer
    (romacs-agent-log-mode)
    (setq romacs-agent-log--session (romacs-agent--make :id "test" :harness 'codex :state 'running)
          romacs-agent-log--end (copy-marker (point-min) t)
          romacs-agent-log--input (point-min-marker))
    (romacs-agent-log--separator t)
    (dolist (event events) (romacs-agent-log-draw romacs-agent-log--session event))
    (buffer-substring (point-min) romacs-agent-log--end)))

(ert-deftest romacs-agent-c1-codex-direct-call-keeps-its-row ()
  (cl-flet* ((line (kind &rest fields)
               (romacs-mcp--object "type" kind "timestamp" "2026-12-20T10:00:00Z"
                                   "payload" (apply #'romacs-mcp--object fields)))
             (call (cmd) (line "response_item" "type" "function_call" "name" "exec_command" "call_id" "c"
                               "arguments" (json-serialize (romacs-mcp--object "cmd" cmd))))
             (output (text) (line "response_item" "type" "function_call_output" "call_id" "c" "output" text))
             (item (cmd code) (line "event_msg" "type" "item_completed" "item"
                                    (romacs-mcp--object "type" "CommandExecution" "id" "c"
                                                        "command" (vector cmd) "exit_code" code)))
             (draw (&rest lines) (romacs-agent-c1-tests--draw (romacs-agent-codex-history--events lines))))
    (let* ((a (call "false")) (failed (item "false" 1)) (error-out (output "failure\ndetails"))
           (b (call "true")) (succeeded (item "true" 0)) (ok (output "success"))
           (local (line "response_item" "type" "local_shell_call" "id" "c"))
           (first (line "event_msg" "type" "user_message" "message" "run"))
           (next (line "event_msg" "type" "user_message" "message" "retry"))
           (text (draw first a failed error-out next b succeeded ok)))
      (should (equal (draw a failed error-out) (draw a error-out)))
      (should (equal (draw failed a error-out) (draw a error-out)))
      (should (equal (draw local failed) (draw local)))
      (should (equal (draw failed error-out) (draw error-out)))
      (should (string-search "✗ false" (draw failed)))
      (should (equal text (draw first a error-out next b ok)))
      (should (< (string-search "false" text) (string-search "true" text)))
      (should (equal (cdr (get-text-property (string-search "false" text) 'romacs-agent-log-full text))
                     "failure\ndetails"))
      (should (equal (cdr (get-text-property (string-search "true" text) 'romacs-agent-log-full text))
                     "success")))))

(ert-deftest romacs-agent-c1-codex-metadata-after-an-interrupted-page ()
  (cl-flet ((line (kind payload)
              (romacs-mcp--object "type" kind "timestamp" "2026-12-20T10:00:00Z" "payload" payload)))
    (let* ((prompt (line "event_msg" (romacs-mcp--object "type" "user_message" "message" "again")))
           (abort (line "event_msg" (romacs-mcp--object "type" "turn_aborted")))
           (model (line "turn_context" (romacs-mcp--object "model" "test")))
           (usage (line "event_msg" (romacs-mcp--object "type" "token_count" "info"
                                                        (romacs-mcp--object "last_token_usage"
                                                                            (romacs-mcp--object "input_tokens" 42)))))
           (blank (line "response_item" (romacs-mcp--object "type" "message" "role" "assistant" "content" "\n\n")))
           (reply (line "response_item" (romacs-mcp--object "type" "message" "role" "assistant" "content" "ok")))
           (first (romacs-agent-codex-history--events (list prompt abort) nil t))
           (next (romacs-agent-codex-history--events (list model usage blank prompt) t t))
           (text (romacs-agent-c1-tests--draw (append first next))))
      (should (string-search "interrupted" text))
      (should (= (romacs-agent-c1-tests--count (romacs-agent-glyph 'turn-end) text) 1))
      (should (= (plist-get (cadr next) :context-used) 42))
      (should (cl-find 'done (romacs-agent-codex-history--events (list model reply usage prompt) t t)
                       :key (lambda (ev) (plist-get ev :type)))))))

(defun romacs-agent-c1-tests--write-codex-rollout (path turns)
  "Write a synthetic Codex rollout JSONL at PATH for TURNS.
Each turn is `(TID PROMPT TOOL-ID TOOL-CMD TOOL-OUT REPLY)'."
  (make-directory (file-name-directory path) t)
  (with-temp-file path
    (insert (json-serialize (romacs-mcp--object "type" "session_meta" "payload" (romacs-mcp--object "id" "th"))) "\n")
    (dolist (turn turns)
      (pcase-let ((`(,tid ,prompt ,cid ,cmd ,out ,reply) turn))
        (insert (json-serialize (romacs-mcp--object "type" "event_msg"
                                                    "payload" (romacs-mcp--object "type" "task_started" "turn_id" tid))) "\n")
        (insert (json-serialize (romacs-mcp--object "type" "event_msg"
                                                    "payload" (romacs-mcp--object "type" "user_message" "message" prompt))) "\n")
        (when cid
          (insert (json-serialize (romacs-mcp--object
                                   "type" "response_item"
                                   "payload" (romacs-mcp--object "type" "function_call" "name" "exec_command"
                                                                 "call_id" cid "arguments" (json-serialize (romacs-mcp--object "cmd" cmd))))) "\n")
          (insert (json-serialize (romacs-mcp--object
                                   "type" "response_item"
                                   "payload" (romacs-mcp--object "type" "function_call_output" "call_id" cid "output" out))) "\n"))
        (insert (json-serialize (romacs-mcp--object
                                 "type" "response_item"
                                 "payload" (romacs-mcp--object "type" "message" "role" "assistant"
                                                               "content" (vector (romacs-mcp--object "type" "output_text" "text" reply))))) "\n")
        (insert (json-serialize (romacs-mcp--object "type" "event_msg"
                                                    "payload" (romacs-mcp--object "type" "task_complete" "turn_id" tid))) "\n")))))

(ert-deftest romacs-agent-c1-codex-rollout-pages-and-missing-shows-note ()
  "Codex rollout on disk pages natively; a missing rollout shows one note."
  (let* ((root (make-temp-file "romacs-c1-codex-" t))
         (cfg (expand-file-name "codex-home" root))
         (tid "01999999-1111-4111-8111-000000000001")
         (rollout (expand-file-name (format "sessions/2026/12/04/rollout-2026-%s.jsonl" tid) cfg))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (romacs-agent-history-page '(3 4096 1048576))
         (chat nil) (missing-chat nil))
    (unwind-protect
        (progn
          (romacs-agent-c1-tests--write-codex-rollout
           rollout
           '(("t1" "first question" nil nil nil "first answer")
             ("t2" "second question" "c2" "ls" "ok" "second answer")
             ("t3" "third question" nil nil nil "third answer")))
          (let* ((session (romacs-agent-c1-tests--session
                           (list (list :harness 'codex :config-dir cfg :id tid))
                           :id "c1-codex-rollout" :harness 'codex :provider "codex"
                           :config-dir cfg :harness-session tid :cwd root :state 'ended))
                 (missing (romacs-agent-c1-tests--session
                           (list (list :harness 'codex :config-dir cfg :id "01999999-1111-4111-8111-999999999999"))
                           :id "c1-codex-missing" :harness 'codex :provider "codex"
                           :config-dir cfg :harness-session "01999999-1111-4111-8111-999999999999"
                           :cwd root :state 'ended)))
            (setq chat (romacs-agent-log-show session))
            (should (string-search "third answer" (romacs-agent-c1-tests--chat-text chat)))
            (with-current-buffer chat
              (should (eq romacs-agent-log--from 'transcript))
              (while (eq romacs-agent-log--from 'transcript)
                (romacs-agent-log-earlier)))
            (should (string-search "first answer" (romacs-agent-c1-tests--chat-text chat)))
            (setq missing-chat (romacs-agent-log-show missing))
            (should (string-search "Codex history unavailable" (romacs-agent-c1-tests--chat-text missing-chat)))))
      (when (buffer-live-p chat) (kill-buffer chat))
      (when (buffer-live-p missing-chat) (kill-buffer missing-chat))
      (delete-directory root t))))

(ert-deftest romacs-agent-c1-agy-journal-pages-tail-first-and-uses-journal-host ()
  "agy launches without `--ring'/`--store' and pages `journal.jsonl' tail-first."
  (let* ((root (make-temp-file "romacs-c1-agy-journal-" t))
         (dir (expand-file-name "01999999-4444-4444-8444-000000000004" root))
         (journal (expand-file-name "journal.jsonl" dir))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (chat nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (let* ((agy (romacs-agent--make :id "c1-agy" :harness 'agy :provider "agy"
                                          :cwd root :dir dir :host-socket (expand-file-name "a.sock" root) :seq 7))
                 (cmd (romacs-agent--host-command agy '("agy") nil nil)))
            (should-not (member "--ring" cmd))
            (should-not (member "--store" cmd)))
          (with-temp-file journal
            (insert (json-serialize (romacs-mcp--object "seq" 1 "t" 1.0
                                                        "out" (romacs-mcp--object "id" "session/new:1"
                                                                                  "result" (romacs-mcp--object "sessionId" "agy-1")))) "\n")
            (let ((seq 1))
              (dotimes (i 8)
                (let ((n (1+ i)))
                  (cl-incf seq)
                  (insert (json-serialize
                           (romacs-mcp--object "seq" seq "t" 1.0
                                               "in" (romacs-mcp--object
                                                     "id" (format "session/prompt:%d" n)
                                                     "method" "session/prompt"
                                                     "params" (romacs-mcp--object
                                                               "prompt" (vector (romacs-mcp--object "type" "text" "text" (format "agy prompt %d" n)))))))
                          "\n")
                  (cl-incf seq)
                  (insert (json-serialize
                           (romacs-mcp--object "seq" seq "t" 1.0
                                               "out" (romacs-mcp--object
                                                      "method" "session/update"
                                                      "params" (romacs-mcp--object
                                                                "update" (romacs-mcp--object
                                                                          "sessionUpdate" "agent_message_chunk"
                                                                          "content" (romacs-mcp--object "type" "text" "text" (format "agy reply %d" n)))))))
                          "\n")
                  (cl-incf seq)
                  (insert (json-serialize
                           (romacs-mcp--object "seq" seq "t" 1.0
                                               "out" (romacs-mcp--object "id" (format "session/prompt:%d" n)
                                                                         "result" (romacs-mcp--object "stopReason" "end_turn"))))
                          "\n")))))
          (let ((session (romacs-agent--make :id "c1-agy-j" :harness 'agy :provider "agy"
                                             :dir dir :cwd root :state 'ended)))
            (setq chat (romacs-agent-log-show session))
            (let ((txt (romacs-agent-c1-tests--chat-text chat)))
              (should (string-search "agy reply 8" txt))
              (should-not (string-search "agy reply 1" txt)))
            (with-current-buffer chat
              (should (eq romacs-agent-log--from 'transcript))
              (while (eq romacs-agent-log--from 'transcript)
                (romacs-agent-log-earlier)))
            (should (string-search "agy reply 1" (romacs-agent-c1-tests--chat-text chat)))))
      (when (buffer-live-p chat) (kill-buffer chat))
      (delete-directory root t))))

(ert-deftest romacs-agent-c1-codex-ring-rollout-ahead-of-turn-started ()
  "Codex `--ring' bounds `logEnd' before turn 2 even before `turn/started' arrives."
  (skip-unless (romacs-agent-c1-tests--host))
  (let* ((host (romacs-agent-c1-tests--host))
         (root (make-temp-file "romacs-c1-ring-" t))
         (run (make-temp-file "c1r-" t))
         (cfg (expand-file-name "home" root))
         (tid "01999999-2222-4222-8222-000000000002")
         (rollout (expand-file-name (format "sessions/2026/12/04/rollout-2026-%s.jsonl" tid) cfg))
         (dir (expand-file-name "s-codex" root))
         (sock (expand-file-name "codex.sock" run))
         (script (expand-file-name "fake_codex_live.py" root))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (proc nil) (cli nil) (chat nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (let* ((fresh-codex (romacs-agent--make :id "c1-fresh" :harness 'codex :provider "codex" :config-dir cfg
                                                  :cwd root :dir dir :host-socket sock :seq 3))
                 (fresh-cmd (romacs-agent--host-command fresh-codex '("codex") nil nil)))
            (should (member "--ring" fresh-cmd))
            (should-not (member "--log" fresh-cmd))
            (should-not (member "--store" fresh-cmd)))
          (with-temp-file script
            (insert (format "import json, os, sys
rollout = %S
os.makedirs(os.path.dirname(rollout), exist_ok=True)
def wlog(obj):
    with open(rollout, 'a') as f:
        f.write(json.dumps(obj) + '\\n')
def emit(obj):
    sys.stdout.write(json.dumps(obj) + '\\n')
    sys.stdout.flush()
emit({'id': 'thread/start:2', 'result': {'thread': {'id': %S, 'path': rollout}, 'model': 'gpt-6.2-sol'}})
for raw in sys.stdin:
    msg = json.loads(raw)
    if msg.get('method') == 'turn/start':
        txt = msg['params']['input'][0]['text']
        if txt == 'turn one':
            emit({'method': 'turn/started', 'params': {'turn': {'id': 'u1'}}})
            wlog({'type': 'event_msg', 'payload': {'type': 'task_started', 'turn_id': 'u1'}})
            wlog({'type': 'event_msg', 'payload': {'type': 'user_message', 'message': 'turn one'}})
            wlog({'type': 'response_item', 'payload': {'type': 'message', 'role': 'assistant', 'content': [{'type': 'output_text', 'text': 'finished codex 1'}]}})
            wlog({'type': 'event_msg', 'payload': {'type': 'task_complete', 'turn_id': 'u1'}})
            emit({'method': 'turn/completed', 'params': {'turn': {'id': 'u1', 'status': 'completed'}}})
        else:
            wlog({'type': 'event_msg', 'payload': {'type': 'task_started', 'turn_id': 'u2'}})
            wlog({'type': 'event_msg', 'payload': {'type': 'user_message', 'message': txt}})
" rollout tid)))
          (setq proc (make-process :name "c1-codex-host" :noquery t :connection-type 'pipe
                                   :command (list host "--dir" dir "--socket" sock "--ring"
                                                  "--" "python3" "-u" script)))
          (should (romacs-agent-c1-tests--wait
                   (lambda () (and (file-exists-p sock) (file-exists-p (expand-file-name "host.json" dir))))))
          (setq cli (make-network-process :name "c1-cli" :family 'local :service sock :noquery t :filter #'ignore))
          (process-send-string cli "{\"attach\":{\"from\":0}}\n")
          (should (romacs-agent-c1-tests--wait
                   (lambda () (let ((s (romacs-agent--dir-status dir)))
                                (and s (equal (gethash "state" s) "idle"))))))
          (process-send-string cli (concat (json-serialize (romacs-mcp--object
                                                            "write" (json-serialize
                                                                     (romacs-mcp--object
                                                                      "id" "turn/start:3" "method" "turn/start"
                                                                      "params" (romacs-mcp--object "input" (vector (romacs-mcp--object "type" "text" "text" "turn one"))))))) "\n"))
          (should (romacs-agent-c1-tests--wait
                   (lambda () (let ((s (romacs-agent--dir-status dir)))
                                (and s (> (or (gethash "doneSeq" s) 0) 0) (equal (gethash "state" s) "idle"))))))
          (process-send-string cli (concat (json-serialize (romacs-mcp--object
                                                            "write" (json-serialize
                                                                     (romacs-mcp--object
                                                                      "id" "turn/start:4" "method" "turn/start"
                                                                      "params" (romacs-mcp--object "input" (vector (romacs-mcp--object "type" "text" "text" "turn two"))))))) "\n"))
          (should (romacs-agent-c1-tests--wait
                   (lambda () (and (file-exists-p rollout)
                                   (with-temp-buffer (insert-file-contents rollout)
                                                     (string-search "turn two" (buffer-string)))))))
          (let ((session (romacs-agent-c1-tests--session
                          (list (list :harness 'codex :config-dir cfg :id tid))
                          :id "c1-codex-live" :harness 'codex :provider "codex"
                          :config-dir cfg :harness-session tid :cwd root :dir dir
                          :host-socket sock :state 'running :connection cli)))
            (setq chat (romacs-agent-log-show session))
            (let ((txt (romacs-agent-c1-tests--chat-text chat)))
              (should (string-search "finished codex 1" txt))
              (should (= 1 (romacs-agent-c1-tests--count "turn two" txt))))))
      (when (buffer-live-p chat) (kill-buffer chat))
      (when (process-live-p cli) (delete-process cli))
      (when (process-live-p proc) (delete-process proc))
      (delete-directory root t)
      (delete-directory run t))))

(ert-deftest romacs-agent-c1-multi-harness-plan-pages-claude-and-codex ()
  "Multi-segment session switching Claude -> Codex pages both segments cleanly."
  (let* ((root (make-temp-file "romacs-c1-multi-" t))
         (claude-cfg (expand-file-name "claude" root))
         (codex-cfg (expand-file-name "codex" root))
         (cwd (expand-file-name "proj" root))
         (cid "01999999-3333-4333-8333-000000000001")
         (tid "01999999-3333-4333-8333-000000000002")
         (slug (replace-regexp-in-string "[^A-Za-z0-9]" "-" (directory-file-name cwd)))
         (claude-log (expand-file-name (format "projects/%s/%s.jsonl" slug cid) claude-cfg))
         (codex-log (expand-file-name (format "sessions/2026/12/04/rollout-2026-%s.jsonl" tid) codex-cfg))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (chat nil))
    (unwind-protect
        (progn
          (make-directory cwd t)
          (make-directory (file-name-directory claude-log) t)
          (with-temp-file claude-log
            (insert (json-serialize (romacs-mcp--object "type" "user" "uuid" "u1" "message" (romacs-mcp--object "content" "claude prompt"))) "\n")
            (insert (json-serialize (romacs-mcp--object "type" "assistant" "uuid" "a1" "parentUuid" "u1"
                                                        "message" (romacs-mcp--object "id" "m1" "content" (vector (romacs-mcp--object "type" "text" "text" "claude reply"))))) "\n"))
          (romacs-agent-c1-tests--write-codex-rollout codex-log '(("t1" "codex prompt" nil nil nil "codex reply")))
          (let* ((session (romacs-agent-c1-tests--session
                           (list (list :harness 'claude :config-dir claude-cfg :id cid)
                                 (list :harness 'codex :config-dir codex-cfg :id tid))
                           :id "c1-multi" :harness 'codex :provider "codex" :config-dir codex-cfg
                           :harness-session tid :cwd cwd :state 'ended))
                 (plan (romacs-agent-history-segment-plan session)))
            (should (= (length plan) 2))
            (should (equal (mapcar (lambda (r) (plist-get r :kind)) plan) '(paged paged)))
            (setq chat (romacs-agent-log-show session))
            (should (string-search "codex reply" (romacs-agent-c1-tests--chat-text chat)))
            (with-current-buffer chat (romacs-agent-log-earlier))
            (let ((txt (romacs-agent-c1-tests--chat-text chat)))
              (should (string-search "claude reply" txt))
              (should (string-search "codex reply" txt))
              (should-not (string-search "log missing" txt)))))
      (when (buffer-live-p chat) (kill-buffer chat))
      (delete-directory root t))))

;;; Imported sessions, oversize records and turn counts (C1 round 3)

(defun romacs-agent-c1-tests--write-agy (path turns &optional seq pad)
  "Write an agy `journal.jsonl' at PATH of TURNS turns, numbered after SEQ,
each reply padded by PAD characters; return the last seq."
  (let ((seq (or seq 0)))
    (with-temp-file path
      (dotimes (i turns)
        (let ((id (format "session/prompt:%d" i)))
          (dolist (record (list (list "in" (romacs-mcp--object
                                            "id" id "method" "session/prompt" "romacsRequest" (1+ i)
                                            "params" (romacs-mcp--object
                                                      "prompt" (vector (romacs-mcp--object "type" "text" "text" (format "agy prompt %02d" i))))))
                                (list "out" (romacs-mcp--object
                                             "method" "session/update"
                                             "params" (romacs-mcp--object
                                                       "update" (romacs-mcp--object
                                                                 "sessionUpdate" "agent_message_chunk"
                                                                 "content" (romacs-mcp--object
                                                                            "type" "text"
                                                                            "text" (concat (format "agy reply %02d " i)
                                                                                           (make-string (or pad 0) ?x)))))))
                                (list "out" (romacs-mcp--object "id" id "result" (romacs-mcp--object "stopReason" "end_turn")))))
            (insert (json-serialize (romacs-mcp--object (car record) (cadr record) "seq" (cl-incf seq) "t" 1.0)) "\n")))))
    seq))

(ert-deftest romacs-agent-c1-imported-agy-journal-goes-on-from-sqlite ()
  "An imported agy session's new journal numbers on from its last seq, its
chat draws the journal, and Earlier goes on into SQLite before it."
  (let* ((root (make-temp-file "romacs-c1-imported-" t))
         (dir (expand-file-name "01999999-5555-4555-8555-000000000005" root))
         (journal (expand-file-name "journal.jsonl" dir))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (session (romacs-agent--make :id "c1-imported" :harness 'agy :provider "agy" :cwd root :dir dir
                                      :host-socket (expand-file-name "i.sock" root) :seq 80 :state 'ended))
         (chat nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent-events-p) (lambda (_) t))
                  ((symbol-function 'romacs-agent-events-end) (lambda (_) 81)))
          (make-directory dir t)
          (let ((cmd (romacs-agent--host-command session '("agy") nil nil)))
            (should (equal (cadr (member "--seq-floor" cmd)) "80"))
            (should-not (member "--store" cmd)))
          (romacs-agent-c1-tests--write-agy journal 2 80)
          (setq chat (romacs-agent-log-show session))
          (should (string-search "agy reply 01" (romacs-agent-c1-tests--chat-text chat)))
          (with-current-buffer chat
            (should (eql romacs-agent-log--from 81)))
          (kill-buffer chat))
      (when (buffer-live-p chat) (kill-buffer chat))
      (delete-directory root t))))

(ert-deftest romacs-agent-c1-kept-journal-beside-its-import ()
  "A journal kept beside its import holds SQLite's records: read alone when
it is as far on, not at all when SQLite went on past it, and from SQLite's
end on, SQLite's records above, when written on past them since."
  (let* ((root (make-temp-file "romacs-c1-kept-" t))
         (dir (expand-file-name "01999999-5555-4555-8555-000000000015" root))
         (journal (expand-file-name "journal.jsonl" dir))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (session (romacs-agent--make :id "c1-kept" :harness 'agy :provider "agy" :cwd root :dir dir :state 'ended))
         (end 79) (chat nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent-events-p) (lambda (_) t))
                  ((symbol-function 'romacs-agent-events-end) (lambda (_) end)))
          (make-directory dir t)
          (romacs-agent-c1-tests--write-agy journal 26)
          (setq chat (romacs-agent-log-show session))
          (with-current-buffer chat
            (should-not (integerp romacs-agent-log--from)))
          (kill-buffer chat)
          (should (romacs-agent--load-journal-tail session nil))
          ;; SQLite went on past the journal (a resume that wrote there).
          (setq end 93)
          (should-not (romacs-agent--load-journal-tail session nil))
          (should (equal (romacs-agent-events-journal-page session (list (list 'line 0 0 "{\"seq\":78}")) nil)
                         (list 93)))
          ;; Written on past SQLite's since: its turn drawn, SQLite's above.
          (romacs-agent-c1-tests--write-agy (concat journal ".past") 1 92)
          (with-temp-buffer
            (insert-file-contents (concat journal ".past"))
            (append-to-file (point-min) (point-max) journal))
          (setq chat (romacs-agent-log-show session))
          (with-current-buffer chat
            (should (eql romacs-agent-log--from 93)))
          ;; The kept copy's own first prompt is not drawn: only the turn past it.
          (should (= 1 (romacs-agent-c1-tests--count "agy prompt 00" (romacs-agent-c1-tests--chat-text chat))))
          (should (romacs-agent--load-journal-tail session nil)))
      (when (buffer-live-p chat) (kill-buffer chat))
      (delete-directory root t))))

(ert-deftest romacs-agent-c1-journal-pages-into-imported-transcript ()
  "Paging a journal into the Claude transcript it was imported from keeps
that transcript's handle open while Earlier is offered, to its first reply."
  (let* ((root (make-temp-file "romacs-c1-prefix-" t))
         (dir (expand-file-name "01999999-6666-4666-8666-000000000006" root))
         (journal (expand-file-name "journal.jsonl" dir))
         (imported (expand-file-name "imported.jsonl" root))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (romacs-agent-history-page '(4 65536 4194304))
         (chat nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (with-temp-file imported
            (dotimes (i 48)
              (insert (json-serialize (romacs-mcp--object "type" "user" "uuid" (format "u%d" i)
                                                          "message" (romacs-mcp--object "role" "user" "content" (format "imported prompt %02d" i))))
                      "\n")
              (insert (json-serialize (romacs-mcp--object
                                       "type" "assistant" "uuid" (format "a%d" i)
                                       "message" (romacs-mcp--object "id" (format "m%d" i) "role" "assistant"
                                                                     "content" (vector (romacs-mcp--object "type" "text" "text" (format "imported reply %02d" i))))))
                      "\n")))
          (romacs-agent-c1-tests--write-agy journal 12)
          (let ((session (romacs-agent--make :id "c1-prefix" :harness 'agy :provider "agy" :dir dir :cwd root :state 'ended)))
            (setf (romacs-agent-imported session)
                  (list :harness 'claude :path imported :size (file-attribute-size (file-attributes imported))))
            (setq chat (romacs-agent-log-show session))
            (with-current-buffer chat
              (let ((pages 0))
                (while (and romacs-agent-log--from (< (cl-incf pages) 40))
                  (romacs-agent-log-earlier)
                  (when (eq romacs-agent-log--from 'transcript)
                    (should romacs-agent-log--transcript)))))
            (let ((txt (romacs-agent-c1-tests--chat-text chat)))
              (should (string-search "agy reply 11" txt))
              (should (string-search "imported reply 47" txt))
              (should (string-search "imported reply 00" txt)))))
      (when (buffer-live-p chat) (kill-buffer chat))
      (delete-directory root t))))

(ert-deftest romacs-agent-c1-oversize-journal-record-shows-a-notice ()
  "A journal record longer than the pager reads shows as a notice row."
  (let* ((root (make-temp-file "romacs-c1-large-" t))
         (dir (expand-file-name "01999999-7777-4777-8777-000000000007" root))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (chat nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (romacs-agent-c1-tests--write-agy (expand-file-name "journal.jsonl" dir) 1 0 (* 4 1024 1024))
          (setq chat (romacs-agent-log-show (romacs-agent--make :id "c1-large" :harness 'agy :provider "agy"
                                                                :dir dir :cwd root :state 'ended)))
          (with-current-buffer chat
            (while romacs-agent-log--from (romacs-agent-log-earlier)))
          (let ((txt (romacs-agent-c1-tests--chat-text chat)))
            (should (string-search "agy prompt 00" txt))
            (should (string-match-p "a record of .* bytes), not shown" txt))))
      (when (buffer-live-p chat) (kill-buffer chat))
      (delete-directory root t))))

(ert-deftest romacs-agent-c1-ended-journal-loads-its-tail-and-counts-turns ()
  "A large ended journal loads its last turn only; a task's status counts
all of its turns."
  (let* ((root (make-temp-file "romacs-c1-turns-" t))
         (process-environment (cons (concat "XDG_STATE_HOME=" root "/state") process-environment))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (id "01999999-8888-4888-8888-000000000008")
         (dir (expand-file-name id (romacs-agent--state-root))))
    (unwind-protect
        (progn
          (make-directory dir t)
          (romacs-agent--write-json (expand-file-name "manifest.json" dir)
                                    (romacs-mcp--object "id" id "harness" "agy" "provider" "agy" "cwd" root
                                                        "title" "turns" "argv" [] "options" (romacs-mcp--object)))
          (romacs-agent-c1-tests--write-agy (expand-file-name "journal.jsonl" dir) 60 0 8192)
          (romacs-agent--load dir)
          (let ((session (romacs-agent-get id)))
            (should (= 1 (romacs-agent-turns session)))
            (should (romacs-agent-tools--ask-owner id))
            (should (= 1 (romacs-agent-turns session)))
            (romacs-agent-tools--count-turns id)
            (should (= 60 (romacs-agent-turns session)))))
      (delete-directory root t))))

(ert-deftest romacs-agent-c1-journal-trailing-notices-still-show-last-turn ()
  "Unsolicited non-rendered notifications past the journal page budget do
not leave an opening chat or an Earlier step blank."
  (let* ((root (make-temp-file "romacs-c1-notices-" t))
         (dir (expand-file-name "01999999-9999-4999-8999-000000000009" root))
         (journal (expand-file-name "journal.jsonl" dir))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (chat nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (let ((seq 0))
            (with-temp-file journal
              (dolist (turn '(("first prompt" "first reply" 1) ("second prompt" "second reply" 2)))
                (pcase-let ((`(,prompt ,reply ,req) turn))
                  (let ((id (format "session/prompt:%d" req)))
                    (dolist (record (list (list "in" (romacs-mcp--object
                                                      "id" id "method" "session/prompt" "romacsRequest" req
                                                      "params" (romacs-mcp--object
                                                                "prompt" (vector (romacs-mcp--object "type" "text" "text" prompt)))))
                                          (list "out" (romacs-mcp--object
                                                       "method" "session/update"
                                                       "params" (romacs-mcp--object
                                                                 "update" (romacs-mcp--object
                                                                           "sessionUpdate" "agent_message_chunk"
                                                                           "content" (romacs-mcp--object "type" "text" "text" reply)))))
                                          (list "out" (romacs-mcp--object "id" id "result" (romacs-mcp--object "stopReason" "end_turn")))))
                      (insert (json-serialize (romacs-mcp--object (car record) (cadr record) "seq" (cl-incf seq) "t" 1.0)) "\n")))
                  (dotimes (i 18)
                    (insert (json-serialize
                             (romacs-mcp--object "seq" (cl-incf seq) "t" 1.0
                                                 "out" (romacs-mcp--object "jsonrpc" "2.0" "method" "notice"
                                                                           "params" (romacs-mcp--object "n" (+ (* req 100) i)))))
                            "\n"))))))
          (let ((session (romacs-agent--make :id "c1-notices" :harness 'agy :provider "agy"
                                             :dir dir :cwd root :state 'ended)))
            (setq chat (romacs-agent-log-show session))
            (let ((txt (romacs-agent-c1-tests--chat-text chat)))
              (should (string-search "second prompt" txt))
              (should (string-search "second reply" txt))
              (should-not (string-search "first reply" txt)))
            (with-current-buffer chat
              (should (eq romacs-agent-log--from 'transcript))
              (romacs-agent-log-earlier))
            (let ((txt (romacs-agent-c1-tests--chat-text chat)))
              (should (string-search "first prompt" txt))
              (should (string-search "first reply" txt)))))
      (when (buffer-live-p chat) (kill-buffer chat))
      (delete-directory root t))))

(ert-deftest romacs-agent-c1-host-status-turns-apply ()
  "A host's `status.json' turn count raises a session's, never lowers it."
  (let ((session (romacs-agent--make :id "c1-status" :harness 'codex :turns 1)))
    (romacs-agent--apply-status session (romacs-mcp--object "turns" 2 "state" "idle"))
    (should (= 2 (romacs-agent-turns session)))
    (romacs-agent--apply-status session (romacs-mcp--object "turns" 1 "state" "idle"))
    (should (= 2 (romacs-agent-turns session)))))

(provide 'romacs-agent-c1-paged-tests)
;;; romacs-agent-c1-paged-tests.el ends here
