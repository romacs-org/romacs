;;; romacs-agent-dead-host-tests.el --- A supervisor that died in the middle of a turn -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A supervisor killed (SIGKILL, the kernel out of memory) records no end of
;; its run.  Real hosts, killed and stopped, of a delegated task's session.

;;; Code:

(require 'ert)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state))
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-kept)
(require 'romacs-agent-log)
(require 'romacs-test-socket)

(defconst romacs-agent-dead-host-tests--prompts
  '((claude . "{\"type\":\"user\",\"uuid\":\"u1\",\"message\":{\"role\":\"user\",\"content\":\"go\"}}")
    (codex . "{\"id\":\"turn/start:1\",\"method\":\"turn/start\",\"params\":{\"threadId\":\"native\",\"input\":[{\"type\":\"text\",\"text\":\"go\"}]}}")
    (agy . "{\"jsonrpc\":\"2.0\",\"id\":\"session/prompt:1\",\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"native\",\"prompt\":[{\"type\":\"text\",\"text\":\"go\"}]}}"))
  "Each harness's line that begins a turn.")

(defconst romacs-agent-dead-host-tests--done
  '((claude . "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"all done\"}")
    (codex . "{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"native\",\"turn\":{\"id\":\"t1\",\"status\":\"completed\"}}}")
    (agy . "{\"jsonrpc\":\"2.0\",\"id\":\"session/prompt:1\",\"result\":{\"stopReason\":\"end_turn\"}}"))
  "Each harness's line that ends that turn.")

(defun romacs-agent-dead-host-tests--wait (what pred)
  "Wait until PRED holds, else fail saying WHAT."
  (let ((end (+ (float-time) 15)) (held nil))
    (while (and (not (setq held (funcall pred))) (< (float-time) end)) (accept-process-output nil 0.02))
    (or held (ert-fail (list 'timeout what)))))

(defun romacs-agent-dead-host-tests--settle ()
  "Let every look for a host and every wake due come, a delayed one last."
  (let ((passed nil))
    ;; Past the longest delay, a wake's half second, and none under way.
    (run-at-time 1.2 nil (lambda () (setq passed t)))
    (romacs-agent-dead-host-tests--wait
     "wakes" (lambda () (and passed (zerop (hash-table-count romacs-agent-tools--scheduled))
                             (zerop (hash-table-count romacs-agent-tools--waking)))))))

(cl-defstruct (romacs-agent-dead-host-tests--run (:conc-name romacs-agent-dead-host-tests--))
  session host dir (wakes nil) (events nil))

(defun romacs-agent-dead-host-tests--load (run)
  "Load RUN's session as a restart does, the last one forgotten."
  (let ((id (file-name-nondirectory (romacs-agent-dead-host-tests--dir run))))
    (when-let* ((old (gethash id romacs-agent--sessions)) (connection (romacs-agent-connection old)))
      (remhash id romacs-agent--sessions)
      (delete-process connection))
    (remhash id romacs-agent--sessions)
    (setf (romacs-agent-dead-host-tests--session run) (romacs-agent--load (romacs-agent-dead-host-tests--dir run)))
    (romacs-agent-tools--wake-missed)
    (romacs-agent-dead-host-tests--session run)))

(defun romacs-agent-dead-host-tests--write-manifest (dir id harness root parent)
  "Record in DIR the session ID of HARNESS, a task of PARENT's, under ROOT."
  (romacs-agent--write-json
   (expand-file-name "manifest.json" dir)
   (romacs-mcp--object "id" id "harness" (symbol-name harness) "provider" (symbol-name harness) "cwd" root
                       "title" "task" "titleAuto" :false "harnessSession" "native" "argv" []
                       "options" (romacs-mcp--object "parent" parent))))

(defun romacs-agent-dead-host-tests--start (harness dir id shell &optional journal)
  "Start the host of session ID in DIR, its HARNESS the command SHELL."
  (let ((host (romacs-agent--found-program "romacs-agent-host")) (socket (romacs-agent--host-socket id)))
    (unless host (ert-skip "no agent host"))
    (make-directory (file-name-directory socket) t)
    (prog1 (apply #'start-process "romacs-dead-host" nil host "--dir" dir "--socket" socket
                  "--note" (format "{\"type\":\"run\",\"harness\":\"%s\",\"provider\":\"%s\"}" harness harness)
                  (append (unless (or journal (eq harness 'agy)) '("--ring")) (list "--" "/bin/sh" "-c" shell)))
      (romacs-agent-dead-host-tests--wait "host" (lambda () (file-exists-p socket))))))

(defun romacs-agent-dead-host-tests--with (harness shell fn &optional journal)
  "Call FN with a run of HARNESS whose process is SHELL, attached, its
wakes and events kept."
  (let* ((root (make-temp-file "romacs-dead-host-" t)) (runtime (romacs-test-socket-directory "dead"))
         (process-environment (append (list (concat "HOME=" root) (concat "XDG_STATE_HOME=" root "/state")
                                            (concat "XDG_RUNTIME_DIR=" runtime))
                                      process-environment))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent-tools--pending (make-hash-table :test #'equal))
         (romacs-agent-tools--scheduled (make-hash-table :test #'equal))
         (romacs-agent-tools--waking (make-hash-table :test #'equal))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (romacs-agent-store--db nil)
         (romacs-agent--reattach-delays '(0.1 0.1 0.1 0.1 0.1))
         ;; Each run's own: what is cached of a session is kept by its id.
         (id (romacs-agent--uuid)) (parent-id (romacs-agent--uuid))
         (dir (expand-file-name id (romacs-agent--state-root)))
         (parent (romacs-agent--make :id parent-id :harness 'claude :title "parent"
                                     :state 'idle :dir (expand-file-name parent-id (romacs-agent--state-root))))
         (run (make-romacs-agent-dead-host-tests--run :dir dir))
         (romacs-agent-event-functions
          (cons (lambda (session event)
                  (when (equal (romacs-agent-id session) id) (push event (romacs-agent-dead-host-tests--events run))))
                romacs-agent-event-functions)))
    (make-directory dir t)
    (make-directory (romacs-agent-dir parent) t)
    (puthash (romacs-agent-id parent) parent romacs-agent--sessions)
    (romacs-agent-dead-host-tests--write-manifest dir id harness root parent-id)
    (cl-letf (((symbol-function 'romacs-agent-tools--deliver)
               (lambda (_session text delivered &rest _)
                 (push text (romacs-agent-dead-host-tests--wakes run)) (funcall delivered) nil)))
      (unwind-protect
          (progn
            (setf (romacs-agent-dead-host-tests--host run) (romacs-agent-dead-host-tests--start harness dir id shell journal))
            (romacs-agent-dead-host-tests--load run)
            (romacs-agent-dead-host-tests--wait
             "attachment" (lambda () (romacs-agent-caught-up (romacs-agent-dead-host-tests--session run))))
            (funcall fn run))
        (when-let* ((host (romacs-agent-dead-host-tests--host run)) ((process-live-p host)))
          (signal-process host 'SIGCONT)
          (delete-process host))
        (maphash (lambda (_ buffer) (when (buffer-live-p buffer) (kill-buffer buffer))) romacs-agent-log--chats)
        (when-let* ((connection (romacs-agent-connection (romacs-agent-dead-host-tests--session run))))
          (delete-process connection))
        (when (cdr romacs-agent-store--db) (ignore-errors (sqlite-close (cdr romacs-agent-store--db))))
        ;; A worker may still write a last file there.
        (romacs-agent-dead-host-tests--wait
         "cleanup" (lambda () (ignore-errors (delete-directory root t)) (not (file-exists-p root))))
        (delete-directory runtime t)))))

(defun romacs-agent-dead-host-tests--write (conn harness)
  (let ((line (cdr (assq harness romacs-agent-dead-host-tests--prompts))))
    (process-send-string conn (concat (json-serialize (romacs-mcp--object "write" line)) "\n"))))

(defun romacs-agent-dead-host-tests--prompt (run harness)
  "Begin a turn of RUN's HARNESS; return once its host says so."
  (let ((session (romacs-agent-dead-host-tests--session run)))
    (romacs-agent-dead-host-tests--write (romacs-agent-connection session) harness)
    (romacs-agent-dead-host-tests--wait
     "turn" (lambda () (integerp (gethash "turnSeq" (or (romacs-agent--read-status session) (make-hash-table))))))))

(defun romacs-agent-dead-host-tests--kill (run)
  "Kill RUN's host with SIGKILL and wait for its end."
  (let ((host (romacs-agent-dead-host-tests--host run)))
    (signal-process host 'SIGKILL)
    (romacs-agent-dead-host-tests--wait "death" (lambda () (not (process-live-p host))))))

(defun romacs-agent-dead-host-tests--told (run)
  "How many turn ends RUN's parent was told: a wake can say several."
  (cl-loop for text in (romacs-agent-dead-host-tests--wakes run)
           sum (cl-count-if (lambda (line) (string-prefix-p "Delegated task " line)) (split-string text "\n"))))

(defun romacs-agent-dead-host-tests--finish (run harness conn file cut)
  "End RUN's HARNESS through CONN and cut FILE at CUT, unless it grew."
  (romacs-agent-dead-host-tests--write conn harness)
  (romacs-agent-dead-host-tests--wait "exit" (lambda () (not (process-live-p (romacs-agent-dead-host-tests--host run)))))
  (unless (eq cut 'grow)
    (with-temp-buffer
      (insert-file-contents file)
      (should (re-search-forward "^{\"exit\":" nil t))
      (when (eq cut 'result)
        (let ((status (romacs-agent--dir-status (file-name-directory file))))
          (goto-char (romacs-agent--record-line-end (gethash "doneSeq" status)))))
      (write-region (point-min) (+ 10 (line-beginning-position)) file nil 'silent))))

(defun romacs-agent-dead-host-tests--cut-exit (run harness cut)
  "Refuse a second attachment to RUN, then end HARNESS at CUT."
  (romacs-agent-dead-host-tests--prompt run harness)
  (let* ((first (romacs-agent-dead-host-tests--session run))
         (conn (romacs-agent-connection first))
         (file (expand-file-name "journal.jsonl" (romacs-agent-dir first))))
    (romacs-agent-mark (romacs-agent-id first) 'owed t)
    (set-process-filter conn #'ignore)
    (set-process-sentinel conn #'ignore)
    (romacs-agent--unpublish first)
    (unwind-protect
        (let ((romacs-agent--reattach-delays '(0)) child retry)
          ;; Let the retry fall due, then run it against the intended journal.
          (cl-letf (((symbol-function 'romacs-agent--reattach) (lambda (s) (setq retry s))))
            (setq child (romacs-agent-dead-host-tests--load run))
            (romacs-agent-dead-host-tests--wait "refusal" (lambda () (eq retry child))))
          (should (and (not (romacs-agent-connection child)) (romacs-agent--partial-ends-p child)))
          (if (eq cut 'grow)
              (cl-letf* ((read-all (symbol-function 'romacs-agent--read-journal))
                         ((symbol-function 'romacs-agent--read-journal)
                          (lambda (session &rest args)
                            (prog1 (apply read-all session args)
                              (when (and (eq session child) (process-live-p conn))
                                (romacs-agent-dead-host-tests--finish run harness conn file cut))))))
                (romacs-agent--reattach child)
                (romacs-agent-dead-host-tests--settle))
            (romacs-agent-dead-host-tests--finish run harness conn file cut)
            (romacs-agent--reattach child)
            (romacs-agent-dead-host-tests--settle))
          (if (eq cut 'result)
              (dotimes (i 2)
                (when (> i 0) (setq child (romacs-agent-dead-host-tests--load run)))
                (romacs-agent-tools--wake-missed)
                (should (romacs-agent--owed-p child))
                (should (romacs-agent--damaged-ends-p child))
                (should (= (length (romacs-agent-dead-host-tests--wakes run)) (1+ i)))
                (should (string-search "romacs_task_read" (car (romacs-agent-dead-host-tests--wakes run)))))
            (should-not (romacs-agent--partial-ends-p child))
            (should (equal (romacs-agent-reply child) "all done"))
            (should (= (romacs-agent-dead-host-tests--told run) 1))
            (should-not (romacs-agent--owed-p child))))
      (when (process-live-p conn) (delete-process conn)))))

(defun romacs-agent-dead-host-tests--refusal (cut)
  (dolist (harness '(claude codex))
    (ert-info ((symbol-name harness))
      (romacs-agent-dead-host-tests--with
       harness
       (format "while read -r line; do case \"$line\" in *go*) break;; esac; done; read -r again; %s echo '%s'"
               (if (eq harness 'claude) ""
                 "echo '{\"method\":\"item/completed\",\"params\":{\"threadId\":\"native\",\"turnId\":\"t1\",\"item\":{\"type\":\"agentMessage\",\"id\":\"m\",\"phase\":\"final_answer\",\"text\":\"all done\"}}}';")
               (cdr (assq harness romacs-agent-dead-host-tests--done)))
       (lambda (run) (romacs-agent-dead-host-tests--cut-exit run harness cut)) t))))

(ert-deftest romacs-agent-dead-host-refused-attachment-cut-exit ()
  (romacs-agent-dead-host-tests--refusal 'exit))

(ert-deftest romacs-agent-dead-host-refused-attachment-cut-result ()
  (romacs-agent-dead-host-tests--refusal 'result))

(ert-deftest romacs-agent-dead-host-refused-attachment-late-result ()
  (romacs-agent-dead-host-tests--refusal 'grow))

(defun romacs-agent-dead-host-tests--exits (run)
  "How many exits RUN's session told."
  (cl-count 'exit (romacs-agent-dead-host-tests--events run) :key (lambda (event) (plist-get event :type))))

(ert-deftest romacs-agent-dead-host-follow-up-can-open-without-input ()
  (dolist (driver '(claude codex agy))
    (dolist (ending '(exit stop closed))
      (ert-info ((format "%s %s" driver ending))
        (let ((child (romacs-agent--make :id (romacs-agent--uuid) :harness driver :state 'idle
                                         :harness-session "native" :driver-state (list :spoken t)
                                         :reply "earlier" :input-seq 2
                                         :done-seq 3 :completed-seq 3 :seq 3 :options '(:parent "p")))
              (romacs-agent-event-functions nil))
          (unless (eq ending 'closed)
            (romacs-agent--record
             child
             (pcase driver
               ('claude (romacs-mcp--object "seq" 4 "out" (romacs-mcp--object "type" "system" "subtype" "init"
                                                                           "session_id" "native")))
               ('codex (romacs-mcp--object "seq" 4 "out"
                                           (romacs-mcp--object "method" "turn/started" "params"
                                                               (romacs-mcp--object "turn" (romacs-mcp--object "id" "next")))))
               ('agy (romacs-mcp--object "seq" 4 "in"
                                         (json-parse-string (cdr (assq driver romacs-agent-dead-host-tests--prompts)))))))
            (unless (eq driver 'agy) (should (= (romacs-agent-input-seq child) 2))))
          (romacs-agent--record
           child (if (eq ending 'exit) (romacs-mcp--object "seq" 5 "exit" 137)
                   (romacs-mcp--object "seq" 5 "note" (romacs-mcp--object "type" "stopped" "turn" 4))))
          (if (eq ending 'closed)
              (should (equal (romacs-agent-reply child) "earlier"))
            (should (romacs-agent-failed child))
            (should (equal (mapcar #'car (romacs-agent-ends child)) '(5)))
            (should (string-search (if (eq ending 'stop) "Stopped by the user" "137")
                                   (romacs-agent-reply child)))))))))

(defun romacs-agent-dead-host-tests--stop-result (run case)
  "Check the stopped task's status and delivery in RUN for CASE."
  (let* ((session (romacs-agent-dead-host-tests--session run))
         (ring (romacs-agent--ring-host-p session))
         (turn (gethash "turnSeq" (romacs-agent--read-status session)))
         (poll (cadr (romacs-agent-tools--wait session 60000 (float-time))))
         (romacs-mcp-deferred-finish-function nil))
    (when ring (cl-incf (romacs-agent-seq session) 10))
    (romacs-agent-stop session)
    (romacs-agent-dead-host-tests--wait "stopped result" (lambda () (romacs-agent-failed session)))
    (when (eq case 'wait)
      (should (equal (gethash "result" (should (car (funcall poll)))) "Stopped by the user"))
      (funcall romacs-mcp-deferred-finish-function t))
    (romacs-agent-dead-host-tests--settle)
    (should-not (romacs-agent--owed-p session))
    (let ((task (romacs-agent-tools--status-of (romacs-mcp--object "taskId" (romacs-agent-id session)))))
      (should (equal (gethash "status" task) "failed"))
      (should (equal (gethash "result" task) "Stopped by the user")))
    (if ring
        (should (= (romacs-agent-done-seq session) turn))
      (should (> (romacs-agent-done-seq session) (romacs-agent-input-seq session)))
      (should (= (romacs-agent-done-seq session) (romacs-agent-seq session))))
    (let ((marker (romacs-agent--stopped-work session)))
      (should marker)
      (romacs-agent-stop session)
      (should (equal (gethash "run" marker) (gethash "run" (romacs-agent--stopped-work session))))
      (should (= turn (gethash "turn" (romacs-agent--stopped-work session)))))
    (let ((count (if (memq case '(none wait)) 0 1)))
      (should (= (romacs-agent-dead-host-tests--told run) count))
      (when (> count 0)
        (should (string-search "Stopped by the user" (car (romacs-agent-dead-host-tests--wakes run)))))
      (let ((again (romacs-agent-dead-host-tests--load run)))
        (romacs-agent-dead-host-tests--settle)
        (should (equal (romacs-agent-reply again) "Stopped by the user"))
        (should (= (romacs-agent-done-seq again) (romacs-agent-done-seq session)))
        (should (= (romacs-agent-dead-host-tests--told run) count))))))

(ert-deftest romacs-agent-dead-host-explicit-stop-ends-only-the-current-work ()
  (dolist (pair '((claude first) (codex first) (agy first) (claude second) (codex none) (agy wait) (claude wait) (codex wait)))
    (ert-info ((format "%S" pair))
      (let ((harness (car pair)) (case (cadr pair)))
        (romacs-agent-dead-host-tests--with
         harness (concat (when (eq case 'second)
                           (concat "while read -r line; do case \"$line\" in *user*) break;; esac; done; "
                                   "echo '{\"type\":\"result\",\"subtype\":\"success\",\"result\":\"[quiet] first reply\",\"is_error\":false}'; "))
                         "exec sleep 600")
         (lambda (run)
           (let ((session (romacs-agent-dead-host-tests--session run)))
             (setf (romacs-agent-options session)
                   (plist-put (romacs-agent-options session) :wake (if (eq case 'none) "none" "failure")))
             (romacs-agent-dead-host-tests--prompt run harness)
             (when (eq case 'second)
               (romacs-agent-dead-host-tests--wait
                "quiet first reply" (lambda () (equal (romacs-agent-reply session) "[quiet] first reply")))
               (romacs-agent-dead-host-tests--settle)
               (let ((line (string-replace "u1" "u2" (cdar romacs-agent-dead-host-tests--prompts))))
                 (process-send-string (romacs-agent-connection session)
                                      (concat (json-serialize (romacs-mcp--object "write" line)) "\n"))))
             (romacs-agent-dead-host-tests--wait
              "running" (lambda () (> (or (romacs-agent-input-seq session) 0) (romacs-agent-done-seq session))))
             (when (and (eq case 'wait) (memq harness '(claude codex)))
               (let ((opening (romacs-agent-input-seq session))
                     (line (if (eq harness 'claude)
                               (string-replace "u1" "u2" (cdar romacs-agent-dead-host-tests--prompts))
                             "{\"method\":\"turn/steer\",\"id\":\"turn/steer:1\",\"params\":{\"threadId\":\"native\",\"expectedTurnId\":\"t1\",\"input\":[{\"type\":\"text\",\"text\":\"more\"}]}}")))
                 (romacs-agent--mark-owed session)
                 (process-send-string (romacs-agent-connection session)
                                      (concat (json-serialize (romacs-mcp--object "write" line)) "\n"))
                 (romacs-agent-dead-host-tests--wait
                  "steer" (lambda () (> (romacs-agent-input-seq session) opening)))))
             (romacs-agent-dead-host-tests--stop-result run case))))))))

(defun romacs-agent-dead-host-tests--finish-during-stop (session)
  "Release SESSION's real reply between the stop marker and termination."
  (let ((stop (symbol-function 'romacs-agent--stop-harness)))
    (cl-letf (((symbol-function 'romacs-agent--stop-harness)
               (lambda (child)
                 (write-region "" nil (expand-file-name "finish" (getenv "HOME")) nil 'silent)
                 (romacs-agent-dead-host-tests--wait "done" (lambda () (equal (romacs-agent-reply child) "all done")))
                 (funcall stop child))))
      (romacs-agent-stop session))))

(ert-deftest romacs-agent-dead-host-stop-respects-completion-and-promised-work ()
  (dolist (case '(race sleep cancel restart promised))
    (ert-info ((symbol-name case))
      (romacs-agent-dead-host-tests--with
       'claude (if (eq case 'race)
                   (concat "while [ ! -f \"$HOME/finish\" ]; do sleep 0.05; done; echo '"
                           (cdar romacs-agent-dead-host-tests--done) "'; exec sleep 600")
                 "exec sleep 600")
       (lambda (run)
         (let* ((session (romacs-agent-dead-host-tests--session run))
                (resumed nil)
                (romacs-agent--resume-function (lambda (child message) (setq resumed (and message child)))))
           (romacs-agent-dead-host-tests--prompt run 'claude)
           (romacs-agent-dead-host-tests--wait "working" (lambda () (> (or (romacs-agent-input-seq session) 0) 0)))
           (pcase case
             ('race (romacs-agent-dead-host-tests--finish-during-stop session))
             ('sleep (romacs-agent-stop session t))
             ('cancel (setf (romacs-agent-cancelled session) t) (romacs-agent-stop session))
             ('restart
              (puthash session t romacs-agent--relaunching)
              (romacs-agent--stop-harness session t))
             ('promised
              (setf (romacs-agent-queue session) (list (romacs-agent-item "next" :kind 'next)))
              (romacs-agent-stop session)))
           (romacs-agent-dead-host-tests--wait "drained" (lambda () (not (romacs-agent-connection session))))
           (romacs-agent-dead-host-tests--settle)
           (remhash session romacs-agent--relaunching)
           (when (eq case 'promised) (should (eq session resumed)))
           (should-not (romacs-agent-failed session))
           (should (= (romacs-agent-dead-host-tests--told run) (if (eq case 'race) 1 0)))
           (when (eq case 'race) (should (equal (romacs-agent-reply session) "all done")))))))))

(ert-deftest romacs-agent-dead-host-killed-mid-turn-wakes-its-parent-once ()
  "A host killed in the middle of a turn, for each harness: its session
reads failed, its chat says so, and its parent is woken once, a restart
after it telling nobody again."
  (dolist (harness '(claude codex agy))
    (romacs-agent-dead-host-tests--with
     harness "exec sleep 600"
     (lambda (run)
       (let ((session (romacs-agent-dead-host-tests--session run)))
         (save-window-excursion (romacs-agent-show session))
         (romacs-agent-dead-host-tests--prompt run harness)
         (romacs-agent-dead-host-tests--kill run)
         (romacs-agent-dead-host-tests--wait "wake" (lambda () (romacs-agent-dead-host-tests--wakes run)))
         (should (eq (romacs-agent-state session) 'ended))
         (should (romacs-agent-failed session))
         (should (romacs-agent-interrupted session))
         (should (eq (romacs-agent-ui--state-key session) 'failed))
         (should (string-search "its supervisor died" (car (romacs-agent-dead-host-tests--wakes run))))
         (should (string-search "[failed" (car (romacs-agent-dead-host-tests--wakes run))))
         (with-current-buffer (gethash (romacs-agent-id session) romacs-agent-log--chats)
           (should (string-search "its supervisor died" (buffer-string))))
         ;; Looked for again, then a restart.
         (romacs-agent--attach session 0)
         (romacs-agent-dead-host-tests--load run)
         (romacs-agent-dead-host-tests--settle)
         (should (= (romacs-agent-dead-host-tests--exits run) 1))
         (should (= (romacs-agent-dead-host-tests--told run) 1)))))))

(ert-deftest romacs-agent-dead-host-resumed-ends-the-cut-turn-silently ()
  "A harness resumed after its host died ends the cut turn (Codex, agy):
its parent has that end.  It is told the next turn's."
  (romacs-agent-dead-host-tests--with
   'codex "exec sleep 600"
   (lambda (run)
     (let ((session (romacs-agent-dead-host-tests--session run)))
       (romacs-agent-dead-host-tests--prompt run 'codex)
       (romacs-agent-dead-host-tests--kill run)
       (romacs-agent-dead-host-tests--wait "wake" (lambda () (romacs-agent-dead-host-tests--wakes run)))
       (romacs-agent--raise session (list :type 'done :seq 5000 :error t :interrupted t :reason "Cut short when Codex stopped"))
       (romacs-agent-dead-host-tests--settle)
       (should (= (romacs-agent-dead-host-tests--told run) 1))
       (romacs-agent--raise session (list :type 'input :seq 5001 :text "again"))
       (romacs-agent--raise session (list :type 'done :seq 5002 :text "went well"))
       (romacs-agent-dead-host-tests--settle)
       (should (= (romacs-agent-dead-host-tests--told run) 2))
       (should (string-search "went well" (car (romacs-agent-dead-host-tests--wakes run))))))))

(ert-deftest romacs-agent-dead-host-resumed-after-a-restart-tells-nothing-again ()
  "The parent of a turn cut by its host's death, told, is told nothing
again when an editor started since resumes its harness, which ends it."
  (romacs-agent-dead-host-tests--with
   'agy "exec sleep 600"
   (lambda (run)
     (romacs-agent-dead-host-tests--prompt run 'agy)
     (romacs-agent-dead-host-tests--kill run)
     (romacs-agent-dead-host-tests--wait "wake" (lambda () (romacs-agent-dead-host-tests--wakes run)))
     (romacs-agent-dead-host-tests--settle)
     (let ((session (romacs-agent-dead-host-tests--load run)))
       (romacs-agent-dead-host-tests--settle)
       (romacs-agent--raise session (list :type 'run :seq 4999 :harness 'agy :provider 'agy))
       (should (romacs-agent-interrupted session))
       (setf (romacs-agent-caught-up session) t)
       (romacs-agent--raise session (list :type 'done :seq 5000 :error t :interrupted t :reason "Cut short"))
       (romacs-agent-dead-host-tests--settle)
       (should (= (romacs-agent-dead-host-tests--told run) 1))))))

(defconst romacs-agent-dead-host-tests--claude
  "#!/bin/sh
log=$(dirname \"$0\")/read
echo \"goes on: ${CLAUDE_CODE_RESUME_INTERRUPTED_TURN:-0}\" >> \"$log\"
while IFS= read -r line; do
  printf '%s\\n' \"$line\" >> \"$log\"
  case $line in
    *'\"initialize\"'*)
      if [ \"$CLAUDE_CODE_RESUME_INTERRUPTED_TURN\" = 1 ]; then
        echo '{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"native\",\"model\":\"m\"}'
      fi
      id=${line#*'\"request_id\":\"'}
      printf '{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"%s\",\"response\":{}}}\\n' \"${id%%'\"'*}\" ;;
    *'\"type\":\"finish\"'*) echo '{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"finished\"}' ;;
    *'\"type\":\"user\"'*) echo '{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"native\",\"model\":\"m\"}' ;;
  esac
done
"
  "A Claude Code that keeps what it reads and ends a turn on request.")

(defun romacs-agent-dead-host-tests--read (run)
  "What the harness RUN was resumed with read: how it goes on, then its messages."
  (let ((file (expand-file-name "read" (file-name-directory (directory-file-name (romacs-agent-dead-host-tests--dir run))))))
    (when (file-exists-p file)
      (cl-loop for line in (split-string (with-temp-buffer (insert-file-contents file) (buffer-string)) "\n" t)
               when (or (string-prefix-p "goes on" line) (string-search "\"type\":\"user\"" line)) collect line))))

(defun romacs-agent-dead-host-tests--resuming (run fn)
  "Call FN with RUN's session, its harness resumed being a real process."
  (let* ((romacs-agent-claude-program
          (expand-file-name "claude" (file-name-directory (directory-file-name (romacs-agent-dead-host-tests--dir run)))))
         ;; Not one this editor itself was started with.
         (process-environment (cons "CLAUDE_CODE_RESUME_INTERRUPTED_TURN" process-environment))
         (session (romacs-agent-dead-host-tests--session run)) (old (process-id (romacs-agent-dead-host-tests--host run))))
    (with-temp-file romacs-agent-claude-program (insert romacs-agent-dead-host-tests--claude))
    (set-file-modes romacs-agent-claude-program #o700)
    ;; A child of the test's own, never a unit of the user's.
    (cl-letf (((symbol-function 'romacs-agent--launch-unit) #'ignore))
      (unwind-protect (funcall fn session)
        (let ((pid (gethash "pid" (romacs-agent--read-json (expand-file-name "host.json" (romacs-agent-dir session))))))
          (unless (eql pid old) (signal-process pid 'SIGTERM)))))))

(ert-deftest romacs-agent-dead-host-exit-before-resumed-message ()
  (romacs-agent-dead-host-tests--with 'claude
   (format "while read -r line; do case $line in *'\"go\"'*) echo '%s';; esac; done" (cdar romacs-agent-dead-host-tests--done))
   (lambda (run)
     (romacs-agent-dead-host-tests--resuming run
      (lambda (session)
        (with-temp-file romacs-agent-claude-program (insert "#!/bin/sh\ngrep -q '\"type\":\"finish\"'\nexit 1\n"))
        (romacs-agent-dead-host-tests--prompt run 'claude)
        (romacs-agent-dead-host-tests--wait "answer" (lambda () (romacs-agent-dead-host-tests--wakes run)))
        (setf (romacs-agent-dead-host-tests--wakes run) nil)
        (romacs-agent-stop session 'reaped)
        (delete-process (romacs-agent-dead-host-tests--host run))
        (romacs-agent-dead-host-tests--settle)
        (romacs-agent-tools--message-to (romacs-agent-get (plist-get (romacs-agent-options session) :parent)) session "one more" "auto")
        (romacs-agent-dead-host-tests--wait "initialize" (lambda () (plist-get (romacs-agent-driver-state session) :initialize)))
        (romacs-agent--line session (romacs-mcp--object "type" "finish"))
        (romacs-agent-dead-host-tests--wait "exit" (lambda () (eq (romacs-agent-state session) 'ended)))
        (romacs-agent-dead-host-tests--settle)
        (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-queue session)) '("one more")))
        (should (romacs-agent-failed session))
        (should (= (romacs-agent-dead-host-tests--told run) 1))
        (should (string-search "harness exited" (car (romacs-agent-dead-host-tests--wakes run)))))))))

(ert-deftest romacs-agent-dead-host-resumed-for-a-message-reads-it-first ()
  "A message to a task whose host died in the middle of a turn resumes it,
and is the first its harness reads: that turn is not taken up before it.
The next goes into the turn it began.  The death was seen, or not yet."
  (dolist (seen '(t nil))
    (romacs-agent-dead-host-tests--with
     'claude "exec sleep 600"
     (lambda (run)
       (romacs-agent-dead-host-tests--resuming
        run
        (lambda (session)
          (let ((parent (romacs-agent-get (plist-get (romacs-agent-options session) :parent)))
                (romacs-agent--reattach-delays (and seen romacs-agent--reattach-delays)))
            (romacs-agent-dead-host-tests--prompt run 'claude)
            (romacs-agent-dead-host-tests--kill run)
            (romacs-agent-dead-host-tests--wait
             "loss" (lambda () (if seen (romacs-agent-dead-host-tests--wakes run) (eq (romacs-agent-state session) 'detached))))
            (romacs-agent-tools--message-to parent session "one" "auto")
            (romacs-agent-dead-host-tests--wait "first" (lambda () (cdr (romacs-agent-dead-host-tests--read run))))
            (pcase-let ((`(,on ,first) (romacs-agent-dead-host-tests--read run)))
              (should (equal on "goes on: 0"))
              (should (string-match-p "your process ended in the middle.*one" first)))
            (should (equal (gethash "delivery" (romacs-agent-tools--message-to parent session "two" "auto")) "steered"))
            (romacs-agent-dead-host-tests--wait "second" (lambda () (cddr (romacs-agent-dead-host-tests--read run))))
            (let ((second (nth 2 (romacs-agent-dead-host-tests--read run))))
              (should (string-search "two" second))
              (should-not (string-search "your process ended" second)))
            (should-not (romacs-agent-queue session))
            (should (eq (romacs-agent-state session) 'running))
            (romacs-agent-dead-host-tests--settle)
            (should (= (romacs-agent-dead-host-tests--told run) 1)))))))))

(ert-deftest romacs-agent-dead-host-renew-after-no-turn-resumed ()
  (let ((session (romacs-agent--make :id "cut" :title "test" :harness 'claude :state 'idle :interrupted t)))
    (should (string-match-p "send a message" (cadr (should-error (romacs-agent-renew session) :type 'user-error))))))

(ert-deftest romacs-agent-dead-host-resumed-for-none-goes-on-with-its-turn ()
  "Resumed for no message, a harness takes up the turn it was cut in."
  (romacs-agent-dead-host-tests--with
   'claude "exec sleep 600"
   (lambda (run)
     (romacs-agent-dead-host-tests--resuming
      run
      (lambda (session)
        (romacs-agent-dead-host-tests--prompt run 'claude)
        (romacs-agent-dead-host-tests--kill run)
        (romacs-agent-dead-host-tests--wait "wake" (lambda () (romacs-agent-dead-host-tests--wakes run)))
        (setf (romacs-agent-dead-host-tests--wakes run) nil)
        (should (string-match-p "interrupted" (cadr (should-error (romacs-agent-renew session) :type 'user-error))))
        (romacs-agent-resume session)
        (romacs-agent-dead-host-tests--wait "start" (lambda () (romacs-agent--ready-p session)))
        (should (equal (romacs-agent-dead-host-tests--read run) '("goes on: 1")))
        (should (romacs-agent-interrupted session))
        (romacs-agent--attempt-due session (car (gethash session romacs-agent--attempts)))
        (should (eq (romacs-agent-state session) 'running))
        ;; Before the first answer the resumed turn has only its init.
        (delete-process (romacs-agent-connection session))
        (romacs-agent-dead-host-tests--wait
         "reattach" (lambda () (and (process-live-p (romacs-agent-connection session)) (romacs-agent-caught-up session))))
        (should (eq (romacs-agent-state session) 'running))
        (should-not (romacs-agent--goes-p session (romacs-agent-item "later" :kind 'next)))
        (setq session (romacs-agent-dead-host-tests--load run))
        (romacs-agent-dead-host-tests--wait "restart" (lambda () (romacs-agent-caught-up session)))
        (should (eq (romacs-agent-state session) 'running))
        (should-not (romacs-agent-tools--idle-p session))
        (should-not (romacs-agent--goes-p session (romacs-agent-item "later" :kind 'next)))
        (romacs-agent--line session (romacs-mcp--object "type" "finish"))
        (romacs-agent-dead-host-tests--wait "completion" (lambda () (romacs-agent-dead-host-tests--wakes run)))
        (should (string-search "[completed" (car (romacs-agent-dead-host-tests--wakes run))))
        (should-not (romacs-agent-failed session)))))))

(ert-deftest romacs-agent-dead-host-every-harness-is-told-its-turn-was-cut ()
  "Resumed for a message, each harness is told before it that its turn was
cut.  A launch that failed leaves the next resume to the message waiting;
for none, or with a /compact ahead, nothing is told."
  (dolist (harness '(claude codex agy))
    (let ((session (romacs-agent--make :id (romacs-agent--uuid) :harness harness :provider (symbol-name harness) :state 'idle))
          (item (romacs-agent-item "waits" :kind 'next)) (compact (romacs-agent-item "/compact" :kind 'next))
          (romacs-agent-event-functions nil))
      (romacs-agent--raise session (list :type 'input :text "a turn" :seq 1))
      (romacs-agent--raise session (list :type 'exit :status "its supervisor died" :seq 2))
      (cl-letf (((symbol-function 'romacs-agent--check-config-dir) #'ignore)
                ((symbol-function 'romacs-agent--argv) #'ignore)
                ((symbol-function 'romacs-agent--launch) #'ignore)
                ((symbol-function 'romacs-agent--attach) #'ignore))
        (cl-flet ((resumed (&optional message)
                    (romacs-agent-resume session message)
                    (romacs-agent--attempt-over session)
                    (list (romacs-agent-brief session)
                          (gethash "forMessage" (json-parse-string (romacs-agent--run-note session))))))
          (should (equal (resumed t) (list romacs-agent--cut-note t)))
          (romacs-agent--raise session (list :type 'unstarted :seq 3 :text "never came up"))
          (romacs-agent--enqueue session item)
          (should (equal (resumed) (list romacs-agent--cut-note t)))
          (romacs-agent--dequeue session item)
          (should (equal (resumed) '(nil :false)))
          (romacs-agent--enqueue session compact)
          (should (equal (resumed t) '(nil t))))))))

(ert-deftest romacs-agent-dead-host-whose-socket-went-first ()
  "A dead host's socket, taken away by who found nothing listening before
its session's connection was seen to end, hides no death."
  (romacs-agent-dead-host-tests--with
   'claude "exec sleep 600"
   (lambda (run)
     (let* ((session (romacs-agent-dead-host-tests--session run)) (end (+ (float-time) 10)))
       (romacs-agent-dead-host-tests--prompt run 'claude)
       (signal-process (romacs-agent-dead-host-tests--host run) 'SIGKILL)
       ;; No output is read here: its connection's end waits.
       (while (and (romacs-agent--supervisor-listens-p session) (< (float-time) end)) (sleep-for 0 0))
       (should-not (file-exists-p (romacs-agent-host-socket session)))
       (romacs-agent-dead-host-tests--wait "wake" (lambda () (romacs-agent-dead-host-tests--wakes run)))
       (romacs-agent-dead-host-tests--settle)
       (should (= (romacs-agent-dead-host-tests--told run) 1))))))

(ert-deftest romacs-agent-dead-host-that-recorded-the-turns-end ()
  "A session this editor began, its attachment lost, whose host recorded
the turn's end before it died: that end is told, and no death."
  (romacs-agent-dead-host-tests--with
   'agy "exec sleep 600"
   (lambda (run)
     (let* ((session (romacs-agent-dead-host-tests--session run)) (dir (romacs-agent-dir session)))
       (romacs-agent-dead-host-tests--prompt run 'agy)
       (cl-letf (((symbol-function 'romacs-agent--reattach-later) #'ignore))
         (romacs-agent-dead-host-tests--kill run)
         (romacs-agent-dead-host-tests--wait "end" (lambda () (eq (romacs-agent-state session) 'detached))))
       (setf (romacs-agent-journal-start session) nil)
       (let ((seq (+ 5 (romacs-agent-seq session))) (status (romacs-agent--read-status session)))
         (write-region (concat (format "{\"seq\":%d,\"t\":3.0,\"out\":{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"native\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"all done\"}}}}}\n" (1- seq))
                               (format "{\"seq\":%d,\"t\":3.0,\"out\":%s}\n" seq (cdr (assq 'agy romacs-agent-dead-host-tests--done))))
                       nil (expand-file-name "journal.jsonl" dir) t 'silent)
         (puthash "state" "idle" status)
         (puthash "doneSeq" seq status)
         (puthash "seq" seq status)
         (romacs-agent--write-json (expand-file-name "status.json" dir) status))
       (romacs-agent--attach session 0)
       (romacs-agent-dead-host-tests--settle)
       (should (= (romacs-agent-dead-host-tests--exits run) 0))
       (should (= (romacs-agent-dead-host-tests--told run) 1))
       (should (string-search "[completed" (car (romacs-agent-dead-host-tests--wakes run))))))))

(ert-deftest romacs-agent-dead-host-stopped-here-is-no-death ()
  "A host this editor stopped, or whose next one is on its way, has died
as it was meant to."
  (let* ((dir (make-temp-file "romacs-dead-meant-" t)) (romacs-agent--launched (make-hash-table :test #'equal))
         (romacs-agent--relaunching (make-hash-table :test #'eq)) (told 0)
         (romacs-agent-event-functions (list (lambda (_ event) (when (eq (plist-get event :type) 'exit) (cl-incf told)))))
         (session nil))
    (unwind-protect
        (cl-flet ((ends (set)
                    (setq session (romacs-agent--make :id "m" :harness 'claude :dir dir :state 'detached :input-seq 5 :seq 5
                                                      :host-socket (expand-file-name "s" dir)))
                    (funcall set)
                    (romacs-agent--end-dead-run session)))
          (romacs-agent--write-json (expand-file-name "host.json" dir) (romacs-mcp--object "pid" (emacs-pid) "startTime" 1))
          (should-not (ends (lambda () (setf (romacs-agent-state session) 'starting))))
          (should-not (ends (lambda () (setf (romacs-agent-cancelled session) t))))
          (should-not (ends (lambda () (setf (romacs-agent-pending-selection session) '(:state restarting)))))
          (should-not (ends (lambda () (puthash session t romacs-agent--relaunching))))
          (should-not (ends (lambda () (puthash "m" 5 romacs-agent--launched))))
          (clrhash romacs-agent--launched)
          (write-region "" nil (expand-file-name "stopped" dir) nil 'silent)
          (should-not (ends #'ignore))
          (delete-file (expand-file-name "stopped" dir))
          (should (= told 0))
          (should (ends #'ignore))
          (should (= told 1))
          ;; Told already.
          (should-not (romacs-agent--end-dead-run session)))
      (delete-directory dir t))))

(ert-deftest romacs-agent-dead-host-found-at-a-restart ()
  "A host killed with no editor there: the next to load its session tells
its parent, once.  One whose socket is long gone is told to nobody."
  (dolist (harness '(claude codex agy))
    (dolist (socket '(t nil))
      (romacs-agent-dead-host-tests--with
       harness "exec sleep 600"
       (lambda (run)
         (romacs-agent-dead-host-tests--prompt run harness)
         (let* ((session (romacs-agent-dead-host-tests--session run)) (connection (romacs-agent-connection session)))
           (remhash (romacs-agent-id session) romacs-agent--sessions)
           (setf (romacs-agent-connection session) nil)
           (delete-process connection)
           (romacs-agent-dead-host-tests--kill run)
           (unless socket (delete-file (romacs-agent-host-socket session))))
         (dotimes (_ 2) (romacs-agent-dead-host-tests--load run) (romacs-agent-dead-host-tests--settle))
         (should (= (romacs-agent-dead-host-tests--told run) (if socket 1 0))))))))

(ert-deftest romacs-agent-dead-host-stopped-is-not-dead ()
  "A host stopped (SIGSTOP) is waited for, never judged dead, however its
attachment went, and goes on once it continues."
  (romacs-agent-dead-host-tests--with
   'claude "exec sleep 600"
   (lambda (run)
     (let ((session (romacs-agent-dead-host-tests--session run)) (host (romacs-agent-dead-host-tests--host run)))
       (romacs-agent-dead-host-tests--prompt run 'claude)
       (signal-process host 'SIGSTOP)
       (romacs-agent-dead-host-tests--wait
        "stop" (lambda () (equal (alist-get 'state (process-attributes (process-id host))) "T")))
       (should-not (romacs-agent--host-dead-p session))
       (delete-process (romacs-agent-connection session))
       (romacs-agent-dead-host-tests--settle)
       ;; Its tries spent.
       (let ((romacs-agent--reattach-delays nil))
         (when (romacs-agent-connection session) (delete-process (romacs-agent-connection session)))
         (romacs-agent-dead-host-tests--settle)
         (romacs-agent--connect-failed session 0 nil))
       (should (eq (romacs-agent-state session) 'detached))
       (should (= (romacs-agent-dead-host-tests--exits run) 0))
       (should-not (romacs-agent-dead-host-tests--wakes run))
       (signal-process host 'SIGCONT)
       (romacs-agent--attach session 0)
       (romacs-agent-dead-host-tests--wait "attachment" (lambda () (eq (romacs-agent-state session) 'running)))))))

(ert-deftest romacs-agent-dead-host-of-a-finished-session-is-quiet ()
  "A host killed between turns, or before any, ends no turn: nobody is
told, then or at a restart, for each harness."
  (dolist (harness '(claude codex agy))
    (dolist (prompted '(t nil))
      (romacs-agent-dead-host-tests--with
       harness (format "while read -r line; do case $line in *'\"go\"'*) printf '%%s\\n' '%s';; esac; done"
                       (cdr (assq harness romacs-agent-dead-host-tests--done)))
       (lambda (run)
         (let ((session (romacs-agent-dead-host-tests--session run)) (told 0))
           (when prompted
             (romacs-agent-dead-host-tests--prompt run harness)
             (romacs-agent-dead-host-tests--wait
              "end" (lambda () (let ((status (romacs-agent--read-status session)))
                                 (> (gethash "doneSeq" status) (gethash "turnSeq" status)))))
             (romacs-agent-dead-host-tests--settle)
             (setq told (romacs-agent-dead-host-tests--told run)))
           (romacs-agent-dead-host-tests--kill run)
           (romacs-agent-dead-host-tests--settle)
           (should (romacs-agent--host-dead-p session))
           (romacs-agent-dead-host-tests--load run)
           (romacs-agent-dead-host-tests--settle)
           (should (= (romacs-agent-dead-host-tests--exits run) 0))
           (should (= (romacs-agent-dead-host-tests--told run) told))))))))

(ert-deftest romacs-agent-dead-host-whose-exit-is-recorded-is-told-once ()
  "A host of before `status.json' that recorded its harness's exit in the
middle of a turn: a restart that owes its parent that end tells it alone."
  (romacs-agent-dead-host-tests--with
   'agy "exec sleep 600"
   (lambda (run)
     (let* ((session (romacs-agent-dead-host-tests--session run)) (dir (romacs-agent-dir session)))
       (romacs-agent-dead-host-tests--prompt run 'agy)
       (remhash (romacs-agent-id session) romacs-agent--sessions)
       (let ((connection (romacs-agent-connection session)))
         (setf (romacs-agent-connection session) nil)
         (delete-process connection))
       (romacs-agent-dead-host-tests--kill run)
       (delete-file (expand-file-name "status.json" dir))
       ;; The editor may trail the last write.  Append at the journal's
       ;; next sequence: a gap withholds the whole result.
       (let ((journal (expand-file-name "journal.jsonl" dir)))
         (write-region (format "{\"seq\":%d,\"t\":3.0,\"exit\":9}\n" (1+ (romacs-agent-store--last-seq journal)))
                       nil journal t 'silent))
       (romacs-agent-mark (romacs-agent-id session) 'owed t)
       (dotimes (_ 2) (romacs-agent-dead-host-tests--load run) (romacs-agent-dead-host-tests--settle))
       (should (= (romacs-agent-dead-host-tests--told run) 1))
       (should (string-search "exited (9)" (car (romacs-agent-dead-host-tests--wakes run))))))))

(ert-deftest romacs-agent-dead-host-evidence ()
  "Death is a pid gone or another process's; what cannot be told is none."
  (let* ((dir (make-temp-file "romacs-dead-evidence-" t))
         (session (romacs-agent--make :id "e" :harness 'claude :dir dir)) (me (emacs-pid)))
    (unwind-protect
        (cl-flet ((dead (&rest fields)
                    (romacs-agent--write-json (expand-file-name "host.json" dir) (apply #'romacs-mcp--object fields))
                    (and (romacs-agent--host-dead-p session) t)))
          (should-not (romacs-agent--host-dead-p session))
          (should-not (dead "harness" 1))
          (should-not (dead "pid" me))
          (should-not (dead "pid" me "startTime" (romacs-agent-tools--start-time me)))
          (should (dead "pid" me "startTime" 1))
          (should (dead "pid" (1- (expt 2 30)) "startTime" 1))
          (should (dead "pid" me "notesOnly" t))
          (cl-letf (((symbol-function 'romacs-agent-tools--start-time) #'ignore))
            (should-not (dead "pid" me "startTime" 1))))
      (delete-directory dir t))))

(ert-deftest romacs-agent-dead-host-unit-goes-on-past-a-tool-out-of-memory ()
  "A session's unit does not stop when the kernel kills one of its processes."
  (let ((romacs-agent-unit-properties '("MemoryMax=8G")) (given nil))
    (cl-letf (((symbol-function 'call-process) (lambda (_program &rest args) (setq given args) 0)))
      (should (romacs-agent--launch-unit "romacs-agent-test" '("true") process-environment)))
    (should (member "--property=OOMPolicy=continue" given))
    ;; A user's own comes later, and wins.
    (should (member "--property=MemoryMax=8G" (member "--property=OOMPolicy=continue" given)))))

(provide 'romacs-agent-dead-host-tests)
;;; romacs-agent-dead-host-tests.el ends here
