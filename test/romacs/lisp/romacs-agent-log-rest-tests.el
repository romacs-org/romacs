;;; romacs-agent-log-rest-tests.el --- A long live turn, its end first -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A chat opened on a long live turn shows its end at once and the rest
;; once that is drawn behind it, against real ring hosts.  What it holds
;; then is what drawing the whole turn in one go gives.

;;; Code:

(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (require 'romacs-agent-ring-tests))

(defconst romacs-agent-log-rest-tests--script
  "import select, sys
from pathlib import Path
root = Path(sys.argv[1])
while True:
    for go in sorted(root.glob('[!.]*.go')):
        go.unlink()
        sys.stdout.write((root / go.stem).read_text(encoding='utf-8'))
        sys.stdout.flush()
    if select.select([sys.stdin], [], [], 0.01)[0] and not sys.stdin.buffer.raw.readline():
        break
"
  "A harness that says what a file holds when told to.")

(defun romacs-agent-log-rest-tests--claude (steps from &optional open)
  "Claude Code's records for STEPS steps of a turn, numbered from FROM; with
OPEN the last one's command runs on."
  (let ((o #'romacs-mcp--object) (records nil))
    (cl-flet* ((out (&rest fields) (push (apply o fields) records))
               (event (&rest fields) (out "type" "stream_event" "event" (apply o fields))))
      (dotimes (n steps)
        (let* ((i (+ from n)) (mid (format "m%d" i)) (tool (format "t%d" i)))
          (event "type" "message_start" "message" (funcall o "id" mid "role" "assistant" "content" []))
          (dolist (text (list (format "Step %d reads" i) " the *next* part."))
            (event "type" "content_block_delta" "index" 0 "delta" (funcall o "type" "text_delta" "text" text)))
          (out "type" "assistant" "uuid" (concat "a-" mid) "message"
               (funcall o "id" mid "role" "assistant"
                        "content" (vector (funcall o "type" "text" "text" (format "Step %d reads the *next* part." i)))))
          (out "type" "assistant" "uuid" (concat "b-" mid) "message"
               (funcall o "id" mid "role" "assistant"
                        "content" (vector (funcall o "type" "tool_use" "id" tool "name" "Bash"
                                                   "input" (funcall o "command" (format "rg -n needle-%d src" i))))))
          (unless (and open (= n (1- steps)))
            (out "type" "user" "uuid" (concat "r-" mid) "message"
                 (funcall o "role" "user" "content" (vector (funcall o "type" "tool_result" "tool_use_id" tool
                                                                     "content" (format "found %d\nand more\n" i)))))))))
    (nreverse records)))

(defun romacs-agent-log-rest-tests--codex (steps from &optional open)
  "Codex's records for STEPS steps of a turn, numbered from FROM; with OPEN
the last one's command runs on."
  (let ((o #'romacs-mcp--object) (records nil))
    (cl-flet ((out (method &rest fields)
                (push (funcall o "method" method "params"
                               (apply o "threadId" "native" "turnId" "turn-1" fields))
                      records)))
      (when (zerop from) (out "turn/started" "turn" (funcall o "id" "turn-1" "status" "inProgress")))
      (dotimes (n steps)
        (let* ((i (+ from n)) (mid (format "m%d" i)) (text (format "Step %d reads the *next* part." i))
               (item (lambda (&rest fields)
                       (apply o "type" "commandExecution" "id" (format "t%d" i) "cwd" "/tmp" "commandActions" []
                              "command" (format "/bin/bash -lc 'rg -n needle-%d src'" i) fields))))
          (out "item/started" "item" (funcall o "type" "agentMessage" "id" mid "text" ""))
          (dolist (part (list (substring text 0 9) (substring text 9)))
            (out "item/agentMessage/delta" "itemId" mid "delta" part))
          (out "item/completed" "item" (funcall o "type" "agentMessage" "id" mid "text" text))
          (out "item/started" "item" (funcall item "status" "inProgress"))
          (unless (and open (= n (1- steps)))
            (out "item/completed" "item" (funcall item "status" "completed" "exitCode" 0
                                                  "aggregatedOutput" (format "found %d\nand more\n" i)))))))
    (nreverse records)))

(defun romacs-agent-log-rest-tests--says (ctx name records)
  "Have the harness of CTX say RECORDS, NAME them."
  (let ((coding-system-for-write 'utf-8-unix) (root (plist-get ctx :root)))
    (write-region (mapconcat (lambda (record) (concat (json-serialize record) "\n")) records "")
                  nil (expand-file-name name root) nil 'silent)
    (write-region "" nil (expand-file-name (concat name ".go") root) nil 'silent)))

(defun romacs-agent-log-rest-tests--with (harness fn)
  "Call FN with a live session of HARNESS, its turn begun: its `:session',
`:id', `:root', and `:steps', which makes its records."
  (unless (romacs-agent-ring-tests--host) (ert-skip "no ring host"))
  (let* ((root (make-temp-file "romacs-log-rest-" t))
         (run (romacs-test-socket-directory "rest"))
         (id "a6176600-1111-4111-8111-111111111111")
         (process-environment (append (list (concat "HOME=" root) (concat "XDG_STATE_HOME=" root "/state")
                                            (concat "XDG_RUNTIME_DIR=" run))
                                      process-environment))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (romacs-agent-approval-policy 'ask) (romacs-agent-store--db nil)
         (romacs-agent-board-source romacs-agent-log-local)
         (dir (expand-file-name id (romacs-agent--state-root)))
         (sock (romacs-agent--host-socket id))
         (script (expand-file-name "harness.py" root))
         (name (symbol-name harness)) (proc nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (make-directory (file-name-directory sock) t)
          (write-region romacs-agent-log-rest-tests--script nil script nil 'silent)
          (romacs-agent--write-json
           (expand-file-name "manifest.json" dir)
           (romacs-mcp--object "id" id "harness" name "provider" name "cwd" root "configDir" root "title" "long"
                               "titleAuto" :false "harnessSession" "native" "argv" [] "options" (romacs-mcp--object)))
          (setq proc (start-process "romacs-log-rest-host" nil (romacs-agent-ring-tests--host)
                                    "--dir" dir "--socket" sock "--ring" "--note"
                                    (json-serialize (romacs-mcp--object "type" "run" "harness" name "provider" name))
                                    "--" "python3" script root))
          (romacs-agent-ring-tests--wait (lambda () (file-exists-p sock)) 10 "socket")
          (let ((session (romacs-agent--load dir)))
            (romacs-agent-ring-tests--wait (lambda () (romacs-agent-caught-up session)) 10 "attach")
            (process-send-string
             (romacs-agent-connection session)
             (concat (json-serialize
                      (romacs-mcp--object
                       "write" (json-serialize
                                (if (eq harness 'claude)
                                    (romacs-mcp--object "type" "user" "uuid" "u-1" "message"
                                                        (romacs-mcp--object "role" "user" "content" "Do it all"))
                                  (romacs-mcp--object
                                   "id" "turn/start:1" "method" "turn/start" "params"
                                   (romacs-mcp--object "threadId" "native" "input"
                                                       (vector (romacs-mcp--object "type" "text" "text" "Do it all"))))))))
                     "\n"))
            (funcall fn (list :id id :root root :session session
                              :steps (if (eq harness 'claude) #'romacs-agent-log-rest-tests--claude
                                       #'romacs-agent-log-rest-tests--codex)))))
      (maphash (lambda (_ b) (when (buffer-live-p b) (kill-buffer b))) romacs-agent-log--chats)
      (when-let* ((s (romacs-agent-loaded id)) (p (romacs-agent-connection s)))
        (when (process-live-p p) (delete-process p)))
      (when (process-live-p proc) (delete-process proc))
      (delete-directory root t)
      (delete-directory run t))))

(defun romacs-agent-log-rest-tests--shows (chat text)
  "Whether CHAT's transcript holds TEXT."
  (string-search text (romacs-agent-ring-tests--chat-text chat)))

(defun romacs-agent-log-rest-tests--printed (text)
  "TEXT and its properties, tables and records in them by what they hold and
keymaps by what they are, as printed."
  (let ((at 0) (text (copy-sequence text)) (print-circle t))
    (while (< at (length text))
      (let ((next (next-single-property-change at 'keymap text (length text)))
            (map (get-text-property at 'keymap text)))
        (put-text-property at next 'keymap (cond ((eq map romacs-agent-log-transcript-map) 'transcript)
                                                 ((eq map romacs-agent-log-ask-map) 'ask) (t (type-of map)))
                           text)
        (setq at next)))
    (mapcar #'prin1-to-string (object-intervals text))))

(defun romacs-agent-log-rest-tests--without-notes (fn)
  "Call FN, what connections say, which no record holds, left undrawn."
  (let ((draw (symbol-function 'romacs-agent-log-draw)))
    (cl-letf (((symbol-function 'romacs-agent-log-draw)
               (lambda (session event)
                 (unless (member (plist-get event :text) '("attached" "detached")) (funcall draw session event)))))
      (funcall fn))))

(defun romacs-agent-log-rest-tests--drawn (chat)
  "CHAT's transcript with what the display and its keys read of it, once
nothing more is drawn behind it."
  (romacs-agent-ring-tests--wait (lambda () (not (buffer-local-value 'romacs-agent-log--filling chat))) 20 "drawn")
  (with-current-buffer chat
    (list (buffer-substring (point-min) romacs-agent-log--end)
          romacs-agent-log--seq romacs-agent-log--from romacs-agent-log--prompts
          (sort (hash-table-keys (or romacs-agent-log--blocks (make-hash-table))) #'string<)
          (mapcar #'romacs-agent-log-ask-id romacs-agent-log--asks))))

(defun romacs-agent-log-rest-tests--same (id chat)
  "Check that CHAT shows session ID as a chat drawn whole does."
  (let* ((drawn (romacs-agent-log-rest-tests--drawn chat))
         (whole (let ((romacs-agent-log-fill-records 100000)
                      (romacs-agent-log--chats (make-hash-table :test #'equal)))
                  (let ((chat (romacs-agent-ring-tests--board-open id)))
                    (unwind-protect (progn (should-not (buffer-local-value 'romacs-agent-log--filling chat))
                                           (romacs-agent-log-rest-tests--drawn chat))
                      (kill-buffer chat))))))
    (should (equal (substring-no-properties (car drawn)) (substring-no-properties (car whole))))
    (should (equal (romacs-agent-log-rest-tests--printed (car drawn)) (romacs-agent-log-rest-tests--printed (car whole))))
    ;; The host's note that it wrote a prompt is a record that draws nothing.
    (should (<= 0 (- (cadr whole) (cadr drawn)) 1))
    (should (equal (cddr drawn) (cddr whole)))))

(ert-deftest romacs-agent-log-rest-shows-a-long-turns-end-first ()
  "The chat opens on the turn's end, takes what comes meanwhile, and then
holds the whole turn, its open command going on in it."
  (dolist (harness '(claude codex))
    (ert-info ((symbol-name harness))
      (romacs-agent-log-rest-tests--with
       harness
       (lambda (ctx)
         (let ((session (plist-get ctx :session)) (steps (plist-get ctx :steps)) (id (plist-get ctx :id)) chat)
           (romacs-agent-log-rest-tests--says ctx "long" (funcall steps 120 0))
           (romacs-agent-ring-tests--wait
            (lambda () (> (romacs-agent-seq session) (* 5 120))) 10 "long turn")
           (setq chat (romacs-agent-ring-tests--board-open id))
           (should (buffer-local-value 'romacs-agent-log--filling chat))
           (should (romacs-agent-log-rest-tests--shows chat "Step 119 reads"))
           (should-not (romacs-agent-log-rest-tests--shows chat "Step 5 reads"))
           ;; Live, on the end shown, while the rest is drawn.
           (romacs-agent-log-rest-tests--says ctx "more" (funcall steps 2 120 t))
           (romacs-agent-ring-tests--wait
            (lambda () (romacs-agent-log-rest-tests--shows chat "needle-121")) 10 "live")
           (romacs-agent-log-rest-tests--same id chat)
           (should (romacs-agent-log-rest-tests--shows chat "Do it all"))
           (should (romacs-agent-log-rest-tests--shows chat "Step 5 reads"))
           ;; The command left open ends in its own place.
           (romacs-agent-log-rest-tests--says ctx "end" (last (funcall steps 1 121)))
           (romacs-agent-log-rest-tests--says ctx "last" (funcall steps 1 122))
           (romacs-agent-ring-tests--wait
            (lambda () (romacs-agent-log-rest-tests--shows chat "needle-122")) 10 "goes on")
           (romacs-agent-ring-tests--wait
            (lambda () (with-current-buffer chat (= romacs-agent-log--seq (romacs-agent-seq session)))) 10 "all drawn")
           (romacs-agent-log-rest-tests--same id chat)))))))

;;; What happens while the rest is drawn

(defun romacs-agent-log-rest-tests--long (ctx steps)
  "Have CTX's harness say STEPS steps; its chat, opened on their end."
  (let ((session (plist-get ctx :session)) (records (funcall (plist-get ctx :steps) steps 0)))
    (romacs-agent-log-rest-tests--says ctx "long" records)
    (romacs-agent-ring-tests--wait (lambda () (> (romacs-agent-seq session) (length records))) 10 "long turn")
    (let ((chat (romacs-agent-ring-tests--board-open (plist-get ctx :id))))
      (should (buffer-local-value 'romacs-agent-log--filling chat))
      chat)))

(defun romacs-agent-log-rest-tests--paged (chat)
  "Wait until the rest of CHAT is being drawn; its `romacs-agent-log-rest'."
  (let ((rest (buffer-local-value 'romacs-agent-log--filling chat)))
    (romacs-agent-ring-tests--wait (lambda () (romacs-agent-log-rest-page rest)) 10 "page")
    (should (eq rest (buffer-local-value 'romacs-agent-log--filling chat)))
    rest))

(defun romacs-agent-log-rest-tests--gone (rest)
  "Check that nothing of REST is left."
  (should-not (process-live-p (romacs-agent-log-rest-process rest)))
  (should-not (memq (romacs-agent-log-rest-timer rest) timer-list))
  (should-not (buffer-live-p (romacs-agent-log-rest-page rest))))

(ert-deftest romacs-agent-log-rest-ends-with-its-chat ()
  "A chat killed, drawn again or failed while its rest is drawn leaves
nothing behind, and one that stays shows the whole turn when asked."
  (romacs-agent-log-rest-tests--with
   'claude
   (lambda (ctx)
     (let* ((id (plist-get ctx :id)) (chat (romacs-agent-log-rest-tests--long ctx 120))
            (rest (romacs-agent-log-rest-tests--paged chat)))
       (kill-buffer chat)
       (romacs-agent-log-rest-tests--gone rest)
       (setq chat (romacs-agent-ring-tests--board-open id) rest (romacs-agent-log-rest-tests--paged chat))
       (with-current-buffer chat
         (romacs-agent-log--clear)
         (setq romacs-agent-log--filled nil)
         (romacs-agent-log--ensure-filled))
       (romacs-agent-log-rest-tests--gone rest)
       (setq rest (romacs-agent-log-rest-tests--paged chat))
       (with-current-buffer chat
         (should-error (romacs-agent-log-earlier) :type 'user-error)
         (romacs-agent-log-rest--fail rest "a test")
         (romacs-agent-log-rest-tests--gone rest)
         (should (romacs-agent-log-rest-tests--shows chat "Step 119 reads"))
         (romacs-agent-log-earlier))
       (romacs-agent-log-rest-tests--same id chat)))))

(ert-deftest romacs-agent-log-rest-keeps-what-the-user-does ()
  "The draft, point, a prompt drawn as it was sent and a question asked
meanwhile are the chat's once its rest is drawn, each once."
  (romacs-agent-log-rest-tests--with
   'claude
   (lambda (ctx)
     (let* ((id (plist-get ctx :id)) (session (plist-get ctx :session))
            (chat (romacs-agent-log-rest-tests--long ctx 120)) at)
       (with-current-buffer chat
         (romacs-agent-log--edit-draft (lambda () (goto-char (point-max)) (insert "a draft")))
         (goto-char (point-min))
         (search-forward "Step 119 reads")
         (setq at (match-beginning 0))
         (goto-char at)
         (romacs-agent-log--draw-ahead "u-2" "And this too" t)
         (romacs-agent-log-rest-note '(ahead "u-2" "And this too" t)))
       (process-send-string
        (romacs-agent-connection session)
        (concat (json-serialize
                 (romacs-mcp--object
                  "write" (json-serialize
                           (romacs-mcp--object "type" "user" "uuid" "u-2" "romacsQueued" "u-2" "message"
                                               (romacs-mcp--object "role" "user" "content" "And this too")))))
                "\n"))
       (romacs-agent-log-rest-tests--says
        ctx "ask" (list (romacs-mcp--object
                         "type" "control_request" "request_id" "ask-1" "request"
                         (romacs-mcp--object "subtype" "can_use_tool" "tool_name" "Bash" "tool_use_id" "t-ask"
                                             "input" (romacs-mcp--object "command" "touch asked")))))
       (romacs-agent-ring-tests--wait
        (lambda () (buffer-local-value 'romacs-agent-log--asks chat)) 10 "question")
       (romacs-agent-ring-tests--wait
        (lambda () (not (buffer-local-value 'romacs-agent-log--filling chat))) 20 "drawn")
       (should (= 1 (romacs-agent-ring-tests--count "And this too" (romacs-agent-ring-tests--chat-text chat))))
       (with-current-buffer chat
         (should (equal (romacs-agent-log--draft-raw) "a draft"))
         (should (looking-at "Step 119 reads"))
         (should (> (point) at))
         (should-not romacs-agent-log--drawn-ahead)
         (let ((ask (car romacs-agent-log--asks)))
           (should (equal (mapcar #'romacs-agent-log-ask-id romacs-agent-log--asks) '("ask-1")))
           (should (eq (marker-buffer (romacs-agent-log-ask-start ask)) chat))))
       (romacs-agent-log-rest-tests--same id chat)))))

(defun romacs-agent-log-rest-tests--missed (ctx chat name records)
  "Have CTX's harness say RECORDS, NAME them, unseen by CHAT, and tell it
where its host is then.  Return whether it draws them behind it."
  (let* ((session (plist-get ctx :session)) (last (+ (romacs-agent-seq session) (length records))))
    (let ((romacs-agent-event-functions nil))
      (romacs-agent-log-rest-tests--says ctx name records)
      (romacs-agent-ring-tests--wait (lambda () (>= (romacs-agent-seq session) last)) 10 "missed"))
    (with-current-buffer chat
      (romacs-agent-log--draw-live session (list :type 'ring-reattach :host-seq (romacs-agent-seq session)))
      romacs-agent-log--filling)))

(ert-deftest romacs-agent-log-rest-draws-what-a-lost-connection-missed ()
  "A chat takes the few records it missed; many, or any while its rest is
drawn, it draws behind it with all of the turn."
  (dolist (harness '(claude codex))
    (ert-info ((symbol-name harness))
      (romacs-agent-log-rest-tests--without-notes
       (lambda ()
         (romacs-agent-log-rest-tests--with
          harness
          (lambda (ctx)
            (let* ((id (plist-get ctx :id)) (session (plist-get ctx :session)) (steps (plist-get ctx :steps))
                   (chat (romacs-agent-log-rest-tests--long ctx 120))
                   (rest (romacs-agent-log-rest-tests--paged chat)))
              ;; Its host sends again what a connection lost missed.
              (romacs-agent-ring-tests--drop session)
              (romacs-agent-log-rest-tests--says ctx "lost" (funcall steps 1 120))
              (romacs-agent--connect session 0 t)
              (romacs-agent-ring-tests--wait
               (lambda () (romacs-agent-log-rest-tests--shows chat "needle-120")) 10 "sent again")
              (should (memq (buffer-local-value 'romacs-agent-log--filling chat) (list rest nil)))
              (romacs-agent-log-rest-tests--same id chat)
              (should-not (romacs-agent-log-rest-tests--missed ctx chat "few" (funcall steps 2 121)))
              (romacs-agent-log-rest-tests--same id chat)
              (should (romacs-agent-log-rest-tests--missed ctx chat "many" (funcall steps 60 123)))
              ;; Before its snapshot is read, and after.
              (should (romacs-agent-log-rest-tests--missed ctx chat "during" (funcall steps 2 183)))
              (setq rest (romacs-agent-log-rest-tests--paged chat))
              (should-not (memq (romacs-agent-log-rest-tests--missed ctx chat "since" (funcall steps 2 185)) (list nil rest)))
              (romacs-agent-log-rest-tests--gone rest)
              (romacs-agent-log-rest-tests--same id chat)
              ;; One that fails can be asked for again.
              (setq rest (romacs-agent-log-rest-tests--missed ctx chat "failed" (funcall steps 60 187)))
              (with-current-buffer chat
                (save-restriction
                  (narrow-to-region (/ (point-max) 2) (point-max))
                  (romacs-agent-log-rest--fail rest "a test"))
                (should (get-text-property (point-min) 'romacs-agent-log-earlier))
                (romacs-agent-log-earlier))
              (romacs-agent-log-rest-tests--same id chat)))))))))

(ert-deftest romacs-agent-log-rest-short-turn-goes-on-as-it-is-read ()
  "What a host sends while a short turn's chat is drawn, and while that is
caught up with, is in the chat once it opens."
  (romacs-agent-log-rest-tests--without-notes
   (lambda ()
     (romacs-agent-log-rest-tests--with
      'claude
      (lambda (ctx)
        (let* ((session (plist-get ctx :session)) (steps (plist-get ctx :steps)) (id (plist-get ctx :id))
               (fetch (symbol-function 'romacs-agent--fetch-ring)) (said 3) chat
               (says (lambda (name from count)
                       (let ((seq (romacs-agent-seq session)))
                         (romacs-agent-log-rest-tests--says ctx name (funcall steps count from))
                         (romacs-agent-ring-tests--wait
                          (lambda () (>= (romacs-agent-seq session) (+ seq (* 6 count)))) 10 name)))))
          (funcall says "short" 0 3)
          (cl-letf (((symbol-function 'romacs-agent--fetch-ring)
                     (lambda (session &optional query wait)
                       (prog1 (funcall fetch session query wait)
                         (unless (or (plist-get query :meta-only) (> said 5))
                           (funcall says (format "more%d" said) said 1)
                           (cl-incf said))))))
            (setq chat (romacs-agent-ring-tests--board-open id)))
          (should (= said 6))
          (should-not (buffer-local-value 'romacs-agent-log--filling chat))
          (should (romacs-agent-log-rest-tests--shows chat "needle-5"))
          (romacs-agent-log-rest-tests--same id chat)))))))

;;; A host slow to answer

(ert-deftest romacs-agent-log-rest-waits-for-a-busy-host ()
  "A chat whose host answers nothing yet opens at once, draws none of the
records its host replays, asks again, and then holds the whole turn."
  (romacs-agent-log-rest-tests--without-notes
   (lambda ()
     (romacs-agent-log-rest-tests--with
      'claude
      (lambda (ctx)
        (let* ((session (plist-get ctx :session)) (id (plist-get ctx :id)) (romacs-agent-log-rest-retry 0.01)
               (request (symbol-function 'romacs-agent--request-ring)) (asked 0) chat)
          (romacs-agent-log-rest-tests--says ctx "long" (funcall (plist-get ctx :steps) 20 0))
          (romacs-agent-ring-tests--wait (lambda () (> (romacs-agent-seq session) 100)) 10 "turn")
          (cl-letf (((symbol-function 'romacs-agent--request-ring)
                     (lambda (&rest args)
                       (let ((process (apply request args)))
                         (when (< (cl-incf asked) romacs-agent-log-rest-tries) (run-at-time 0 nil #'delete-process process))
                         process))))
            (cl-letf (((symbol-function 'romacs-agent--fetch-ring) #'ignore))
              (setq chat (romacs-agent-ring-tests--board-open id)))
            (with-current-buffer chat
              (should romacs-agent-log--filling)
              (should (get-text-property (point-min) 'romacs-agent-log-earlier))
              (cl-letf (((symbol-function 'romacs-agent--replaying-p) (lambda (_) t)))
                (romacs-agent-log--draw-live session (list :type 'note :text "replayed" :seq 5 :last t)))
              (should-not (romacs-agent-log-rest-tests--shows chat "replayed")))
            (romacs-agent-log-rest-tests--drawn chat)
            (should (= asked romacs-agent-log-rest-tries)))
          (romacs-agent-log-rest-tests--same id chat)))))))

(ert-deftest romacs-agent-log-rest-a-mute-host-is-given-up ()
  "A ring request is answered once: with nil by a host that says nothing, or
whose connection ends, and never when there is none."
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

(provide 'romacs-agent-log-rest-tests)
;;; romacs-agent-log-rest-tests.el ends here
