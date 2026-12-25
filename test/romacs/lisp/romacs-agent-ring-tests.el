;;; romacs-agent-ring-tests.el --- Live ring host, whole-turn join, and interleaving -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; End-to-end ERT tests for memory-only whole-turn ring hosts
;; (`romacs-agent-host --ring'), exact logEnd boundary joins, drop-on-evidence,
;; unified open/reattach/gap refill preserving draft and window position,
;; per-segment mixed history, and seeded interleaving invariants.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'romacs-agent)
(require 'romacs-agent-kept)
(require 'romacs-agent-fold)
(require 'romacs-agent-log)
(require 'romacs-agent-history)
(require 'romacs-agent-board)
(require 'romacs-agent-store)
(require 'romacs-agent-test-ring)
(require 'romacs-agent-test-stored)
(require 'romacs-agent-events)
(require 'romacs-test-socket)

(defun romacs-agent-ring-tests--host ()
  "Path to `romacs-agent-host' when it supports `--ring', or nil."
  (when-let* ((host (romacs-agent--found-program "romacs-agent-host")))
    (with-temp-buffer
      (call-process host nil t nil)
      (and (search-backward "--ring" nil t) host))))

(defun romacs-agent-ring-tests--wait (pred &optional timeout what)
  "Wait up to TIMEOUT seconds until PRED returns non-nil."
  (let ((deadline (+ (float-time) (or timeout 10.0))) (held nil))
    ;; Asked once a turn: what held can hold no more a moment later.
    (while (and (not (setq held (funcall pred))) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (or held (ert-fail (list 'timeout (or what "condition"))))))

(defun romacs-agent-ring-tests--write-claude-log (path turns)
  "Write Claude JSONL TURNS (list of `(UUID PROMPT MSG-ID REPLY)') to PATH."
  (make-directory (file-name-directory path) t)
  (let ((parent nil) (lines nil))
    (pcase-dolist (`(,uuid ,prompt ,mid ,reply) turns)
      (let ((auuid (concat uuid "-a")))
        (push (json-serialize
               (romacs-mcp--object
                "type" "user" "uuid" uuid "parentUuid" (or parent :null)
                "sessionId" "native-1" "cwd" "/tmp/proj" "timestamp" "2026-12-01T00:00:00Z"
                "message" (romacs-mcp--object "role" "user" "content" prompt)))
              lines)
        (push (json-serialize
               (romacs-mcp--object
                "type" "assistant" "uuid" auuid "parentUuid" uuid
                "sessionId" "native-1" "cwd" "/tmp/proj" "timestamp" "2026-12-01T00:00:01Z"
                "message" (romacs-mcp--object
                           "id" mid "role" "assistant" "model" "claude-test"
                           "content" (vector (romacs-mcp--object "type" "text" "text" reply)))))
              lines)
        (setq parent auuid)))
    (with-temp-file path
      (insert (mapconcat #'identity (nreverse lines) "\n") "\n"))))

(defun romacs-agent-ring-tests--write-harness (path script)
  "Write executable Python harness SCRIPT to PATH."
  (with-temp-file path (insert script))
  (set-file-modes path #o755))

(defun romacs-agent-ring-tests--start-host (host dir sock extra argv)
  "Spawn HOST for DIR on SOCK with EXTRA flags and harness ARGV."
  (apply #'start-process "romacs-ring-test-host" nil host
         (append (list "--dir" dir "--socket" sock
                       "--note" "{\"type\":\"run\",\"harness\":\"claude\",\"provider\":\"claude\"}")
                 extra (cons "--" argv))))

(defun romacs-agent-ring-tests--count (needle text)
  "Count non-overlapping occurrences of NEEDLE in TEXT."
  (let ((pos 0) (n 0) (step (max 1 (length needle))))
    (while (setq pos (string-search needle text pos))
      (setq n (1+ n) pos (+ pos step)))
    n))

(defun romacs-agent-ring-tests--assert-once-in-order (text tokens)
  "Assert every token in TOKENS appears exactly once in TEXT, in strict order."
  (let ((prev -1))
    (dolist (tok tokens)
      (let ((count (romacs-agent-ring-tests--count tok text))
            (pos (string-search tok text)))
        (unless (= count 1)
          (ert-fail (list 'count-mismatch :token tok :count count :text text)))
        (unless (and pos (> pos prev))
          (ert-fail (list 'order-mismatch :token tok :pos pos :prev prev :text text)))
        (setq prev pos)))))

(defconst romacs-agent-ring-tests--control-script
  "import json, select, sys, time
from pathlib import Path

log, control, native = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
past, pending, current = 'prior-a', {}, None

def emit(out):
    print(json.dumps(out, separators=(',', ':')), flush=True)

def assistant(msg, blocks, parent, uuid_suffix='-uuid'):
    return {'type': 'assistant', 'uuid': msg + uuid_suffix, 'parentUuid': parent,
            'message': {'id': msg, 'role': 'assistant', 'content': blocks}}

def append_lines(records):
    global past
    log.parent.mkdir(parents=True, exist_ok=True)
    with log.open('a', encoding='utf-8') as f:
        for rec in records:
            print(json.dumps(rec, separators=(',', ':')), file=f)
    for rec in records:
        if rec.get('uuid'):
            past = rec['uuid']

def delta(text):
    emit({'type': 'stream_event', 'event': {'type': 'content_block_delta', 'index': 0,
          'delta': {'type': 'text_delta', 'text': text}}})

def command(action):
    if action == 'result':
        emit({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': 'ok'})
    elif action == 'abort':
        emit({'type': 'result', 'subtype': 'error_during_execution', 'is_error': True, 'errors': ['interrupted']})
    elif action.startswith('flush-'):
        append_lines(pending[action.removeprefix('flush-')])
    elif action in ('partial-mid', 'partial-ordinal'):
        mode = action.removeprefix('partial-')
        user, reply = pending[mode]
        pref = assistant(reply['message']['id'], [{'type': 'thinking', 'thinking': 'durable-prefix-' + mode}],
                         user['uuid'], '-thinking')
        append_lines([user, pref])
    elif action in ('late-mid', 'late-ordinal'):
        mode = action.removeprefix('late-')
        append_lines(pending[mode][1:])
    elif action == 'ask':
        emit({'type': 'control_request', 'request_id': 'pending-question',
              'request': {'subtype': 'can_use_tool', 'tool_name': 'Bash',
                          'input': {'command': 'echo fixture'}}})
    elif action == 'log-prefix':
        ans = assistant('m-durable', [{'type': 'text', 'text': 'prefix only'}], current)
        append_lines([pending['durable'][0], ans])
    elif action == 'ring-fuller':
        ans = assistant('m-durable', [{'type': 'text', 'text': 'prefix only then actual suffix arrived'}], current)
        emit(ans)
    elif action == 'finish-detached':
        ans = assistant('m-detached-finish', [{'type': 'text', 'text': 'reply-detached-finish'}], current)
        pending['detached-finish'] = [pending['detached-finish'][0], ans]
        emit(ans)
        emit({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': 'ok'})
    elif action == 'long-turn':
        # One turn of many records: thinking, a streamed message, two calls that overlap.
        for n in range(30):
            mid = 'm-long-%d' % n
            emit(assistant(mid, [{'type': 'thinking', 'thinking': 'thought-%02d.' % n}], current, '-t'))
            emit({'type': 'stream_event', 'event': {'type': 'message_start', 'message': {'id': mid}}})
            for part in ('step-%02d.' % n, ' goes', ' on', ' end-%02d.' % n):
                delta(part)
            emit(assistant(mid, [{'type': 'text', 'text': 'step-%02d. goes on end-%02d.' % (n, n)}], current, '-a'))
            for call in 'ab':
                emit(assistant(mid, [{'type': 'tool_use', 'id': 'c%02d%s' % (n, call), 'name': 'Bash',
                                      'input': {'command': 'run-%02d%s.' % (n, call)}}], current, '-' + call))
            for call in 'ba':
                emit({'type': 'user', 'uuid': mid + '-r' + call, 'message': {'role': 'user', 'content': [
                      {'type': 'tool_result', 'tool_use_id': 'c%02d%s' % (n, call), 'content': 'out-%02d%s' % (n, call)}]}})
    elif action == 'long-reply':
        # One message's two calls, one ended long before the other, then a long reply.
        emit(assistant('m-two', [{'type': 'tool_use', 'id': 'two-' + call, 'name': 'Bash', 'input': {'command': 'two-%s.' % call}}
                                 for call in 'ab'], current))
        tool_result = lambda call: emit({'type': 'user', 'uuid': 'm-two-r' + call, 'message': {'role': 'user', 'content': [
            {'type': 'tool_result', 'tool_use_id': 'two-' + call, 'content': 'two-out-' + call}]}})
        tool_result('a')
        emit({'type': 'stream_event', 'event': {'type': 'message_start', 'message': {'id': 'm-reply'}}})
        for n in range(200):
            delta('w%03dx' % n)
        emit(assistant('m-reply', [{'type': 'text', 'text': ''.join('w%03dx' % n for n in range(200))}], current, '-a'))
        tool_result('b')
    elif action == 'open-reply':
        # A message still streamed.
        emit({'type': 'stream_event', 'event': {'type': 'message_start', 'message': {'id': 'm-open'}}})
        for n in range(200):
            delta('o%03dx' % n)
    elif action == 'call':
        emit(assistant('m-call', [{'type': 'tool_use', 'id': 'call', 'name': 'Bash', 'input': {'command': 'make-it'}}], current))
    elif action == 'call-fails':
        emit({'type': 'user', 'uuid': 'm-call-r', 'message': {'role': 'user', 'content': [
              {'type': 'tool_result', 'tool_use_id': 'call', 'is_error': True, 'content': 'it-failed'}]}})
    elif action == 'more':
        for n in range(200, 210):
            delta('o%03dx' % n)
    elif action == 'exit':
        raise SystemExit(9)
    (control / (action + '.done')).touch()

def prompt(obj):
    global current
    text = obj['message']['content']
    current = obj['uuid']
    user = {'timestamp': '2026-12-01T00:00:00Z', **obj, 'parentUuid': past, 'sessionId': native}
    if text == 'durable':
        pending[text] = [user]
        (control / 'durable-prompt.done').touch()
        return
    if text == 'detached-finish':
        pending[text] = [user]
        (control / 'detached-prompt.done').touch()
        return
    if text in ('mid', 'ordinal'):
        reply = assistant('m-' + text, [{'type': 'text', 'text': 'reply-' + text}], current)
        reply['parentUuid'] = reply['uuid'] + '-thinking'
        pending[text] = [user, reply]
        if text == 'mid':
            emit({'type': 'stream_event', 'event': {'type': 'message_start', 'message': {'id': 'm-mid'}}})
        delta('reply-' + text)
        return
    if text == 'thinking':
        t_rec = assistant('m-thinking', [{'type': 'thinking', 'thinking': 'review distinct thought'}], current, '-t')
        a_rec = assistant('m-thinking', [{'type': 'text', 'text': 'reply-thinking'}], t_rec['uuid'], '-a')
        pending[text] = [user, t_rec, a_rec]
        emit(t_rec)
        emit(a_rec)
        return
    reply = assistant('m-' + text, [{'type': 'text', 'text': 'reply-' + text}], current)
    pending[text] = [user, reply]
    if text == 'race':
        append_lines([user, reply])
        (control / 'race-prompt.done').touch()
    emit(reply)

emit({'type': 'system', 'subtype': 'init', 'session_id': native, 'model': 'claude-test'})
while True:
    # write-region briefly creates a .#NAME.go lock beside the command.
    for marker in sorted(control.glob('[!.]*.go')):
        marker.unlink()
        command(marker.stem)
    if select.select([sys.stdin], [], [], 0.02)[0]:
        early = control / 'early.json'
        if early.exists():
            # Answered before its line is read: the host is still writing it.
            prompt(json.loads(early.read_text()))
            early.unlink()
            while not (control / 'read').exists():
                time.sleep(0.01)
            sys.stdin.buffer.raw.readline()
            continue
        # Do not read the next prompt into a buffer select cannot see.
        line = sys.stdin.buffer.raw.readline()
        if not line:
            break
        obj = json.loads(line)
        if obj.get('type') == 'user':
            prompt(obj)
"
  "Controllable mock Claude harness for live-ring regression tests.")

(defun romacs-agent-ring-tests--send-prompt (session text &optional uuid draft)
  "Write a Claude user prompt TEXT (with optional UUID), sent as DRAFT, to
SESSION's host."
  (romacs-agent-ring-tests--client-prompt (romacs-agent-connection session) text uuid draft))

(defun romacs-agent-ring-tests--client-prompt (client text &optional uuid draft time)
  "Write a prompt to CLIENT's host, as `romacs-agent-ring-tests--send-prompt';
its harness logs it as said at TIME."
  (let ((line (romacs-mcp--object "type" "user" "uuid" (or uuid (concat "u-" text))
                                  "message" (romacs-mcp--object "role" "user" "content" text))))
    (when draft (puthash "romacsQueued" draft line))
    (when time (puthash "timestamp" (format-time-string "%FT%T.%3NZ" time t) line))
    (process-send-string client (concat (json-serialize (romacs-mcp--object "write" (json-serialize line))) "\n"))))

(defun romacs-agent-ring-tests--action (control action)
  "Trigger ACTION in CONTROL directory and wait for its completion marker."
  (let ((done (expand-file-name (concat action ".done") control)))
    (when (file-exists-p done) (delete-file done))
    (write-region "" nil (expand-file-name (concat action ".go") control) nil 'silent)
    (romacs-agent-ring-tests--wait (lambda () (file-exists-p done)) 5 action)))

(defun romacs-agent-ring-tests--snap-has (session marker)
  "Whether SESSION's ring snapshot records contain MARKER."
  (cl-some (lambda (rec) (string-search marker (json-serialize rec)))
           (plist-get (romacs-agent--fetch-ring session) :records)))

(defun romacs-agent-ring-tests--drop (session)
  "Disconnect SESSION's attachment without scheduling an automatic reconnect."
  (cl-letf (((symbol-function 'romacs-agent--reattach-later) #'ignore))
    (let ((p (romacs-agent-connection session)))
      (when (process-live-p p) (delete-process p))
      (romacs-agent-ring-tests--wait
       (lambda () (not (process-live-p (romacs-agent-connection session)))) 5 "disconnect"))))

(defun romacs-agent-ring-tests--heard-p (chat session)
  "Whether SESSION has heard all its host's ring holds, and CHAT waits for
none of it.  CHAT's own seq says less: a record that draws nothing never
moves it, and the host's word that it passed a prompt on (`written') can
be its last, after the reply."
  (and (>= (romacs-agent-seq session) (gethash "seq" (plist-get (romacs-agent--fetch-ring session) :meta)))
       (null (buffer-local-value 'romacs-agent-log--awaited chat))))

(defun romacs-agent-ring-tests--chat-text (buffer)
  "Return the transcript body of chat BUFFER."
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) romacs-agent-log--end)))

(defun romacs-agent-ring-tests--board-open (id)
  "Open session ID through the board's normal path."
  (save-window-excursion
    (romacs-agent-board--open-row (list :kind 'thread :summary (romacs-agent-summary--make :id id)))))

(defun romacs-agent-ring-tests--with-live (cap fn)
  "Run FN with a live ring host (optional CAP) and controllable mock harness."
  (unless (romacs-agent-ring-tests--host) (ert-skip "no ring host"))
  (let* ((host (romacs-agent-ring-tests--host))
         (root (make-temp-file "romacs-ring-reg-" t))
         (run (romacs-test-socket-directory "rreg"))
         (cfg (expand-file-name "claude-cfg" root))
         (control (expand-file-name "control" root))
         (script (expand-file-name "harness.py" root))
         (id "a6171100-1111-4111-8111-111111111111")
         (native "a6172200-1111-4111-8111-111111111111")
         (log (expand-file-name (concat "projects/-test/" native ".jsonl") cfg))
         (process-environment (append (list (concat "HOME=" root)
                                            (concat "XDG_STATE_HOME=" root "/state")
                                            (concat "XDG_RUNTIME_DIR=" run))
                                      process-environment))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (romacs-agent-approval-policy 'ask)

         (romacs-agent-store--db nil)
         (romacs-agent-approval-policy 'ask)
         (romacs-agent-board-source romacs-agent-log-local)
         (dir (expand-file-name id (romacs-agent--state-root)))
         (sock (romacs-agent--host-socket id))
         (proc nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (make-directory control)
          (make-directory (file-name-directory sock) t)
          (romacs-agent-ring-tests--write-harness script (concat "#!/usr/bin/env python3\n"
                                                                 romacs-agent-ring-tests--control-script))
          (romacs-agent-ring-tests--write-claude-log log '(("prior" "known prior prompt" "m-prior" "known prior reply")))
          (romacs-agent--write-json
           (expand-file-name "manifest.json" dir)
           (romacs-mcp--object "id" id "harness" "claude" "provider" "claude" "cwd" root
                               "configDir" cfg "title" "ring reg" "titleAuto" :false
                               "harnessSession" native
                               "segments" (vector (romacs-mcp--object "harness" "claude" "configDir" cfg "id" native))
                               "argv" [] "options" (romacs-mcp--object)))
          (setq proc (romacs-agent-ring-tests--start-host
                      host dir sock
                      (list "--ring" "--log" log)
                      (list "python3" script log control native)))
          (romacs-agent-ring-tests--wait (lambda () (file-exists-p sock)) 5 "socket")
          (let ((session (romacs-agent--load dir)))
            (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up session)) 5 "attach")
            (funcall fn (list :id id :native native :dir dir :cfg cfg :log log
                              :control control :proc proc :session session :root root))))
      (maphash (lambda (_ b) (when (buffer-live-p b) (kill-buffer b))) romacs-agent-log--chats)
      (when-let* ((s (romacs-agent-loaded id)) (p (romacs-agent-connection s)))
        (when (process-live-p p) (delete-process p)))
      (when (process-live-p proc) (delete-process proc))
      (when (cdr romacs-agent-store--db) (ignore-errors (sqlite-close (cdr romacs-agent-store--db))))
      (delete-directory root t)
      (delete-directory run t))))

(ert-deftest romacs-agent-ring-launch-uses-ring-for-claude-and-codex ()
  "Claude and Codex launch with `--ring'; agy writes `journal.jsonl'."
  (let* ((root (make-temp-file "romacs-ring-cmd-" t))
         (process-environment (cons (concat "HOME=" root) process-environment)))
    (unwind-protect
        (let* ((claude (romacs-agent--make :id "aaaaaaaa-0000-4000-8000-000000000001"
                                           :harness 'claude :provider "claude" :cwd "/tmp/proj"
                                           :dir root :seq 42
                                           :host-socket (expand-file-name "c.sock" root)))
               (codex (romacs-agent--make :id "bbbbbbbb-0000-4000-8000-000000000002"
                                          :harness 'codex :provider "codex" :cwd "/tmp/proj"
                                          :dir root :seq 5
                                          :host-socket (expand-file-name "x.sock" root)))
               (agy (romacs-agent--make :id "cccccccc-0000-4000-8000-000000000003"
                                        :harness 'agy :provider "agy" :cwd "/tmp/proj"
                                        :dir root :seq 9
                                        :host-socket (expand-file-name "a.sock" root)))
               (claude-cmd (romacs-agent--host-command claude '("claude") nil nil))
               (codex-cmd (romacs-agent--host-command codex '("codex") nil nil))
               (agy-cmd (romacs-agent--host-command agy '("agy") nil nil))
               (non-ring-cmd (cl-letf (((symbol-function 'romacs-agent--ring-launch-p) #'ignore))
                               (romacs-agent--host-command codex '("codex") nil nil))))
          (should (member "--ring" claude-cmd))
          (should (member "--log" claude-cmd))
          (should (equal (cadr (member "--seq-floor" claude-cmd)) "42"))
          (should-not (member "--store" claude-cmd))
          (should (member "--ring" codex-cmd))
          (should-not (member "--store" codex-cmd))
          (should-not (member "--ring" agy-cmd))
          (should-not (member "--store" agy-cmd))
          (should-not (member "--ring" non-ring-cmd))
          ;; Imported, its records go on in its journal past SQLite's.
          (should-not (member "--store" non-ring-cmd))
          (should (equal (cadr (member "--seq-floor" non-ring-cmd)) "5")))
      (delete-directory root t))))

(ert-deftest romacs-agent-ring-first-launch-asks-no-other-project-for-its-log ()
  "A session's first launch looks in no project for its log.  One that
ran, or was imported, finds it in whichever project holds it."
  (let* ((home (make-temp-file "romacs-ring-home-" t))
         (dir (make-temp-file "romacs-ring-dir-" t))
         (id "aaaaaaaa-0000-4000-8000-000000000001")
         (log (expand-file-name (format "projects/-elsewhere/%s.jsonl" id) home))
         (find (symbol-function 'romacs-agent-claude-history--find))
         (looks 0))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--home) (lambda (&rest _) home))
                  ((symbol-function 'romacs-agent-claude-history--find)
                   (lambda (&rest args) (cl-incf looks) (apply find args))))
          (cl-flet ((path (&rest more)
                      (romacs-agent--claude-log-path
                       (apply #'romacs-agent--make :id id :harness 'claude :cwd "/tmp/proj" :dir dir more))))
            (should (equal (path) (expand-file-name (format "projects/%s/%s.jsonl"
                                                            (romacs-agent--claude-project (file-truename "/tmp/proj")) id)
                                                    home)))
            (should (= looks 0))
            (make-directory (file-name-directory log) t)
            (write-region "" nil log nil 'silent)
            (should (equal (path :harness-session id) log))
            (write-region "{}" nil (expand-file-name "manifest.json" dir) nil 'silent)
            (should (equal (path) log))))
      (delete-directory home t)
      (delete-directory dir t))))

(ert-deftest romacs-agent-ring-chat-joins-log-and-live-stream-without-duplicates ()
  "Opening a live ring chat bounds log strictly before the active turn and streams live."
  (skip-unless (romacs-agent-ring-tests--host))
  (let* ((host (romacs-agent-ring-tests--host))
         (root (make-temp-file "romacs-ring-live-" t))
         (run (romacs-test-socket-directory "ring"))
         (process-environment (append (list (concat "HOME=" root)
                                            (concat "XDG_STATE_HOME=" root "/state")
                                            (concat "XDG_RUNTIME_DIR=" run))
                                      process-environment))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (romacs-agent-approval-policy 'ask)
         (id "11111111-1111-4111-8111-111111111111")
         (native "22222222-2222-4222-8222-222222222222")
         (dir (expand-file-name id (romacs-agent--state-root)))
         (sock (romacs-agent--host-socket id))
         (log (expand-file-name (format ".claude/projects/-tmp-proj/%s.jsonl" native) root))
         (script (expand-file-name "fake.py" root))
         (proc nil) (chat nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (make-directory (file-name-directory sock) t)
          (romacs-agent-ring-tests--write-claude-log
           log '(("u-1" "old question one" "m-1" "old answer one")
                 ("u-2" "old question two" "m-2" "old answer two")))
          (romacs-agent--write-json
           (expand-file-name "manifest.json" dir)
           (romacs-mcp--object
            "id" id "harness" "claude" "provider" "claude" "cwd" "/tmp/proj"
            "title" "live-ring" "titleAuto" :false "harnessSession" native
            "segments" (vector (romacs-mcp--object "harness" "claude" "configDir" :null "id" native))
            "argv" [] "options" (romacs-mcp--object)))
          (romacs-agent-ring-tests--write-harness
           script
           (concat "#!/usr/bin/env python3\n"
                   "import json, sys\n"
                   "log_path = sys.argv[1]\n"
                   "print(json.dumps({'type':'system','subtype':'init','session_id':'" native "'}), flush=True)\n"
                   "for line in sys.stdin:\n"
                   "    obj = json.loads(line)\n"
                   "    if obj.get('type') != 'user':\n"
                   "        continue\n"
                   "    content = obj.get('message', {}).get('content', '')\n"
                   "    if content == 'finish':\n"
                   "        print(json.dumps({'type':'stream_event','event':{'type':'content_block_delta','index':0,'delta':{'type':'text_delta','text':' tail-chunk'}}}), flush=True)\n"
                   "        print(json.dumps({'type':'assistant','uuid':'a-4','message':{'id':'m-live','role':'assistant','content':[{'type':'text','text':'live-head tail-chunk'}]}}), flush=True)\n"
                   "        print(json.dumps({'type':'result','subtype':'success','is_error':False,'result':'done'}), flush=True)\n"
                   "        break\n"
                   "    # Write u-live to log too so exact boundary cuts strictly before u-live.\n"
                   "    with open(log_path, 'a') as f:\n"
                   "        f.write(json.dumps({'type':'user','uuid':'u-live','parentUuid':'u-2-a','sessionId':'" native "','cwd':'/tmp/proj','timestamp':'2026-12-01T00:00:02Z','message':{'role':'user','content':'live prompt'}}) + '\\n')\n"
                   "    print(json.dumps({'type':'stream_event','event':{'type':'message_start','message':{'id':'m-live'}}}), flush=True)\n"
                   "    print(json.dumps({'type':'stream_event','event':{'type':'content_block_delta','index':0,'delta':{'type':'text_delta','text':'live-head'}}}), flush=True)\n"))
          (setq proc (romacs-agent-ring-tests--start-host
                      host dir sock (list "--ring" "--log" log) (list "python3" script log)))
          (romacs-agent-ring-tests--wait (lambda () (file-exists-p sock)) 5 "socket")
          (let ((session (romacs-agent--load dir)))
            (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up session)) 5 "attach")
            (should-not (file-exists-p (expand-file-name "journal.jsonl" dir)))
            (should (file-exists-p (expand-file-name "status.json" dir)))
            (romacs-agent-ring-tests--send-prompt session "live prompt" "u-live")
            (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "live-head")) 5 "ring")
            (setq chat (romacs-agent-show session '(display-buffer-same-window)))
            (romacs-agent-ring-tests--assert-once-in-order
             (romacs-agent-ring-tests--chat-text chat)
             '("old answer one" "old answer two" "live prompt" "live-head"))
            (romacs-agent-ring-tests--send-prompt session "finish" "u-finish")
            (romacs-agent-ring-tests--wait
             (lambda () (string-search "tail-chunk" (romacs-agent-ring-tests--chat-text chat))) 5 "tail")
            (romacs-agent-ring-tests--assert-once-in-order
             (romacs-agent-ring-tests--chat-text chat)
             '("old answer one" "old answer two" "live prompt" "live-head" "tail-chunk"))
            (should-not (file-exists-p (expand-file-name "journal.jsonl" dir)))))
      (when (buffer-live-p chat) (kill-buffer chat))
      (when (process-live-p proc) (delete-process proc))
      (delete-directory root t)
      (delete-directory run t))))

(ert-deftest romacs-agent-ring-late-flushed-turn-stays-visible-at-both-joins ()
  "LR-01: A completed turn flushed late stays visible while idle and during the next turn."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let ((session (plist-get ctx :session))
           (control (plist-get ctx :control))
           (id (plist-get ctx :id)))
       (romacs-agent-ring-tests--send-prompt session "first")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-first")) 5 "reply-first")
       (romacs-agent-ring-tests--action control "result")
       (romacs-agent-ring-tests--wait
        (lambda () (equal (gethash "state" (plist-get (romacs-agent--fetch-ring session) :meta)) "idle")) 5 "idle")
       (let ((idle (romacs-agent-ring-tests--board-open id)))
         (romacs-agent-ring-tests--assert-once-in-order
          (romacs-agent-ring-tests--chat-text idle) '("known prior reply" "reply-first"))
         (kill-buffer idle))
       (romacs-agent-ring-tests--send-prompt session "second")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-second")) 5 "reply-second")
       (romacs-agent-ring-tests--action control "flush-first")
       (let ((active (romacs-agent-ring-tests--board-open id)))
         (romacs-agent-ring-tests--assert-once-in-order
          (romacs-agent-ring-tests--chat-text active)
          '("known prior reply" "reply-first" "reply-second")))))))

(ert-deftest romacs-agent-ring-thinking-block-drawn-once-across-join ()
  "LR-01a: Completed thinking + text message with shared msg_id draws once."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let ((session (plist-get ctx :session))
           (control (plist-get ctx :control))
           (id (plist-get ctx :id)))
       (romacs-agent-ring-tests--send-prompt session "thinking")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "review distinct thought")) 5 "thought")
       ;; Check before flush (ring only) and after flush + result (log only).
       (let ((mid (romacs-agent-ring-tests--board-open id)))
         (romacs-agent-ring-tests--assert-once-in-order
          (romacs-agent-ring-tests--chat-text mid) '("known prior reply" "review distinct thought" "reply-thinking"))
         (kill-buffer mid))
       (romacs-agent-ring-tests--action control "flush-thinking")
       (romacs-agent-ring-tests--action control "result")
       (romacs-agent-ring-tests--wait
        (lambda () (equal (gethash "state" (plist-get (romacs-agent--fetch-ring session) :meta)) "idle")) 5 "idle")
       (let ((after (romacs-agent-ring-tests--board-open id)))
         (romacs-agent-ring-tests--assert-once-in-order
          (romacs-agent-ring-tests--chat-text after)
          '("known prior reply" "review distinct thought" "reply-thinking")))))))

(ert-deftest romacs-agent-ring-log-prefix-does-not-hide-fuller-ring-message ()
  "LR-01a: Exact turn boundary cuts before the active turn so a log prefix never hides fuller ring text."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let ((session (plist-get ctx :session))
           (control (plist-get ctx :control))
           (id (plist-get ctx :id)))
       (romacs-agent-ring-tests--send-prompt session "durable")
       (romacs-agent-ring-tests--wait (lambda () (file-exists-p (expand-file-name "durable-prompt.done" control))) 5 "prompt")
       (romacs-agent-ring-tests--action control "log-prefix")
       (romacs-agent-ring-tests--action control "ring-fuller")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "actual suffix arrived")) 5 "fuller")
       (let ((chat (romacs-agent-ring-tests--board-open id)))
         (romacs-agent-ring-tests--assert-once-in-order
          (romacs-agent-ring-tests--chat-text chat)
          '("known prior reply" "prefix only then actual suffix arrived")))))))

(ert-deftest romacs-agent-ring-reattach-shows-detached-completed-turn-and-keeps-draft ()
  "LR-01b: Reattach refills an open chat with a detached unflushed turn and keeps draft and scroll."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let ((session (plist-get ctx :session))
           (control (plist-get ctx :control))
           (id (plist-get ctx :id)))
       (let ((chat (romacs-agent-ring-tests--board-open id))
             (win (selected-window))
             saved-pos)
         (set-window-buffer win chat)
         (with-current-buffer chat
           (romacs-agent-log--edit-draft (lambda () (goto-char (point-max)) (insert "keep-this-draft")))
           (goto-char (point-min))
           (should (search-forward "known prior reply" nil t))
           (setq saved-pos (match-beginning 0))
           (set-window-point win saved-pos))
         (romacs-agent-ring-tests--send-prompt session "detached-finish")
         (romacs-agent-ring-tests--wait
          (lambda ()
            (when-let* ((snap (romacs-agent--fetch-ring session)))
              (and (cl-some (lambda (r) (hash-table-p (gethash "in" r))) (plist-get snap :records))
                   (>= (romacs-agent-seq session) (gethash "seq" (plist-get snap :meta))))))
          5 "prompt recorded")
         (romacs-agent-ring-tests--drop session)
         ;; The host can record input before the harness consumes it.
         (romacs-agent-ring-tests--wait
          (lambda () (file-exists-p (expand-file-name "detached-prompt.done" control)))
          5 "detached prompt received")
         (romacs-agent-ring-tests--action control "finish-detached")
         (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-detached-finish")) 5 "retained")
         (romacs-agent--connect session 0 t)
         (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up session)) 5 "reconnect")
         (romacs-agent-ring-tests--drawn chat)
         (romacs-agent-ring-tests--assert-once-in-order
          (romacs-agent-ring-tests--chat-text chat)
          '("known prior reply" "❯ detached-finish" "reply-detached-finish"))
         (with-current-buffer chat
           (should (equal (romacs-agent-log--draft-raw) "keep-this-draft"))
           (should (<= (abs (- (window-point win) saved-pos)) 2))))))))

(ert-deftest romacs-agent-ring-cross-run-paging-and-missing-log-open-journal ()
  "LR-04: Paging across 3 paged runs keeps oldest segments; missing logs and unpaged rows open journal."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session))
            (dir (plist-get ctx :dir))
            (cfg (plist-get ctx :cfg))
            (id (plist-get ctx :id))
            (native (plist-get ctx :native))
            (log-dir (file-name-directory (plist-get ctx :log)))
            (older "a6173300-1111-4111-8111-111111111111")
            (oldest "a6174400-1111-4111-8111-111111111111")
            (romacs-agent-history-page '(1 500 1))
            (segments (list (list :harness 'claude :config-dir cfg :id "missing-old-claude")
                            (list :harness 'claude :config-dir cfg :id oldest)
                            (list :harness 'agy :config-dir cfg :id "older-agy")
                            (list :harness 'claude :config-dir cfg :id older)
                            (list :harness 'codex :config-dir cfg :id "later-codex")
                            (list :harness 'claude :config-dir cfg :id native))))
       (romacs-agent-ring-tests--write-claude-log
        (expand-file-name (concat older ".jsonl") log-dir)
        (cl-loop for i from 1 to 4 collect (list (format "u-old-%d" i) "middle prompt"
                                                 (format "m-old-%d" i) (format "middle reply %d" i))))
       (romacs-agent-ring-tests--write-claude-log
        (expand-file-name (concat oldest ".jsonl") log-dir)
        '(("u-oldest" "oldest prompt" "m-oldest" "oldest-run reply")))
       (let ((m (romacs-agent--manifest-of session)))
         (puthash "segments" (romacs-agent--segments-object segments) m)
         (romacs-agent--write-json (expand-file-name "manifest.json" dir) m))
       (romacs-agent--set-segments session segments)
       (let ((chat (romacs-agent-ring-tests--board-open id)))
         (with-current-buffer chat
           (let ((n 0))
             (while (and romacs-agent-log--from (< (cl-incf n) 30))
               (romacs-agent-log-earlier)))
           (should-not romacs-agent-log--from)
           (romacs-agent-ring-tests--assert-once-in-order
            (romacs-agent-ring-tests--chat-text chat)
            '("earlier Claude log missing: open the journal view"
              "oldest-run reply" "earlier Agy log missing: open the journal view"
              "middle reply 1" "middle reply 4"
              "earlier Codex log missing: open the journal view" "known prior reply"))
           ;; RET on the journal placeholder opens the journal view cleanly.
           (goto-char (point-min))
           (should (search-forward "earlier Codex log missing: open the journal view" nil t))
           (backward-char 4)
           (let ((jbuf (save-window-excursion (romacs-agent-log-open))))
             (should (buffer-live-p jbuf))
             (kill-buffer jbuf))))))))

(ert-deftest romacs-agent-ring-quiet-watcher-wakes-on-unattached-ring-ask ()
  "LR-06 (quiet watcher): An unloaded quiet ring session wakes when status.json reports an ask."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let (
           (romacs-agent--quiet (make-hash-table :test #'equal))
           (romacs-agent--quiet-timer nil)
           (session (plist-get ctx :session))
           (dir (plist-get ctx :dir))
           (id (plist-get ctx :id)))
       (unwind-protect
           (progn
             (romacs-agent-test-old-records session nil)
             (setf (romacs-agent-state session) 'idle)
             (romacs-agent-ring-tests--wait
              (lambda () (integerp (romacs-agent-index-quiet-p dir))) 5 "quiet idle")
             (should (integerp (romacs-agent-index-quiet-p dir)))
             (romacs-agent-ring-tests--drop session)
             (remhash id romacs-agent--sessions)
             (should (romacs-agent--unloaded-p dir))
             (should (gethash id romacs-agent--quiet))
             (romacs-agent-ring-tests--action (plist-get ctx :control) "ask")
             (romacs-agent-ring-tests--wait
              (lambda () (romacs-agent-ring-tests--snap-has session "pending-question")) 5 "ask in ring")
             (romacs-agent--quiet-tick)
             (let ((loaded (romacs-agent-loaded id)))
               (should loaded)
               (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up loaded)) 5 "reattach")
               (should (gethash "pending-question" (romacs-agent-approvals loaded)))))
         (romacs-agent--quiet-stop))))))

(ert-deftest romacs-agent-ring-warm-desktop-restore-fills-from-live-ring-not-row ()
  "LR-06 (warm view): Desktop restore fills from log pages plus live ring, never a SQLite row."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let ((session (plist-get ctx :session))
           (id (plist-get ctx :id)))
       (romacs-agent-ring-tests--send-prompt session "first")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-first")) 5 "wire reply")
       (should (romacs-agent-index-session id))
       (romacs-agent-ring-tests--drop session)
       (remhash id romacs-agent--sessions)
       (let* ((draft "unsent fixture draft")
              (chat (romacs-agent-log-desktop-restore nil nil (list :session id :draft draft))))
         (should (bufferp chat))
         (with-current-buffer chat (romacs-agent-log--ensure-filled))
         (should (string-search "reply-first" (romacs-agent-ring-tests--chat-text chat)))
         (should (with-current-buffer chat (string-search draft (buffer-string)))))))))

(ert-deftest romacs-agent-ring-kept-prompt-not-replayed-after-delete-fails ()
  "A ring echo on cold replay proves delivery after a failed deletion."
  (romacs-agent-ring-tests--with-live nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session)) (id (plist-get ctx :id))
            (dir (plist-get ctx :dir)) (control (plist-get ctx :control))
            (save (symbol-function 'romacs-agent-store--queued-write-file))
            (writes 0) warnings
            (romacs-agent-input-functions (cons (lambda (&rest _) (cl-incf writes)) romacs-agent-input-functions)))
       (should (process-get (romacs-agent-connection session) 'ring-host))
       (romacs-agent-ring-tests--send-prompt session "prime")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-prime")) 5 "prime")
       (romacs-agent-ring-tests--action control "result")
       (romacs-agent-ring-tests--wait
        (lambda () (and (romacs-agent--ready-p session) (eq (romacs-agent-state session) 'idle))) 5 "ready")
       (cl-letf (((symbol-function 'romacs-agent-store--queued-write-file)
                  (lambda (path items &rest more)
                    (if items (apply save path items more) (error "Disk full")))))
         (romacs-agent-send-later session "first")
         (romacs-agent-ring-tests--wait
          (lambda () (and (romacs-agent-ring-tests--snap-has session "reply-first")
                          (not (gethash session romacs-agent--unconfirmed)))) 5 "reply and input echo"))
       (should (= writes 1))
       (should (equal (mapcar #'car (romacs-agent-store-queued id)) '("first")))
       (romacs-agent-ring-tests--action control "result")
       (romacs-agent-ring-tests--wait
        (lambda () (equal (gethash "state" (plist-get (romacs-agent--fetch-ring session) :meta)) "idle")) 5 "idle")
       (should-not (file-exists-p (expand-file-name "journal.jsonl" dir)))
       (let ((romacs-agent-event-functions
              (cons (lambda (_s event) (when (plist-get event :unsure) (push event warnings)))
                    romacs-agent-event-functions)))
         (dotimes (_ 2)
           (romacs-agent-ring-tests--drop session)
           (remhash id romacs-agent--sessions)
           (setq session (romacs-agent--load dir))
           (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up session)) 5 "reattach")
           (should (= writes 1))
           (should-not (romacs-agent-queue session))
           (should-not (romacs-agent-store-queued id))))
       (should (= (length warnings) 1))))))

(ert-deftest romacs-agent-ring-cold-attach-and-exit-preserve-resume ()
  "LR-07: Cold-attaching to an idle ring host preserves --resume after exit via the non-empty log."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let ((session (plist-get ctx :session))
           (dir (plist-get ctx :dir))
           (id (plist-get ctx :id))
           (control (plist-get ctx :control)))
       (romacs-agent-ring-tests--send-prompt session "first")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-first")) 5 "reply")
       (romacs-agent-ring-tests--action control "flush-first")
       (romacs-agent-ring-tests--action control "result")
       (romacs-agent-ring-tests--wait
        (lambda () (equal (gethash "state" (plist-get (romacs-agent--fetch-ring session) :meta)) "idle")) 5 "idle")
       (romacs-agent-ring-tests--drop session)
       (remhash id romacs-agent--sessions)
       (setq session (romacs-agent--load dir))
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up session)) 5 "cold attach")
       (write-region "" nil (expand-file-name "exit.go" control) nil 'silent)
       (romacs-agent-ring-tests--wait (lambda () (not (process-live-p (plist-get ctx :proc)))) 5 "exited")
       (romacs-agent-ring-tests--wait (lambda () (not (process-live-p (romacs-agent-connection session)))) 5 "closed")
       (let ((argv nil))
         (cl-letf (((symbol-function 'romacs-agent--check-resume) #'ignore)
                   ((symbol-function 'romacs-agent--launch) (lambda (_ args &rest _) (setq argv args)))
                   ((symbol-function 'romacs-agent--attach) #'ignore))
           (romacs-agent-resume session))
         (should (member "--resume" argv)))))))

(ert-deftest romacs-agent-ring-sigkill-marks-unreachable-session-ended ()
  "SIGKILL: Reloading a ring session whose socket refuses and pid is gone marks it ended."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session))
            (dir (plist-get ctx :dir))
            (id (plist-get ctx :id))
            (proc (plist-get ctx :proc))
            (child (gethash "harness" (romacs-agent--read-json (expand-file-name "host.json" dir)))))
       (romacs-agent-ring-tests--send-prompt session "first")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-first")) 5 "wire reply")
       (signal-process (process-id proc) 'SIGKILL)
       (romacs-agent-ring-tests--wait (lambda () (not (process-live-p proc))) 5 "host killed")
       (when (integerp child) (ignore-errors (signal-process child 'SIGKILL)))
       (romacs-agent-ring-tests--wait (lambda () (not (process-live-p (romacs-agent-connection session)))) 5 "disconnect")
       (should (equal (gethash "state" (romacs-agent--read-status session)) "running"))
       (remhash id romacs-agent--sessions)
       (setq session (romacs-agent--load dir))
       (should (eq (romacs-agent-state session) 'ended))))))

(ert-deftest romacs-agent-ring-idle-snapshot-bounds-concurrent-append ()
  "LR3-01: Idle snapshot returns an exact byte logEnd so concurrent appends never duplicate."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session))
            (control (plist-get ctx :control))
            (id (plist-get ctx :id))
            (fill (symbol-function 'romacs-agent-log--fill-ring))
            (fired nil)
            (chat
             (cl-letf (((symbol-function 'romacs-agent-log--fill-ring)
                        (lambda (s snap)
                          (unless fired
                            (setq fired t)
                            (should (integerp (gethash "logEnd" (plist-get snap :meta))))
                            (should (stringp (gethash "logPath" (plist-get snap :meta))))
                            (romacs-agent-ring-tests--send-prompt s "race")
                            ;; Wait for independent disk append without pumping primary attachment.
                            (let ((until (+ (float-time) 5.0))
                                  (done (expand-file-name "race-prompt.done" control)))
                              (while (and (not (file-exists-p done)) (< (float-time) until)))
                              (should (file-exists-p done))))
                          (funcall fill s snap))))
               (romacs-agent-ring-tests--board-open id))))
       (should fired)
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-race")) 5 "wire")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--heard-p chat session)) 5 "drawn")
       (romacs-agent-ring-tests--assert-once-in-order
        (romacs-agent-ring-tests--chat-text chat)
        '("known prior reply" "reply-race"))))))

(ert-deftest romacs-agent-ring-chat-draws-a-reply-ahead-of-its-prompts-written-record ()
  "A harness can answer before its host records that it passed the prompt
on: the reply is drawn as it comes, once, though that record is the last."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session)) (control (plist-get ctx :control))
            (chat (romacs-agent-ring-tests--board-open (plist-get ctx :id)))
            (line (romacs-mcp--object "type" "user" "uuid" "u-race"
                                      "message" (romacs-mcp--object "role" "user" "content" "race"))))
       (romacs-agent--write-json (expand-file-name "early.json" control) line)
       ;; More than a pipe holds: its host writes on until it is read.
       (puthash "pad" (make-string 300000 ?x) line)
       (process-send-string (romacs-agent-connection session)
                            (concat (json-serialize (romacs-mcp--object "write" (json-serialize line))) "\n"))
       (romacs-agent-ring-tests--wait
        (lambda () (string-search "reply-race" (romacs-agent-ring-tests--chat-text chat))) 5 "reply")
       (write-region "" nil (expand-file-name "read" control) nil 'silent)
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "\"written\"")) 5 "written")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--heard-p chat session)) 5 "heard")
       (should (gethash "written" (car (last (plist-get (romacs-agent--fetch-ring session) :records)))))
       (should (< (buffer-local-value 'romacs-agent-log--seq chat) (romacs-agent-seq session)))
       (romacs-agent-ring-tests--assert-once-in-order
        (romacs-agent-ring-tests--chat-text chat) '("known prior reply" "reply-race"))))))

;;; A long turn, a page at a time

(defun romacs-agent-ring-tests--open-with (id records)
  "Open session ID's chat afresh, RECORDS of its ring at a time."
  (when-let* ((chat (gethash id romacs-agent-log--chats))) (kill-buffer chat))
  (let ((romacs-agent-log-ring-records records)) (romacs-agent-ring-tests--board-open id)))

(defun romacs-agent-ring-tests--page-all (chat records)
  "Read CHAT's earlier turns to the session's start, RECORDS at a time."
  (with-current-buffer chat
    (let ((romacs-agent-log-ring-records records) (pages 0))
      (while romacs-agent-log--from
        (when (> (setq pages (1+ pages)) 400) (ert-fail "earlier turns never end"))
        (romacs-agent-log-earlier))
      pages)))

(defun romacs-agent-ring-tests--with-long-turn (fn)
  "Call FN with the context of a live session whose ring holds a long turn."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let ((session (plist-get ctx :session)))
       (romacs-agent-ring-tests--send-prompt session "durable")
       (romacs-agent-ring-tests--action (plist-get ctx :control) "long-turn")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "out-29a")) 5 "long turn")
       (funcall fn ctx)))))

(ert-deftest romacs-agent-ring-long-turn-opens-on-its-last-records ()
  "A chat decodes the end of a long turn, whatever its ring holds."
  (romacs-agent-ring-tests--with-long-turn
   (lambda (ctx)
     (let* ((session (plist-get ctx :session))
            (held (length (plist-get (romacs-agent--fetch-ring session) :records)))
            (replayed 0)
            (replay (symbol-function 'romacs-agent-replay-record))
            (chat (cl-letf (((symbol-function 'romacs-agent-replay-record)
                             (lambda (copy record) (setq replayed (1+ replayed)) (funcall replay copy record))))
                    (romacs-agent-ring-tests--open-with (plist-get ctx :id) 40)))
            (text (romacs-agent-ring-tests--chat-text chat)))
       (should (> held 300))
       (should (< replayed 60))
       (should (string-search "earlier turns" text))
       (should (string-search "step-29. goes on end-29." text))
       (should-not (string-search "step-10." text))
       (should-not (string-search "known prior reply" text))))))

(ert-deftest romacs-agent-ring-long-turn-pages-to-the-same-chat ()
  "Read a page at a time, wherever pages meet, a chat says what it does whole.
Only the blank between two pages may differ, and of two calls at once,
the one drawn first."
  (romacs-agent-ring-tests--with-long-turn
   (lambda (ctx)
     (let* ((id (plist-get ctx :id))
            (said (lambda (text)
                    (replace-regexp-in-string
                     "\\(\\$ run-..b\\. · out-..b\\) \\(\\$ run-..a\\. · out-..a\\)" "\\2 \\1"
                     (string-join (split-string text) " "))))
            (whole (romacs-agent-ring-tests--chat-text (romacs-agent-ring-tests--open-with id 100000))))
       (should (string-search "known prior reply" whole))
       (should (= 1 (romacs-agent-ring-tests--count "step-00." whole)))
       (dolist (records '(3 7 10 11 12 13 40 101))
         (let ((chat (romacs-agent-ring-tests--open-with id records)))
           (should (> (romacs-agent-ring-tests--page-all chat records) 1))
           (ert-info ((format "%d records a page" records))
             (should (equal (funcall said (romacs-agent-ring-tests--chat-text chat)) (funcall said whole))))))))))

(ert-deftest romacs-agent-ring-long-reply-is-drawn-whole ()
  "A reply of more records than a page is never cut in two, nor the
output lost of a call whose message made another that went on."
  (romacs-agent-ring-tests--with-long-turn
   (lambda (ctx)
     (let ((session (plist-get ctx :session))
           (reply (mapconcat (lambda (n) (format "w%03dx" n)) (number-sequence 0 199))))
       (romacs-agent-ring-tests--action (plist-get ctx :control) "long-reply")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "two-out-b")) 5 "long reply")
       (dolist (records '(1 2 5 40 150 201 202 203 204))
         (ert-info ((format "%d records a page" records))
           (let* ((chat (romacs-agent-ring-tests--open-with (plist-get ctx :id) records))
                  (first (romacs-agent-ring-tests--chat-text chat)))
             (should (string-search "two-out-b" first))
             (should (string-search "two-b." first))
             (when (string-search "w199x" first) (should (string-search reply first)))
             (romacs-agent-ring-tests--page-all chat (max 40 records))
             (let ((text (romacs-agent-ring-tests--chat-text chat)))
               (dolist (once (list reply "two-out-a" "two-out-b" "two-a." "two-b." "known prior reply"))
                 (should (= 1 (romacs-agent-ring-tests--count once text))))))))))))

(defun romacs-agent-ring-tests--opened (id records)
  "Session ID's chat opened with its last RECORDS, and how many queries and
records of its ring that took."
  (let ((fetch (symbol-function 'romacs-agent--fetch-ring)) (queries 0) (read 0))
    (cl-letf (((symbol-function 'romacs-agent--fetch-ring)
               (lambda (&rest args)
                 (let ((snap (apply fetch args)))
                   (setq queries (1+ queries) read (+ read (length (plist-get snap :records))))
                   snap))))
      (list (romacs-agent-ring-tests--open-with id records) queries read))))

(ert-deftest romacs-agent-ring-chat-opens-within-a-long-reply ()
  "A chat opened as its agent writes a long reply shows all of it so far
from one short page, goes on with it, and pages back from its start."
  (romacs-agent-ring-tests--with-long-turn
   (lambda (ctx)
     (let ((session (plist-get ctx :session)) (control (plist-get ctx :control)) (id (plist-get ctx :id))
           (reply (lambda (to) (mapconcat (lambda (n) (format "o%03dx" n)) (number-sequence 0 to)))))
       (romacs-agent-ring-tests--action control "open-reply")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "o199x")) 5 "long reply")
       (romacs-agent-ring-tests--caught-up session)
       (pcase-let ((`(,chat ,queries ,read) (romacs-agent-ring-tests--opened id 40)))
         (should (string-search (funcall reply 199) (romacs-agent-ring-tests--chat-text chat)))
         (should (<= queries 2))
         (should (< read 40))
         (romacs-agent-ring-tests--action control "more")
         (romacs-agent-ring-tests--wait
          (lambda () (string-search (funcall reply 209) (romacs-agent-ring-tests--chat-text chat))) 5 "the rest")
         (romacs-agent-ring-tests--page-all chat 40)
         (should (equal (romacs-agent-ring-tests--said chat) (romacs-agent-ring-tests--whole id))))))))

(ert-deftest romacs-agent-ring-remote-page-begins-with-a-long-reply ()
  "A page a service reads within a long reply has all of it, and the one
before it goes on right where it begins."
  (romacs-agent-ring-tests--with-long-turn
   (lambda (ctx)
     (let* ((session (plist-get ctx :session))
            (ops (list :unit-budget 1000000 :live-peer-p #'always :epoch (lambda (_) 1) :adapter (lambda (_) "claude")
                       :bounded (lambda (events _) (romacs-agent-service--bounded events)) :token (lambda (_ _) "tok")))
            (read (lambda (upto) (romacs-agent-test-history-read nil ops session upto nil 3 40)))
            (seqs (lambda (reply) (mapcar (lambda (unit) (gethash "seq" unit)) (gethash "units" reply)))))
       (romacs-agent-ring-tests--action (plist-get ctx :control) "open-reply")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "o199x")) 5 "long reply")
       (romacs-agent-ring-tests--caught-up session)
       (let* ((last (romacs-agent-seq session)) (reply (funcall read last)) (from (gethash "from" reply))
              (before (funcall read (1- from))))
         ;; The message's start, then its 200 deltas.
         (should (= from (- last 200)))
         (should (equal (last (funcall seqs reply)) (list last)))
         (should (string-search (mapconcat (lambda (n) (format "o%03dx" n)) (number-sequence 0 199)) (json-serialize reply)))
         (should (= (car (last (funcall seqs before))) (1- from)))
         (should (string-search "out-29a" (json-serialize before)))
         (should-not (string-search "o000x" (json-serialize before))))))))

;; Codex's notifications, a host's answers made here: a reply streamed in
;; many deltas, its call, and a run of reasoning its chat draws nothing of.
(defun romacs-agent-ring-tests--codex-records ()
  "The records of a running Codex turn, oldest first."
  (let ((seq 0) (records nil))
    (cl-flet ((out (method &rest params)
                (push (romacs-mcp--object "seq" (cl-incf seq) "t" 1 "out"
                                          (romacs-mcp--object "method" method "params"
                                                              (apply #'romacs-mcp--object "threadId" "th" "turnId" "t1" params)))
                      records)))
      (out "turn/started" "turn" (romacs-mcp--object "id" "t1"))
      (dotimes (m 2)
        (dotimes (n 60) (out "item/agentMessage/delta" "itemId" (format "m%d" m) "delta" (format "r%dw%02dx" m n)))
        (out "item/completed" "item" (romacs-mcp--object
                                      "type" "agentMessage" "id" (format "m%d" m)
                                      "text" (mapconcat (lambda (n) (format "r%dw%02dx" m n)) (number-sequence 0 59)))))
      (dotimes (_ 90) (out "item/reasoning/textDelta" "itemId" "why" "delta" "hidden")))
    (nreverse records)))

(ert-deftest romacs-agent-ring-codex-turn-is-paged ()
  "A Codex turn ending in records that draw nothing opens on what it said
last, whole, and pages to all of it."
  (let* ((records (romacs-agent-ring-tests--codex-records))
         (session (romacs-agent--make :id "codex-pages" :harness 'codex :provider "codex" :title "codex"
                                      :dir temporary-file-directory))
         (reply (lambda (m) (mapconcat (lambda (n) (format "r%dw%02dx" m n)) (number-sequence 0 59))))
         (seq (length records)) (answers nil))
    (cl-letf (((symbol-function 'romacs-agent--live-host-p) (lambda (_) t))
              ((symbol-function 'romacs-agent--ring-host-p) (lambda (_) t))
              ((symbol-function 'romacs-agent-history-segment-plan) #'ignore)
              ((symbol-function 'romacs-agent--fetch-ring)
               (lambda (_ &optional query _wait)
                 (unless (eql answers 0)
                   (when answers (setq answers (1- answers)))
                   (list :meta (romacs-mcp--object "ring" t "seq" seq "firstSeq" 1 "state" "running" "selections" [])
                       :records (unless (plist-get query :meta-only)
                                  (seq-filter (lambda (record)
                                                (or (= 1 (gethash "seq" record))
                                                    (< (or (plist-get query :after) 0) (gethash "seq" record)
                                                       (1+ (or (plist-get query :upto) seq)))))
                                              records)))))))
      (dolist (page '(0 7 40 100 130 1000))
        (ert-info ((format "%d records a page" page))
          (let* ((romacs-agent-log-ring-records page)
                 (chat (romacs-agent-log-chat session)))
            (unwind-protect
                (progn
                  (should (string-search (funcall reply 1) (romacs-agent-ring-tests--chat-text chat)))
                  (romacs-agent-ring-tests--page-all chat page)
                  (let ((text (romacs-agent-ring-tests--chat-text chat)))
                    (dotimes (m 2) (should (= 1 (romacs-agent-ring-tests--count (funcall reply m) text))))
                    (should (< (string-search "r0w00x" text) (string-search "r1w00x" text)))))
              (kill-buffer chat)))))
      ;; Its host answers no more after a first page that draws nothing.
      (let* ((romacs-agent-log-ring-records 40)
             (synced 0)
             (chat (cl-letf (((symbol-function 'romacs-agent-log--sync-asks) (lambda (_) (setq synced (1+ synced)))))
                     (setq answers 2)
                     (romacs-agent-log-chat session))))
        (unwind-protect
            (with-current-buffer chat
              (should (= synced 1))
              (should-error (romacs-agent-log-earlier) :type 'user-error)
              (setq answers nil)
              (romacs-agent-log-earlier)
              (should (string-search (funcall reply 1) (romacs-agent-ring-tests--chat-text chat))))
          (kill-buffer chat))))))

(defun romacs-agent-ring-tests--pages (metas upto)
  "The queries a page of 800 records up to UPTO makes of a ring of METAS, a
fields' list for each answer, the last again after them; and its :after."
  (let* ((asked nil)
         (page (romacs-agent-ring-page
                (lambda (query then)
                  (push query asked)
                  (funcall then (list :meta (apply #'romacs-mcp--object "seq" 2000 (if (cdr metas) (pop metas) (car metas))))))
                upto 800 #'identity)))
    (list (nreverse asked) (plist-get page :after))))

(ert-deftest romacs-agent-ring-page-is-asked-again-when-the-ring-moves ()
  "Records let go between a page's two queries leave the rest to be read."
  (should (equal (romacs-agent-ring-tests--pages '(("heldSeq" 1) ("heldSeq" 501)) 1500)
                 '(((:meta-only t) (:after 700 :upto 1500 :page t)) 700)))
  (should (equal (romacs-agent-ring-tests--pages '(("heldSeq" 1) ("heldSeq" 801)) 1500)
                 '(((:meta-only t) (:after 700 :upto 1500 :page t) (:upto 1500)) nil)))
  (should (equal (romacs-agent-ring-tests--pages '(("heldSeq" 1) ("heldSeq" 1900 "seq" 2900) ("heldSeq" 1900)) nil)
                 `(((:meta-only t) (:after 1200 :upto ,most-positive-fixnum :page t) (:after 2100 :upto ,most-positive-fixnum :page t)) 2100))))

(ert-deftest romacs-agent-ring-page-begins-where-its-host-says ()
  "It follows the seq its host moved it back to, which one started before
pages does not say."
  (dolist (case '((("heldSeq" 1 "after" 40) 40 t) (("heldSeq" 1 "after" 1200) 1200 nil) (("heldSeq" 1) 1200 nil)))
    (let ((page (romacs-agent-ring-page
                 (lambda (_query then) (funcall then (list :meta (apply #'romacs-mcp--object "seq" 2000 (car case)))))
                 nil 800 #'identity)))
      (should (equal (list (plist-get page :after) (plist-get page :entry)) (cdr case))))))

(ert-deftest romacs-agent-ring-page-leaves-an-open-request-out ()
  "A request held since before its turn was logged does not say the records
after it are held; one of a host that says no more than its first is
taken for that while it waits on the user."
  (dolist (case '((("heldSeq" 1500 "firstSeq" 3) nil) (("heldSeq" 1200 "firstSeq" 3) 1200) (("heldSeq" :null "firstSeq" 3) nil)
                  (("state" "ask" "turnSeq" 1500 "firstSeq" 3) nil) (("state" "ask" "turnSeq" 1100 "firstSeq" 3) 1200)
                  (("state" "ask" "turnSeq" :null "firstSeq" 3) nil) (("state" "running" "turnSeq" 1500 "firstSeq" 3) 1200)))
    (should (eql (cadr (romacs-agent-ring-tests--pages (list (car case)) nil)) (cadr case)))))

(ert-deftest romacs-agent-ring-window-keeps-a-subagent-under-its-call ()
  "A page before the one that drew a subagent's call has its work under it."
  (let* ((call '(:type tool :state started :id "sub" :seq 2))
         (tool (lambda (seq id &rest more) (append (list :type 'tool :state 'started :id id :seq seq) more)))
         (later (romacs-agent-log-ring-window 5))
         (ends '(:type tool :state completed :id "sub" :seq 6))
         (earlier nil))
    (should-not (romacs-agent-log-ring-take later call))
    (should (equal (romacs-agent-log-ring-take later ends) (list call ends)))
    (setq earlier (romacs-agent-log-ring-window nil later))
    (should-not (romacs-agent-log-ring-take earlier call))
    (let ((one (funcall tool 3 "x" :parent "sub")) (two (funcall tool 4 "y" :parent "sub")))
      (should (equal (romacs-agent-log-ring-take earlier one) (list call one)))
      (should (equal (romacs-agent-log-ring-take earlier two) (list two))))))

(ert-deftest romacs-agent-ring-page-goes-on-in-the-log-once-pruned ()
  "Earlier records the host let go of since are read from the log."
  (romacs-agent-ring-tests--with-long-turn
   (lambda (ctx)
     (let* ((session (plist-get ctx :session))
            (chat (romacs-agent-ring-tests--open-with (plist-get ctx :id) 40)))
       (romacs-agent-ring-tests--action (plist-get ctx :control) "log-prefix")
       (romacs-agent-ring-tests--action (plist-get ctx :control) "ring-fuller")
       (romacs-agent-ring-tests--action (plist-get ctx :control) "result")
       (romacs-agent-ring-tests--wait
        (lambda () (null (plist-get (romacs-agent--fetch-ring session) :records))) 5 "pruned")
       (romacs-agent-ring-tests--page-all chat 40)
       (let ((text (romacs-agent-ring-tests--chat-text chat)))
         (should (= 1 (romacs-agent-ring-tests--count "known prior reply" text)))
         (should (= 1 (romacs-agent-ring-tests--count "prefix only" text))))))))

;;; A host slow to answer, or not heard for a while

(defun romacs-agent-ring-tests--said (chat)
  "What CHAT's transcript says, blanks aside."
  (string-join (split-string (romacs-agent-ring-tests--chat-text chat)) " "))

(defun romacs-agent-ring-tests--whole (id)
  "What session ID's chat says drawn whole."
  (let ((romacs-agent-log--chats (make-hash-table :test #'equal)))
    (let ((chat (romacs-agent-ring-tests--open-with id 100000)))
      (unwind-protect (romacs-agent-ring-tests--said chat) (kill-buffer chat)))))

(defun romacs-agent-ring-tests--missed (session fn)
  "Call FN, what SESSION's host sends meanwhile not drawn; then say that
its host was found again.  Return how many records were read for that."
  (let ((replayed 0) (replay (symbol-function 'romacs-agent-replay-record))
        (last (lambda () (gethash "seq" (plist-get (romacs-agent--fetch-ring session '(:meta-only t)) :meta)))))
    (cl-letf (((symbol-function 'romacs-agent-log-draw) #'ignore)
              ((symbol-function 'romacs-agent-log--draw-live) #'ignore))
      (funcall fn)
      (romacs-agent-ring-tests--wait (lambda () (>= (romacs-agent-seq session) (funcall last))) 5 "said"))
    (cl-letf (((symbol-function 'romacs-agent-replay-record)
               (lambda (copy record) (cl-incf replayed) (funcall replay copy record))))
      (romacs-agent-log--on-event session (list :type 'ring-reattach :host-seq (funcall last))))
    replayed))

(ert-deftest romacs-agent-ring-chat-draws-what-was-missed ()
  "The records a chat missed are drawn after what it shows, a page of them
at once and the rest behind it."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((id (plist-get ctx :id)) (session (plist-get ctx :session)) (control (plist-get ctx :control))
            (romacs-agent-log-ring-records 40)
            (chat (progn (romacs-agent-ring-tests--send-prompt session "durable")
                         (romacs-agent-ring-tests--wait
                          (lambda () (romacs-agent-ring-tests--snap-has session "durable")) 5 "prompt")
                         (romacs-agent-ring-tests--board-open id))))
       (with-current-buffer chat
         (romacs-agent-log--edit-draft (lambda () (goto-char (point-max)) (insert "a draft"))))
       (should (< 0 (romacs-agent-ring-tests--missed
                     session (lambda () (romacs-agent-ring-tests--send-prompt session "ordinal")
                               (romacs-agent-ring-tests--wait
                                (lambda () (romacs-agent-ring-tests--snap-has session "reply-ordinal")) 5 "reply")))
                  20))
       (should (equal (romacs-agent-ring-tests--said chat) (romacs-agent-ring-tests--whole id)))
       (should (< 0 (romacs-agent-ring-tests--missed
                     session (lambda () (romacs-agent-ring-tests--action control "long-turn")))
                  80))
       (should-not (string-search "step-29." (romacs-agent-ring-tests--said chat)))
       (romacs-agent-ring-tests--wait (lambda () (not (buffer-local-value 'romacs-agent-log--awaited chat))) 10 "drawn")
       (should (equal "a draft" (with-current-buffer chat (romacs-agent-log--draft-raw))))
       (should (equal (romacs-agent-ring-tests--said chat) (romacs-agent-ring-tests--whole id)))))))

(ert-deftest romacs-agent-ring-chat-goes-on-with-a-missed-codex-reply ()
  "A Codex reply cut where a chat stopped hearing it is drawn once, whole."
  (let* ((records (romacs-agent-ring-tests--codex-records)) (end 30)
         (session (romacs-agent--make :id "codex-gap" :harness 'codex :provider "codex" :title "codex"
                                      :dir temporary-file-directory)))
    (cl-letf (((symbol-function 'romacs-agent--live-host-p) (lambda (_) t))
              ((symbol-function 'romacs-agent--ring-host-p) (lambda (_) t))
              ((symbol-function 'romacs-agent-history-segment-plan) #'ignore)
              ((symbol-function 'romacs-agent--fetch-ring)
               (lambda (_ &optional query _wait)
                 (list :meta (romacs-mcp--object "ring" t "seq" end "heldSeq" 1 "state" "running")
                       :records (seq-filter (lambda (record)
                                              (let ((seq (gethash "seq" record)))
                                                (or (= seq 1) (< (or (plist-get query :after) 0) seq (1+ (min end (or (plist-get query :upto) end)))))))
                                            records)))))
      (let ((chat (romacs-agent-log-chat session)))
        (unwind-protect
            (progn
              (dolist (seq (list 50 (length records)))
                (setq end seq)
                (romacs-agent-log--on-event session (list :type 'ring-reattach :host-seq seq)))
              (dotimes (m 2)
                (should (= 1 (romacs-agent-ring-tests--count
                              (mapconcat (lambda (n) (format "r%dw%02dx" m n)) (number-sequence 0 59))
                              (romacs-agent-ring-tests--chat-text chat))))))
          (kill-buffer chat))))))

(defun romacs-agent-ring-tests--open-as-it-goes-on (ctx count silent)
  "Open the chat of CTX's session, a reply coming after each of its host's
first COUNT answers with records, none coming after those when SILENT."
  (let* ((session (plist-get ctx :session)) (said 0) (fetch (symbol-function 'romacs-agent--fetch-ring))
         (say (lambda ()
                (let ((text (format "late-%d" (cl-incf said))))
                  (romacs-agent-ring-tests--send-prompt session text)
                  (romacs-agent-ring-tests--wait
                   (lambda ()
                     (let ((snap (funcall fetch session)))
                       (and (string-search (concat "reply-" text) (json-serialize (vconcat (plist-get snap :records))))
                            (>= (romacs-agent-seq session) (gethash "seq" (plist-get snap :meta))))))
                   5 text)))))
    (cl-letf (((symbol-function 'romacs-agent--fetch-ring)
               (lambda (session &optional query wait)
                 (unless (and silent (= said count))
                   (prog1 (funcall fetch session query wait)
                     (unless (or (plist-get query :meta-only) (= said count)) (funcall say)))))))
      (romacs-agent-ring-tests--board-open (plist-get ctx :id)))))

(ert-deftest romacs-agent-ring-chat-has-what-came-while-it-was-read ()
  "What a host sends as its chat reads the ring is in the chat a moment
after it opens; when the host then falls silent, once it answers."
  (pcase-dolist (`(,count . ,silent) '((2) (1 . t)))
    (romacs-agent-ring-tests--with-live
     nil
     (lambda (ctx)
       (let ((chat (romacs-agent-ring-tests--open-as-it-goes-on ctx count silent)))
         (romacs-agent-ring-tests--wait (lambda () (not (buffer-local-value 'romacs-agent-log--awaited chat))) 10 "drawn")
         (dotimes (n count)
           (should (= 1 (romacs-agent-ring-tests--count (format "reply-late-%d" (1+ n))
                                                        (romacs-agent-ring-tests--chat-text chat))))))))))

(defun romacs-agent-ring-tests--caught-up (session)
  "Wait until SESSION has heard all its host has sent."
  (romacs-agent-ring-tests--wait
   (lambda () (>= (romacs-agent-seq session)
                  (gethash "seq" (plist-get (romacs-agent--fetch-ring session '(:meta-only t)) :meta))))
   10 "heard"))

(defun romacs-agent-ring-tests--open-late (ctx fn)
  "Open the chat of CTX's session on a busy host, whose last records come
only once FN has been called and its session has heard what that sent."
  (let* ((session (plist-get ctx :session)) (request (symbol-function 'romacs-agent--request-ring)) (late nil))
    (cl-letf (((symbol-function 'romacs-agent--request-ring)
               (lambda (session query then)
                 (funcall request session query
                          (if (or late (plist-get query :meta-only)) then
                            (lambda (snap) (setq late (lambda () (funcall then snap)))))))))
      (let ((chat (cl-letf (((symbol-function 'romacs-agent--fetch-ring) #'ignore))
                    (romacs-agent-ring-tests--board-open (plist-get ctx :id)))))
        (romacs-agent-ring-tests--wait (lambda () late) 10 "answer")
        (funcall fn)
        (romacs-agent-ring-tests--caught-up session)
        (funcall late)
        (romacs-agent-ring-tests--wait (lambda () (not (buffer-local-value 'romacs-agent-log--awaited chat))) 10 "drawn")
        chat))))

(ert-deftest romacs-agent-ring-chat-goes-on-past-a-late-answer ()
  "What a session was sent before its chat had its host's answer is drawn
too: many records, and those of a turn that ended and is logged now."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let ((session (plist-get ctx :session)) (control (plist-get ctx :control)) (romacs-agent-log-ring-records 40) chat)
       (romacs-agent-ring-tests--send-prompt session "durable")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "durable")) 5 "prompt")
       (setq chat (romacs-agent-ring-tests--open-late
                   ctx (lambda () (romacs-agent-ring-tests--action control "long-turn"))))
       (dolist (step '("step-00." "step-15." "step-29."))
         (should (= 1 (romacs-agent-ring-tests--count step (romacs-agent-ring-tests--chat-text chat)))))
       (kill-buffer chat)
       (setq chat (romacs-agent-ring-tests--open-late
                   ctx (lambda ()
                         (dolist (action '("log-prefix" "ring-fuller" "result"))
                           (romacs-agent-ring-tests--action control action))
                         (romacs-agent-ring-tests--wait
                          (lambda () (null (plist-get (romacs-agent--fetch-ring session) :records))) 5 "logged"))))
       (should (= 1 (romacs-agent-ring-tests--count "prefix only" (romacs-agent-ring-tests--chat-text chat))))))))

(ert-deftest romacs-agent-ring-chat-keeps-its-pages-over-a-gap ()
  "A chat read back to earlier turns still shows them, and once, when it
has missed more than a page."
  (romacs-agent-ring-tests--with-long-turn
   (lambda (ctx)
     (let* ((session (plist-get ctx :session)) (chat (romacs-agent-ring-tests--open-with (plist-get ctx :id) 40))
            (romacs-agent-log-ring-records 40) (at nil))
       (romacs-agent-ring-tests--page-all chat 40)
       (with-current-buffer chat
         (goto-char (point-min)) (search-forward "step-05.") (setq at (point)))
       (romacs-agent-ring-tests--missed session (lambda () (romacs-agent-ring-tests--action (plist-get ctx :control) "long-reply")))
       (romacs-agent-ring-tests--wait (lambda () (not (buffer-local-value 'romacs-agent-log--awaited chat))) 10 "drawn")
       (should (= at (with-current-buffer chat (point))))
       (dolist (once (list "step-05." "two-out-a" "two-out-b" (mapconcat (lambda (n) (format "w%03dx" n)) (number-sequence 0 199))))
         (should (= 1 (romacs-agent-ring-tests--count once (romacs-agent-ring-tests--chat-text chat)))))))))

(ert-deftest romacs-agent-ring-chat-keeps-its-pages-under-a-slow-host ()
  "A page that comes late, or not at first, is not one the ring lost."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session)) (chat (romacs-agent-ring-tests--board-open (plist-get ctx :id)))
            (request (symbol-function 'romacs-agent--request-ring)) (queries nil))
       (romacs-agent-ring-tests--send-prompt session "ordinal")
       (romacs-agent-ring-tests--wait (lambda () (string-search "reply-ordinal" (romacs-agent-ring-tests--chat-text chat))) 5 "reply")
       (cl-letf (((symbol-function 'romacs-agent--fetch-ring) #'ignore)
                 ((symbol-function 'romacs-agent--request-ring)
                  (lambda (session query then)
                    (push query queries)
                    (if (cdr queries) (funcall request session query then) (run-at-time 0 nil then nil) t))))
         (romacs-agent-log--on-event session (list :type 'ring-reattach :host-seq (+ 5 (romacs-agent-seq session))))
         (should (buffer-local-value 'romacs-agent-log--awaited chat))
         (romacs-agent-ring-tests--wait (lambda () (not (buffer-local-value 'romacs-agent-log--awaited chat))) 5 "drawn"))
       (should (equal (car queries) (cadr queries)))
       (should (integerp (plist-get (car queries) :after)))
       (should (string-search "reply-ordinal" (romacs-agent-ring-tests--chat-text chat)))))))

(ert-deftest romacs-agent-ring-chat-loses-nothing-to-a-silent-host ()
  "A chat whose host does not answer keeps what it shows, and shows a
request to the user and what no record holds as they come; its host is
asked again until it answers."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session)) (id (plist-get ctx :id)) (asked 0)
            (says (lambda (chat text) (string-search text (romacs-agent-ring-tests--chat-text chat))))
            (mute (lambda (fn)
                    (cl-letf (((symbol-function 'romacs-agent--fetch-ring) #'ignore)
                              ((symbol-function 'romacs-agent--request-ring)
                               (lambda (_ _ then) (cl-incf asked) (run-at-time 0 nil then nil) t)))
                      (funcall fn)))))
       (romacs-agent-ring-tests--send-prompt session "ordinal")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-ordinal")) 5 "reply")
       (romacs-agent-ring-tests--caught-up session)
       (let ((shown (romacs-agent-ring-tests--board-open id))
             (blank (let ((romacs-agent-log--chats (make-hash-table :test #'equal)))
                      (funcall mute (lambda () (romacs-agent-ring-tests--board-open id))))))
         (funcall mute (lambda ()
                         (romacs-agent-log--on-event session (list :type 'ring-reattach :host-seq (+ 5 (romacs-agent-seq session))))
                         (with-current-buffer shown
                           (should-error (romacs-agent-log--ring-earlier session) :type 'user-error))
                         (romacs-agent-ring-tests--wait (lambda () (>= asked 3)) 10 "asked again")
                         (should (funcall says shown "reply-ordinal"))))
         (puthash id blank romacs-agent-log--chats)
         (funcall mute (lambda ()
                         (romacs-agent--raise session (list :type 'error :text "never sent"))
                         (romacs-agent-ring-tests--action (plist-get ctx :control) "ask")
                         (romacs-agent-ring-tests--wait
                          (lambda () (buffer-local-value 'romacs-agent-log--asks blank)) 5 "request")
                         (should (funcall says blank "never sent"))
                         (should-not (funcall says blank "reply-ordinal"))))
         ;; Nothing more comes of the session: its host is asked all the same.
         (romacs-agent-ring-tests--wait (lambda () (funcall says blank "reply-ordinal")) 10 "answered")
         (should (= 1 (romacs-agent-ring-tests--count "never sent" (romacs-agent-ring-tests--chat-text blank))))
         (should (= 1 (length (buffer-local-value 'romacs-agent-log--asks blank))))
         (kill-buffer blank))))))

(defun romacs-agent-ring-tests--drawn (chat)
  "Wait until CHAT waits for its host no more."
  (romacs-agent-ring-tests--wait (lambda () (not (buffer-local-value 'romacs-agent-log--awaited chat))) 10 "drawn"))

(ert-deftest romacs-agent-ring-chat-keeps-what-an-unreached-host-gave ()
  "A host whose socket fails for a moment while its attachment lives is not
gone: its chat keeps what it shows, and has the rest once it is reached."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session)) (id (plist-get ctx :id)) (socket (romacs-agent-host-socket session)) chat)
       (romacs-agent-ring-tests--send-prompt session "ordinal")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-ordinal")) 5 "reply")
       (romacs-agent-ring-tests--caught-up session)
       (setq chat (romacs-agent-ring-tests--board-open id))
       (rename-file socket (concat socket ".away"))
       (unwind-protect
           (progn (romacs-agent-log--on-event session (list :type 'ring-reattach :host-seq (1+ (romacs-agent-seq session))))
                  (accept-process-output nil 0.2)
                  (should (string-search "reply-ordinal" (romacs-agent-ring-tests--chat-text chat)))
                  (should (buffer-local-value 'romacs-agent-log--awaited chat)))
         (rename-file (concat socket ".away") socket))
       (romacs-agent-ring-tests--send-prompt session "thinking")
       (romacs-agent-ring-tests--wait
        (lambda () (string-search "reply-thinking" (romacs-agent-ring-tests--chat-text chat))) 10 "reached")
       (romacs-agent-ring-tests--drawn chat)
       (should (equal (romacs-agent-ring-tests--said chat) (romacs-agent-ring-tests--whole id)))))))

(defun romacs-agent-ring-tests--behind (ctx fn &optional missed)
  "Open the chat of CTX's session, then call FN with it as its host, mute,
does not say what it lacks, all that was MISSED being called.  Return it
once it has that."
  (let ((session (plist-get ctx :session)) chat)
    (romacs-agent-ring-tests--send-prompt session "durable")
    (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "durable")) 5 "prompt")
    (romacs-agent-ring-tests--caught-up session)
    (setq chat (romacs-agent-ring-tests--board-open (plist-get ctx :id)))
    (when missed
      (cl-letf (((symbol-function 'romacs-agent-log--draw-live) #'ignore)) (funcall missed)))
    (cl-letf (((symbol-function 'romacs-agent--fetch-ring) #'ignore)
              ((symbol-function 'romacs-agent--request-ring) (lambda (_ _ then) (run-at-time 0 nil then nil) t)))
      (romacs-agent-log--on-event session (list :type 'ring-reattach :host-seq (1+ (romacs-agent-seq session))))
      (funcall fn chat))
    (romacs-agent-ring-tests--drawn chat)
    chat))

(ert-deftest romacs-agent-ring-chat-keeps-the-order-of-a-request-shown-early ()
  "A request shown as its host was silent, made then or missed before,
comes after the records before it."
  (dolist (missed '(nil t))
    (romacs-agent-ring-tests--with-live
     nil
     (lambda (ctx)
       (let* ((session (plist-get ctx :session))
              (ask (lambda ()
                     (romacs-agent-ring-tests--action (plist-get ctx :control) "ring-fuller")
                     (romacs-agent-ring-tests--action (plist-get ctx :control) "ask")
                     (romacs-agent-ring-tests--wait
                      (lambda () (< 0 (hash-table-count (romacs-agent-approvals session)))) 5 "ask")))
              (chat (romacs-agent-ring-tests--behind
                     ctx (lambda (chat)
                           (unless missed (funcall ask))
                           (romacs-agent-ring-tests--wait (lambda () (buffer-local-value 'romacs-agent-log--asks chat)) 5 "shown"))
                     (and missed ask))))
         (should (= 1 (length (buffer-local-value 'romacs-agent-log--asks chat))))
         (should (equal (romacs-agent-ring-tests--said chat) (romacs-agent-ring-tests--whole (plist-get ctx :id)))))))))

(ert-deftest romacs-agent-ring-chat-keeps-the-order-of-a-prompt-shown-early ()
  "A prompt drawn as it was sent comes after the records before it."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session))
            (chat (romacs-agent-ring-tests--behind
                   ctx (lambda (chat)
                         (romacs-agent-ring-tests--action (plist-get ctx :control) "ring-fuller")
                         (romacs-agent-ring-tests--action (plist-get ctx :control) "result")
                         (with-current-buffer chat
                           (romacs-agent-log--edit-draft (lambda () (goto-char (point-max)) (insert "ordinal")))
                           (romacs-agent-log--draw-sent (list :draft-id "d1") nil nil))
                         (romacs-agent-ring-tests--send-prompt session "ordinal")))))
       (romacs-agent-ring-tests--wait
        (lambda () (string-search "reply-ordinal" (romacs-agent-ring-tests--chat-text chat))) 10 "reply")
       (should (equal (romacs-agent-ring-tests--said chat) (romacs-agent-ring-tests--whole (plist-get ctx :id))))))))

(defun romacs-agent-ring-tests--sends (chat text id)
  "Send TEXT from CHAT as draft ID, accepted, its record not come yet."
  (with-current-buffer chat
    (romacs-agent-log--edit-draft (lambda () (goto-char (point-max)) (insert text)))
    (romacs-agent-log--draw-sent (list :draft-id id) nil nil)
    (romacs-agent-log--sent)))

(ert-deftest romacs-agent-ring-chat-keeps-a-prompt-until-its-record ()
  "A prompt is shown from its sending on, whatever is drawn meanwhile: the
records before it, or all of the chat afresh; and once its record is
drawn, where that is."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session)) (said (lambda (chat) (romacs-agent-ring-tests--said chat))) chat)
       (setq chat (romacs-agent-ring-tests--behind
                   ctx (lambda (chat)
                         (romacs-agent-ring-tests--action (plist-get ctx :control) "ring-fuller")
                         (romacs-agent-ring-tests--action (plist-get ctx :control) "result")
                         (romacs-agent-ring-tests--sends chat "ordinal" "d1")
                         (romacs-agent-ring-tests--sends chat "a second" "d2"))))
       (should (string-suffix-p "❯ ordinal ❯ a second" (funcall said chat)))
       (should (string-search "actual suffix" (funcall said chat)))
       (with-current-buffer chat
         (romacs-agent-log--redraw (lambda () (romacs-agent-log-source-fill romacs-agent-log--source session))))
       (should (string-suffix-p "❯ ordinal ❯ a second" (funcall said chat)))
       (should (equal '("a second" "ordinal") (seq-take (buffer-local-value 'romacs-agent-log--prompts chat) 2)))
       ;; The first one's record, among others, then the other's.
       (with-current-buffer chat (setf (romacs-agent-log-ahead-id (cadr romacs-agent-log--drawn-ahead)) "sent-ordinal"))
       (romacs-agent-ring-tests--missed
        session (lambda ()
                  (romacs-agent-ring-tests--send-prompt session "ordinal" nil "sent-ordinal")
                  (romacs-agent-ring-tests--wait
                   (lambda () (romacs-agent-ring-tests--snap-has session "reply-ordinal")) 5 "reply")))
       (romacs-agent-ring-tests--drawn chat)
       (should (string-suffix-p "❯ a second" (funcall said chat)))
       (should (= 1 (romacs-agent-ring-tests--count "❯ ordinal" (funcall said chat))))
       (should (< (string-search "❯ ordinal" (funcall said chat)) (string-search "reply-ordinal" (funcall said chat))
                  (string-search "❯ a second" (funcall said chat))))
       (should (equal (concat (romacs-agent-ring-tests--whole (plist-get ctx :id)) " ❯ a second") (funcall said chat)))))))

(ert-deftest romacs-agent-ring-chat-goes-on-above-a-sent-prompt ()
  "What a turn says before the record of a prompt sent in it is drawn above
the prompt: the rest of a reply, unbroken, and a call's output, under
its call; a gap or a chat drawn afresh changes nothing of that."
  (pcase-dolist (`(,begun ,shown ,more ,came)
                 '(("open-reply" "o199x" "more" "o199xo200x") ("call" "make-it" "call-fails" "it-failed")))
    (dolist (gap '(nil t))
      (romacs-agent-ring-tests--with-live
       nil
       (lambda (ctx)
         (let* ((session (plist-get ctx :session)) (control (plist-get ctx :control)) (id (plist-get ctx :id)) chat
                (romacs-agent-log-ring-records 1000)
                (go-on (lambda ()
                         (romacs-agent-ring-tests--action control more)
                         (romacs-agent-ring-tests--caught-up session)))
                (said (lambda () (romacs-agent-ring-tests--said chat)))
                (check (lambda ()
                         (should (string-search came (funcall said)))
                         (should (equal (funcall said) (concat (romacs-agent-ring-tests--whole id) " ❯ ordinal"))))))
           (romacs-agent-ring-tests--send-prompt session "durable")
           (romacs-agent-ring-tests--action control begun)
           (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session shown)) 5 "begun")
           (romacs-agent-ring-tests--caught-up session)
           (setq chat (romacs-agent-ring-tests--board-open id))
           (romacs-agent-ring-tests--sends chat "ordinal" "d1")
           (if gap (romacs-agent-ring-tests--missed session go-on) (funcall go-on))
           (romacs-agent-ring-tests--drawn chat)
           (funcall check)
           (romacs-agent-ring-tests--missed session (lambda () (romacs-agent-ring-tests--action control "ring-fuller")
                                                      (romacs-agent-ring-tests--caught-up session)))
           (romacs-agent-ring-tests--drawn chat)
           (funcall check)
           (with-current-buffer chat
             (romacs-agent-log--redraw (lambda () (romacs-agent-log-source-fill romacs-agent-log--source session))))
           (funcall check)))))))

(ert-deftest romacs-agent-ring-chat-has-a-request-answered-early-once ()
  "A request answered while its host was silent is drawn once, after the
records before it."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session)) (control (plist-get ctx :control))
            (pending (lambda () (hash-table-keys (romacs-agent-approvals session))))
            (chat (romacs-agent-ring-tests--behind
                   ctx (lambda (chat)
                         (dolist (action '("ring-fuller" "ask")) (romacs-agent-ring-tests--action control action))
                         (romacs-agent-ring-tests--wait (lambda () (buffer-local-value 'romacs-agent-log--asks chat)) 5 "shown")
                         (romacs-agent-respond session (car (funcall pending)) t nil 'user)
                         (romacs-agent-ring-tests--wait (lambda () (null (funcall pending))) 5 "answered")
                         (with-current-buffer chat (romacs-agent-log--show-asks session))))))
       (should-not (buffer-local-value 'romacs-agent-log--asks chat))
       (should (= 1 (romacs-agent-ring-tests--count "asked to run" (romacs-agent-ring-tests--said chat))))
       (should (equal (romacs-agent-ring-tests--said chat) (romacs-agent-ring-tests--whole (plist-get ctx :id))))))))

(ert-deftest romacs-agent-ring-chat-keeps-its-pages-under-a-sent-prompt ()
  "A gap after a prompt was sent leaves the pages read back as they are."
  (romacs-agent-ring-tests--with-long-turn
   (lambda (ctx)
     (let* ((session (plist-get ctx :session)) (romacs-agent-log-ring-records 40)
            (chat (romacs-agent-ring-tests--open-with (plist-get ctx :id) 40)))
       (romacs-agent-ring-tests--page-all chat 40)
       (romacs-agent-ring-tests--sends chat "ordinal" "sent-ordinal")
       (romacs-agent-ring-tests--missed
        session (lambda ()
                  (romacs-agent-ring-tests--send-prompt session "ordinal" nil "sent-ordinal")
                  (romacs-agent-ring-tests--wait
                   (lambda () (romacs-agent-ring-tests--snap-has session "reply-ordinal")) 5 "reply")))
       (romacs-agent-ring-tests--drawn chat)
       (dolist (once '("step-05." "↪ ordinal" "reply-ordinal"))
         (should (= 1 (romacs-agent-ring-tests--count once (romacs-agent-ring-tests--said chat)))))
       (should-not (buffer-local-value 'romacs-agent-log--drawn-ahead chat))))))

(defun romacs-agent-ring-tests--turns-while-detached (ctx texts)
  "Have CTX's session, detached, end a logged turn of each of TEXTS, sent by
another client now; then attach it."
  (let* ((session (plist-get ctx :session))
         (client (make-network-process :name "ring-other" :family 'local :noquery t :filter #'ignore
                                       :service (romacs-agent-host-socket session))))
    (unwind-protect
        (progn
          (process-send-string client "{\"attach\":{\"from\":1}}\n")
          (dolist (text texts)
            (romacs-agent-ring-tests--client-prompt client text nil nil (current-time))
            (romacs-agent-ring-tests--wait
             (lambda () (romacs-agent-ring-tests--snap-has session (concat "reply-" text))) 5 text)
            (dolist (action (list "result" (concat "flush-" text)))
              (romacs-agent-ring-tests--action (plist-get ctx :control) action))))
      (delete-process client))
    (romacs-agent--attach session)
    (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up session)) 5 "attach")))

(ert-deftest romacs-agent-ring-chat-has-each-turn-that-ended-while-detached ()
  "Of two turns that ended and were logged while a session was detached its
host replays the last at most: a chat shown all along has both, once."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session)) (id (plist-get ctx :id)) chat)
       (romacs-agent-ring-tests--send-prompt session "ordinal")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-ordinal")) 5 "reply")
       (romacs-agent-ring-tests--action (plist-get ctx :control) "result")
       (romacs-agent-ring-tests--caught-up session)
       (setq chat (romacs-agent-ring-tests--board-open id))
       (romacs-agent-ring-tests--drop session)
       (romacs-agent-ring-tests--turns-while-detached ctx '("thinking" "second"))
       (romacs-agent-ring-tests--drawn chat)
       (dolist (once '("reply-thinking" "reply-second"))
         (should (= 1 (romacs-agent-ring-tests--count once (romacs-agent-ring-tests--said chat)))))))))

(ert-deftest romacs-agent-ring-chat-finds-a-sent-prompt-in-the-log ()
  "A prompt whose record came and was let go of while its session was
detached is found in the harness's log, which has no draft id: drawn
there, once.  An older one that says the same is another."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session)) chat said)
       (romacs-agent-ring-tests--send-prompt session "first")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-first")) 5 "reply")
       (dolist (action '("result" "flush-first")) (romacs-agent-ring-tests--action (plist-get ctx :control) action))
       (romacs-agent-ring-tests--caught-up session)
       (setq chat (romacs-agent-ring-tests--board-open (plist-get ctx :id)))
       (dolist (sent '(("ordinal" . "d1") ("known prior prompt" . "d2")))
         (romacs-agent-ring-tests--sends chat (car sent) (cdr sent)))
       (romacs-agent-ring-tests--drop session)
       (romacs-agent-ring-tests--turns-while-detached ctx '("ordinal" "second"))
       (romacs-agent-ring-tests--drawn chat)
       (setq said (romacs-agent-ring-tests--said chat))
       (should (= 1 (romacs-agent-ring-tests--count "❯ ordinal" said)))
       (should (< (string-search "❯ ordinal" said) (string-search "reply-ordinal" said) (string-search "reply-second" said)))
       (should (string-suffix-p "❯ known prior prompt" said))
       (should (= 2 (romacs-agent-ring-tests--count "known prior prompt" said)))
       (should (equal '("d2") (mapcar #'romacs-agent-log-ahead-id (buffer-local-value 'romacs-agent-log--drawn-ahead chat))))))))

(defun romacs-agent-ring-tests--with-stub-host (seq answer fn)
  "Call FN with a session at SEQ and a function to answer the oldest ask its
host has, with ANSWER's status and no records; that returns nil without
one.  A caller that waits for the host gets nothing."
  (let ((session (romacs-agent--make :id "stub-host" :harness 'codex :provider "codex" :title "codex"
                                     :dir temporary-file-directory :seq seq))
        (asks nil))
    (cl-letf (((symbol-function 'romacs-agent--live-host-p) (lambda (_) t))
              ((symbol-function 'romacs-agent--ring-host-p) (lambda (_) t))
              ((symbol-function 'romacs-agent-history-segment-plan) #'ignore)
              ((symbol-function 'romacs-agent--fetch-ring) #'ignore)
              ((symbol-function 'romacs-agent--request-ring)
               (lambda (_ _ then) (setq asks (append asks (list then))))))
      (let ((chat (romacs-agent-log-chat session)))
        (unwind-protect
            (funcall fn session chat (lambda () (when-let* ((then (pop asks))) (funcall then (list :meta (funcall answer) :next #'ignore)) t)))
          (kill-buffer chat))))))

(ert-deftest romacs-agent-ring-chat-is-drawn-once-from-a-ring-behind-its-session ()
  "A ring that ends before what its session heard has no more to say."
  (romacs-agent-ring-tests--with-stub-host
   30 (lambda () (romacs-mcp--object "ring" t "seq" 20 "heldSeq" :null "state" "idle"))
   (lambda (_session chat answer)
     (let ((answers 0))
       (while (and (< answers 9) (funcall answer)) (cl-incf answers) (accept-process-output nil 0.01))
       (should (< answers 9)))
     (should-not (buffer-local-value 'romacs-agent-log--awaited chat)))))

(ert-deftest romacs-agent-ring-chat-keeps-what-no-record-holds ()
  "What came as a chat waited is drawn once each time it is drawn afresh,
and an answer to what it waited for before that changes nothing."
  (let ((seq 10) (held 1))
    (romacs-agent-ring-tests--with-stub-host
     10 (lambda () (romacs-mcp--object "ring" t "seq" seq "heldSeq" held "state" "running"))
     (lambda (session chat answer)
       (let ((shown (lambda () (romacs-agent-ring-tests--count "never sent" (romacs-agent-ring-tests--chat-text chat))))
             (late (with-current-buffer chat (romacs-agent-log--while-waiting (lambda (&rest _) (error "Late"))))))
         (romacs-agent-log--on-event session (list :type 'error :text "never sent"))
         (should (= 1 (funcall shown)))
         ;; Its session goes on past the page it gets; that is logged since.
         (setf (romacs-agent-seq session) 20)
         (while (zerop (buffer-local-value 'romacs-agent-log--seq chat)) (should (funcall answer)))
         (setq seq 20 held 18)
         (while (funcall answer) (accept-process-output nil 0.01))
         (should-not (buffer-local-value 'romacs-agent-log--awaited chat))
         (should (= 1 (funcall shown)))
         (funcall late)
         (should (= 1 (funcall shown))))))))

(ert-deftest romacs-agent-ring-chat-opened-in-a-replay-offers-an-older-request ()
  "A request before the page a chat opened with, as its session was
replayed it, is offered once it was."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let ((session (plist-get ctx :session)) (control (plist-get ctx :control))
           (romacs-agent-log-ring-records 40) (romacs-agent-log-ring-wait 10))
       (romacs-agent-ring-tests--send-prompt session "ordinal")
       (dolist (action '("ask" "long-turn")) (romacs-agent-ring-tests--action control action))
       (romacs-agent-ring-tests--caught-up session)
       (romacs-agent-ring-tests--drop session)
       (remhash (plist-get ctx :id) romacs-agent--sessions)
       (let* ((session (romacs-agent--load (plist-get ctx :dir))) (chat (romacs-agent-log-chat session)))
         (should-not (buffer-local-value 'romacs-agent-log--asks chat))
         (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up session)) 5 "attach")
         (should (= 1 (length (buffer-local-value 'romacs-agent-log--asks chat)))))))))

(ert-deftest romacs-agent-ring-chat-opened-in-a-replay-offers-its-request ()
  "A request a chat drew from the ring before its session was replayed it
is still open once it is."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let ((session (plist-get ctx :session)) (id (plist-get ctx :id)))
       (romacs-agent-ring-tests--send-prompt session "ordinal")
       (romacs-agent-ring-tests--action (plist-get ctx :control) "ask")
       (romacs-agent-ring-tests--caught-up session)
       (romacs-agent-ring-tests--drop session)
       (remhash id romacs-agent--sessions)
       (let* ((session (romacs-agent--load (plist-get ctx :dir))) (chat (romacs-agent-log-chat session))
              (asks (lambda () (mapcar #'romacs-agent-log-ask-id (buffer-local-value 'romacs-agent-log--asks chat))))
              (text (romacs-agent-ring-tests--chat-text chat)))
         (should (= 1 (length (funcall asks))))
         (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up session)) 5 "attach")
         (should (equal (funcall asks) (hash-table-keys (romacs-agent-approvals session))))
         (should (string-prefix-p (string-trim-right text) (romacs-agent-ring-tests--chat-text chat))))))))

(ert-deftest romacs-agent-ring-chat-waits-for-a-busy-host ()
  "A chat whose host does not answer yet opens at once, draws nothing its
host sends meanwhile, and holds all of it once it answers."
  (romacs-agent-ring-tests--with-long-turn
   (lambda (ctx)
     (let* ((id (plist-get ctx :id)) (session (plist-get ctx :session)) (romacs-agent-log-ring-records 800)
            (chat (cl-letf (((symbol-function 'romacs-agent--fetch-ring) #'ignore)) (romacs-agent-ring-tests--board-open id))))
       (with-current-buffer chat
         (should (eq romacs-agent-log--from 'ring))
         (should (string-search "earlier turns" (romacs-agent-ring-tests--chat-text chat)))
         (should-error (romacs-agent-log-earlier) :type 'user-error)
         (romacs-agent-log--edit-draft (lambda () (goto-char (point-max)) (insert "a draft")))
         (romacs-agent-log--draw-live session (list :type 'note :text "replayed" :seq 5 :last t))
         (should-not (string-search "replayed" (romacs-agent-ring-tests--chat-text chat))))
       (romacs-agent-ring-tests--send-prompt session "ordinal")
       (romacs-agent-ring-tests--wait
        (lambda () (string-search "reply-ordinal" (romacs-agent-ring-tests--chat-text chat))) 10 "answered")
       (should (equal "a draft" (with-current-buffer chat (romacs-agent-log--draft-raw))))
       (should (equal (romacs-agent-ring-tests--said chat) (romacs-agent-ring-tests--whole id)))))))

(ert-deftest romacs-agent-ring-chat-of-a-host-gone-is-drawn-from-its-logs ()
  "A chat that waits for a host shows what the logs have when it goes."
  (romacs-agent-ring-tests--with-long-turn
   (lambda (ctx)
     (let* ((then nil)
            (chat (cl-letf (((symbol-function 'romacs-agent--fetch-ring) #'ignore)
                            ((symbol-function 'romacs-agent--request-ring) (lambda (_session _query fn) (setq then fn) t)))
                    (romacs-agent-ring-tests--board-open (plist-get ctx :id)))))
       (cl-letf (((symbol-function 'romacs-agent--live-host-p) #'ignore)) (funcall then nil))
       (should-not (buffer-local-value 'romacs-agent-log--awaited chat))
       (should (string-search "known prior reply" (romacs-agent-ring-tests--chat-text chat)))))))

(ert-deftest romacs-agent-ring-request-is-answered-once ()
  "It is with nil by a host that says nothing, or whose connection ends,
and never when there is none."
  (let* ((run (romacs-test-socket-directory "mute")) (socket (expand-file-name "s" run))
         (session (romacs-agent--make :id "mute" :harness 'claude :provider "claude"))
         (server (make-network-process :name "mute-host" :server t :family 'local :service socket :noquery t))
         (romacs-agent--ring-silence 0.2) (answers nil)
         (ask (lambda () (romacs-agent--request-ring session nil (lambda (snap) (push snap answers))))))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--ring-host-p) (lambda (_) t))
                  ((symbol-function 'romacs-agent-host-socket) (lambda (_) socket)))
          (should (funcall ask))
          ;; Its session's records still come: it replays them.
          (dotimes (_ 10)
            (sleep-for 0.1)
            (cl-incf (romacs-agent-seq session)))
          (should-not answers)
          (romacs-agent-ring-tests--wait (lambda () answers) 5 "given up")
          (delete-process (funcall ask))
          (romacs-agent-ring-tests--wait (lambda () (cdr answers)) 5 "ended")
          (cl-letf (((symbol-function 'process-send-string) (lambda (&rest _) (error "Broken pipe"))))
            (should-not (funcall ask)))
          (sleep-for 0.5)
          (should (equal answers '(nil nil))))
      (delete-process server)
      (delete-directory run t))))

(ert-deftest romacs-agent-ring-interrupted-stream-not-pruned-by-prefix-id-or-offset ()
  "LR4-01: Neither message_start id nor assistant offset prunes an interrupted stream."
  (dolist (mode '("mid" "ordinal"))
    (romacs-agent-ring-tests--with-live
     nil
     (lambda (ctx)
       (let ((session (plist-get ctx :session))
             (control (plist-get ctx :control))
             (id (plist-get ctx :id))
             (token (concat "reply-" mode)))
         (romacs-agent-ring-tests--send-prompt session mode)
         (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session token)) 5 "delta")
         (romacs-agent-ring-tests--action control (concat "partial-" mode))
         (romacs-agent-ring-tests--action control "abort")
         (romacs-agent-ring-tests--wait
          (lambda () (equal (gethash "state" (plist-get (romacs-agent--fetch-ring session) :meta)) "idle")) 5 "abort")
         ;; Ring MUST keep the interrupted turn despite the prefix line sharing message.id/offset.
         (let* ((snap (romacs-agent--fetch-ring session))
                (fresh (romacs-agent-ring-tests--board-open id)))
           (should (equal (gethash "boundaryUuid" (plist-get snap :meta)) (concat "u-" mode)))
           (romacs-agent-ring-tests--assert-once-in-order
            (romacs-agent-ring-tests--chat-text fresh) (list "known prior reply" token))
           (kill-buffer fresh))
         ;; Once the final block and next turn's start uuid land in the log, turn 1 prunes cleanly.
         (romacs-agent-ring-tests--action control (concat "late-" mode))
         (romacs-agent-ring-tests--send-prompt session "next")
         (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-next")) 5 "next")
         (romacs-agent-ring-tests--action control "flush-next")
         (let* ((snap2 (romacs-agent--fetch-ring session))
                (after (romacs-agent-ring-tests--board-open id)))
           (should (equal (gethash "boundaryUuid" (plist-get snap2 :meta)) "u-next"))
           (romacs-agent-ring-tests--assert-once-in-order
            (romacs-agent-ring-tests--chat-text after) (list "known prior reply" token "reply-next"))))))))

(ert-deftest romacs-agent-ring-long-project-slug-uses-old-path-not-ring ()
  "LR4-04: Fresh Claude chats in >200-char project slugs launch on the old path, never --ring."
  (skip-unless (romacs-agent-ring-tests--host))
  (let* ((root (make-temp-file "romacs-long-slug-" t))
         (run (romacs-test-socket-directory "long-slug"))
         (cwd (expand-file-name (concat (make-string 210 ?d) "/checkout") root))
         (cfg (expand-file-name "claude-cfg" root))
         (control (expand-file-name "control" root))
         (script (expand-file-name "harness.py" root))
         (id "a6178888-1111-4111-8111-111111111111")
         (native "a6178889-1111-4111-8111-111111111111")
         (log (expand-file-name (concat "projects/project-slug-3f3/" native ".jsonl") cfg))
         (process-environment (append (list (concat "HOME=" root)
                                            (concat "XDG_STATE_HOME=" root "/state")
                                            (concat "XDG_RUNTIME_DIR=" run))
                                      process-environment))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent-log--chats (make-hash-table :test #'equal))

         (romacs-agent-board-source romacs-agent-log-local)
         (dir (expand-file-name id (romacs-agent--state-root)))
         (sock (romacs-agent--host-socket id))
         (config (romacs-agent--make :id id :dir dir :host-socket sock :harness 'claude
                                     :provider "claude" :config-dir cfg :cwd cwd :harness-session native))
         (proc nil) (session nil) (chat nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (make-directory cwd t)
          (make-directory control)
          (make-directory (file-name-directory sock) t)
          (romacs-agent-ring-tests--write-harness script (concat "#!/usr/bin/env python3\n"
                                                                 romacs-agent-ring-tests--control-script))
          (romacs-agent--write-json
           (expand-file-name "manifest.json" dir)
           (romacs-mcp--object "id" id "harness" "claude" "provider" "claude" "cwd" cwd
                               "configDir" cfg "title" "long project" "titleAuto" :false
                               "harnessSession" native "argv" [] "options" (romacs-mcp--object)
                               "segments" (vector (romacs-mcp--object "harness" "claude" "configDir" cfg "id" native))))
          (let ((argv (romacs-agent--host-command config (list "python3" script log control native) nil nil)))
            (should-not (member "--ring" argv))
            (should-not (member "--log" argv))
            (let ((default-directory cwd))
              (setq proc (apply #'start-process "romacs-long-slug-host" nil (car argv) (cdr argv)))))
          (romacs-agent-ring-tests--wait (lambda () (file-exists-p sock)) 5 "socket")
          (setq session (romacs-agent--load dir))
          (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up session)) 5 "attach")
          (should-not (romacs-agent--ring-host-p session))
          (romacs-agent-ring-tests--send-prompt session "first")
          (romacs-agent-ring-tests--wait
           (lambda () (with-temp-buffer
                        (let ((j (expand-file-name "journal.jsonl" dir)))
                          (when (file-exists-p j) (insert-file-contents j)))
                        (string-search "reply-first" (buffer-string))))
           5 "journal reply")
          (romacs-agent-ring-tests--action control "flush-first")
          (setq chat (romacs-agent-ring-tests--board-open id))
          (romacs-agent-ring-tests--assert-once-in-order
           (romacs-agent-ring-tests--chat-text chat) '("reply-first")))
      (when (buffer-live-p chat) (kill-buffer chat))
      (when (and session (process-live-p (romacs-agent-connection session)))
        (delete-process (romacs-agent-connection session)))
      (when (process-live-p proc) (delete-process proc))
      (delete-directory root t)
      (delete-directory run t))))

(ert-deftest romacs-agent-ring-missing-active-log-keeps-older-segment ()
  "LR3-04: A missing active log bounds only itself and leaves earlier readable segments whole."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let* ((session (plist-get ctx :session))
            (cfg (plist-get ctx :cfg))
            (id (plist-get ctx :id))
            (native (plist-get ctx :native))
            (older-id "a6173300-1111-4111-8111-111111111111")
            (older (expand-file-name (concat "projects/-test/" older-id ".jsonl") cfg)))
       (delete-file (plist-get ctx :log))
       (romacs-agent-ring-tests--write-claude-log older '(("older" "older prompt" "m-older" "readable older reply")))
       (romacs-agent--set-segments
        session (list (list :harness 'claude :config-dir cfg :id older-id)
                      (list :harness 'claude :config-dir cfg :id native)))
       (romacs-agent-ring-tests--send-prompt session "first")
       (romacs-agent-ring-tests--wait (lambda () (romacs-agent-ring-tests--snap-has session "reply-first")) 5 "active")
       (let ((chat (romacs-agent-ring-tests--board-open id)))
         (romacs-agent-ring-tests--assert-once-in-order
          (romacs-agent-ring-tests--chat-text chat)
          '("readable older reply" "reply-first"))
         (should-not (string-search "log missing" (romacs-agent-ring-tests--chat-text chat))))))))

(ert-deftest romacs-agent-ring-non-ring-host-never-receives-snapshot-probe ()
  "LR3-05: Opening a non-ring host never sends `{\"ring\":true}' over its socket."
  (skip-unless (romacs-agent-ring-tests--host))
  (let* ((host (romacs-agent-ring-tests--host))
         (root (make-temp-file "romacs-non-ring-" t))
         (run (romacs-test-socket-directory "non-ring"))
         (process-environment (append (list (concat "HOME=" root)
                                            (concat "XDG_STATE_HOME=" root "/state")
                                            (concat "XDG_RUNTIME_DIR=" run))
                                      process-environment))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (romacs-agent-board-source romacs-agent-log-local)
         (id "a6179999-1111-4111-8111-111111111111")
         (dir (expand-file-name id (romacs-agent--state-root)))
         (sock (romacs-agent--host-socket id))
         (probed nil) (proc nil) (chat nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (make-directory (file-name-directory sock) t)
          (romacs-agent--write-json
           (expand-file-name "manifest.json" dir)
           (romacs-mcp--object "id" id "harness" "claude" "provider" "claude" "cwd" root
                               "configDir" root "title" "old-host" "argv" [] "options" (romacs-mcp--object)))
          (with-temp-file (expand-file-name "journal.jsonl" dir)
            (insert "{\"seq\":1,\"t\":1.0,\"note\":{\"type\":\"run\",\"harness\":\"claude\"}}\n"
                    "{\"seq\":2,\"t\":1.0,\"in\":{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"old sentinel\"}}}\n"))
          ;; Start a non-ring host (no --ring flag): host.json has no "ring": true.
          (setq proc (romacs-agent-ring-tests--start-host host dir sock nil (list "cat")))
          (romacs-agent-ring-tests--wait (lambda () (file-exists-p sock)) 5 "socket")
          (romacs-agent-ring-tests--wait (lambda () (file-exists-p (expand-file-name "host.json" dir))) 5 "host.json")
          (let ((parse (symbol-function 'romacs-agent--ring-reply)))
            (cl-letf (((symbol-function 'romacs-agent--ring-reply)
                       (lambda (text) (setq probed text) (funcall parse text))))
              (setq chat (romacs-agent-ring-tests--board-open id))
              (should-not probed)
              (should-not (romacs-agent--fetch-ring (romacs-agent-loaded id))))))
      (when (buffer-live-p chat) (kill-buffer chat))
      (when (process-live-p proc) (delete-process proc))
      (delete-directory root t)
      (delete-directory run t))))

;;; Seeded interleaving invariant suite (DESIGN §13.22)

(defconst romacs-agent-ring-tests--interleave-script
  "import json, select, sys
from pathlib import Path

log, control, native = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
past = 'prior-a'
turns = {}
prompts = set()

def emit(out):
    print(json.dumps(out, separators=(',', ':')), flush=True)

def append_recs(recs):
    global past
    log.parent.mkdir(parents=True, exist_ok=True)
    with log.open('a', encoding='utf-8') as f:
        for r in recs:
            print(json.dumps(r, separators=(',', ':')), file=f)
    for r in recs:
        if r.get('uuid'):
            past = r['uuid']

def append_split_head(recs):
    global past
    log.parent.mkdir(parents=True, exist_ok=True)
    if len(recs) > 1:
        append_recs(recs[:-1])
    raw = (json.dumps(recs[-1], separators=(',', ':')) + '\\n').encode('utf-8')
    mid = len(raw) // 2
    with log.open('ab') as f:
        f.write(raw[:mid])
    return raw[mid:]

def handle(spec):
    global past
    op = spec['op']
    k = spec.get('k')
    if op == 'begin':
        u = spec['uuid']
        user = {'type': 'user', 'uuid': u, 'parentUuid': past,
                'timestamp': '2026-12-01T00:00:00Z', 'sessionId': native,
                'message': {'role': 'user', 'content': spec['prompt']}}
        shape = spec['shape']
        recs = [user]
        if shape == 'simple':
            a = {'type': 'assistant', 'uuid': f'a-{k}', 'parentUuid': u,
                 'message': {'id': f'm-{k}', 'role': 'assistant',
                             'content': [{'type': 'text', 'text': f'T{k}-TEXT'}]}}
            recs.append(a)
        elif shape == 'medium':
            a = {'type': 'assistant', 'uuid': f'a-{k}', 'parentUuid': u,
                 'message': {'id': f'm-{k}', 'role': 'assistant',
                             'content': [{'type': 'text', 'text': f'T{k}-MED ' + ('m' * 1100)}]}}
            recs.append(a)
        elif shape == 'thinking':
            th = {'type': 'assistant', 'uuid': f'th-{k}', 'parentUuid': u,
                  'message': {'id': f'm-{k}', 'role': 'assistant',
                              'content': [{'type': 'thinking', 'thinking': f'T{k}-THINK'}]}}
            a = {'type': 'assistant', 'uuid': f'a-{k}', 'parentUuid': f'th-{k}',
                 'message': {'id': f'm-{k}', 'role': 'assistant',
                             'content': [{'type': 'text', 'text': f'T{k}-TEXT'}]}}
            recs.extend([th, a])
        elif shape == 'multiblock':
            a = {'type': 'assistant', 'uuid': f'a-{k}', 'parentUuid': u,
                 'message': {'id': f'm-{k}', 'role': 'assistant',
                             'content': [{'type': 'text', 'text': f'T{k}-B1'},
                                         {'type': 'text', 'text': f'T{k}-B2'}]}}
            recs.append(a)
        elif shape == 'tool-ask':
            tu = {'type': 'assistant', 'uuid': f'tu-{k}', 'parentUuid': u,
                  'message': {'id': f'mt-{k}', 'role': 'assistant',
                              'content': [{'type': 'tool_use', 'id': f'tool-{k}', 'name': 'Bash',
                                           'input': {'command': f'echo TOOL{k}'}}]}}
            tr = {'type': 'user', 'uuid': f'tr-{k}', 'parentUuid': f'tu-{k}',
                  'message': {'role': 'user',
                              'content': [{'type': 'tool_result', 'tool_use_id': f'tool-{k}',
                                           'content': f'OUT{k}'}]}}
            a = {'type': 'assistant', 'uuid': f'a-{k}', 'parentUuid': f'tr-{k}',
                 'message': {'id': f'm-{k}', 'role': 'assistant',
                             'content': [{'type': 'text', 'text': f'T{k}-AFTERTOOL'}]}}
            recs.extend([tu, tr, a])
        elif shape == 'interrupted':
            th = {'type': 'assistant', 'uuid': f'th-{k}', 'parentUuid': u,
                  'message': {'id': f'm-{k}', 'role': 'assistant',
                              'content': [{'type': 'thinking', 'thinking': f'T{k}-ITHINK'}]}}
            a = {'type': 'assistant', 'uuid': f'a-{k}', 'parentUuid': f'th-{k}',
                 'message': {'id': f'm-{k}', 'role': 'assistant',
                             'content': [{'type': 'text', 'text': f'T{k}-INT'}]}}
            recs.extend([th, a])
        turns[k] = {'shape': shape, 'recs': recs, 'flushed': 0, 'split_tail': None}
        if shape == 'interrupted':
            if spec.get('with_mid', True):
                emit({'type': 'stream_event', 'event': {'type': 'message_start', 'message': {'id': f'm-{k}'}}})
            emit({'type': 'stream_event', 'event': {'type': 'content_block_delta', 'index': 0,
                  'delta': {'type': 'text_delta', 'text': f'T{k}-INT'}}})
        elif shape == 'tool-ask':
            emit(recs[1])
            emit({'type': 'control_request', 'request_id': f'ask-{k}',
                  'request': {'subtype': 'can_use_tool', 'tool_name': 'Bash',
                              'input': {'command': f'echo TOOL{k}'}}})
        else:
            for r in recs[1:]:
                emit(r)
            if spec.get('flush_now'):
                append_recs(recs)
                turns[k]['flushed'] = len(recs)
    elif op == 'tool-finish':
        t = turns[k]
        for r in t['recs'][2:]:
            emit(r)
    elif op == 'flush-prefix':
        t = turns[k]
        if t['flushed'] == 0:
            if t['shape'] in ('thinking', 'interrupted'):
                append_recs(t['recs'][:2])
                t['flushed'] = 2
            else:
                append_recs([t['recs'][0]])
                t['flushed'] = 1
    elif op == 'flush-split-head':
        t = turns[k]
        rem = t['recs'][t['flushed']:]
        if rem and t['split_tail'] is None:
            t['split_tail'] = append_split_head(rem)
    elif op == 'flush-split-tail':
        t = turns[k]
        if t['split_tail'] is not None:
            with log.open('ab') as f:
                f.write(t['split_tail'])
            t['split_tail'] = None
            t['flushed'] = len(t['recs'])
            if t['recs'][-1].get('uuid'):
                past = t['recs'][-1]['uuid']
    elif op == 'flush-all':
        t = turns[k]
        if t['split_tail'] is not None:
            with log.open('ab') as f:
                f.write(t['split_tail'])
            t['split_tail'] = None
            t['flushed'] = len(t['recs'])
        else:
            rem = t['recs'][t['flushed']:]
            if rem:
                append_recs(rem)
                t['flushed'] = len(t['recs'])
    elif op == 'result':
        emit({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': 'ok'})
    elif op == 'abort':
        emit({'type': 'result', 'subtype': 'error_during_execution', 'is_error': True, 'errors': ['interrupted']})

emit({'type': 'system', 'subtype': 'init', 'session_id': native, 'model': 'claude-test'})
while True:
    for marker in sorted(control.glob('*.json')):
        spec = json.loads(marker.read_text())
        if spec['op'] == 'begin' and spec['uuid'] not in prompts:
            break
        marker.unlink()
        handle(spec)
        (control / (marker.stem + '.done')).touch()
    if select.select([sys.stdin], [], [], 0.01)[0]:
        # Leave a prompt queued behind the handshake visible to select.
        line = sys.stdin.buffer.raw.readline()
        if not line:
            break
        message = json.loads(line)
        if message.get('type') == 'user':
            prompts.add(message['uuid'])
"
  "Seeded interleaving harness for late, prefix, thinking, multi-block,
large unevidenced, tool/approval, split JSONL, and interrupted-stream turns.")

(defun romacs-agent-ring-tests--rand (cell bound)
  "Advance LCG state in CELL and return integer in [0, BOUND)."
  (setcar cell (mod (+ (* 1103515245 (car cell)) 12345) 2147483648))
  (mod (/ (car cell) 65536) bound))

(defun romacs-agent-ring-tests--write-cmd (control stem spec)
  "Atomically write JSON command SPEC as STEM.json into CONTROL."
  (let ((tmp (expand-file-name (concat stem ".tmp") control))
        (dst (expand-file-name (concat stem ".json") control)))
    (write-region (json-serialize spec) nil tmp nil 'silent)
    (rename-file tmp dst t)))

(defun romacs-agent-ring-tests--cmd (control seq spec)
  "Send JSON command SPEC to interleaving harness CONTROL with sequence SEQ."
  (let* ((stem (format "c%04d" seq))
         (done (expand-file-name (concat stem ".done") control)))
    (romacs-agent-ring-tests--write-cmd control stem spec)
    (romacs-agent-ring-tests--wait (lambda () (file-exists-p done)) 5 stem)))

(defun romacs-agent-ring-tests--expected-tokens (k shape)
  "Expected rendered tokens for turn K of SHAPE."
  (pcase shape
    ("simple" (list (format "P%d" k) (format "T%d-TEXT" k)))
    ("medium" (list (format "P%d" k) (format "T%d-MED" k)))
    ("thinking" (list (format "P%d" k) (format "T%d-THINK" k) (format "T%d-TEXT" k)))
    ("multiblock" (list (format "P%d" k) (format "T%d-B1" k) (format "T%d-B2" k)))
    ("tool-ask" (list (format "P%d" k) (format "T%d-AFTERTOOL" k)))
    ("interrupted" (list (format "P%d" k) (format "T%d-INT" k)))))

(defun romacs-agent-ring-tests--flush-turn (control cmd-seq-cell k split-p)
  "Flush turn K on CONTROL, optionally splitting the final JSONL record."
  (if split-p
      (progn
        (romacs-agent-ring-tests--cmd control (cl-incf (car cmd-seq-cell))
                                      (romacs-mcp--object "op" "flush-split-head" "k" k))
        (romacs-agent-ring-tests--cmd control (cl-incf (car cmd-seq-cell))
                                      (romacs-mcp--object "op" "flush-split-tail" "k" k)))
    (romacs-agent-ring-tests--cmd control (cl-incf (car cmd-seq-cell))
                                  (romacs-mcp--object "op" "flush-all" "k" k))))

(defun romacs-agent-ring-tests--flush-up-to (control cmd-seq-cell unflushed-cell limit split-p)
  "Flush pending turns older than LIMIT in strict monotonic turn order."
  (let ((to-flush nil) (keep nil))
    (dolist (old (nreverse (car unflushed-cell)))
      (if (< old limit) (push old to-flush) (push old keep)))
    (setcar unflushed-cell keep)
    (dolist (old (nreverse to-flush))
      (romacs-agent-ring-tests--flush-turn control cmd-seq-cell old split-p))))

(defun romacs-agent-ring-tests--run-seed (seed)
  "Run one deterministic interleaving schedule for SEED against a real ring host."
  (let* ((rng (list (+ 17 (* seed 7919))))
         (host (romacs-agent-ring-tests--host))
         (root (make-temp-file (format "romacs-ring-s%d-" seed) t))
         (run (romacs-test-socket-directory (format "s%d" seed)))
         (cfg (expand-file-name "cfg" root))
         (control (expand-file-name "ctl" root))
         (script (expand-file-name "inter.py" root))
         (id (format "a617%04d-1111-4111-8111-111111111111" seed))
         (native (format "b617%04d-1111-4111-8111-111111111111" seed))
         (older-id (format "c617%04d-1111-4111-8111-111111111111" seed))
         (log (expand-file-name (concat "projects/-s/" native ".jsonl") cfg))
         (older-log (expand-file-name (concat "projects/-s/" older-id ".jsonl") cfg))
         (mixed (= (mod seed 2) 0))
         (missing-active (and mixed (= (mod seed 4) 0)))
         (process-environment (append (list (concat "HOME=" root)
                                            (concat "XDG_STATE_HOME=" root "/state")
                                            (concat "XDG_RUNTIME_DIR=" run))
                                      process-environment))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (romacs-agent-approval-policy 'ask)

         (romacs-agent-board-source romacs-agent-log-local)
         (dir (expand-file-name id (romacs-agent--state-root)))
         (sock (romacs-agent--host-socket id))
         (shapes ["simple" "medium" "thinking" "multiblock" "tool-ask" "interrupted"])
         (cmd-seq (list 0))
         (expected (unless missing-active (list "PRIOR-REPLY")))
         (earlier-expected (when mixed (list "OLDER-SEG-REPLY" "earlier Codex log missing: open the journal view")))
         (unflushed (list nil)) (proc nil) (chat nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (make-directory control)
          (make-directory (file-name-directory sock) t)
          (romacs-agent-ring-tests--write-harness script (concat "#!/usr/bin/env python3\n"
                                                                 romacs-agent-ring-tests--interleave-script))
          (when mixed
            (romacs-agent-ring-tests--write-claude-log older-log '(("old-u" "OLD-Q" "m-old" "OLDER-SEG-REPLY"))))
          (unless missing-active
            (romacs-agent-ring-tests--write-claude-log log '(("prior" "PRIOR-Q" "m-prior" "PRIOR-REPLY"))))
          (romacs-agent--write-json
           (expand-file-name "manifest.json" dir)
           (romacs-mcp--object
            "id" id "harness" "claude" "provider" "claude" "cwd" root
            "configDir" cfg "title" (format "seed-%d" seed) "titleAuto" :false
            "harnessSession" native
            "segments" (if mixed
                           (vector (romacs-mcp--object "harness" "claude" "configDir" cfg "id" older-id)
                                   (romacs-mcp--object "harness" "codex" "configDir" cfg "id" "codex-mid")
                                   (romacs-mcp--object "harness" "claude" "configDir" cfg "id" native))
                         (vector (romacs-mcp--object "harness" "claude" "configDir" cfg "id" native)))
            "argv" [] "options" (romacs-mcp--object)))
          (setq proc (romacs-agent-ring-tests--start-host
                      host dir sock (list "--ring" "--log" log)
                      (list "python3" script log control native)))
          (romacs-agent-ring-tests--wait (lambda () (file-exists-p sock)) 5 "socket")
          (let ((session (romacs-agent--load dir)))
            (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up session)) 5 "attach")
            (setq chat (romacs-agent-ring-tests--board-open id))
            (when missing-active
              (romacs-agent-ring-tests--assert-once-in-order
               (romacs-agent-ring-tests--chat-text chat) earlier-expected))
            (dotimes (idx 5)
              (let* ((k (1+ idx))
                     (raw-shape (cond ((and (= seed 1) (< idx 2)) "medium")
                                      ((and (= seed 2) (= idx 1)) "interrupted")
                                      ((and (= seed 3) (= idx 1)) "tool-ask")
                                      (t (aref shapes (romacs-agent-ring-tests--rand rng (length shapes))))))
                     ;; Leave room for a subsequent turn after an interrupted stream so the ring can drain idle.
                     (shape (if (and (= idx 4) (equal raw-shape "interrupted")) "simple" raw-shape))
                     (flush-mode (cond ((and (= seed 1) (< idx 2)) 3)
                                       ((equal shape "interrupted") 0)
                                       (t (romacs-agent-ring-tests--rand rng 4))))
                     (do-detach (cond ((equal shape "tool-ask") nil)
                                      (t (= (romacs-agent-ring-tests--rand rng 2) 1))))
                     (split-flush (= (romacs-agent-ring-tests--rand rng 2) 1))
                     (uuid (format "u-%d-%d" seed k))
                     (prompt-txt (format "P%d" k)))
                ;; Keep up to 2 unevidenced turns retained together before flushing the oldest.
                (when (> (length (car unflushed)) 1)
                  (let ((oldest (car (last (car unflushed)))))
                    (setcar unflushed (butlast (car unflushed)))
                    (romacs-agent-ring-tests--flush-turn control cmd-seq oldest split-flush)))
                (romacs-agent-ring-tests--send-prompt session prompt-txt uuid)
                (romacs-agent-ring-tests--wait
                 (lambda () (romacs-agent-ring-tests--snap-has session uuid)) 5 "prompt in ring")
                (when do-detach (romacs-agent-ring-tests--drop session))
                (romacs-agent-ring-tests--cmd control (cl-incf (car cmd-seq))
                                              (romacs-mcp--object "op" "begin" "k" k "uuid" uuid
                                                                  "prompt" prompt-txt "shape" shape
                                                                  "with_mid" (if (= (mod (+ seed k) 2) 0) t :false)))
                (when (equal shape "tool-ask")
                  (let ((ask-id (format "ask-%d" k)))
                    (romacs-agent-ring-tests--wait
                     (lambda () (gethash ask-id (romacs-agent-approvals session))) 5 "tool ask")
                    (romacs-agent-respond session ask-id t)
                    (romacs-agent-ring-tests--cmd control (cl-incf (car cmd-seq))
                                                  (romacs-mcp--object "op" "tool-finish" "k" k))))
                (when (= flush-mode 0)
                  (romacs-agent-ring-tests--flush-up-to control cmd-seq unflushed k split-flush)
                  (romacs-agent-ring-tests--cmd control (cl-incf (car cmd-seq))
                                                (romacs-mcp--object "op" "flush-prefix" "k" k)))
                (when (= flush-mode 1)
                  (romacs-agent-ring-tests--flush-up-to control cmd-seq unflushed k split-flush)
                  (romacs-agent-ring-tests--flush-turn control cmd-seq k split-flush))
                (romacs-agent-ring-tests--cmd control (cl-incf (car cmd-seq))
                                              (romacs-mcp--object "op" (if (equal shape "interrupted") "abort" "result")
                                                                  "k" k))
                (romacs-agent-ring-tests--wait
                 (lambda () (equal (gethash "state" (plist-get (romacs-agent--fetch-ring session) :meta)) "idle")) 5 "idle")
                (when (= flush-mode 2)
                  (romacs-agent-ring-tests--flush-up-to control cmd-seq unflushed k split-flush)
                  (romacs-agent-ring-tests--flush-turn control cmd-seq k split-flush))
                (when (memq flush-mode '(0 3))
                  (push k (car unflushed)))
                (if do-detach
                    (progn
                      (romacs-agent--connect session 0 t)
                      (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up session)) 5 "reattach")
                      (romacs-agent-ring-tests--drawn chat))
                  (romacs-agent-ring-tests--wait
                   (lambda () (romacs-agent-ring-tests--heard-p chat session)) 5 "live caught up"))
                (setq expected (append expected (romacs-agent-ring-tests--expected-tokens k shape)))
                (romacs-agent-ring-tests--assert-once-in-order (romacs-agent-ring-tests--chat-text chat) expected)
                (when (or (equal shape "interrupted") (= (romacs-agent-ring-tests--rand rng 2) 1))
                  (kill-buffer chat)
                  (setq chat (romacs-agent-ring-tests--board-open id))
                  (romacs-agent-ring-tests--assert-once-in-order (romacs-agent-ring-tests--chat-text chat) expected))))
            ;; Flush any remaining late turns, then exercise idle-snapshot-vs-concurrent-append race!
            (romacs-agent-ring-tests--flush-up-to control cmd-seq unflushed 99 t)
            (romacs-agent-ring-tests--wait
             (lambda () (null (plist-get (romacs-agent--fetch-ring session) :records)))
             5 "ring drained idle")
            (kill-buffer chat)
            (let* ((fill (symbol-function 'romacs-agent-log--fill-ring))
                   (race-fired nil)
                   (race-k 99)
                   (race-uuid (format "u-%d-race" seed)))
              (setq chat
                    (cl-letf (((symbol-function 'romacs-agent-log--fill-ring)
                               (lambda (s snap)
                                 (unless race-fired
                                   (setq race-fired t)
                                   (should (integerp (gethash "logEnd" (plist-get snap :meta))))
                                   (romacs-agent-ring-tests--send-prompt s (format "P%d" race-k) race-uuid)
                                   (let ((stem (format "c%04d" (cl-incf (car cmd-seq)))))
                                     (romacs-agent-ring-tests--write-cmd
                                      control stem
                                      (romacs-mcp--object "op" "begin" "k" race-k "uuid" race-uuid
                                                          "prompt" (format "P%d" race-k) "shape" "simple"
                                                          "flush_now" t))
                                     (let ((until (+ (float-time) 5.0))
                                           (done (expand-file-name (concat stem ".done") control)))
                                       (while (and (not (file-exists-p done)) (< (float-time) until)))
                                       (should (file-exists-p done)))))
                                 (funcall fill s snap))))
                      (romacs-agent-ring-tests--board-open id)))
              (romacs-agent-ring-tests--cmd control (cl-incf (car cmd-seq))
                                            (romacs-mcp--object "op" "result" "k" race-k))
              (romacs-agent-ring-tests--wait
               (lambda ()
                 (and (string-search (format "T%d-TEXT" race-k) (romacs-agent-ring-tests--chat-text chat))
                      (romacs-agent-ring-tests--heard-p chat session)))
               5 "race drawn")
              (setq expected (append expected (romacs-agent-ring-tests--expected-tokens race-k "simple")))
              (romacs-agent-ring-tests--assert-once-in-order (romacs-agent-ring-tests--chat-text chat) expected)
              (when earlier-expected
                (with-current-buffer chat
                  (let ((pages 0))
                    (while (and romacs-agent-log--from (< (cl-incf pages) 20))
                      (romacs-agent-log-earlier))))
                (romacs-agent-ring-tests--assert-once-in-order
                 (romacs-agent-ring-tests--chat-text chat)
                 (append earlier-expected expected))))))
      (when (buffer-live-p chat) (kill-buffer chat))
      (when-let* ((s (romacs-agent-loaded id)) (p (romacs-agent-connection s)))
        (when (process-live-p p) (delete-process p)))
      (when (process-live-p proc) (delete-process proc))
      (delete-directory root t)
      (delete-directory run t))))

(ert-deftest romacs-agent-ring-seeded-interleaving-invariants ()
  "Every turn's rows appear once and in order across seeded wire/log/reattach/interrupted interleavings."
  (skip-unless (romacs-agent-ring-tests--host))
  (dotimes (seed 12)
    (romacs-agent-ring-tests--run-seed (1+ seed))))

(provide 'romacs-agent-ring-tests)
;;; romacs-agent-ring-tests.el ends here
