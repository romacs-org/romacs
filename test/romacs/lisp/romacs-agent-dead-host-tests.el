;;; romacs-agent-dead-host-tests.el --- A supervisor that died in the middle of a turn -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A supervisor killed (SIGKILL, the kernel out of memory) records no end of
;; its run.  Real hosts, killed and stopped, of a delegated task's session.

;;; Code:

(require 'ert)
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

(defun romacs-agent-dead-host-tests--start (harness dir id shell)
  "Start the host of session ID in DIR, its HARNESS the command SHELL."
  (let ((host (romacs-agent--found-program "romacs-agent-host")) (socket (romacs-agent--host-socket id)))
    (unless host (ert-skip "no agent host"))
    (make-directory (file-name-directory socket) t)
    (prog1 (apply #'start-process "romacs-dead-host" nil host "--dir" dir "--socket" socket
                  "--note" (format "{\"type\":\"run\",\"harness\":\"%s\",\"provider\":\"%s\"}" harness harness)
                  (append (unless (eq harness 'agy) '("--ring")) (list "--" "/bin/sh" "-c" shell)))
      (romacs-agent-dead-host-tests--wait "host" (lambda () (file-exists-p socket))))))

(defun romacs-agent-dead-host-tests--with (harness shell fn)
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
            (setf (romacs-agent-dead-host-tests--host run) (romacs-agent-dead-host-tests--start harness dir id shell))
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

(defun romacs-agent-dead-host-tests--prompt (run harness)
  "Begin a turn of RUN's HARNESS; return once its host says so."
  (let ((session (romacs-agent-dead-host-tests--session run)))
    (process-send-string (romacs-agent-connection session)
                         (concat (json-serialize
                                  (romacs-mcp--object "write" (cdr (assq harness romacs-agent-dead-host-tests--prompts))))
                                 "\n"))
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

(defun romacs-agent-dead-host-tests--exits (run)
  "How many exits RUN's session told."
  (cl-count 'exit (romacs-agent-dead-host-tests--events run) :key (lambda (event) (plist-get event :type))))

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
       (write-region (format "{\"seq\":%d,\"t\":3.0,\"exit\":9}\n" (+ 10 (romacs-agent-seq session)))
                     nil (expand-file-name "journal.jsonl" dir) t 'silent)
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
      (should (romacs-agent--launch-unit "romacs-agent-test" '("true"))))
    (should (member "--property=OOMPolicy=continue" given))
    ;; A user's own comes later, and wins.
    (should (member "--property=MemoryMax=8G" (member "--property=OOMPolicy=continue" given)))))

(provide 'romacs-agent-dead-host-tests)
;;; romacs-agent-dead-host-tests.el ends here
