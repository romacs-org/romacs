;;; romacs-agent-codex-subagent-tests.el --- A subagent's end is not its session's -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Codex reports a subagent's turns on its session's connection.  What a
;; host says of a session not loaded, and so what is done about it, goes
;; by the session's own turn alone.

;;; Code:

(require 'ert)
(require 'romacs-agent)
(require 'romacs-agent-tools)
(require 'romacs-agent-reap)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-ring-tests))

(defconst romacs-agent-codex-subagent-tests--harness
  "import json, sys
def out(**record): print(json.dumps(record, separators=(',', ':')), flush=True)
def turn(what, thread, turn_id):
    out(method='turn/' + what, params={'threadId': thread, 'turn': {'id': turn_id, 'rootTurnId': 't1', 'status': 'completed'}})
for line in sys.stdin:
    record = json.loads(line)
    method = record.get('method')
    if method == 'thread/start':
        out(id=record['id'], result={'thread': {'id': 'main'}, 'model': 'm'})
    elif method == 'turn/start':
        turn('started', 'main', 't1')
        turn('started', 'sub', 't2')
    elif method == 'sub-ends':
        turn('completed', 'sub', 't2')
        out(method='item/completed', params={'threadId': 'main', 'item': {'type': 'agentMessage', 'id': 'a', 'text': 'still at it'}})
    elif method == 'main-ends':
        turn('completed', 'main', 't1')
"
  "A Codex whose turn has a subagent, each ended when told to.")

(defun romacs-agent-codex-subagent-tests--with (fn)
  "Call FN with a settled task's id, its directory and a function sending its
harness METHOD: a live host's, its session not loaded."
  (unless (romacs-agent-ring-tests--host) (ert-skip "no ring host"))
  (let* ((root (make-temp-file "romacs-subagent-" t)) (run (romacs-test-socket-directory "suba"))
         (process-environment (append (list (concat "HOME=" root) (concat "XDG_STATE_HOME=" root "/state")
                                            (concat "XDG_RUNTIME_DIR=" run))
                                      process-environment))
         (romacs-agent--sessions (make-hash-table :test #'equal)) (romacs-agent-store--db nil)
         (id "a6179900-1111-4111-8111-111111111111") (dir (expand-file-name id (romacs-agent--state-root)))
         (sock (romacs-agent--host-socket id)) (script (expand-file-name "codex.py" root)) (host nil) (client nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (make-directory (file-name-directory sock) t)
          (romacs-agent-ring-tests--write-harness script romacs-agent-codex-subagent-tests--harness)
          (romacs-agent--write-json
           (expand-file-name "manifest.json" dir)
           (romacs-mcp--object "id" id "harness" "codex" "provider" "codex" "cwd" root "title" "sub" "titleAuto" :false
                               "argv" [] "settledSeq" romacs-agent--inactive-settlement
                               "options" (romacs-mcp--object "parent" "a6179900-2222-4222-8222-222222222222")))
          (setq host (start-process "romacs-subagent-host" nil (romacs-agent-ring-tests--host) "--dir" dir "--socket" sock
                                    "--ring" "--note" "{\"type\":\"run\",\"harness\":\"codex\",\"provider\":\"codex\"}"
                                    "--" "python3" "-u" script))
          (romacs-agent-ring-tests--wait (lambda () (and (file-exists-p sock) (romacs-agent--dir-status dir))) 10 "host")
          (setq client (make-network-process :name "romacs-subagent" :family 'local :service sock :noquery t :filter #'ignore))
          (process-send-string client "{\"attach\":{\"from\":0}}\n")
          (funcall fn id dir
                   (lambda (method)
                     (process-send-string
                      client (concat (json-serialize
                                      (romacs-mcp--object
                                       "write" (json-serialize
                                                (romacs-mcp--object "id" (concat method ":1") "method" method
                                                                    "params" (romacs-mcp--object "threadId" "main")))))
                                     "\n")))))
      (dolist (process (list client host)) (when (process-live-p process) (delete-process process)))
      (delete-directory root t)
      (delete-directory run t))))

(ert-deftest romacs-agent-codex-subagent-end-leaves-its-session-at-work ()
  "A session whose subagent ended is shown at work, wakes no parent and is
not stopped, its records are held, and all that comes with its own end."
  (romacs-agent-codex-subagent-tests--with
   (lambda (id dir send)
     (cl-letf* ((stopped 0)
                ((symbol-function 'romacs-agent--takes-ends-p) #'always)
                ((symbol-function 'romacs-agent-tools--signal-host) (lambda (&rest _) (setq stopped (1+ stopped)) t))
                (status (lambda (key) (gethash key (romacs-agent--dir-status dir))))
                (manifest (romacs-agent--read-json (expand-file-name "manifest.json" dir)))
                (owes (lambda () (romacs-agent-index--pending-end-p dir manifest (romacs-agent--dir-status dir))))
                (asked (romacs-agent--make :id id :harness 'codex :dir dir :host-socket (romacs-agent--host-socket id)))
                (held (lambda () (romacs-agent-ring-tests--snap-has asked "still at it"))))
       (funcall send "thread/start")
       (romacs-agent-ring-tests--wait (lambda () (equal (funcall status "state") "idle")) 5 "thread")
       (funcall send "turn/start")
       (romacs-agent-ring-tests--wait (lambda () (equal (funcall status "state") "running")) 5 "turn")
       (funcall send "sub-ends")
       (romacs-agent-ring-tests--wait held 5 "what it says after its subagent's end")
       (should (eq (romacs-agent-state (romacs-agent-get id t)) 'running))
       (should-not (romacs-agent-index-quiet-p dir))
       (should-not (funcall owes))
       (should-not (romacs-agent-tools--reap-host id))
       (should (= stopped 0))
       (funcall send "main-ends")
       (romacs-agent-ring-tests--wait (lambda () (equal (funcall status "state") "idle")) 5 "its own end")
       (should (= (funcall status "turns") 1))
       (should (funcall owes))
       (should (eq (romacs-agent-tools--reap-host id) 'reaped))
       (should (= stopped 1))))))

;; Codex takes back what a subagent asked, before its user answers.
(ert-deftest romacs-agent-codex-subagent-request-is-withdrawn ()
  "A request of a subagent's that Codex settles waits on nobody, and the
session, its own turn going on, is at work again."
  (let ((session (romacs-agent--make :id "ask" :harness 'codex :harness-session "main" :state 'running))
        (romacs-agent-approval-policy 'ask) (romacs-agent-event-functions nil) (seq 0))
    (cl-flet ((out (&rest fields)
                (romacs-agent--record session (romacs-mcp--object "seq" (cl-incf seq) "t" 1.0
                                                                  "out" (apply #'romacs-mcp--object fields)))))
      (out "method" "turn/started" "params"
           (romacs-mcp--object "threadId" "main" "turn" (romacs-mcp--object "id" "t1" "status" "inProgress")))
      (out "id" 7 "method" "item/commandExecution/requestApproval" "params"
           (romacs-mcp--object "threadId" "sub" "turnId" "t2" "itemId" "i" "command" "rm -r x"))
      (should (eq (romacs-agent-state session) 'waiting-approval))
      (should (= (hash-table-count (romacs-agent-approvals session)) 1))
      (out "method" "serverRequest/resolved" "params" (romacs-mcp--object "threadId" "sub" "requestId" 7))
      (should (= (hash-table-count (romacs-agent-approvals session)) 0))
      (should (eq (romacs-agent-state session) 'running)))))

(provide 'romacs-agent-codex-subagent-tests)
;;; romacs-agent-codex-subagent-tests.el ends here
