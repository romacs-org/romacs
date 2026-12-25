;;; romacs-agent-launch-tests.el --- A session whose supervisor never comes up -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state))
(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-test-socket)

;; Loading romacs-agent installs romacs-agent-tools: the endpoint's
;; registrations are left as they were.
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-tools)
  (require 'romacs-agent-claude))

(defmacro romacs-agent-launch-tests--with (&rest body)
  "BODY with the idle session `parent' and its task `child', which has a
directory under `root' and no supervisor, its socket's under `run' (short
whatever TMPDIR is); `delivered' collects wakes."
  (declare (indent 0))
  `(let* ((root (make-temp-file "romacs-launch-" t))
          (run (romacs-test-socket-directory "launch-"))
          (romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--children (make-hash-table :test #'equal))
          (romacs-agent-tools--pending (make-hash-table :test #'equal))
          (romacs-agent-tools--waking (make-hash-table :test #'equal))
          (romacs-agent-tools--answered (make-hash-table :test #'equal))
          (romacs-agent-tools--scheduled (make-hash-table :test #'equal))
          (parent (romacs-agent--make :id "pppppppp-0000-4000-8000-000000000000" :harness 'claude :state 'idle
                                      :dir (expand-file-name "parent" root)))
          (child (romacs-agent--make :id "cccccccc-0000-4000-8000-000000000000" :harness 'claude :title "janitor"
                                     :dir (expand-file-name "child" root) :cwd root
                                     :host-socket (expand-file-name "host.sock" run)
                                     :options (list :parent "pppppppp-0000-4000-8000-000000000000")))
          (delivered nil))
     (make-directory (romacs-agent-dir child) t)
     (dolist (s (list parent child)) (puthash (romacs-agent-id s) s romacs-agent--sessions))
     (romacs-agent--index child)
     (cl-letf (((symbol-function 'romacs-agent-tools--deliver)
                (lambda (_session text done &rest _) (push text delivered) (funcall done)))
               ((symbol-function 'run-at-time) #'ignore))
       (unwind-protect (progn ,@body) (delete-directory root t) (delete-directory run t)))))

(defun romacs-agent-launch-tests--call (peer name args)
  (romacs-mcp--enqueue
   peer (romacs-mcp--object "jsonrpc" "2.0" "id" 1 "method" "tools/call"
                            "params" (romacs-mcp--object "name" name "arguments" args))))

(defun romacs-agent-launch-tests--dispatch-next ()
  (should (zerop (romacs-mcp--retire 10)))
  (let ((romacs-mcp--active (romacs-mcp--unqueue (pop romacs-mcp--queue))))
    (romacs-mcp--dispatch (plist-get romacs-mcp--active :peer)
                          (plist-get romacs-mcp--active :message))))

(ert-deftest romacs-agent-launch-cancel-before-queued-delegation ()
  (dolist (harness '(claude codex agy))
    (romacs-agent-launch-tests--with
      (let* ((owner (make-process :name "owner" :command '("cat") :noquery t))
             (peer (make-process :name "caller" :command '("cat") :noquery t))
             (romacs-mcp--peers (list owner peer)) (romacs-mcp--active nil)
             (romacs-mcp--queue nil) (romacs-mcp--queued (make-hash-table :test #'equal))
             (romacs-mcp-admission-paused t)
             (romacs-mcp-tools (copy-alist romacs-mcp-tools))
             (brief (romacs-mcp--object "task" "verify" "cwd" root))
             started)
        (unwind-protect
            (cl-letf (((symbol-function 'romacs-agent-start)
                       (lambda (&rest _) (setq started t) (user-error "Unexpected launch"))))
              (load "romacs-agent-tools" nil t)
              (setf (romacs-agent-harness child) harness)
              (dolist (p romacs-mcp--peers) (process-put p 'legacy 'ready))
              (process-put owner 'romacs-agent-session (romacs-agent-id parent))
              (process-put peer 'romacs-agent-session (romacs-agent-id child))
              (romacs-agent-launch-tests--call owner "romacs_task_cancel"
                                               (romacs-mcp--object "taskId" (romacs-agent-id child)))
              (romacs-agent-launch-tests--call peer "romacs_delegate_task" brief)
              (dotimes (_ 2) (romacs-agent-launch-tests--dispatch-next))
              (should (romacs-agent-cancelled child))
              (should-not started)
              (romacs-agent-launch-tests--call peer "romacs_delegate_task" brief)
              (delete-process peer)
              (should (= 1 (romacs-mcp--retire 10))))
          (delete-process owner)
          (when (process-live-p peer) (delete-process peer)))))))

(ert-deftest romacs-agent-launch-cancel-during-task-preparation ()
  (romacs-agent-launch-tests--with
    (let* ((id (romacs-agent-id parent))
           (romacs-agent--requests (make-hash-table :test #'equal))
           (caller id)
           (brief (romacs-mcp--object "task" "go" "cwd" root))
           prepare started)
      (cl-letf (((symbol-function 'romacs-agent-tools--caller) (lambda () caller))
                ((symbol-function 'romacs-agent-worktree-create) (lambda (_cwd callback) (setq prepare callback)))
                ((symbol-function 'romacs-agent-start) (lambda (&rest _) (setq started t) child)))
        (let ((cell (romacs-agent-tools--isolating (cons id nil) root #'romacs-agent-start)))
          (setf (romacs-agent-cancelled parent) t)
          (funcall prepare (list :cwd root :path root :branch "work"))
          (should (plist-get (car cell) :error)))
        (should-error (romacs-agent-adopt-session (romacs-agent-id child) id "none") :type 'user-error)
        (should-error (romacs-agent-tools--delegate (romacs-mcp--object "task" "go" "resume" "old" "cwd" root))
                      :type 'user-error)
        (setf (romacs-agent-cancelled child) t)
        (romacs-agent--changed child)
        (puthash (cons id "known") (romacs-agent-id child) romacs-agent--requests)
        (should (equal (romacs-agent-id child)
                       (gethash "taskId" (romacs-agent-tools--delegate
                                          (romacs-mcp--object "task" "go" "clientRequestId" "known")))))
        (should-not started)
        (setq caller nil)
        (romacs-agent-tools--delegate brief)
        (should started)))))

(ert-deftest romacs-agent-launch-a-missing-companion-is-an-error ()
  (let ((invocation-directory (file-name-as-directory (make-temp-file "romacs-bin-" t)))
        (exec-path nil))
    (unwind-protect
        (let ((err (should-error (romacs-agent--check-companions) :type 'user-error)))
          (should (string-match-p "romacs-agent-host is neither beside .* nor on PATH" (cadr err)))
          ;; Checked before anything is made: no half-made session.
          (let ((romacs-agent--sessions (make-hash-table :test #'equal))
                (romacs-agent-providers '(("claude" . nil))))
            (should-error (romacs-agent-start temporary-file-directory "go" "t" "claude") :type 'user-error)
            (should (= (hash-table-count romacs-agent--sessions) 0))))
      (delete-directory invocation-directory t))))

(defun romacs-agent-launch-tests--early-exit (harness ended)
  "Start HARNESS with a brief it never gets to read, beside a finished task.
ENDED: it has ended before the first look for its supervisor."
  (let ((timer (symbol-function 'run-at-time)) (launch (symbol-function 'romacs-agent--launch)))
    (romacs-agent-launch-tests--with
      (let* ((process-environment (append (list (concat "HOME=" root) (concat "XDG_STATE_HOME=" root)
                                                (concat "XDG_RUNTIME_DIR=" run)) process-environment))
             (prog (expand-file-name "fake" root))
             (romacs-agent-claude-program prog) (romacs-agent-codex-program prog) (romacs-agent-agy-program prog)
             (romacs-agent-providers '(("claude") ("codex") ("agy")))
             (options (list :parent (romacs-agent-id parent) :wake "all")))
        (with-temp-file prog (insert "#!/bin/sh\nexit 1\n"))
        (set-file-modes prog #o700)
        (cl-letf (((symbol-function 'run-at-time) timer)
                  ((symbol-function 'romacs-agent--launch-unit) #'ignore)
                  ((symbol-function 'romacs-agent--check-config-dir) #'ignore)
                  ((symbol-function 'romacs-agent--launch)
                   (lambda (session &rest args)
                     (apply launch session args)
                     (when ended
                       (with-timeout (5 (ert-fail "its host never ended"))
                         (while (or (not (romacs-agent--exited-after-p (romacs-agent--read-status session) nil))
                                    (file-exists-p (romacs-agent-host-socket session)))
                           (sleep-for 0.02)))))))
          (let ((task (romacs-agent-start root "do the work" "task" (symbol-name harness) options))
                (until (+ (float-time) 5)))
            (setf (romacs-agent-options child) options (romacs-agent-state child) 'running)
            (romacs-agent--raise child '(:type done :text "sibling" :seq 7))
            (while (and (not delivered) (< (float-time) until)) (accept-process-output nil 0.05))
            (should (romacs-agent-failed task))
            (should (equal (gethash "status" (car (funcall (cadr (romacs-agent-tools--wait task 60000 (float-time))))))
                           "failed"))
            (should (string-search "sibling" (car delivered)))
            (should (string-search "harness exited" (car delivered)))
            (romacs-agent--unpublish task)
            (setq task (romacs-agent--load (romacs-agent-dir task)))
            (romacs-agent-tools--wake-missed)
            (should (equal (romacs-agent-tools--status (romacs-agent-summary-held task)) "failed"))
            (should-not (romacs-agent-tools--all-pending-p parent))
            (romacs-agent-tools--flush parent)
            (should (length= delivered 1))))))))

(ert-deftest romacs-agent-launch-early-exit-releases-siblings ()
  (dolist (harness '(claude codex agy))
    (dolist (ended '(nil t))
      (ert-info ((format "%s, ended first: %s" harness ended)) (romacs-agent-launch-tests--early-exit harness ended)))))

(ert-deftest romacs-agent-launch-attaches-though-its-first-prompt-is-refused ()
  (romacs-agent-launch-tests--with
    (let ((process-environment (append (list (concat "HOME=" root) (concat "XDG_STATE_HOME=" root) (concat "XDG_RUNTIME_DIR=" run))
                                       process-environment))
          (attached nil))
      (cl-letf (((symbol-function 'romacs-agent--check-config-dir) #'ignore)
                ((symbol-function 'romacs-agent--launch) #'ignore)
                ((symbol-function 'romacs-agent--attach) (lambda (&rest _) (setq attached t)))
                ((symbol-function 'romacs-agent-send) (lambda (&rest _) (user-error "Refused"))))
        (let ((romacs-agent-providers '(("claude"))))
          (should-error (romacs-agent-start root "/compact focus" "task" "claude") :type 'user-error))
        (should attached)))))

(ert-deftest romacs-agent-launch-never-started-is-a-failed-end ()
  (romacs-agent-launch-tests--with
    ;; The last look for its supervisor, with no record of one.
    (romacs-agent--attach child 0)
    (should (eq (romacs-agent-state child) 'unstarted))
    (let ((task (romacs-agent-tools--task (romacs-agent-summary (romacs-agent-id child)))))
      (should (equal (gethash "status" task) "failed"))
      (should (equal (gethash "state" task) "unstarted"))
      (should (string-match-p "never started" (gethash "result" task))))
    ;; Its parent is woken with the failure.
    (romacs-agent-tools--wake child)
    (romacs-agent-tools--flush parent)
    (should (equal (plist-get (romacs-agent-tools--wake-parse (car delivered)) :state) "failed"))
    ;; One that ran once is detached, as before.
    (let ((ran (romacs-agent--make :id "dddddddd-0000-4000-8000-000000000000" :harness 'claude
                                   :dir (expand-file-name "ran" root) :host-socket (expand-file-name "x.sock" run))))
      (make-directory (romacs-agent-dir ran))
      (write-region "" nil (expand-file-name "journal.jsonl" (romacs-agent-dir ran)))
      (romacs-agent--attach ran 0)
      (should (eq (romacs-agent-state ran) 'detached)))))

(ert-deftest romacs-agent-launch-a-delegate-that-never-starts-fails-the-call ()
  (romacs-agent-launch-tests--with
    (let ((poll (cadr (romacs-agent-tools--started child (lambda () (romacs-agent-tools--task (romacs-agent-summary (romacs-agent-id child))))))))
      ;; Starting: no answer yet.
      (setf (romacs-agent-state child) 'starting)
      (should-not (funcall poll))
      (romacs-agent--attach child 0)
      (should-error (funcall poll) :type 'user-error)
      ;; The caller has the failure: no wake besides.
      (romacs-agent-tools--wake child)
      (romacs-agent-tools--flush parent)
      (should-not delivered))))

(ert-deftest romacs-agent-launch-a-delegate-answers-once-its-brief-is-had ()
  ;; A task started with its brief is answered once its supervisor has the
  ;; brief, not only once attached: an editor stopped right after leaves no
  ;; task that never had it.
  (romacs-agent-launch-tests--with
    (let ((poll (cadr (romacs-agent-tools--started child (lambda () 'answered) t))))
      ;; Attached, idle, the brief not yet journaled back: no answer yet.
      (setf (romacs-agent-state child) 'idle)
      (should-not (funcall poll))
      ;; Had: answered.
      (setf (romacs-agent-input-seq child) 4)
      (should (equal (funcall poll) '(answered)))))
  ;; Its harness gone before it had the brief: the call fails, not waits,
  ;; and the caller having the failure, its end wakes no one besides.
  (romacs-agent-launch-tests--with
    (let ((poll (cadr (romacs-agent-tools--started child (lambda () 'answered) t))))
      (setf (romacs-agent-state child) 'starting)
      (romacs-agent--raise child (list :type 'exit :status 1 :seq 3))
      (should (eq (romacs-agent-state child) 'ended))
      (should-error (funcall poll) :type 'user-error)
      (romacs-agent-tools--wake child)
      (romacs-agent-tools--flush parent)
      (should-not delivered))))

(ert-deftest romacs-agent-launch-each-failure-wakes-and-says-failed ()
  (romacs-agent-launch-tests--with
    ;; The first failure the delegate's caller had; a retry's fails again.
    (romacs-agent--attach child 0)
    (romacs-agent-tools--answer child (romacs-agent-done-seq child))
    (romacs-agent-tools--wake child)
    (romacs-agent-tools--flush parent)
    (should-not delivered)
    (setf (romacs-agent-state child) 'starting)
    (romacs-agent--attach child 0)
    (romacs-agent-tools--wake child)
    (romacs-agent-tools--flush parent)
    (should (= (length delivered) 1))
    ;; A message waiting for it does not make it running.
    (romacs-agent--enqueue child (romacs-agent-item "hello"))
    (should (equal (romacs-agent-tools--status (romacs-agent-summary (romacs-agent-id child))) "failed"))))

(ert-deftest romacs-agent-launch-waits-for-attach-as-long-as-it-tries ()
  (let ((scheduled nil) (session (romacs-agent--make :id "x" :harness 'claude)))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_time _repeat _fn _s request) (push (cdr request) scheduled))))
      (romacs-agent--stop-harness session))
    (should (equal scheduled (list (1- romacs-agent--launch-tries))))))

(ert-deftest romacs-agent-launch-new-turn-expires-waiting-stop ()
  (romacs-agent-launch-tests--with
    (let ((new (make-pipe-process :name "next-turn" :noquery t))
          timer stopped)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-agent--argv) #'ignore)
                    ((symbol-function 'romacs-agent--launch) #'ignore)
                    ((symbol-function 'romacs-agent--attach)
                     (lambda (session _) (setf (romacs-agent-connection session) new)))
                    ((symbol-function 'romacs-agent--stop-detached)
                     (lambda (session _relaunch) (setq stopped session))))
            (cl-letf (((symbol-function 'run-at-time)
                       (lambda (_time _repeat fn &rest args) (setq timer (cons fn args)))))
              (romacs-agent-stop child))
            (should timer)
            (should (gethash child romacs-agent--pending-stops))
            (romacs-agent--turn child "go")
            (should (eq (romacs-agent-connection child) new))
            (should-not (gethash child romacs-agent--pending-stops))
            (apply (car timer) (cdr timer))
            (should-not stopped))
        (delete-process new)))))

(ert-deftest romacs-agent-launch-a-restart-knows-it-never-started ()
  (romacs-agent-launch-tests--with
    (let ((dir (romacs-agent-dir child)))
      (romacs-agent--write-json (expand-file-name "manifest.json" dir)
                                (romacs-mcp--object "id" "eeeeeeee-0000-4000-8000-000000000000" "harness" "claude"
                                                    "cwd" root "title" "janitor"
                                                    "hostSocket" (expand-file-name "none.sock" run)))
      (let ((loaded (romacs-agent--load dir)))
        (should (eq (romacs-agent-state loaded) 'unstarted))
        (should (equal (romacs-agent-tools--status (romacs-agent-summary (romacs-agent-id loaded))) "failed"))))))

(ert-deftest romacs-agent-launch-resume-begins-a-conversation-that-never-was ()
  (romacs-agent-launch-tests--with
    (let ((resumed nil))
      (cl-letf (((symbol-function 'romacs-agent--argv) (lambda (_session resume) (push resume resumed) '("harness")))
                ((symbol-function 'romacs-agent--launch) #'ignore)
                ((symbol-function 'romacs-agent--attach) #'ignore)
                ((symbol-function 'romacs-agent--check-companions) #'ignore))
        (setf (romacs-agent-state child) 'unstarted)
        (romacs-agent-resume child)
        ;; A message reached it once: its conversation is there to resume.
        (setf (romacs-agent-input-seq child) 4)
        (romacs-agent-resume child))
      (should (equal resumed '(4 nil))))))

;; A launch's relay config written again only when it differs: an
;; unchanged one is neither written nor renamed.
(ert-deftest romacs-agent-launch-an-unchanged-config-is-not-written-again ()
  (let* ((root (make-temp-file "romacs-launch-json-" t))
         (file (expand-file-name "mcp.json" root))
         (writes 0)
         (write (symbol-function 'romacs-agent--write-json)))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--write-json)
                   (lambda (&rest args) (cl-incf writes) (apply write args))))
          (romacs-agent--keep-json file (romacs-mcp--object "a" 1 "b" "é"))
          (romacs-agent--keep-json file (romacs-mcp--object "a" 1 "b" "é"))
          (should (= writes 1))
          (romacs-agent--keep-json file (romacs-mcp--object "a" 2 "b" "é"))
          (should (= writes 2))
          (should (equal (gethash "a" (romacs-agent--read-json file)) 2)))
      (delete-directory root t))))

(provide 'romacs-agent-launch-tests)
;;; romacs-agent-launch-tests.el ends here

(defvar romacs-server-name)

(ert-deftest romacs-agent-launch-a-relay-knows-where-a-restart-says-it-is-under-way ()
  ;; A named server's sessions' relays get its restart's pending record,
  ;; so a call made during a restart waits for the successor; an unnamed
  ;; one's get none, and a call waits a short while alone.
  (require 'warm-restart)
  (let* ((root (make-temp-file "romacs-relay-" t))
         (warm-restart-directory root)
         (session (romacs-agent--make :id "r" :harness 'claude :dir root)))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--route) (lambda (_) "/route")))
          (let ((romacs-server-name "main"))
            (should (equal (member "--restart-pending" (romacs-agent--relay-args session))
                           (list "--restart-pending" (warm-restart-pending-file "main")))))
          (let ((romacs-server-name nil))
            (should-not (member "--restart-pending" (romacs-agent--relay-args session)))
            (should (equal (seq-take (romacs-agent--relay-args session) 5)
                           '("--socket" "/route" "--reconnect" "--session" "r")))))
      (delete-directory root t))))

(ert-deftest romacs-agent-launch-a-start-launches-at-once ()
  ;; A start launches its supervisor at once; one whose launch fails ends
  ;; the session unstarted and failed, as a supervisor that never came up,
  ;; and its caller has the error too.
  (let* ((root (make-temp-file "romacs-start-" t))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent--children (make-hash-table :test #'equal))
         (romacs-agent-providers (list (cons "claude" root)))
         (launched nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--check-companions) #'ignore)
                  ((symbol-function 'romacs-agent--state-root) (lambda () root))
                  ((symbol-function 'romacs-agent--argv) (lambda (&rest _) '("harness")))
                  ((symbol-function 'romacs-agent--launch) (lambda (session &rest _) (push (romacs-agent-id session) launched)))
                  ((symbol-function 'romacs-agent--attach) #'ignore)
                  ((symbol-function 'romacs-agent--no-supervisor) #'ignore))
          (let ((session (romacs-agent-start root nil nil "claude")))
            (should (equal launched (list (romacs-agent-id session)))))
          (cl-letf (((symbol-function 'romacs-agent--launch) (lambda (&rest _) (error "No such directory"))))
            (should-error (romacs-agent-start root nil nil "claude"))
            (let ((session (cl-find-if (lambda (s) (not (member (romacs-agent-id s) launched)))
                                       (hash-table-values romacs-agent--sessions))))
              (should (eq (romacs-agent-state session) 'unstarted))
              (should (romacs-agent-failed session))
              (should (string-match-p "No such directory" (romacs-agent-reply session))))))
      (delete-directory root t))))

(ert-deftest romacs-agent-launch-a-refusal-past-the-deadline-corrects-its-end ()
  ;; The deadline ended the launch, its harness left running: refused after
  ;; that, its reason is the harness's, and its parent has one end of it,
  ;; whether that end had gone to it by then, not yet, or was being told.
  (require 'romacs-agent-codex)
  (dolist (handed '(nil t telling))
    (romacs-agent-launch-tests--with
      (setf (romacs-agent-harness child) 'codex (romacs-agent-state child) 'starting (romacs-agent-caught-up child) t)
      (let ((token (romacs-agent--attempt child)) (seq 0))
        (cl-flet ((feed (key object)
                    (romacs-agent--record child (romacs-mcp--object "seq" (cl-incf seq) key object)))
                  (hand-on () (romacs-agent-tools--wake child) (romacs-agent-tools--flush parent)))
          (cl-letf (((symbol-function 'romacs-agent--line) #'ignore))
            (feed "note" (romacs-mcp--object "type" "run" "harness" "codex"))
            (setf (romacs-agent-state child) 'starting)
            (let* ((refuse (lambda (&rest _)
                             (feed "in" (romacs-mcp--object
                                         "id" "initialize:1" "method" "initialize"
                                         "params" (romacs-mcp--object "capabilities" (romacs-mcp--object))))
                             (feed "out" (romacs-mcp--object "id" "initialize:1" "error"
                                                             (romacs-mcp--object "code" -1 "message" "bad")))))
                   (observer (lambda (&rest _)
                               (when (eq handed 'telling)
                                 (setq handed nil)
                                 (funcall refuse)
                                 (setq refuse #'ignore))))
                   (romacs-agent-event-functions (cons observer romacs-agent-event-functions)))
              (romacs-agent--attempt-due child token)
              (when handed (hand-on))
              (funcall refuse)))
          (should (eq (romacs-agent-state child) 'unstarted))
          (should (equal (romacs-agent-reply child) "Codex could not start: bad"))
          ;; Two would go in one wake.
          (should (= (length (romacs-agent-ends child)) 1))
          (hand-on)
          (should (= (length delivered) 1))
          (should (string-match-p (if handed "did not come up" "Codex could not start: bad") (car delivered)))
          ;; The next launch's refusal is an end of its own.
          (romacs-agent--attempt child)
          (setf (romacs-agent-state child) 'starting)
          (cl-letf (((symbol-function 'romacs-agent--line) #'ignore))
            (feed "note" (romacs-mcp--object "type" "run" "harness" "codex"))
            (feed "out" (romacs-mcp--object "id" "initialize:2" "error" (romacs-mcp--object "code" -1 "message" "again"))))
          (hand-on)
          (should (= (length delivered) 2)))))))

(ert-deftest romacs-agent-launch-each-refused-launch-replayed-is-an-end ()
  ;; Replayed, two refusals with no exit between (a host killed) are two
  ;; launches': neither end is lost.
  (require 'romacs-agent-codex)
  (romacs-agent-launch-tests--with
    (setf (romacs-agent-harness child) 'codex)
    (let ((seq 0))
      (dolist (why '("bad" "again"))
        (dolist (record (list (list "note" (romacs-mcp--object "type" "run" "harness" "codex"))
                              (list "out" (romacs-mcp--object "id" "initialize:1" "error"
                                                              (romacs-mcp--object "code" -1 "message" why)))))
          (romacs-agent--record-from-disk child (apply #'romacs-mcp--object "seq" (cl-incf seq) record)))))
    (should (equal (mapcar #'cl-second (romacs-agent-ends child))
                   '("Codex could not start: again" "Codex could not start: bad")))))

(defun romacs-agent-launch-tests--resuming (body)
  "Call BODY with an ended session that can be resumed, with no supervisor,
and two functions: FIRE calls its launch attempt's last deadline, DUE
returns the timers armed, each (FUNCTION . ARGS)."
  (let* ((root (make-temp-file "romacs-launch-" t))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent--children (make-hash-table :test #'equal))
         (romacs-agent--attempts (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--resuming (make-hash-table :test #'equal))
         (session (romacs-agent--make :id "cccccccc-0000-4000-8000-000000000000" :harness 'claude :title "janitor"
                                      :dir (expand-file-name "child" root) :cwd root :state 'ended :input-seq 4
                                      ;; Never listened at: its launch and attach are the test's.
                                      :host-socket (expand-file-name "host.sock" root)))
         (due nil))
    (make-directory (romacs-agent-dir session) t)
    (puthash (romacs-agent-id session) session romacs-agent--sessions)
    (cl-letf (((symbol-function 'romacs-agent--check-companions) #'ignore)
              ((symbol-function 'romacs-agent--attach) #'ignore)
              ((symbol-function 'run-at-time) (lambda (_time _repeat function &rest args) (push (cons function args) due) nil)))
      (unwind-protect
          (funcall body session
                   (lambda () (let ((entry (cl-find 'romacs-agent--attempt-due due :key #'car)))
                                (apply (car entry) (cdr entry))))
                   (lambda () due))
        (delete-directory root t)))))

(ert-deftest romacs-agent-launch-a-resume-that-fails-or-is-quit-ends-failed ()
  "romacs#271: a resume whose launch fails or is quit ends the session
failed, saying why, and its caller has the error: never `starting' for
ever."
  (dolist (raised '((error "argv broke") (quit)))
    (romacs-agent-launch-tests--resuming
     (lambda (session _fire _due)
       (cl-letf (((symbol-function 'romacs-agent--argv) (lambda (&rest _) (signal (car raised) (cdr raised)))))
         (should (eq (car raised) (car (condition-case err (romacs-agent-resume session) ((error quit) err)))))
         (should (eq (romacs-agent-state session) 'unstarted))
         (should (romacs-agent-failed session))
         (should (string-match-p (if (eq (car raised) 'quit) "Quit" "argv broke") (romacs-agent-reply session)))
         (should-not (gethash (romacs-agent-id session) romacs-agent--resuming)))))))

(ert-deftest romacs-agent-launch-a-resume-with-no-run-ends-failed-at-its-deadline ()
  "romacs#271: a launch no run of its harness follows within
`romacs-agent-start-deadline' of its launch, or whose run never comes
up, ends the session failed, saying so; a run that comes up disarms it."
  (romacs-agent-launch-tests--resuming
   (lambda (session fire _due)
     (let ((launched 0))
       (cl-letf (((symbol-function 'romacs-agent--argv) (lambda (&rest _) '("harness")))
                 ((symbol-function 'romacs-agent--launch) (lambda (&rest _) (cl-incf launched))))
         ;; Launched, no run: failed at the deadline.
         (romacs-agent-resume session)
         (should (= launched 1))
         (funcall fire)
         (should (eq (romacs-agent-state session) 'unstarted))
         (should (string-match-p "no run of its harness began" (romacs-agent-reply session)))
         ;; Its new supervisor never attached, the session taken for
         ;; detached by its earlier run's records: failed all the same.
         (romacs-agent-resume session)
         (setf (romacs-agent-state session) 'detached)
         (funcall fire)
         (should (eq (romacs-agent-state session) 'unstarted))
         ;; A run began and came up: the deadline does nothing, whatever
         ;; the run's state since.
         (dolist (state '(idle detached))
           (setf (romacs-agent-state session) 'ended)
           (romacs-agent-resume session)
           (romacs-agent--raise session (list :type 'run :seq (1+ (romacs-agent-seq session))))
           (setf (romacs-agent-state session) state)
           (funcall fire)
           (should (eq (romacs-agent-state session) state)))
         ;; A run began and never came up (its startup unanswered): failed,
         ;; saying so, its supervisor left running (no stop, no other host):
         ;; stopped, the queue would resume it at once.
         (setf (romacs-agent-state session) 'ended)
         (romacs-agent-resume session)
         (romacs-agent--raise session (list :type 'run :seq (1+ (romacs-agent-seq session))))
         (setf (romacs-agent-state session) 'starting)
         (let ((touched 0))
           (cl-letf (((symbol-function 'romacs-agent-stop) (lambda (&rest _) (cl-incf touched)))
                     ((symbol-function 'romacs-agent--no-supervisor) (lambda (&rest _) (cl-incf touched))))
             (funcall fire))
           (should (= touched 0)))
         (should (eq (romacs-agent-state session) 'unstarted))
         (should (string-match-p "did not come up" (romacs-agent-reply session)))
         (should (= launched 5)))))))

(ert-deftest romacs-agent-launch-a-renewal-whose-resume-failed-waits-for-the-next ()
  "romacs#271: a renewal whose new run failed to launch is finished by the
next resume, and its session says so."
  (require 'romacs-agent-renew)
  (romacs-agent-launch-tests--resuming
   (lambda (session _fire _due)
     (let* ((said nil)
            (romacs-agent-event-functions (cons (lambda (_ event) (when (eq (plist-get event :type) 'error)
                                                                     (push (plist-get event :text) said)))
                                                romacs-agent-event-functions)))
       (setf (romacs-agent-renewing session) t)
       (puthash session t romacs-agent-renew--finishing)
       (cl-letf (((symbol-function 'romacs-agent--argv) (lambda (&rest _) (error "argv broke"))))
         (ignore-errors (romacs-agent-resume session)))
       (should-not (gethash session romacs-agent-renew--finishing))
       (should (cl-some (lambda (text) (string-match-p "Renewal not finished" text)) said))))))

(ert-deftest romacs-agent-launch-selection-replacement-exits-before-attach ()
  (romacs-agent-launch-tests--resuming
   (lambda (session _fire _due)
     (let ((romacs-agent--launched (make-hash-table :test #'equal)))
       (setf (romacs-agent-state session) 'starting
             (romacs-agent-journal-start session) 0
             (romacs-agent-pending-selection session) (list :state 'resuming))
       (puthash (romacs-agent-id session) 0 romacs-agent--launched)
       (with-temp-file (expand-file-name "journal.jsonl" (romacs-agent-dir session))
         (insert "{\"seq\":1,\"t\":1,\"note\":{\"type\":\"run\"}}\n"
                 "{\"seq\":2,\"t\":2,\"exit\":1}\n"))
       (romacs-agent--connect-failed session 1 nil)
       (should (eq (romacs-agent-state session) 'ended))
       (should-not (romacs-agent-pending-selection session))
       (should (romacs-agent--ended-p session))
       (should-error (romacs-agent-send session "after") :type 'user-error)
       (should-not (romacs-agent-queue session))))))

(ert-deftest romacs-agent-launch-a-new-sessions-exit-is-read-unattached ()
  "A new session's run that ended before anything attached ends it failed.
Until its status says so nothing of it is folded, and what an earlier
run left unseen, its exit too, ends no later launch."
  (dolist (earlier '(0 2))
    (romacs-agent-launch-tests--with
      (let* ((romacs-agent--launched (make-hash-table :test #'equal))
             (exits nil)
             (romacs-agent-event-functions
              (list (lambda (_session event) (when (eq (plist-get event :type) 'exit) (push (plist-get event :seq) exits))))))
        (cl-flet ((write (file append &rest records)
                    (write-region (mapconcat (lambda (record) (concat (romacs-agent--json record) "\n")) records) nil
                                  (expand-file-name file (romacs-agent-dir child)) append 'silent))
                  (record (seq key value) (romacs-mcp--object "seq" seq "t" 1.0 key value)))
          (let ((run (romacs-mcp--object "type" "run")))
            (when (> earlier 0)
              (write "journal.jsonl" t (record 1 "note" run) (record 2 "exit" 1))
              (write "status.json" nil (romacs-mcp--object "state" "exited" "seq" 2 "failed" "exited 1")))
            (puthash (romacs-agent-id child) earlier romacs-agent--launched)
            (setf (romacs-agent-state child) 'starting)
            (should-not (romacs-agent--caught-up-p child))
            (write "journal.jsonl" t (record (+ earlier 1) "note" run))
            (should-not (romacs-agent--caught-up-p child))
            (should (zerop (romacs-agent-seq child)))
            (write "journal.jsonl" t (record (+ earlier 2) "exit" 1))
            (write "status.json" nil (romacs-mcp--object "state" "exited" "seq" (+ earlier 2) "failed" "exited 1"))
            (should (romacs-agent--caught-up-p child))
            (should (eq (romacs-agent-state child) 'ended))
            (should (romacs-agent-failed child))
            (should (= (romacs-agent-seq child) (+ earlier 2)))
            (should (memql (+ earlier 2) exits))))))))

(ert-deftest romacs-agent-launch-an-unanswered-attachment-reads-the-end ()
  "A supervisor that took the attachment and left without a word ended its
run, unless it says it still runs or another server has it."
  (dolist (case '(("exited" nil ended) ("running" nil detached) ("exited" t detached)))
    (pcase-let ((`(,status ,refused ,state) case))
      (ert-info ((format "%S" case))
        (romacs-agent-launch-tests--with
          (let ((romacs-agent--launched (make-hash-table :test #'equal)))
            (write-region (concat "{\"seq\":1,\"t\":1,\"note\":{\"type\":\"run\"}}\n"
                                  (when (equal status "exited") "{\"seq\":2,\"t\":2,\"exit\":1}\n"))
                          nil (expand-file-name "journal.jsonl" (romacs-agent-dir child)) nil 'silent)
            (write-region (format "{\"state\":%S,\"seq\":2}" status)
                          nil (expand-file-name "status.json" (romacs-agent-dir child)) nil 'silent)
            (puthash (romacs-agent-id child) 0 romacs-agent--launched)
            (setf (romacs-agent-state child) 'starting)
            (romacs-agent--connection-closed child refused)
            (should (eq (romacs-agent-state child) state))
            (should (eq (and (romacs-agent-failed child) t) (eq state 'ended)))
            (should-not (gethash (romacs-agent-id child) romacs-agent--launched))))))))

(ert-deftest romacs-agent-launch-an-unanswered-attachment-ends-no-later-run ()
  "An earlier run's unseen exit does not end the launched one, whose
supervisor died without a word; what fails to read stops no clean-up."
  (dolist (unreadable '(nil t))
    (romacs-agent-launch-tests--with
      (let ((romacs-agent--launched (make-hash-table :test #'equal)))
        (write-region (concat "{\"seq\":1,\"t\":1,\"note\":{\"type\":\"run\"}}\n{\"seq\":2,\"t\":2,\"exit\":1}\n"
                              "{\"seq\":3,\"t\":3,\"note\":{\"type\":\"run\"}}\n")
                      nil (expand-file-name "journal.jsonl" (romacs-agent-dir child)) nil 'silent)
        (write-region (format "{\"state\":%S,\"seq\":3}" (if unreadable "exited" "starting"))
                      nil (expand-file-name "status.json" (romacs-agent-dir child)) nil 'silent)
        (setf (romacs-agent-seq child) 1 (romacs-agent-state child) 'starting)
        (puthash (romacs-agent-id child) 2 romacs-agent--launched)
        (cl-letf* ((read (symbol-function 'romacs-agent--read-journal))
                   ((symbol-function 'romacs-agent--read-journal)
                    (lambda (&rest args) (if unreadable (error "Unreadable") (apply read args)))))
          (romacs-agent--connection-closed child))
        (should (eq (romacs-agent-state child) 'detached))
        (should-not (gethash (romacs-agent-id child) romacs-agent--launched))))))

(ert-deftest romacs-agent-launch-knows-what-an-unseen-run-left ()
  "The launched run is numbered, and known to be, after its last
supervisor's records too."
  (romacs-agent-launch-tests--with
    (let ((romacs-agent--launched (make-hash-table :test #'equal)))
      (write-region "{\"state\":\"exited\",\"seq\":2}" nil (expand-file-name "status.json" (romacs-agent-dir child)) nil 'silent)
      (cl-letf (((symbol-function 'romacs-agent--host-command) (lambda (&rest _) '("true")))
                ((symbol-function 'romacs-agent--session-host-tracking) #'ignore)
                ((symbol-function 'romacs-agent--manifest) #'ignore))
        (romacs-agent--launch child nil))
      (should (eql (gethash (romacs-agent-id child) romacs-agent--launched) 2))
      (should (equal (romacs-agent--seq-floor child) '("--seq-floor" "2"))))))

(ert-deftest romacs-agent-launch-an-earlier-runs-exit-is-no-end-of-a-launch ()
  "A launched supervisor not yet listening is waited for, though the
records read on hold the exit of the run before it: only an exit after
the launched run's own `run' note ends it."
  (romacs-agent-launch-tests--resuming
   (lambda (session _fire _due)
     (let ((journal (expand-file-name "journal.jsonl" (romacs-agent-dir session)))
           (romacs-agent--launched (make-hash-table :test #'equal)))
       (cl-flet ((write (&rest records)
                   (dolist (record records)
                     (write-region (concat (romacs-agent--json record) "\n") nil journal t 'silent))))
         (write (romacs-mcp--object "seq" 1 "t" 1.0 "note" (romacs-mcp--object "type" "run"))
                (romacs-mcp--object "seq" 2 "t" 2.0 "exit" 0))
         (setf (romacs-agent-journal-start session) 0)
         ;; No launch waits: its last run ended.
         (should (romacs-agent--caught-up-p session))
         ;; A launch waits: that exit was the run before it.
         (puthash (romacs-agent-id session) (romacs-agent-seq session) romacs-agent--launched)
         (should-not (romacs-agent--caught-up-p session))
         ;; The launched run began, read by one try; it ended before the
         ;; next one attached.
         (write (romacs-mcp--object "seq" 3 "t" 3.0 "note" (romacs-mcp--object "type" "run")))
         (should-not (romacs-agent--caught-up-p session))
         (write (romacs-mcp--object "seq" 4 "t" 4.0 "exit" 0))
         (should (romacs-agent--caught-up-p session)))))))

(defun romacs-agent-launch-tests--stop-boundary (session case)
  "Try CASE at the instant SESSION asks the manager to reuse its unit."
  (let* ((romacs-agent--unit-stops (make-hash-table :test #'equal))
         (unit (concat "romacs-agent-" (romacs-agent--key (romacs-agent-id session))))
         (client (make-pipe-process :name "old-stop" :noquery t))
         (timer (timer-create)) (later (symbol-function 'run-at-time))
         (cancel (symbol-function 'cancel-timer)) cancelled retry calls told boundary)
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--session-host-tracking) (lambda (_) 'unit))
                  ((symbol-function 'romacs-agent--host-command) #'ignore)
                  ((symbol-function 'romacs-agent--argv) (lambda (&rest _) '("fake")))
                  ((symbol-function 'romacs-agent--project-environment) #'identity)
                  ((symbol-function 'make-process) (lambda (&rest args) (push (plist-get args :sentinel) calls) client))
                  ((symbol-function 'run-at-time)
                   (lambda (delay repeat fn &rest args)
                     (if (not (equal delay 5)) (apply later delay repeat fn args)
                       (setq retry (lambda () (apply fn args))) timer)))
                  ((symbol-function 'cancel-timer)
                   (lambda (tm) (if (eq tm timer) (setq cancelled t) (funcall cancel tm))))
                  ((symbol-function 'romacs-agent--launch-unit)
                   (lambda (_unit _command _environment)
                     (when retry (funcall retry))
                     (setq boundary (list (process-live-p client) (length calls) told (hash-table-count romacs-agent--unit-stops)))
                     (not (eq case 'refused)))))
          (romacs-agent--systemctl-stop unit (lambda (ok) (push ok told)))
          (when (eq case 'paused)
            (delete-process client)
            (romacs-agent-launch-tests--signal (car calls) client)
            (should retry))
          (romacs-agent-launch-tests--reuse session case)
          (should (equal boundary '(nil 1 (t) 0)))
          (should (eq cancelled (eq case 'paused)))
          (unless (eq case 'refused)
            (romacs-agent-stop session)
            (should (= (length calls) 2))
            (setq retry nil)
            (romacs-agent-launch-tests--signal (cadr calls) client)
            (should-not retry)
            (should (equal told '(t)))))
      (when (process-live-p client) (delete-process client)))))

(defun romacs-agent-launch-tests--signal (sentinel client)
  (cl-letf (((symbol-function 'process-status) (lambda (_) 'signal)))
    (funcall sentinel client "killed")))

(defun romacs-agent-launch-tests--reuse (session case)
  (let ((item (romacs-agent-item "waiting")))
    (setf (romacs-agent-queue session) (list item))
    (if (eq case 'refused)
        (progn
          (should-error (romacs-agent-resume session t))
          (should (romacs-agent-failed session))
          (should (equal (romacs-agent-queue session) (list item))))
      (romacs-agent-resume session t))))

(ert-deftest romacs-agent-launch-retires-stop-before-retry ()
  (romacs-agent-launch-tests--resuming
   (lambda (session _fire _due) (romacs-agent-launch-tests--stop-boundary session 'paused))))

(ert-deftest romacs-agent-launch-retires-stop-before-reuse ()
  (romacs-agent-launch-tests--resuming
   (lambda (session _fire _due) (romacs-agent-launch-tests--stop-boundary session 'running))))

(ert-deftest romacs-agent-launch-retires-stop-before-refusal ()
  (romacs-agent-launch-tests--resuming
   (lambda (session _fire _due) (romacs-agent-launch-tests--stop-boundary session 'refused))))
