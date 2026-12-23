;;; romacs-agent-attach-race-tests.el --- A run gone before its attachment -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

;; Loading romacs-agent installs romacs-agent-tools: the endpoint's
;; registrations are left as they were.
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent))

;; Codex's app-server driver is persistent: what a per-turn harness does is
;; a test harness's, reading the lines `codex exec' wrote.
(romacs-agent-define-harness 'perturn :lifetime 'per-turn :config-variable "PERTURN_HOME"
                             :config-default "~/.perturn" :decode-context #'romacs-agent--codex-decode-context
                             :decode (lambda (direction object context)
                                       (and (eq direction 'out) (romacs-agent--codex-decode direction object context))))

(defun romacs-agent-attach-race-tests--closed (session)
  "SESSION's connection, closed as a supervisor leaving closes it."
  (let ((process (make-process :name "closed" :command '("true") :noquery t :sentinel #'ignore)))
    (while (process-live-p process) (accept-process-output process 0.01))
    (process-put process 'romacs-agent session)
    (setf (romacs-agent-connection session) process)
    process))

(defun romacs-agent-attach-race-tests--journal (dir &rest records)
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region (mapconcat (lambda (record) (concat (romacs-agent--json record) "\n")) records "")
                  nil (expand-file-name "journal.jsonl" dir) nil 'silent)))

(defmacro romacs-agent-attach-race-tests--with (&rest body)
  (declare (indent 0))
  `(let* ((dir (make-temp-file "romacs-attach-race-" t))
          (session (romacs-agent--make :id "s" :harness 'perturn :provider "perturn" :dir dir :state 'starting
                                       :journal-start 0)))
     (unwind-protect (cl-letf (((symbol-function 'romacs-agent--drop-relays) #'ignore)) ,@body)
       (delete-directory dir t))))

(ert-deftest romacs-agent-attach-race-a-finished-run-is-read-from-its-journal ()
  ;; It ended before the attachment was answered: nothing was replayed,
  ;; and the journal says it all.
  (romacs-agent-attach-race-tests--with
    (romacs-agent-attach-race-tests--journal
     dir
     (romacs-mcp--object "seq" 1 "t" 1.0 "out" (romacs-mcp--object "type" "turn.started"))
     (romacs-mcp--object "seq" 2 "t" 1.0
                         "out" (romacs-mcp--object "type" "item.completed"
                                                   "item" (romacs-mcp--object "type" "agent_message" "id" "i" "text" "fast")))
     (romacs-mcp--object "seq" 3 "t" 1.0 "out" (romacs-mcp--object "type" "turn.completed"))
     (romacs-mcp--object "seq" 4 "t" 1.0 "exit" 0))
    (let ((next nil))
      (romacs-agent--enqueue session (romacs-agent-item "next"))
      (cl-letf (((symbol-function 'romacs-agent--turn) (lambda (_session text &rest _) (setq next text))))
        (romacs-agent--sentinel (romacs-agent-attach-race-tests--closed session) "finished\n"))
      (should (eq (romacs-agent-state session) 'idle))
      (should (equal (romacs-agent-reply session) "fast"))
      ;; And what waited for it goes.
      (should (equal next "next")))))

(ert-deftest romacs-agent-attach-race-a-run-still-going-is-detached ()
  ;; No exit in the journal: the supervisor may still run.
  (romacs-agent-attach-race-tests--with
    (romacs-agent-attach-race-tests--journal
     dir (romacs-mcp--object "seq" 1 "t" 1.0 "out" (romacs-mcp--object "type" "turn.started")))
    (romacs-agent--sentinel (romacs-agent-attach-race-tests--closed session) "finished\n")
    (should (eq (romacs-agent-state session) 'detached))))

(ert-deftest romacs-agent-attach-race-an-earlier-run-s-exit-is-not-this-one-s ()
  ;; A restored session reads its whole journal: the last run still goes.
  (romacs-agent-attach-race-tests--with
    (romacs-agent-attach-race-tests--journal
     dir
     (romacs-mcp--object "seq" 1 "t" 1.0 "out" (romacs-mcp--object "type" "turn.completed"))
     (romacs-mcp--object "seq" 2 "t" 1.0 "exit" 0)
     (romacs-mcp--object "seq" 3 "t" 1.0 "note" (romacs-mcp--object "type" "run"))
     (romacs-mcp--object "seq" 4 "t" 1.0 "in" "second")
     (romacs-mcp--object "seq" 5 "t" 1.0 "out" (romacs-mcp--object "type" "turn.started")))
    (romacs-agent--sentinel (romacs-agent-attach-race-tests--closed session) "finished\n")
    (should (eq (romacs-agent-state session) 'detached))))

(require 'romacs-agent-test-stored)

(defmacro romacs-agent-attach-race-tests--replay (&rest body)
  "Run BODY with a replay that can be replaced during a durable write."
  (declare (indent 0))
  `(romacs-agent-test-with-store
     (let* ((id (romacs-agent--uuid))
            (dir (expand-file-name id (romacs-agent--state-root)))
            (manifest (expand-file-name "manifest.json" dir))
            (old (make-pipe-process :name "old" :noquery t))
            (new (make-pipe-process :name "new" :noquery t))
            (session (romacs-agent--make :id id :dir dir :title "old" :title-auto 'prompt
                                         :cwd default-directory :state 'idle :harness 'claude
                                         :connection old :driver-state (list :spoken t :ready t)))
            (romacs-agent--sessions (make-hash-table :test #'equal))
            (romacs-agent-event-functions nil)
            (romacs-agent-caught-up-functions (list #'romacs-agent--manifest-caught-up))
            (ack (romacs-mcp--object "ring" t "lastRequest" 0 "state" "idle" "turns" 0))
            paused)
       (puthash id session romacs-agent--sessions)
       (make-directory dir t)
       (write-region "{}" nil manifest nil 'silent)
       (dolist (p (list old new)) (process-put p 'romacs-agent-kept t))
       (unwind-protect
           (cl-flet ((replace-host ()
                       (setq paused t)
                       (delete-process old)
                       (setf (romacs-agent-connection session) new (romacs-agent-caught-up session) nil)))
             ,@body)
         (delete-process old)
         (delete-process new)))))

(defmacro romacs-agent-attach-race-tests--recover (during &rest after)
  "Run DURING while saving a recovered row, then check AFTER."
  (declare (indent 1))
  `(romacs-agent-attach-race-tests--replay
     (let ((previous (make-pipe-process :name "previous" :noquery t))
           (item (romacs-agent-item "retry" :id "retry" :user t))
           (temporary (symbol-function 'romacs-mcp-private-temporary))
           (romacs-agent--dispatching nil) timers writes)
       (process-put previous 'host-run "same")
       (process-put previous 'ring-host t)
       (delete-process previous)
       (setf (romacs-agent-item-position item) 1.0 (romacs-agent-item-held item) 'sending)
       (romacs-agent--keep-item session item)
       (setf (romacs-agent-item-held item) 'written)
       (puthash session (list (list (list item) previous 1 nil nil)) romacs-agent--unconfirmed)
       (cl-letf (((symbol-function 'romacs-agent--read-status) (lambda (_) (romacs-mcp--object "hostRun" "same")))
                 ((symbol-function 'process-send-string) (lambda (p _) (push p writes)))
                 ((symbol-function 'run-at-time) (lambda (delay _repeat fn &rest args)
                                                   (when (equal delay 0) (push (cons fn args) timers))))
                 ((symbol-function 'romacs-mcp-private-temporary)
                  (lambda (file)
                    (when (and (not paused) (equal (file-name-nondirectory file) "queued.json"))
                      (setq paused t)
                      ,during)
                    (funcall temporary file))))
         (romacs-agent--supervisor-attached session old ack)
         (should paused)
         ,@after))))

(ert-deftest romacs-agent-attach-race-recovered-write ()
  (dolist (when-ack '(during echo after ordinary))
    (let (sent)
      (romacs-agent-attach-race-tests--recover
          (unless (eq when-ack 'ordinary)
            (replace-host)
            (unless (eq when-ack 'after)
              (romacs-agent--supervisor-attached session new ack)
              (setq sent writes)
              (when (eq when-ack 'echo)
                (romacs-agent--confirm-input session (romacs-mcp--object "romacsQueued" "retry")))))
        (while timers (let ((timer (pop timers))) (apply (car timer) (cdr timer))))
        (when (eq when-ack 'after)
          (should-not writes)
          (romacs-agent--supervisor-attached session new ack))
        (should (equal writes (list (romacs-agent-connection session))))
        (should-not (romacs-agent-queue session))
        (when (memq when-ack '(during echo))
          (should (equal sent (list new)))
          (let ((fresh (romacs-agent--make :id id :dir dir :state 'ended :harness 'claude)))
            (romacs-agent--restore-queue fresh nil)
            (should-not (romacs-agent-queue fresh))
            (should (equal (mapcar #'car (romacs-agent-unconfirmed-messages fresh))
                           (unless (eq when-ack 'echo) '("retry"))))))))))

(ert-deftest romacs-agent-attach-race-stop-during-recovery ()
  (dolist (close-during '(t nil))
    (let* ((romacs-agent--unit-stops (make-hash-table :test #'equal))
           (romacs-agent--pending-stops (make-hash-table :test #'eq))
           (romacs-agent-hold-functions (list (lambda (_) t)))
           starts (romacs-agent--resume-function (lambda (&rest _) (push t starts))))
      (cl-letf (((symbol-function 'make-process) (lambda (&rest _) (make-pipe-process :name "unit" :noquery t))))
        (romacs-agent-attach-race-tests--recover
            (progn
              (replace-host)
              (romacs-agent--supervisor-attached session new ack)
              (setf (romacs-agent-unit session) "fixture.service")
              (romacs-agent-stop session)
              (when close-during (delete-process new) (romacs-agent--connection-closed session)))
          (unless close-during (delete-process new) (romacs-agent--connection-closed session))
          (while timers (let ((timer (pop timers))) (apply (car timer) (cdr timer))))
          (should-not writes)
          (should-not starts)
          (romacs-agent--end-unit-stop "fixture.service" t)
          (should (equal starts '(t)))
          (should (equal (romacs-agent-queue session) (list item))))))))

(ert-deftest romacs-agent-attach-race-newer-manifest ()
  (dolist (conversation '(t nil))
    (romacs-agent-attach-race-tests--replay
      (when conversation (setf (romacs-agent-harness-session session) "first"))
      (puthash session t romacs-agent--manifest-owed)
      (let ((temporary (symbol-function 'romacs-mcp-private-temporary)))
        (cl-letf (((symbol-function 'romacs-mcp-private-temporary)
                   (lambda (file)
                     (when (and (not paused) (equal file manifest))
                       (replace-host)
                       (romacs-agent--apply-title-event session '(:title "new"))
                       (when conversation
                         (romacs-agent--apply-session-event session '(:harness-session "second")))
                       (romacs-agent--supervisor-attached session new ack))
                     (funcall temporary file))))
          (romacs-agent--supervisor-attached session old ack)))
      (should paused)
      (let ((saved (romacs-agent--read-json manifest)))
        (should (equal (gethash "title" saved) "new"))
        (should (equal (gethash "titleAuto" saved) "harness"))
        (when conversation
          (should (equal (gethash "harnessSession" saved) "second"))
          (should (equal (mapcar (lambda (row) (gethash "id" row)) (gethash "segments" saved))
                         '("first" "second")))))
      (should-not (gethash session romacs-agent--manifest-owed)))))

(ert-deftest romacs-agent-attach-race-seeding-segments ()
  (romacs-agent-attach-race-tests--replay
    (let ((derive (symbol-function 'romacs-agent--derive-legacy-segments)))
      (setf (romacs-agent-harness-session session) "first")
      (puthash session t romacs-agent--manifest-owed)
      (cl-letf (((symbol-function 'romacs-agent--derive-legacy-segments)
                 (lambda (s)
                   (prog1 (funcall derive s)
                     (unless paused
                       (replace-host)
                       (romacs-agent--apply-session-event session '(:harness-session "second"))
                       (romacs-agent--supervisor-attached session new ack))))))
        (romacs-agent--supervisor-attached session old ack)))
    (should paused)
    (let ((saved (romacs-agent--read-json manifest)))
      (should (equal (gethash "harnessSession" saved) "second"))
      (should (equal (gethash "id" (car (last (append (gethash "segments" saved) nil)))) "second")))))

(defun romacs-agent-attach-race-tests--blocked (harness exit outcome late)
  "Replace HARNESS during a send with EXIT, replay OUTCOME now or LATE."
  (romacs-agent-attach-race-tests--replay
    (let ((send (symbol-function 'process-send-string))
          (body (if (eq exit 'return) "message" (make-string 250000 ?a)))
          (romacs-agent--dispatching nil) timers writes result)
      (unless (eq exit 'return)
        (delete-process old)
        (setq old (make-process :name "blocked" :command '("sleep" "60") :connection-type 'pipe :noquery t)))
      (setf (romacs-agent-harness session) harness (romacs-agent-connection session) old (romacs-agent-caught-up session) t)
      (setf (romacs-agent-harness-session session) "thread")
      (romacs-agent--apply-driver-state session (list :thread "thread" :session "thread"))
      (process-put old 'host-run "same")
      (process-put old 'ring-host t)
      (when (memq outcome '(stored echo)) (puthash "lastRequest" 1 ack))
      (cl-flet ((interrupt ()
                  (replace-host)
                  (when (eq outcome 'echo)
                    (let ((key (romacs-agent-item-id (car (romacs-agent-queue session)))))
                      (romacs-agent--confirm-input session (romacs-mcp--object "romacsQueued" key))))
                  (unless late (romacs-agent--supervisor-attached session new ack))
                  (when (eq exit 'quit) (signal 'quit nil))))
        (cl-letf (((symbol-function 'romacs-agent--read-status)
                   (lambda (_) (romacs-mcp--object "hostRun" (if (eq outcome 'other) "other" "same"))))
                  ((symbol-function 'run-at-time)
                   (lambda (delay _repeat fn &rest args) (when (equal delay 0) (push (cons fn args) timers))))
                  ((symbol-function 'romacs--wait-reading-process-output)
                   (lambda (&rest args) (when (eq old (car (last args))) (interrupt))))
                  ((symbol-function 'process-send-string)
                   (lambda (p line)
                     (cond ((eq p new) (push line writes))
                           ((eq exit 'return) (interrupt))
                           (t (funcall send p line))))))
          (setq result (condition-case err (progn (romacs-agent-send session body nil nil nil nil t) 'return)
                         ((error quit) (car err))))
          (should paused)
          (when late (should-not writes) (romacs-agent--supervisor-attached session new ack))
          (while timers (let ((timer (pop timers))) (apply (car timer) (cdr timer))))
          (should (eq result (if (eq exit 'quit) 'quit 'return)))
          (should-not (romacs-agent-queue session))
          (should (= (length writes) (if (eq outcome 'missing) 1 0)))
          (pcase outcome
            ('missing (should (string-search body (car writes))))
            ('echo (should-not (romacs-agent-store-queued id)))
            (_ (romacs-agent-attach-race-tests--unsure session body))))))))

(defun romacs-agent-attach-race-tests--unsure (session body)
  "Check BODY remains available for review in SESSION and on reload."
  (let ((fresh (romacs-agent--make :id (romacs-agent-id session) :dir (romacs-agent-dir session)
                                   :state 'ended :harness (romacs-agent-harness session))))
    (romacs-agent--restore-queue fresh nil)
    (should-not (romacs-agent-queue fresh))
    (dolist (s (list session fresh))
      (let ((items (romacs-agent-unconfirmed-messages s)))
        (should (= 1 (length items)))
        (should (equal body (caar items)))))))

(ert-deftest romacs-agent-attach-race-blocked-write ()
  (dolist (harness '(claude codex agy))
    (dolist (exit '(error quit return))
      (dolist (outcome '(other missing stored echo))
        (dolist (late '(nil t))
          (ert-info ((format "%s %s %s late=%s" harness exit outcome late))
            (romacs-agent-attach-race-tests--blocked harness exit outcome late)))))))

(ert-deftest romacs-agent-attach-race-joined-write ()
  (romacs-agent-attach-race-tests--replay
    (process-put old 'host-run "same")
    (process-put old 'ring-host t)
    (dolist (text '("first" "second"))
      (romacs-agent--enqueue session (romacs-agent-item text :id text :kind 'next
                                                       :messages (list (romacs-agent-make-message text "parent" '(:session "p"))))))
    (setf (romacs-agent-caught-up session) t)
    (let ((romacs-agent-dequeued-functions
           (list (lambda (_ _item)
                   (unless paused
                     (replace-host)
                     (setf (romacs-agent-state session) 'detached)
                     (romacs-agent--supervisor-attached session new ack)))))
          writes)
      (cl-letf (((symbol-function 'romacs-agent--read-status) (lambda (_) (romacs-mcp--object "hostRun" "same")))
                ((symbol-function 'process-send-string) (lambda (p line) (when (eq p new) (push line writes)))))
        (romacs-agent--dispatch session))
      (should paused)
      (should (= (length writes) 1))
      (should (string-search "first" (car writes)))
      (should (string-search "second" (car writes)))
      (should-not (romacs-agent-queue session)))))

(provide 'romacs-agent-attach-race-tests)
;;; romacs-agent-attach-race-tests.el ends here
