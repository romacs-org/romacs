;;; romacs-agent-index-tests.el --- Disk-backed session row readers (zero SQLite) -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Verifies the single-source disk session index (`romacs-agent-index-one' and
;; `romacs-agent-index-window') with zero SQLite calls:
;; - Every host (Claude, Codex, agy) writes `status.json' + `host.json' with a
;;   matching `hostRun' and `harness' (regardless of `ring').
;; - Pre-ring, `notesOnly', and mismatched directories derive state from
;;   `manifest.json', markers, and `journal.jsonl'.
;; - Attention-first window selection, ancestor walking, auto-grow past settled
;;   slices, rename order preservation, stop-marker watching, and archive gating.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-store)
(require 'romacs-agent-index)
(require 'romacs-agent-api)
(require 'romacs-agent-summary)
(require 'romacs-agent-board)
(require 'romacs-agent-agy)
(require 'romacs-agent-codex)
(require 'romacs-agent-service)
(require 'romacs-agent-tools)
(require 'romacs-mcp)
(require 'romacs-test-socket)
(require 'romacs-agent-test-index)

(defun romacs-agent-index-tests--socket (session)
  "Create a live host socket server for SESSION."
  (let ((socket (romacs-agent--host-socket (romacs-agent-id session))))
    (make-directory (file-name-directory socket) t)
    (make-network-process :name (concat "idx-test-" (romacs-agent-id session))
                          :family 'local :server t :service socket :noquery t)))

(defun romacs-agent-index-tests--wait (pred &optional timeout)
  "Poll PRED up to TIMEOUT seconds (default 5) while accepting process output."
  (let ((deadline (+ (float-time) (or timeout 5.0))))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (should (funcall pred))))

(defun romacs-agent-index-tests--wait-row (id pred)
  "Wait until session ID's own host has written its status and PRED holds of
its row.  A session seeded idle says so before its host has said anything,
and the file is there a moment before its change is told: only the row says
what the index knows."
  (let ((dir (expand-file-name id (romacs-agent--state-root))))
    (romacs-agent-index-tests--wait
     (lambda ()
       (let ((host (romacs-agent--read-json (expand-file-name "host.json" dir)))
             (status (romacs-agent--read-json (expand-file-name "status.json" dir))))
         (and host status (stringp (gethash "hostRun" host))
              (equal (gethash "hostRun" host) (gethash "hostRun" status))
              (funcall pred (romacs-agent-index-session id))))))))

(defun romacs-agent-index-tests--wait-state (id state)
  "Wait until session ID's own host says STATE (`romacs-agent-index-tests--wait-row')."
  (romacs-agent-index-tests--wait-row id (lambda (row) (eq state (romacs-agent-state row)))))

(defun romacs-agent-index-tests--wait-turn (id)
  "Wait until session ID's turn is over: nothing but notes follows it, so its
row and its journal, read one after the other, are of the same moment."
  (romacs-agent-index-tests--wait-row id (lambda (row) (> (or (romacs-agent-done-seq row) 0) 0))))

(defun romacs-agent-index-tests--start-real-host (dir socket script)
  "Launch real `romacs-agent-host' (non-ring) for DIR and SOCKET running python SCRIPT."
  (make-directory (file-name-directory socket) t)
  (let ((program (or (romacs-agent--found-program "romacs-agent-host")
                     (ert-fail "romacs-agent-host is neither beside this binary nor on PATH: build romacs-mcp"))))
    (make-process :name "idx-real-host" :noquery t :connection-type 'pipe
                  :command (list program "--dir" dir "--socket" socket
                                 "--" "python3" "-u" script))))

(defun romacs-agent-index-tests--send-write (client payload)
  "Send one host `write' command containing JSON PAYLOAD over CLIENT."
  (process-send-string
   client
   (concat (json-serialize (romacs-mcp--object "write" (json-serialize payload))) "\n")))

(ert-deftest romacs-agent-index-codex-host-row-without-sqlite ()
  "A real non-ring Codex `romacs-agent-host' drives status.json and board rows with 0 SQLite."
  (romacs-agent-test-index-with-no-sqlite
    (let* ((s (romacs-agent-test-index-seed root 501 'codex 'idle :project "codex-live" :title "Codex live"))
           (id (romacs-agent-id s))
           (dir (romacs-agent-dir s))
           (socket (romacs-agent--host-socket id))
           (script (expand-file-name "mock-codex.py" root))
           (host nil) (client nil))
      (with-temp-file script
        (insert
         "import json, sys\n"
         "for raw in sys.stdin:\n"
         "    msg = json.loads(raw)\n"
         "    m = msg.get('method')\n"
         "    i = msg.get('id')\n"
         "    if m == 'initialize':\n"
         "        print(json.dumps({'id': i, 'result': {}}), flush=True)\n"
         "    elif m == 'thread/start':\n"
         "        print(json.dumps({'id': i, 'result': {'thread': {'id': 'th-1'}, 'model': 'gpt-5.4'}}), flush=True)\n"
         "    elif m == 'turn/start':\n"
         "        print(json.dumps({'method': 'turn/started', 'params': {'turn': {'id': 't1'}}}), flush=True)\n"
         "        print(json.dumps({'method': 'item/commandExecution/requestApproval', 'id': 7, 'params': {}}), flush=True)\n"
         "    elif i == 7 and 'result' in msg:\n"
         "        print(json.dumps({'method': 'turn/completed', 'params': {'turn': {'id': 't1', 'status': 'completed'}}}), flush=True)\n"
         "        break\n"))
      (unwind-protect
          (progn
            (setq host (romacs-agent-index-tests--start-real-host dir socket script))
            (romacs-agent-index-tests--wait
             (lambda () (and (file-exists-p socket) (file-exists-p (expand-file-name "host.json" dir)))))
            (setq client (make-network-process :name "codex-client" :family 'local
                                               :service socket :noquery t :filter #'ignore))
            (process-send-string client "{\"attach\":{\"from\":0}}\n")
            (romacs-agent-index-tests--send-write client (romacs-mcp--object "method" "initialize" "id" "initialize:1"))
            (romacs-agent-index-tests--send-write client (romacs-mcp--object "method" "thread/start" "id" "thread/start:2"))
            (romacs-agent-index-tests--wait-state id 'idle)
            (let ((meta (romacs-agent--read-json (expand-file-name "host.json" dir))))
              (should-not (eq (gethash "ring" meta) t))
              (should (stringp (gethash "hostRun" meta))))
            (should (equal (romacs-agent-model (romacs-agent-index-session id)) "gpt-5.4"))
            (romacs-agent-index-tests--send-write client (romacs-mcp--object "method" "turn/start" "id" "turn/start:3" "params" (romacs-mcp--object "input" [])))
            (romacs-agent-index-tests--wait-state id 'waiting-approval)
            (let ((row (cl-find id (plist-get (romacs-agent-index-window 16) :rows)
                                :key #'romacs-agent-row-id :test #'equal)))
              (should row)
              (should (equal (romacs-agent-row-harness row) "codex"))
              (should (equal (romacs-agent-row-state row) "waiting-approval")))
            (should (eq (romacs-agent-summary-state-key (romacs-agent-summary id)) 'approval))
            (romacs-agent-index-tests--send-write client (romacs-mcp--object "id" 7 "result" (romacs-mcp--object "decision" "accept")))
            (romacs-agent-index-tests--wait (lambda () (not (process-live-p host))))
            (should (eq (romacs-agent-state (romacs-agent-index-session id)) 'ended)))
        (dolist (p (list client host)) (when (process-live-p p) (delete-process p)))))))

(ert-deftest romacs-agent-index-agy-host-row-without-sqlite ()
  "A real non-ring agy `romacs-agent-host' drives status.json and board rows with 0 SQLite."
  (romacs-agent-test-index-with-no-sqlite
    (let* ((s (romacs-agent-test-index-seed root 502 'agy 'idle :project "agy-live" :title "Agy live"))
           (id (romacs-agent-id s))
           (dir (romacs-agent-dir s))
           (socket (romacs-agent--host-socket id))
           (script (expand-file-name "mock-agy.py" root))
           (host nil) (client nil))
      (with-temp-file script
        (insert
         "import json, sys\n"
         "for raw in sys.stdin:\n"
         "    msg = json.loads(raw)\n"
         "    m = msg.get('method')\n"
         "    i = msg.get('id')\n"
         "    if m == 'initialize':\n"
         "        print(json.dumps({'jsonrpc': '2.0', 'id': i, 'result': {}}), flush=True)\n"
         "    elif m == 'session/new':\n"
         "        print(json.dumps({'jsonrpc': '2.0', 'id': i, 'result': {'sessionId': 'agy-1'}}), flush=True)\n"
         "    elif m == 'session/prompt':\n"
         "        print(json.dumps({'jsonrpc': '2.0', 'id': 'perm-1', 'method': 'session/request_permission', 'params': {}}), flush=True)\n"
         "    elif i == 'perm-1' and 'result' in msg:\n"
         "        print(json.dumps({'jsonrpc': '2.0', 'id': 'session/prompt:3', 'result': {'stopReason': 'end_turn'}}), flush=True)\n"
         "        break\n"))
      (unwind-protect
          (progn
            (setq host (romacs-agent-index-tests--start-real-host dir socket script))
            (romacs-agent-index-tests--wait
             (lambda () (and (file-exists-p socket) (file-exists-p (expand-file-name "host.json" dir)))))
            (setq client (make-network-process :name "agy-client" :family 'local
                                               :service socket :noquery t :filter #'ignore))
            (process-send-string client "{\"attach\":{\"from\":0}}\n")
            (romacs-agent-index-tests--send-write client (romacs-mcp--object "jsonrpc" "2.0" "method" "initialize" "id" "initialize:1"))
            (romacs-agent-index-tests--send-write client (romacs-mcp--object "jsonrpc" "2.0" "method" "session/new" "id" "session/new:2"))
            (romacs-agent-index-tests--wait-state id 'idle)
            (let ((meta (romacs-agent--read-json (expand-file-name "host.json" dir))))
              (should-not (eq (gethash "ring" meta) t))
              (should (stringp (gethash "hostRun" meta))))
            (romacs-agent-index-tests--send-write client (romacs-mcp--object "jsonrpc" "2.0" "method" "session/prompt" "id" "session/prompt:3" "params" (romacs-mcp--object "prompt" [])))
            (romacs-agent-index-tests--wait-state id 'waiting-approval)
            (let ((row (cl-find id (plist-get (romacs-agent-index-window 16) :rows)
                                :key #'romacs-agent-row-id :test #'equal)))
              (should row)
              (should (equal (romacs-agent-row-harness row) "agy"))
              (should (equal (romacs-agent-row-state row) "waiting-approval")))
            (should (eq (romacs-agent-summary-state-key (romacs-agent-summary id)) 'approval))
            (romacs-agent-index-tests--send-write client (romacs-mcp--object "jsonrpc" "2.0" "id" "perm-1" "result" (romacs-mcp--object "outcome" (romacs-mcp--object "optionId" "allow_once"))))
            (romacs-agent-index-tests--wait (lambda () (not (process-live-p host))))
            (should (eq (romacs-agent-state (romacs-agent-index-session id)) 'ended)))
        (dolist (p (list client host)) (when (process-live-p p) (delete-process p)))))))

(ert-deftest romacs-agent-index-reads-ring-sessions-without-sqlite ()
  "Validated status sessions (including markers and settled) read with 0 SQLite."
  (romacs-agent-test-index-with-no-sqlite
    (romacs-agent-test-index-seed root 1 'claude 'waiting-approval :id "s-ask" :title "Ring ask"
                                    :at 1700000100.5 :status "ask" :input 3 :done 4 :failed t)
    (romacs-agent-test-index-seed root 2 'claude 'idle :id "s-settled" :at 1700000030 :settled -1
                                    :status "idle" :done 2)
    (romacs-agent-test-index-seed root 3 'claude 'ended :id "s-reaped" :at 1700000020 :marker 'reaped
                                    :status "exited" :done 2)
    (romacs-agent-test-index-seed root 4 'claude 'running :id "s-stopped" :at 1700000010 :marker 'stopped
                                    :status "running" :done 2)
    (let ((ask (romacs-agent-get "s-ask" t))
          (settled (romacs-agent-get "s-settled" t))
          (reaped (romacs-agent-get "s-reaped" t))
          (stopped (romacs-agent-get "s-stopped" t)))
      (should (eq (romacs-agent-state ask) 'waiting-approval))
      (should (romacs-agent-failed ask))
      (should (= (romacs-agent-input-seq ask) 3))
      (should (= (romacs-agent-done-seq ask) 4))
      (should (romacs-agent-settled-p settled))
      (should (eq (romacs-agent-state reaped) 'idle))
      (should (eq (romacs-agent-state stopped) 'ended))
      (should (= 4 (length (romacs-agent-summary nil)))))))

(ert-deftest romacs-agent-index-legacy-derived-and-notes-only-fallback-without-sqlite ()
  "Pre-ring dirs, notesOnly hosts, and mismatched harnesses derive cleanly with 0 SQLite."
  (romacs-agent-test-index-with-no-sqlite
    (let ((unstarted (romacs-agent-test-index-seed root 10 'claude 'unstarted :seen nil))
          (journal (romacs-agent-test-index-seed root 11 'codex 'idle :journal t :at 1700000050))
          (stopped (romacs-agent-test-index-seed root 12 'agy 'ended :journal t :marker 'stopped))
          (reaped (romacs-agent-test-index-seed root 13 'agy 'idle :journal t :marker 'reaped))
          (cancelled (romacs-agent-test-index-seed root 14 'claude 'ended :journal t :marker 'cancelled))
          (notes (romacs-agent-test-index-seed root 15 'claude 'idle :status "ask" :notes-only t :journal t))
          (switched (romacs-agent-test-index-seed root 16 'codex 'idle :status "ask" :status-harness 'claude :journal t)))
      (should (eq (romacs-agent-state (romacs-agent-index-session (romacs-agent-id unstarted))) 'unstarted))
      (let ((j (romacs-agent-index-session (romacs-agent-id journal))))
        (should (eq (romacs-agent-state j) 'idle))
        (should (= (romacs-agent-last-time j) 1700000050.0)))
      (should (eq (romacs-agent-state (romacs-agent-index-session (romacs-agent-id stopped))) 'ended))
      (should (eq (romacs-agent-state (romacs-agent-index-session (romacs-agent-id reaped))) 'idle))
      (should (eq (romacs-agent-state (romacs-agent-index-session (romacs-agent-id cancelled))) 'ended))
      ;; Notes-only and mismatched-harness stale status.json must NOT report ask.
      (should (eq (romacs-agent-state (romacs-agent-index-session (romacs-agent-id notes))) 'idle))
      (should (eq (romacs-agent-state (romacs-agent-index-session (romacs-agent-id switched))) 'idle)))))

(ert-deftest romacs-agent-index-unloaded-sessions-say-their-turns ()
  "A row's turns are its host's count, and unknown, never zero, with none.
Asked as a task, which loads it, it says the same."
  (romacs-agent-test-index-with-no-sqlite
    (pcase-dolist (`(,n ,turns ,done ,seed ,status)
                   '((30 5 10 (:status "exited" :ring t) "completed")
                     (31 0 0 (:status "exited" :ring t) "failed")
                     ;; An older host's status says no count.
                     (32 nil 10 (:status "exited" :ring t) "completed")
                     (33 nil 0 (:status "exited" :ring t) "failed")
                     ;; A chat recorded before hosts kept a status.
                     (34 nil 10 (:journal t :marker stopped) "completed")))
      (apply #'romacs-agent-test-index-seed root n 'codex 'ended :turns turns :done done :seen done seed)
      (let* ((id (romacs-agent-test-index-id n)) (summary (romacs-agent-summary id)))
        (should-not (romacs-agent-info id :loaded))
        (should (equal (list n (romacs-agent-info id :turns)) (list n turns)))
        (should (equal (list n (romacs-agent-tools--status summary)) (list n status)))
        (should (equal (gethash "turns" (romacs-agent-tools--task summary)) (or turns :null)))
        (when (plist-get seed :ring)
          (let ((task (romacs-agent-tools--status-of (romacs-mcp--object "taskId" id))))
            (should (romacs-agent-info id :loaded))
            (should (equal (list n (gethash "turns" task) (gethash "status" task)) (list n (or turns :null) status)))
            (should (equal (list n (romacs-agent-info id :turns)) (list n turns)))))))
    ;; Loaded uncounted, it says a host's count as that comes, none asked.
    (pcase-dolist (`(,n ,turns) '((35 5) (36 0)))
      (romacs-agent-test-index-seed root n 'codex 'ended :done 10 :status "exited" :ring t)
      (let* ((id (romacs-agent-test-index-id n)) (session (romacs-agent-load-session id)))
        (should-not (romacs-agent-info id :turns))
        (romacs-agent--apply-status session (romacs-mcp--object "turns" turns))
        (should (equal (romacs-agent-info id :turns) turns))
        (should (equal (gethash "turns" (romacs-agent-tools--task (romacs-agent-summary id))) turns))))))

(ert-deftest romacs-agent-index-a-loaded-session-that-ended-keeps-its-time ()
  "No event of an ended session is replayed that would say it."
  (romacs-agent-test-index-with-no-sqlite
    (romacs-agent-test-index-seed root 1 'codex 'ended :at 1700000123 :status "exited" :ring t)
    (should (equal (romacs-agent-last-time (romacs-agent-load-session (romacs-agent-test-index-id 1))) 1700000123.0))))

(ert-deftest romacs-agent-index-board-window-and-auto-grow-without-sqlite ()
  "Initial board paint stays bounded with no `more-sessions' row and auto-grows near end."
  (romacs-agent-test-index-with-no-sqlite
    (dotimes (i 20)
      (romacs-agent-test-index-seed
       root i (pcase (mod i 3) (0 'claude) (1 'codex) (_ 'agy)) 'idle
       :project (format "proj-%02d" i)
       :title (if (= i 1) "needle-oldest-active" (format "Session %02d" i))
       :at (+ 1700000000.0 (* i 60.0)) :status "idle" :done 2))
    (let ((romacs-agent-board-window-limit 4) (listed 0))
      (cl-letf* ((orig (symbol-function 'romacs-agent-store--row-of))
                 ((symbol-function 'romacs-agent-store--row-of)
                  (lambda (row) (cl-incf listed) (funcall orig row))))
        (with-temp-buffer
          (romacs-agent-board-mode)
          (romacs-agent-board--redraw t)
          (should (= listed 4))
          (should (= 16 romacs-agent-board--more-sessions))
          (should (= 4 (seq-count (lambda (row) (eq (plist-get row :kind) 'thread)) (romacs-list-shown-rows))))
          (should-not (romacs-list--find 'more-sessions))
          (goto-char (point-max))
          (forward-line -1)
          (let ((this-command 'romacs-list-next))
            (romacs-agent-board--maybe-grow))
          (should (= 8 romacs-agent-board--window-size))
          (should (= 8 (seq-count (lambda (row) (eq (plist-get row :kind) 'thread)) (romacs-list-shown-rows))))
          (setq romacs-agent-board--words '("needle-oldest-active"))
          (romacs-agent-board--redraw)
          (should (romacs-list--find (romacs-agent-test-index-id 1))))))))

(ert-deftest romacs-agent-index-request-retries-with-loaded-and-parked-sessions ()
  (romacs-agent-test-index-with-no-sqlite
    (let* ((root (romacs-agent--state-root))
           (older (romacs-agent-test-index-seed root 1 'codex 'idle :parent "p" :request "r"))
           (newer (romacs-agent-test-index-seed root 2 'codex 'idle :parent "p" :request "r"))
           (id (romacs-agent-id newer)))
      (should (equal (romacs-agent-index-requested "p" "r") id))
      (puthash id newer romacs-agent--sessions)
      (should (equal (romacs-agent-index-requested "p" "r") (romacs-agent-id older)))
      (should (equal (romacs--agent-rows-requested root "p" "r" (list id)) (romacs-agent-id older)))
      ;; A start can finish before the worker hands its answer back.
      (let ((romacs-agent-requested-functions
             (list (lambda (_parent _request)
                     (romacs-agent--index newer)
                     (romacs-agent-id older)))))
        (should (eq newer (romacs-agent-requested "p" "r")))))))

(ert-deftest romacs-agent-index-ids-since-requested-quiet-and-settle ()
  "Statx ids/prefix/since, requested lookup, quiet-p, and settle work with 0 SQLite."
  (romacs-agent-test-index-with-no-sqlite
    (let* ((s1 (romacs-agent-test-index-seed
                root 1 'claude 'idle :id "aa000001-0000-4000-8000-000000000001"
                :at 1700000010 :status "idle" :done 7 :numbered 7))
           (s2 (romacs-agent-test-index-seed
                root 2 'codex 'idle :id "bb000002-0000-4000-8000-000000000002"
                :parent "aa000001-0000-4000-8000-000000000001" :request "req-77"
                :at 1700000020 :status "idle" :done 3 :numbered 3))
           (d1 (romacs-agent-dir s1)) (d2 (romacs-agent-dir s2)))
      (should (= 2 (hash-table-count (romacs-agent-index-ids))))
      (should (equal (romacs-agent-index-prefixed-ids "bb00") '("bb000002-0000-4000-8000-000000000002")))
      (should (equal (romacs-agent-index-requested "aa000001-0000-4000-8000-000000000001" "req-77")
                     "bb000002-0000-4000-8000-000000000002"))
      (should (eql (romacs-agent-index-quiet-p d1) 7))
      (should (romacs-agent-settle-recorded "aa000001-0000-4000-8000-000000000001"))
      (should (eq (romacs-agent-index-quiet-p d1) 'settled))
      (let ((place (cdr (romacs-agent-index-since nil))))
        (should-not (car (romacs-agent-index-since place)))
        (set-file-times (expand-file-name "status.json" d2))
        (should (equal (car (romacs-agent-index-since place))
                       '("bb000002-0000-4000-8000-000000000002")))))))

(ert-deftest romacs-agent-index-prefix-lookup-follows-its-wait ()
  (romacs-agent-test-index-with-no-sqlite
    (let ((old "aa000001-0000-4000-8000-000000000001") (new "aa000002-0000-4000-8000-000000000002"))
      (romacs-agent-test-index-seed root 1 'claude 'idle :id old :at 1700000010 :status "idle")
      (should (equal (romacs-agent-api--prefixed "aa0000") (list old)))
      ;; Recorded after a scan, found by the next.
      (romacs-agent-test-index-seed root 2 'claude 'idle :id new :at 1700000020 :status "idle")
      (should (equal (sort (romacs-agent-api--prefixed "aa0000") #'string<) (list old new)))
      (cl-letf (((symbol-function 'romacs--agent-rows-ids)
                 (lambda (&rest _) (puthash "aa000003" t romacs-agent--sessions) (list old))))
        ;; Loaded while the scan waited.
        (should (equal (sort (romacs-agent-api--prefixed "aa0000") #'string<) (list old "aa000003"))))
      (remhash "aa000003" romacs-agent--sessions)
      ;; No scan where the turn cannot wait: said so, never none.
      (cl-letf (((symbol-function 'romacs--agent-rows-ids) (lambda (&rest _) t)))
        (should-error (romacs-agent-index-prefixed-ids "aa") :type 'romacs-agent-store-unread)
        (should-error (romacs-agent-index-ids) :type 'romacs-agent-store-unread)
        ;; Nor does a title answer for a prefix not looked up.
        (cl-letf (((symbol-function 'romacs-agent-api--named) (lambda (&rest _) (list old))))
          (should-error (romacs-agent-find "aa0000") :type 'romacs-agent-store-unread))))))

(ert-deftest romacs-agent-index-a-prefix-goes-before-a-title ()
  (romacs-agent-test-index-with-no-sqlite
    (let ((named "feed0001-0000-4000-8000-000000000001") (titled "ab120002-0000-4000-8000-000000000002"))
      (romacs-agent-test-index-seed root 1 'claude 'idle :id named :at 1700000010 :status "idle")
      (romacs-agent-test-index-seed root 2 'claude 'idle :id titled :at 1700000020 :status "idle")
      (romacs-agent-rename titled "feed")
      (cl-letf (((symbol-function 'romacs-agent-index-unloaded) (lambda (&rest _) (ert-fail "Every row read"))))
        (should (equal (romacs-agent-info "feed" :id) named))
        (should (equal (save-window-excursion (romacs-agent-info "feed" :id)) named))
        ;; No prefix: the title, asked of the index; unread there, never none.
        (romacs-agent-rename titled "The title")
        (should (equal (romacs-agent-info "The title" :id) titled))
        (should-not (romacs-agent-info "No title" :id))
        (cl-letf (((symbol-function 'romacs--agent-rows-named) (lambda (&rest _) t)))
          (should-error (romacs-agent-info "The title" :id) :type 'romacs-agent-store-unread))
        ;; Renamed since it was loaded, its old title names it no more.
        (cl-letf (((symbol-function 'romacs--agent-rows-named) (lambda (&rest _) (list titled))))
          (puthash titled (romacs-agent--make :id titled :title "New") romacs-agent--sessions)
          (should-not (romacs-agent-info "The title" :id))
          (remhash titled romacs-agent--sessions))))))

(ert-deftest romacs-agent-index-request-id-survives-loading ()
  (pcase-dolist (`(,current ,legacy) '(("client" nil) ("client" "old") (:null "old") (17 "old")))
    (romacs-agent-test-index-with-no-sqlite
      (let* ((session (romacs-agent-test-index-seed (romacs-agent--state-root) 1 'claude 'idle
                                                     :parent "lead" :request current))
             (id (romacs-agent-id session))
             (options (romacs-agent--options-object (romacs-agent-options session))))
        (should (equal (gethash "clientRequestId" options) current))
        (when legacy (puthash "request" legacy options))
        (romacs-agent--manifest-put session "options" options)
        (should-not (romacs-agent-requested "lead" "old"))
        (let ((found (romacs-agent-requested "lead" "client"))
              (loaded (romacs-agent-get id)))
          (should loaded)
          (should (eq found (and (stringp current) loaded)))
          (should (eq found (romacs-agent-requested "lead" "client")))
          (should-not (romacs-agent-requested "lead" "old"))
          (should (equal (plist-get (romacs-agent-options loaded) :request)
                         (and (stringp current) current))))))))

(ert-deftest romacs-agent-index-order-follows-activity-after-rename ()
  "Renaming an older thread does not reorder it ahead of newer activity."
  (romacs-agent-test-index-with-no-sqlite
    (let* ((old (romacs-agent-test-index-seed root 20 'codex 'idle :status "idle" :at 1700000001 :project "old"))
           (_new (romacs-agent-test-index-seed root 21 'agy 'idle :status "idle" :at 1700001000 :project "new")))
      (puthash (romacs-agent-id old) old romacs-agent--sessions)
      (romacs-agent-rename (romacs-agent-id old) "Renamed without new work")
      (remhash (romacs-agent-id old) romacs-agent--sessions)
      (with-temp-buffer
        (romacs-agent-board-mode)
        (romacs-agent-board--redraw t)
        (should (equal (cl-loop for row in (romacs-list-shown-rows)
                                when (eq (plist-get row :kind) 'thread) collect (plist-get row :cwd))
                       '("/work/new" "/work/old")))))))

(ert-deftest romacs-agent-index-window-keeps-waiting-child-and-older-waiting-root ()
  "Attention-first window returns waiting children and older waiting roots; default board stays root-only."
  (romacs-agent-test-index-with-no-sqlite
    (let* ((parent (romacs-agent-test-index-seed root 30 'claude 'idle :settled -1 :status "idle" :project "waiting"))
           (child (romacs-agent-test-index-seed root 31 'codex 'waiting-approval :status "ask" :project "waiting"
                                                  :parent (romacs-agent-id parent)))
           (ask (romacs-agent-test-index-seed root 32 'agy 'waiting-approval :status "ask" :project "needs-approval"
                                                :at 1699999000))
           (procs (list (romacs-agent-index-tests--socket child) (romacs-agent-index-tests--socket ask))))
      (unwind-protect
          (progn
            (dotimes (i 65)
              (romacs-agent-test-index-seed root (+ i 100) 'claude 'idle :status "idle"
                                              :project "recent" :at (+ 1700000100 i)))
            (let ((windowed (plist-get (romacs-agent-summary-window 64) :summaries)))
              (should (eq (romacs-agent-summary-state-key
                           (cl-find (romacs-agent-id child) windowed
                                    :key #'romacs-agent-summary-id :test #'equal))
                          'approval)))
            (with-temp-buffer
              (romacs-agent-board-mode)
              (romacs-agent-board--redraw t)
              (let ((order (cl-loop for row in (romacs-list-shown-rows)
                                    when (eq (plist-get row :kind) 'thread) collect (plist-get row :cwd))))
                (should-not (cl-find (romacs-agent-id child) (romacs-list-shown-rows)
                                     :key (lambda (r) (plist-get r :id)) :test #'equal))
                (should (equal (car order) "/work/needs-approval")))))
        (mapc #'delete-process procs)))))

(ert-deftest romacs-agent-index-watcher-and-archive-gate ()
  "Polling detects external stop markers; ordinary board skips archive and SQLite."
  (romacs-agent-test-index-with-no-sqlite
    (let* ((s (romacs-agent-test-index-seed root 33 'claude 'idle :status "idle"))
           (id (romacs-agent-id s))
           (romacs-agent-service--list (romacs-agent-service--list-make))
           (romacs-agent-service--dirty nil) (romacs-agent-service--peers nil)
           (romacs-agent-service--store-place nil) (romacs-agent-service--whole-at (float-time))
           (romacs-agent-service--refresh-timer nil))
      (romacs-agent-service--catch-up)
      (let ((romacs-agent-event-functions nil)
            (romacs-agent--summaries (make-hash-table :test #'equal)))
        (romacs-agent-stop s))
      (cl-letf (((symbol-function 'romacs-agent-service--listening-p) (lambda () t)))
        (unwind-protect
            (progn
              (romacs-agent-service--poll)
              (romacs-agent-service--refresh)
              (romacs-agent-service--reconcile)
              (romacs-agent-service--refresh)
              (let ((row (gethash id (romacs-agent-service--list-rows romacs-agent-service--list))))
                (should (equal (gethash "state" row) "ended")))
              (should (eq (romacs-agent-summary-state (romacs-agent-summary id)) 'ended)))
          (when (timerp romacs-agent-service--refresh-timer)
            (cancel-timer romacs-agent-service--refresh-timer)))))
    (let ((romacs-agent-history--listing
           (list (list :path (expand-file-name "ext.jsonl" root) :harness 'claude :config-dir root
                       :id (romacs-agent-test-index-id 99) :title "External" :cwd "/work/ext" :mtime 1700000000))))
      (with-temp-buffer
        (romacs-agent-board-mode)
        (romacs-agent-board--redraw t)
        (should-not (romacs-list--find "/work/ext"))))))

(ert-deftest romacs-agent-index-a-stop-marker-is-replaced-whole ()
  "It is written beside its place and renamed into it, never in place."
  (romacs-agent-test-index-with-no-sqlite
    (let* ((create-lockfiles nil)
           (session (romacs-agent-test-index-seed root 5 'claude 'idle :status "idle" :at 1700000000))
           (dir (romacs-agent-dir session)) (file (expand-file-name "stopped" dir)))
      (romacs-agent--set-stopped session 'reaped)
      (should (eq (romacs-agent--stopped-state dir) 'idle))
      (let ((inode (file-attribute-inode-number (file-attributes file))))
        (add-name-to-file file (expand-file-name "kept" dir))
        (set-file-times dir (seconds-to-time 1700000000))
        (romacs-agent--set-stopped session t)
        (should (eq (romacs-agent--stopped-state dir) 'ended))
        (should-not (eql inode (file-attribute-inode-number (file-attributes file))))
        (should (> (float-time (file-attribute-modification-time (file-attributes dir))) 1700000000))))))

(ert-deftest romacs-agent-index-window-fills-past-settled-slice ()
  "The window passes over settled roots, however many are newer."
  (romacs-agent-test-index-with-no-sqlite
    (romacs-agent-test-index-seed root 700 'claude 'idle :status "idle" :at 1700000000 :project "older-unsettled")
    (dotimes (i 193)
      (romacs-agent-test-index-seed root (+ i 701) 'claude 'idle :status "idle" :settled -1
                                      :at (+ 1700000010 i) :project (format "settled-%03d" i)))
    (with-temp-buffer
      (romacs-agent-board-mode)
      (romacs-agent-board--redraw t)
      (should (equal (cl-loop for row in (romacs-list-shown-rows)
                              when (eq (plist-get row :kind) 'thread) collect (plist-get row :cwd))
                     '("/work/older-unsettled")))
      (should (= 0 romacs-agent-board--more-sessions)))))

(ert-deftest romacs-agent-index-pre-ring-display-time-and-host-watermark ()
  "Pre-ring window sorts by displayed time (created vs journal), and host.json advances watermark."
  (romacs-agent-test-index-with-no-sqlite
    (let* ((active (romacs-agent-test-index-seed root 900 'codex 'idle :at 1700000900 :journal t))
           (active-id (romacs-agent-id active)))
      ;; Compare peers: a never-started session outranks a read result regardless of time.
      (dotimes (i 64)
        (let ((old (romacs-agent-test-index-seed root i 'codex 'idle :at (+ 1700000000 i))))
          (set-file-times (expand-file-name "manifest.json" (romacs-agent-dir old))
                          (seconds-to-time (+ 1710000000 i)))))
      (let ((rows (plist-get (romacs-agent-index-window 64) :rows)))
        (should (equal active-id (romacs-agent-row-id (car rows)))))
      (let* ((place (cdr (romacs-agent-index-since nil)))
             (dir (romacs-agent-dir active))
             (host-file (expand-file-name "host.json" dir))
             (status-file (expand-file-name "status.json" dir))
             (tie-time (current-time)))
        (romacs-agent--write-json host-file (romacs-mcp--object "hostRun" "tie-run"))
        (set-file-times host-file tie-time)
        (let ((after-host (romacs-agent-index-since place)))
          (should (member active-id (car after-host)))
          (romacs-agent--write-json status-file (romacs-mcp--object "harness" "codex" "hostRun" "tie-run" "state" "starting"))
          (set-file-times status-file tie-time)
          (let ((after-status (romacs-agent-index-since (cdr after-host))))
            (should (member active-id (car after-status)))
            (should-not (car (romacs-agent-index-since (cdr after-status))))))))))

;;; Settled with their parent

(defun romacs-agent-index-tests--key (session)
  "SESSION's state key as every view shows it."
  (romacs-agent-summary-state-key (romacs-agent-summary (romacs-agent-id session))))

(ert-deftest romacs-agent-index-finished-children-are-settled-with-their-root ()
  "What ended well under a settled session is settled with it, at any
depth and unwritten; what goes on, asks, failed or owes its end shows."
  (romacs-agent-test-index-with-no-sqlite
    (let* ((lead (romacs-agent-test-index-seed root 1 'claude 'idle :status "idle" :settled -1))
           (id (romacs-agent-id lead))
           (child (lambda (n harness &rest keys)
                    (apply #'romacs-agent-test-index-seed root n harness 'idle :parent id keys)))
           (ring (funcall child 2 'codex :status "idle"))
           (journal (funcall child 3 'agy :journal t))
           (under (romacs-agent-test-index-seed root 4 'claude 'idle :parent (romacs-agent-id ring) :status "idle"))
           (failed (funcall child 5 'codex :status "idle" :failed "boom" :seen 5))
           (asks (funcall child 6 'claude :status "ask"))
           (owes (funcall child 7 'codex :status "idle"))
           (manifest (expand-file-name "manifest.json" (romacs-agent-dir ring)))
           (before (file-attribute-modification-time (file-attributes manifest))))
      (make-directory (expand-file-name "marks" root) t)
      (write-region "" nil (expand-file-name (format "marks/%s.owed" (romacs-agent-id owes)) root) nil 'silent)
      (dolist (session (list lead ring journal under))
        (should (eq (romacs-agent-index-tests--key session) 'settled)))
      (should (eq (romacs-agent-index-tests--key failed) 'failed))
      (should (memq (romacs-agent-index-tests--key asks) '(approval ended)))
      (should (eq (romacs-agent-index-tests--key owes) 'completed))
      (should (equal before (file-attribute-modification-time (file-attributes manifest))))
      ;; Each as a listing has it, too.
      (dolist (summary (romacs-agent-summary nil))
        (should (eq (romacs-agent-summary-state-key summary)
                    (romacs-agent-summary-state-key (romacs-agent-summary (romacs-agent-summary-id summary))))))
      ;; The end given, or the session above taken up again: they follow.
      (delete-file (expand-file-name (format "marks/%s.owed" (romacs-agent-id owes)) root))
      (should (eq (romacs-agent-index-tests--key owes) 'settled))
      (romacs-agent-test-index-seed root 1 'claude 'idle :status "idle")
      (dolist (session (list ring owes under))
        (should (eq (romacs-agent-index-tests--key session) 'completed))))))

;; A finished child still waits while a loaded worker of its own goes on.
(ert-deftest romacs-agent-index-a-settled-root-comes-with-a-child-that-waits ()
  (romacs-agent-test-index-with-no-sqlite
    (let* ((lead (romacs-agent-test-index-seed root 1 'claude 'idle :status "idle" :settled -1))
           (child (romacs-agent-test-index-seed root 2 'codex 'idle :status "idle" :parent (romacs-agent-id lead)))
           (worker (romacs-agent-test-index-seed root 3 'claude 'idle :status "idle" :parent (romacs-agent-id child)))
           (listed (lambda ()
                     (cl-find (romacs-agent-id child) (plist-get (romacs-agent-summary-window nil 'settled) :summaries)
                              :key #'romacs-agent-summary-id :test #'equal))))
      (should-not (funcall listed))
      (setf (romacs-agent-state worker) 'running)
      (puthash (romacs-agent-id worker) worker romacs-agent--sessions)
      (romacs-agent-ui--put-unloaded-waiting (romacs-agent-id child) t)
      (should (eq (romacs-agent-summary-state-key (funcall listed)) 'waiting)))))

(ert-deftest romacs-agent-index-parents-in-a-circle-are-only-known ()
  (romacs-agent-test-index-with-no-sqlite
    (let ((a (romacs-agent-test-index-id 1)) (b (romacs-agent-test-index-id 2)))
      (romacs-agent-test-index-seed root 1 'claude 'idle :status "idle" :parent b)
      (romacs-agent-test-index-seed root 2 'claude 'idle :status "idle" :parent a)
      (should (eq (romacs-agent-summary-state-key (romacs-agent-summary a)) 'completed))
      (should (= 2 (length (romacs-agent-summary nil)))))))

;;; Task lists read what they answer

(ert-deftest romacs-agent-index-task-pages-are-the-whole-list-s ()
  "Pages, and those at work, are what a list of every session filtered says."
  (romacs-agent-test-index-with-no-sqlite
    (dotimes (i 30)
      (let* ((status (pcase (mod i 5) (0 "ask") (1 "running") (_ "idle")))
             (parent (and (/= 0 (mod i 3)) (romacs-agent-test-index-id (* 3 (/ i 3)))))
             (session (romacs-agent-test-index-seed
                       root i (nth (mod i 3) '(claude codex agy)) 'idle :parent parent :status status
                       :at (+ 1700000000 (* 7 (mod (* i 11) 30))) :settled (and (or (= 0 (mod i 6)) (= 0 (mod i 11))) -1))))
        (when (= 0 (mod i 7)) (puthash (romacs-agent-id session) session romacs-agent--sessions))))
    (dolist (caller (list nil (romacs-agent-test-index-id 9)))
     (cl-letf (((symbol-function 'romacs-mcp-check-instance) #'ignore)
              ((symbol-function 'romacs-agent-tools--caller) (lambda () caller)))
      (let* ((every (romacs-agent-tools--listing))
             (page (lambda (&rest pairs)
                     (let ((answer (romacs-agent-tools--list (apply #'romacs-mcp--object pairs))))
                       (cons (gethash "total" answer)
                             (mapcar (lambda (row) (gethash "taskId" row)) (gethash "tasks" answer))))))
             (expected (lambda (all offset limit keep)
                         (let ((found (sort (seq-filter (lambda (summary)
                                                          (and (romacs-agent-tools--listed-p summary caller all)
                                                               (funcall keep summary)))
                                                        every)
                                            (lambda (a b) (> (romacs-agent-summary-last-time a)
                                                             (romacs-agent-summary-last-time b))))))
                           (cons (length found) (mapcar #'romacs-agent-summary-id
                                                        (seq-take (nthcdr offset found) limit)))))))
        (dolist (all '(t nil))
          (dolist (offset '(0 3 18 40))
            (should (equal (funcall page "all" (or all :false) "limit" 4 "offset" offset)
                           (funcall expected all offset 4 #'always)))
            (should (equal (funcall page "all" (or all :false) "limit" 4 "offset" offset "titleContains" "SESSION 1")
                           (funcall expected all offset 4
                                    (lambda (summary) (string-prefix-p "Session 1" (romacs-agent-summary-title summary)))))))
          (should (equal (funcall page "all" (or all :false) "status" "active")
                         (funcall expected all 0 50
                                  (lambda (summary)
                                    (member (romacs-agent-tools--status summary) '("running" "waiting" "watching"))))))))))))

(ert-deftest romacs-agent-index-full-boards-are-the-whole-list-s ()
  "The Settled view and filters show each root, and what goes on under it,
as a board of every session recorded would."
  (romacs-agent-test-index-with-no-sqlite
    (make-directory (expand-file-name "marks" root) t)
    (let ((marks nil))
      (dotimes (i 60)
        (let* ((parent (and (/= 0 (mod i 4)) (romacs-agent-test-index-id (if (= 3 (mod i 4)) (1- i) (* 4 (/ i 4))))))
               (session (romacs-agent-test-index-seed
                         root i (nth (mod i 3) '(claude codex agy)) 'idle :parent parent
                         :status (pcase (mod i 7) (0 "ask") (1 "running") (2 nil) (_ "idle"))
                         :at (+ 1700000000 (* 7 (mod (* i 11) 60)))
                         :seen (and (/= 2 (mod i 7)) 5) :failed (and (= 3 (mod i 9)) "boom") :settled (and (< (mod i 8) 5) (/= 0 (mod i 5)) (= 0 (mod i 4)) -1))))
          (when (= 2 (mod i 9))
            (write-region "" nil (expand-file-name (format "marks/%s.owed" (romacs-agent-id session)) root) nil 'silent))
          (when (= 0 (mod i 13)) (puthash (romacs-agent-id session) session romacs-agent--sessions))))
      (with-temp-buffer
        (let ((romacs-agent-board-source romacs-agent-log-local)
              (every (romacs-agent-summary nil)))
          (pcase-dolist (`(,settled . ,words) `((t) (t "session") (nil "session") (nil "session 4")
                                                (nil ,(concat "parent:" (romacs-agent-test-index-id 20)))))
            (setq romacs-agent-board--settled settled romacs-agent-board--words words romacs-agent-board--listing nil)
            (cl-flet ((shown (rows) (mapcar (lambda (row)
                                              (list (plist-get row :id) (plist-get row :key)
                                                    (sort (mapcar #'symbol-name (plist-get row :children)) #'string<)))
                                            rows)))
              (let ((rows (shown (romacs-agent-board--listing-rows (romacs-agent-board--listing romacs-agent-board-source)
                                                                   (romacs-agent-board--view)))))
                (should rows)
                (setq marks (append (mapcan (lambda (row) (copy-sequence (nth 2 row))) rows) marks))
                (should (equal rows (shown (romacs-agent-board-rows every nil (romacs-agent-board--view)))))))))
        ;; The store has each case the views tell apart.
        (should (cl-subsetp '("completed" "failed" "unstarted") marks :test #'equal))))))

(ert-deftest romacs-agent-index-unread-store-is-said-never-none ()
  "Where the store is not read and the turn cannot wait, nothing is none."
  (romacs-agent-test-index-with-no-sqlite
    (let ((session (romacs-agent-test-index-seed root 1 'claude 'idle :status "idle" :title "Mine")))
      (cl-letf (((symbol-function 'romacs--agent-rows-window) (lambda (&rest _) t))
                ((symbol-function 'romacs--agent-rows-all) (lambda (&rest _) t))
                ((symbol-function 'romacs--agent-rows-named) (lambda (&rest _) t))
                ((symbol-function 'romacs--agent-rows-ids) (lambda (&rest _) t))
                ((symbol-function 'romacs--agent-rows-since) (lambda (&rest _) t))
                ((symbol-function 'romacs--agent-rows-requested) (lambda (&rest _) t)))
        (dolist (form '((romacs-agent-index-window 4) (romacs-agent-index-unloaded) (romacs-agent-index-unloaded "p")
                        (romacs-agent-index-named 'title "Mine") (romacs-agent-index-prefixed-ids "0") (romacs-agent-index-ids)
                        (romacs-agent-index-since 0) (romacs-agent-index-requested "p" "r") (romacs-agent-index-under "p")))
          (should-error (eval form t) :type 'romacs-agent-store-unread))
        ;; One named in full is still answered, and a board says it paints less.
        (should (romacs-agent-summary (romacs-agent-id session)))
        (let ((romacs-agent-index-held t))
          (should (plist-get (romacs-agent-summary-window 4) :unread)))
        (should-error (romacs-agent-summary-window 4) :type 'romacs-agent-store-unread)
        ;; Its rows as they were, and made again by the next batch.
        (let ((parent (romacs-agent--make :id "p" :crew (romacs-agent-crew-fill (romacs-agent-crew--make) '((:tool "job" :key idle)))))
              (romacs-agent-ui--children-changed (make-hash-table :test #'eq)) (romacs-agent-ui--children-timer t))
          (romacs-agent-ui--summarize-children parent)
          (should (equal (romacs-agent-children-rows parent) '((:tool "job" :key idle))))
          (should (gethash parent romacs-agent-ui--children-changed)))))))

(defun romacs-agent-index-tests--write-parity-script (path)
  "Write Python protocol fixture driving Claude, Codex, and agy parity cases to PATH."
  (with-temp-file path
    (insert
     "import json, sys, time\n"
     "mode = sys.argv[1]\n"
     "emit = lambda obj: print(json.dumps(obj), flush=True)\n"
     "if mode == 'exec':\n"
     "    emit({'type': 'thread.started', 'thread_id': 'exec-1'})\n"
     "    emit({'type': 'turn.started'})\n"
     "    time.sleep(0.2)\n"
     "    emit({'type': 'turn.failed', 'error': {'message': 'exec boom'}})\n"
     "    sys.exit(1)\n"
     "if mode == 'claude-ring':\n"
     "    emit({'type': 'system', 'subtype': 'init', 'session_id': 'cl-1', 'model': 'claude-haiku'})\n"
     "prompts = []\n"
     "for raw in sys.stdin:\n"
     "    m = json.loads(raw)\n"
     "    meth, ident = m.get('method'), m.get('id')\n"
     "    if mode == 'claude-ring':\n"
     "        if m.get('type') == 'user':\n"
     "            if sys.argv[2:] == ['hold']: continue\n"
     "            emit({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': 'ok'})\n"
     "            break\n"
     "    elif meth == 'initialize': emit({'jsonrpc': '2.0', 'id': ident, 'result': {}})\n"
     "    elif meth == 'thread/start': emit({'id': ident, 'result': {'thread': {'id': 'th-1'}, 'model': 'gpt-5.4'}})\n"
     "    elif meth == 'session/new':\n"
     "        if mode == 'agy-auth': emit({'jsonrpc': '2.0', 'id': ident, 'error': {'code': -32000, 'message': 'auth_required'}})\n"
     "        else: emit({'jsonrpc': '2.0', 'id': ident, 'result': {'sessionId': 'agy-1'}})\n"
     "    elif meth == 'turn/start':\n"
     "        emit({'method': 'turn/started', 'params': {'turn': {'id': 't1'}}})\n"
     "        if mode == 'codex-plan':\n"
     "            emit({'method': 'item/completed', 'params': {'item': {'id': 'p1', 'type': 'plan', 'text': '1. Plan'}, 'turnId': 't1'}})\n"
     "            emit({'method': 'turn/completed', 'params': {'turn': {'id': 't1', 'status': 'completed'}}})\n"
     "        elif mode == 'codex-fail':\n"
     "            emit({'method': 'turn/completed', 'params': {'turn': {'id': 't1', 'status': 'failed', 'error': {'message': 'app boom'}}}})\n"
     "        elif mode == 'codex-ok':\n"
     "            emit({'method': 'turn/completed', 'params': {'turn': {'id': 't1', 'status': 'completed'}}})\n"
     "    elif meth == 'session/prompt':\n"
     "        prompts.append(ident)\n"
     "        if mode == 'agy-fail': emit({'jsonrpc': '2.0', 'id': ident, 'result': {'stopReason': 'error'}})\n"
     "        elif mode == 'agy-ok': emit({'jsonrpc': '2.0', 'id': ident, 'result': {'stopReason': 'end_turn'}})\n"
     "        elif mode == 'agy-steer' and len(prompts) == 2:\n"
     "            emit({'jsonrpc': '2.0', 'id': prompts[0], 'result': {'stopReason': 'cancelled'}})\n"
     "    elif meth == 'fixture/finish': emit({'jsonrpc': '2.0', 'id': prompts[-1], 'result': {'stopReason': 'end_turn'}})\n"
     "    elif meth == 'fixture/exit': break\n")))

(defun romacs-agent-index-tests--fold (dir)
  "Fold DIR's journal through the standard Lisp drivers for parity checking."
  (let (
        (copy (romacs-agent-replay-copy
               (romacs-agent--of-manifest dir (romacs-agent--read-json (expand-file-name "manifest.json" dir)))
               nil)))
    (romacs-agent--read-journal copy (lambda (rec) (romacs-agent-replay-record copy rec)))
    copy))

(defun romacs-agent-index-tests--rpc (client method id &rest params)
  "Send a JSON-RPC request for METHOD and ID with PARAMS over CLIENT."
  (romacs-agent-index-tests--send-write
   client (romacs-mcp--object "jsonrpc" "2.0" "method" method "id" id
                              "params" (apply #'romacs-mcp--object params))))

(defun romacs-agent-index-tests--assert-parity (id dir label)
  "Assert unloaded disk row for ID matches folded DIR journal on state/failure/plan/key."
  (let ((row (romacs-agent-get id t))
        (summary (romacs-agent-summary id))
        (fold (romacs-agent-index-tests--fold dir)))
    (ert-info ((format "parity case %s: row=(%S fail=%S offer=%S key=%S) fold=(%S fail=%S offer=%S key=%S)"
                       label (romacs-agent-state row) (romacs-agent-failed row)
                       (romacs-agent-plan-offer-waits row) (romacs-agent-summary-state-key summary)
                       (romacs-agent-state fold) (romacs-agent-failed fold)
                       (romacs-agent-plan-offer-waits fold) (romacs-agent-ui--state-key fold)))
      (should (eq (romacs-agent-state row) (romacs-agent-state fold)))
      (should (eq (and (romacs-agent-failed row) t) (and (romacs-agent-failed fold) t)))
      (should (eq (and (romacs-agent-plan-offer-waits row) t) (and (romacs-agent-plan-offer-waits fold) t)))
      (should (eq (romacs-agent-summary-state-key summary) (romacs-agent-ui--state-key fold))))))

(ert-deftest romacs-agent-index-status-matches-lisp-fold-parity ()
  "Table-driven parity: real `romacs-agent-host' status matches Lisp fold across harnesses."
  (romacs-agent-test-index-with-no-sqlite
    (let ((script (expand-file-name "parity-child.py" root))
          (program (or (romacs-agent--found-program "romacs-agent-host")
                       (ert-fail "romacs-agent-host is neither beside this binary nor on PATH: build romacs-mcp")))
          (cases '((codex-ok codex "codex-ok" nil)
                   (codex-plan codex "codex-plan" t)
                   (codex-plan-mode codex "codex-plan" t)
                   (codex-fail codex "codex-fail" nil)
                   (codex-exec codex "exec" nil)
                   (agy-ok agy "agy-ok" nil)
                   (agy-steer agy "agy-steer" nil)
                   (agy-auth agy "agy-auth" nil)
                   (agy-fail agy "agy-fail" nil)
                   (claude-ring claude "claude-ring" nil))))
      (romacs-agent-index-tests--write-parity-script script)
      (cl-loop for (name harness mode plan) in cases
               for idx from 800
               do (let* ((s (romacs-agent-test-index-seed root idx harness 'idle :seen 0))
                         (id (romacs-agent-id s))
                         (dir (romacs-agent-dir s))
                         (sock (romacs-agent--host-socket id))
                         (log (expand-file-name (format "claude-%d.jsonl" idx) root))
                         (input (expand-file-name (format "exec-%d.in" idx) root))
                         (host nil) (client nil))
                    (when plan
                      (let* ((mf (expand-file-name "manifest.json" dir))
                             (doc (romacs-agent--read-json mf)))
                        (puthash "plan" t (gethash "options" doc))
                        (romacs-agent--write-json mf doc)))
                    (make-directory (file-name-directory sock) t)
                    (unwind-protect
                        (pcase name
                          ('codex-exec
                           (with-temp-file input (insert "one shot"))
                           (setq host (make-process :name "parity-exec" :noquery t :connection-type 'pipe
                                                    :command (list program "--dir" dir "--socket" sock
                                                                   "--input" input "--" "python3" "-u" script mode)))
                           (romacs-agent-index-tests--wait (lambda () (not (process-live-p host))))
                           (romacs-agent-index-tests--assert-parity id dir name))
                          ('claude-ring
                           (with-temp-file log)
                           (setq host (make-process :name "parity-ring" :noquery t :connection-type 'pipe
                                                    :command (list program "--dir" dir "--socket" sock
                                                                   "--ring" "--log" log "--" "python3" "-u" script mode)))
                           (romacs-agent-index-tests--wait
                            (lambda () (and (file-exists-p sock) (file-exists-p (expand-file-name "host.json" dir)))))
                           (setq client (make-network-process :name "parity-cli" :family 'local :service sock :noquery t :filter #'ignore))
                           (process-send-string client "{\"attach\":{\"from\":0}}\n")
                           (romacs-agent-index-tests--wait-state id 'idle)
                           (romacs-agent-index-tests--send-write
                            client (romacs-mcp--object "type" "user" "uuid" "000000aa-1111-4111-8111-0000000000aa"
                                                       "message" (romacs-mcp--object "role" "user" "content" "hi")))
                           (romacs-agent-index-tests--wait (lambda () (not (process-live-p host))))
                           (should (eq 'ended (romacs-agent-state (romacs-agent-get id t))))
                           (should-not (romacs-agent-failed (romacs-agent-get id t))))
                          (_
                           (setq host (make-process :name "parity-host" :noquery t :connection-type 'pipe
                                                    :command (list program "--dir" dir "--socket" sock
                                                                   "--" "python3" "-u" script mode)))
                           (romacs-agent-index-tests--wait
                            (lambda () (and (file-exists-p sock) (file-exists-p (expand-file-name "host.json" dir)))))
                           (setq client (make-network-process :name "parity-cli" :family 'local :service sock :noquery t :filter #'ignore))
                           (process-send-string client "{\"attach\":{\"from\":0}}\n")
                           (romacs-agent-index-tests--rpc client "initialize" "initialize:1"
                                                          "capabilities" (romacs-mcp--object "experimentalApi" t))
                           (if (eq harness 'codex)
                               (romacs-agent-index-tests--rpc client "thread/start" "thread/start:2")
                             (romacs-agent-index-tests--rpc client "session/new" "session/new:2"))
                           (pcase name
                             ('agy-auth
                              (romacs-agent-index-tests--wait-state id 'unstarted)
                              (romacs-agent-index-tests--assert-parity id dir name))
                             ('agy-steer
                              (romacs-agent-index-tests--wait-state id 'idle)
                              (romacs-agent-index-tests--rpc client "session/prompt" "session/prompt:3" "prompt" [])
                              (romacs-agent-index-tests--wait-state id 'running)
                              (let ((first-seq (gethash "turnSeq" (romacs-agent--read-json (expand-file-name "status.json" dir)))))
                                (romacs-agent-index-tests--rpc client "session/prompt" "session/prompt:4" "prompt" [])
                                (romacs-agent-index-tests--wait
                                 (lambda () (> (gethash "seq" (romacs-agent--read-json (expand-file-name "status.json" dir))) (1+ first-seq))))
                                (romacs-agent-index-tests--assert-parity id dir 'agy-steer-interim)
                                (romacs-agent-index-tests--rpc client "fixture/finish" "fixture/finish:5")
                                (romacs-agent-index-tests--wait-state id 'idle)
                                (romacs-agent-index-tests--assert-parity id dir 'agy-steer-done)))
                             ('codex-plan-mode
                              (romacs-agent-index-tests--wait-state id 'idle)
                              (romacs-agent-index-tests--rpc client "turn/start" "turn/start:3" "input" [])
                              (romacs-agent-index-tests--wait-turn id)
                              (should (romacs-agent-plan-offer (romacs-agent-get id t)))
                              (let ((live (romacs-agent-get id t))
                                    (romacs-agent--held-notes (make-hash-table :test #'equal)))
                                (setf (romacs-agent-connection live) client)
                                (romacs-agent-set-mode live "untrusted readOnly user")
                                (romacs-agent-set-plan live t)
                                (romacs-agent-index-tests--wait-row id (lambda (row) (not (romacs-agent-plan-offer row))))
                                (romacs-agent-index-tests--assert-parity id dir name)))
                             (_
                              (romacs-agent-index-tests--wait-state id 'idle)
                              (if (eq harness 'codex)
                                  (romacs-agent-index-tests--rpc client "turn/start" "turn/start:3" "input" [])
                                (romacs-agent-index-tests--rpc client "session/prompt" "session/prompt:3" "prompt" []))
                              (romacs-agent-index-tests--wait-turn id)
                              (romacs-agent-index-tests--assert-parity id dir name)))))
                      (dolist (p (list client host)) (when (process-live-p p) (delete-process p)))))))))

(ert-deftest romacs-agent-index-dead-host-resolves-ended-for-all-harnesses ()
  "SIGKILL on a live supervisor resolves busy rows to `ended' across all harnesses despite stale sockets."
  (romacs-agent-test-index-with-no-sqlite
    (let ((script (expand-file-name "dead-child.py" root))
          (program (or (romacs-agent--found-program "romacs-agent-host")
                       (ert-fail "romacs-agent-host is neither beside this binary nor on PATH: build romacs-mcp"))))
      (romacs-agent-index-tests--write-parity-script script)
      (cl-loop for (harness mode extras) in `((codex "hold" nil) (agy "hold" nil)
                                              (claude "claude-ring" ("--ring" "--log" ,(expand-file-name "d.jsonl" root))))
               for idx from 850
               do (let* ((s (romacs-agent-test-index-seed root idx harness 'idle :seen 0))
                         (id (romacs-agent-id s))
                         (dir (romacs-agent-dir s))
                         (sock (romacs-agent--host-socket id))
                         (host nil) (client nil))
                    (when (eq harness 'claude) (with-temp-file (nth 2 extras)))
                    (make-directory (file-name-directory sock) t)
                    (unwind-protect
                        (progn
                          (setq host (make-process :name "dead-host" :noquery t :connection-type 'pipe
                                                   :command (append (list program "--dir" dir "--socket" sock)
                                                                    extras
                                                                    (list "--" "python3" "-u" script mode "hold"))))
                          (romacs-agent-index-tests--wait
                           (lambda () (and (file-exists-p sock) (file-exists-p (expand-file-name "host.json" dir)))))
                          (setq client (make-network-process :name "dead-cli" :family 'local :service sock :noquery t :filter #'ignore))
                          (process-send-string client "{\"attach\":{\"from\":0}}\n")
                          (unless (eq harness 'claude)
                            (romacs-agent-index-tests--rpc client "initialize" "initialize:1"
                                                          "capabilities" (romacs-mcp--object "experimentalApi" t))
                            (romacs-agent-index-tests--rpc client (if (eq harness 'codex) "thread/start" "session/new")
                                                           (if (eq harness 'codex) "thread/start:2" "session/new:2")))
                          (romacs-agent-index-tests--wait-state id 'idle)
                          (pcase harness
                            ('claude (romacs-agent-index-tests--send-write
                                      client (romacs-mcp--object "type" "user" "uuid" "000000aa-1111-4111-8111-0000000000bb"
                                                                 "message" (romacs-mcp--object "role" "user" "content" "hold"))))
                            ('codex (romacs-agent-index-tests--rpc client "turn/start" "turn/start:3" "input" []))
                            ('agy (romacs-agent-index-tests--rpc client "session/prompt" "session/prompt:3" "prompt" [])))
                          (romacs-agent-index-tests--wait-state id 'running)
                          (let ((romacs-agent-service--list (romacs-agent-service--list-make))
                                (peer (romacs-agent-rpc-make nil (romacs-agent-service--peer-make)))
                                (romacs-agent-service--peers nil)
                                (romacs-agent-service--dirty nil)
                                (romacs-agent-service--whole-at (float-time))
                                (romacs-agent-service--refresh-timer nil)
                                (romacs-agent-service--idle-timer nil))
                            (setq romacs-agent-service--peers (list peer))
                            (romacs-agent-service--watch peer (romacs-agent-rpc-object))
                            (signal-process (process-id host) 9)
                            (romacs-agent-index-tests--wait (lambda () (not (process-live-p host))))
                            (should (file-exists-p sock))
                            ;; No file says it: the poll finds the host gone.
                            (romacs-agent-index-tests--wait
                             (lambda ()
                               (romacs-agent-service--poll-store romacs-agent-service--generation)
                               (romacs-agent-service--refresh)
                               (equal "ended" (gethash "state" (gethash id (romacs-agent-service--list-rows
                                                                             romacs-agent-service--list))))))
                            (should (eq 'ended (romacs-agent-state (romacs-agent-get id t))))))
                      (dolist (p (list client host)) (when (process-live-p p) (delete-process p)))))))))

(ert-deftest romacs-agent-index-row-plist-status-seq-attention-and-quiet ()
  "Index rows are compact keyword plists with `:status-seq' and `:attention',
and `romacs-agent-index-quiet-p' answers from them without reading JSON files."
  (romacs-agent-test-index-with-no-sqlite
    (let* ((s (romacs-agent-test-index-seed
               root 910 'claude 'idle :id "cc000001-0000-4000-8000-000000000001"
               :at 1700000010 :status "idle" :done 7 :numbered 9))
           (id (romacs-agent-id s))
           (dir (romacs-agent-dir s))
           (row (romacs-agent-index-one id))
           (reads 0) (read-json (symbol-function 'romacs-agent--read-json)))
      (should (equal (romacs-agent-row-id row) id))
      (should (eql (romacs-agent-row-status-seq row) 9))
      (should-not (romacs-agent-row-attention-p row))
      (should-not (plist-member row :attention))
      (should-not (plist-member row :plan))
      (should-not (plist-member row :failed))
      (should-not (plist-member row :owed))
      (should-not (plist-member row :parent))
      ;; SMELL(test-stub): verify index-first quiet-p skips JSON disk reads
      (cl-letf (((symbol-function 'romacs-agent--read-json)
                 (lambda (file) (cl-incf reads) (funcall read-json file))))
        (should (eql (romacs-agent-index-quiet-p dir) 9))
        ;; asksBytes != 0 while state is idle sets :attention t and makes it non-quiet.
        (romacs-agent--write-json
         (expand-file-name "status.json" dir)
         (romacs-mcp--object "harness" "claude" "hostRun" "fixture-host-910"
                             "state" "idle" "seq" 10 "doneSeq" 7 "attention" 0 "asksBytes" 120))
        (let ((updated (romacs-agent-index-one id)))
          (should (eql (romacs-agent-row-status-seq updated) 10))
          (should (romacs-agent-row-attention-p updated))
          (should (eq (plist-get updated :attention) t)))
        (should-not (romacs-agent-index-quiet-p dir))
        (should (= reads 0)))
      ;; Without host.json, row status_seq is nil and quiet-p falls back to disk status.
      (delete-file (expand-file-name "host.json" dir))
      (let ((unmatched (romacs-agent-index-one id)))
        (should-not (romacs-agent-row-status-seq unmatched))
        (should-not (romacs-agent-row-attention-p unmatched)))
      (should-not (romacs-agent-index-quiet-p dir))
      (romacs-agent--write-json
       (expand-file-name "status.json" dir)
       (romacs-mcp--object "state" "idle" "seq" 11 "attention" 0 "asksBytes" 0))
      (should (eql (romacs-agent-index-quiet-p dir) 11)))))

(provide 'romacs-agent-index-tests)
;;; romacs-agent-index-tests.el ends here
