;;; romacs-agent-before-launch-tests.el --- Launch checks before a supervisor starts -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-before-launch))
(require 'romacs-agent)
(require 'romacs-agent-preparation)

(ert-deftest romacs-agent-before-launch-checks-advance-once-across-processes ()
  ;; A delayed duplicate notification from one check must not let a
  ;; second login through.  The last process has already ended on return.
  (let ((token (cons 'attempt 'checking)) events first second)
    (cl-labels ((login () (make-process :name "login" :command '("cat") :connection-type 'pipe :noquery t))
                (finish (process)
                  (process-send-eof process)
                  (let ((until (+ (float-time) 5)))
                    (while (and (< (float-time) until)
                                (or (process-live-p process) (eq (cdr token) process)))
                      (accept-process-output nil 0.05)))
                  (should-not (process-live-p process))))
      (let ((romacs-agent-before-launch-functions
             (list (lambda (s) (push s events) (setq first (login)))
                   (lambda (s) (push s events) (setq second (login)))
                   (lambda (s) (push s events) (let ((done (login))) (finish done) done)))))
        (unwind-protect
            (progn
              (romacs-agent--run-launch-checks 'session token (romacs-agent--launch-checks)
                                               (lambda () (push 'launched events)) #'funcall)
              (should (equal events '(session)))
              (let ((late (process-sentinel first)))
                (finish first)
                (should (process-live-p second))
                (funcall late first "finished")
                (should (equal events '(session session)))
                (finish second)
                (funcall late first "finished")
                (should (equal events '(launched session session session)))))
          (romacs-agent--cancel-check token))))))

(ert-deftest romacs-agent-before-launch-vetoes-new-and-resumed-harnesses ()
  (dolist (provider '("claude" "codex" "agy"))
    (romacs-agent-before-launch-tests--with
      (let ((romacs-agent-before-launch-functions
             (list (lambda (session)
                     (when (equal (romacs-agent-provider session) provider)
                       (user-error "Login refused")))))
            child)
        (should-error (romacs-agent-start root nil nil provider nil (lambda (s) (setq child s)))
                      :type 'user-error)
        (should (eq (romacs-agent-state child) 'unstarted))
        (should (string-match-p "Login refused" (romacs-agent-reply child)))
        (should-error (romacs-agent-resume child) :type 'user-error)
        (should-not started)
        (let ((romacs-agent-before-launch-functions nil))
          (romacs-agent-send child "retry" nil nil nil nil t))
        (should (equal started (list child)))))))

(ert-deftest romacs-agent-before-launch-waits-in-order-with-queued-prompts ()
  (romacs-agent-before-launch-tests--with
    (let* ((seen nil)
           (romacs-agent-before-launch-functions
            (list (lambda (s)
                    (push s seen)
                    (setq login (make-process :name "login" :command '("cat") :connection-type 'pipe :noquery t)))
                  (lambda (s) (push s seen))))
           (child (romacs-agent-start root "first" nil "claude")))
      (should (equal seen (list child)))
      (romacs-agent-resume child)
      (should (romacs-agent--checking-p child))
      (should-not (romacs-agent--begins-p child (romacs-mcp--object "seq" 2 "note" (romacs-mcp--object "type" "run")) 0))
      (romacs-agent-send child "second")
      (should-not started)
      (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-queue child)) '("first" "second")))
      (process-send-eof login)
      (let ((until (+ 5 (float-time))))
        (while (and (not started) (< (float-time) until)) (accept-process-output nil 0.05)))
      (should (equal seen (list child child)))
      (should (equal started (list child))))))

(ert-deftest romacs-agent-before-launch-stop-retires-the-login ()
  (romacs-agent-before-launch-tests--with
    (let* ((romacs-agent-before-launch-functions
            (list (lambda (_s) (setq login (make-process :name "login" :command '("cat") :noquery t)))))
           (child (romacs-agent-start root "wait" nil "codex")))
      (should (process-live-p login))
      (let ((late (process-sentinel login)))
        (romacs-agent-stop child)
        (should-not (process-live-p login))
        (should-not (eq (romacs-agent-state child) 'starting))
        (let ((romacs-agent-before-launch-functions nil))
          (romacs-agent-resume child))
        (funcall late login "killed")
        (should (equal started (list child)))
        (should (eq (romacs-agent-state child) 'starting))))))

(ert-deftest romacs-agent-before-launch-failed-or-expired-login-keeps-its-prompt ()
  (dolist (reason '(exit timeout))
    (romacs-agent-before-launch-tests--with
      (let* ((romacs-agent-before-launch-functions
              (list (lambda (_s)
                      (setq login (make-process :name "login" :connection-type 'pipe :noquery t
                                                :command '("sh" "-c" "read answer || exit 7"))))
                    (lambda (_) (ert-fail "A failed login advanced to another check"))))
             (child (romacs-agent-start root "wait" nil "codex")))
        (should (process-live-p login))
        (let ((late (process-sentinel login)))
          (if (eq reason 'timeout)
              (romacs-agent--attempt-due child (car (gethash child romacs-agent--attempts)))
            (process-send-eof login)
            (let ((limit (+ 5 (float-time))))
              (while (and (eq (romacs-agent-state child) 'starting) (< (float-time) limit))
                (accept-process-output nil 0.05))))
          (should-not (process-live-p login))
          (should-not (gethash child romacs-agent--attempts))
          (should (eq (romacs-agent-state child) 'unstarted))
          (should (string-match-p (if (eq reason 'timeout) "check" "exit 7") (romacs-agent-reply child)))
          (funcall late login "late")
          (should-not started)
          (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-queue child)) '("wait"))))))))

(defun romacs-agent-before-launch-tests--finish (process)
  "Let PROCESS finish successfully and handle its sentinel."
  (process-send-eof process)
  ;; Exit can be visible one turn before the sentinel resumes the launch.
  (let ((limit (+ 5 (float-time))))
    (while (and (< (float-time) limit)
                (or (process-live-p process)
                    (cl-loop for entry being the hash-values of romacs-agent--attempts
                             thereis (eq process (cdar entry)))))
      (accept-process-output nil 0.05)))
  (should-not (process-live-p process)))

(ert-deftest romacs-agent-before-launch-turn-reselects-before-retiring-input ()
  ;; Approval during dispatch must survive reentry, and only the edited
  ;; prompt may reach the harness.  A dropped prompt leaves no deadline,
  ;; while a configuration failure propagates to delegate and service polls.
  (require 'romacs-agent-service-commands)
  (dolist (action '(edit drop hold config))
    (romacs-agent-before-launch-tests--with
      (let* ((romacs-agent-before-launch-functions
              (list (lambda (_s) (setq login (make-process :name "login" :command '("cat")
                                                           :connection-type 'pipe :noquery t)))))
             (session (romacs-agent-before-launch-tests--turn root))
             (poll (cadr (romacs-agent-tools--started session (lambda () 'accepted) t))))
        (romacs-agent-send session "first" nil nil nil nil t)
        (should-not (funcall poll))
        (should (eq (romacs-agent-service--launch-state session) 'waiting))
        (should-not started)
        (let ((item (car (romacs-agent-queue session))))
          (should (romacs-agent-item-kept item))
          (pcase action
            ('drop (romacs-agent-queue-drop session item))
            ('hold (romacs-agent-queue-hold session item t))
            ('edit (romacs-agent-queue-edit session item "edited"))))
        (setf (romacs-agent-dispatch session) 'busy)
        (romacs-agent-before-launch-tests--finish login)
        (should (eq (romacs-agent-dispatch session) 'again))
        (setf (romacs-agent-dispatch session) nil)
        (when (eq action 'config) (setf (romacs-agent-config-dir session) (expand-file-name "gone" root)))
        (romacs-agent--dispatch session)
        (should-not (gethash session romacs-agent--attempts))
        (should-not (romacs-agent--preparing-p session))
        (pcase action
          ('edit
           (should (equal started (list session)))
           (should-not (romacs-agent-queue session))
           (should (equal "edited" (with-temp-buffer
                                     (insert-file-contents (expand-file-name "input" (romacs-agent-dir session)))
                                     (buffer-string)))))
          ('config
           (should-not started)
           (should (romacs-agent-item-kept (car (romacs-agent-queue session))))
           (should (eq (romacs-agent-state session) 'unstarted))
           (should-error (funcall poll) :type 'user-error)
           (let ((svc (romacs-agent-service--launch-state session)))
             (should (eq (car-safe svc) 'error))
             (should (equal (nth 2 svc) "not-live"))))
          (_
           (should-not started)
           (should (eq (romacs-agent-state session) 'idle))))))))

(ert-deftest romacs-agent-before-launch-cancel-drops-delegated-prompt ()
  (romacs-agent-before-launch-tests--with
    (let* ((parent (romacs-agent-before-launch-tests--turn root))
           (romacs-agent-before-launch-functions
            (list (lambda (_) (setq login (make-process :name "login" :command '("cat") :noquery t)))))
           (child (romacs-agent-start root "work" nil "claude" (list :parent (romacs-agent-id parent))))
           (late (process-sentinel login)))
      (cl-letf (((symbol-function 'romacs-mcp-check-instance) #'ignore)
                ;; SMELL(test-stub): The parent calls directly without an MCP transport.
                ((symbol-function 'romacs-agent-tools--caller) (lambda () (romacs-agent-id parent))))
        (romacs-agent-tools--cancel (romacs-mcp--object "taskId" (romacs-agent-id child))))
      (should-not (process-live-p login))
      (funcall late login "killed")
      (should-not (romacs-agent-queue child))
      (should-not (romacs-agent-tools--any-wanted-p child))
      (should-not started)
      ;; A deliberate later resume may launch a previously cancelled session.
      (let ((romacs-agent-before-launch-functions '(ignore)))
        (romacs-agent-resume child)
        (should (equal started (list child)))))))

(ert-deftest romacs-agent-before-launch-import-and-relaunch-recompute-argv ()
  (romacs-agent-before-launch-tests--with
    (let* ((transcript (expand-file-name "thread.jsonl" root))
           (checks 0) requested
           (romacs-agent-before-launch-functions
            (list (lambda (_) (cl-incf checks)
                    (setq login (make-process :name "login" :command '("cat") :connection-type 'pipe :noquery t))))))
      (with-temp-file transcript (insert "{}\n"))
      ;; SMELL(test-stub): Observe argv construction relative to login completion.
      (cl-letf (((symbol-function 'romacs-agent--argv) (lambda (&rest _) (push checks requested) '("agent"))))
        (let ((child (romacs-agent--import-create (romacs-agent--uuid) 'claude "thread" transcript
                                                  root "Import" "claude" nil nil)))
          (dolist (n '(1 2))
            (when (= n 2) (romacs-agent--relaunch child))
            (romacs-agent-resume child)
            (should (= checks n))
            (should (= (length started) (1- n)))
            (should (= (length requested) (1- n)))
            (romacs-agent-before-launch-tests--finish login)
            (should (= (car requested) n))
            (should (= (length started) n))))))))

(ert-deftest romacs-agent-before-launch-one-shot-rejects-once ()
  (romacs-agent-before-launch-tests--with
    (let* (answers
           (romacs-agent-before-launch-functions
            (list (lambda (_) (setq login (make-process :name "login" :command '("cat")
                                                        :connection-type 'pipe :noquery t)))
                  (lambda (_) (user-error "Login denied"))))
           (cancel (romacs-agent-ask "work" #'ert-fail (lambda (why) (push why answers))
                                     :provider "agy" :cwd root)))
      (romacs-agent-before-launch-tests--finish login)
      (funcall cancel)
      (should (equal answers '("Login denied")))
      (should-not started))))

(ert-deftest romacs-agent-before-launch-stop-before-checks-is-final ()
  (romacs-agent-before-launch-tests--with
    (let ((child (romacs-agent--create :id (romacs-agent--uuid) :harness 'claude
                                       :provider "claude" :cwd root :title "Stop" :state 'ended))
          (checked nil) (stopped nil))
      (romacs-agent--manifest child '("old"))
      (let ((romacs-agent-before-launch-functions (list (lambda (_) (setq checked t))))
            (romacs-agent-event-functions
             (cons (lambda (s e)
                     (when (and (not stopped) (eq (plist-get e :type) 'changed))
                       (setq stopped t)
                       (romacs-agent-stop s)))
                   romacs-agent-event-functions)))
        ;; SMELL(test-stub): A simulated Stop has no supervisor to signal.
        (cl-letf (((symbol-function 'romacs-agent--stop-harness) #'ignore))
          (should-error (romacs-agent-resume child))))
      (should stopped)
      (should (romacs-agent-stopped child))
      (should-not checked)
      (should-not started))))

(ert-deftest romacs-agent-before-launch-selection-changes-during-login ()
  (romacs-agent-before-launch-tests--with
    (let* (models
           (romacs-agent-before-launch-functions
            (list (lambda (s)
                    (push (plist-get (romacs-agent-options s) :model) models)
                    (unless (car models)
                      (setq login (make-process :name "login" :command '("cat") :connection-type 'pipe :noquery t))))))
           (session (romacs-agent-before-launch-tests--turn root)))
      ;; SMELL(test-stub): No host exists to journal the test selection.
      (cl-letf (((symbol-function 'romacs-agent--note) #'ignore))
        (romacs-agent-send session "work")
        (romacs-agent-select session "new" nil)
        (romacs-agent-before-launch-tests--finish login))
      (should (equal models '("new" nil)))
      (should (equal started (list session)))
      (should-not (romacs-agent-queue session)))))

(ert-deftest romacs-agent-before-launch-turn-synchronous-refusal-returns-draft ()
  (romacs-agent-before-launch-tests--with
    (let ((session (romacs-agent-before-launch-tests--turn root))
          (romacs-agent-before-launch-functions (list #'ignore)))
      (setf (romacs-agent-config-dir session) (expand-file-name "gone" root))
      (should-error (romacs-agent-send session "work" nil nil nil nil t) :type 'user-error)
      (should-not (romacs-agent-queue session))
      (should-not (romacs-agent--preparing-p session))
      (should-not started))))

(ert-deftest romacs-agent-before-launch-delegate-veto-answered-then-retried ()
  (romacs-agent-before-launch-tests--with
    (let* ((parent (romacs-agent-before-launch-tests--turn root))
           (id (romacs-agent-id parent)) child
           (romacs-agent-before-launch-functions (list (lambda (s) (setq child s) (user-error "Denied"))))
           (romacs-mcp-deferred-finish-function nil) (romacs-mcp-deferred-expected-error nil))
      (cl-letf (((symbol-function 'romacs-mcp-check-instance) #'ignore)
                ;; SMELL(test-stub): The parent calls directly without an MCP transport.
                ((symbol-function 'romacs-agent-tools--caller) (lambda () id)))
        (let* ((args (romacs-mcp--object "cwd" root "task" "go" "target" (romacs-mcp--object "provider" "claude")))
               (poll (cadr (romacs-agent-tools--delegate args))))
          (should-error (funcall poll) :type 'user-error)
          (funcall romacs-mcp-deferred-finish-function t)
          (should-not (romacs-agent-tools--any-wanted-p child))))
      (should-not started)
      ;; The correspondence flush belongs to this temporary store alone.
      (let ((romacs-agent-before-launch-functions nil)
            (romacs-agent-messages--store nil))
        (unwind-protect
            (romacs-agent-tools--message-to parent child "try again" "queue")
          (when-let* ((log romacs-agent-messages--store) (timer (romacs-agent-messages--timer log)))
            (cancel-timer timer))))
      (should (equal started (list child)))
      (should (equal (romacs-agent-item-text (car (last (romacs-agent-queue child)))) "try again")))))

(ert-deftest romacs-agent-before-launch-chat-keeps-the-refusal ()
  (require 'romacs-agent-log)
  (romacs-agent-before-launch-tests--with
    (let ((romacs-agent-before-launch-functions (list (lambda (_) (user-error "Refresh refused")))) child)
      (should-error (romacs-agent-start root "work" nil "codex" nil (lambda (s) (setq child s))))
      (dotimes (_ 2)
        (let ((chat (romacs-agent-log-chat child)))
          (unwind-protect
              (with-current-buffer chat
                (should (= (how-many "Refresh refused" (point-min) (point-max)) 1)))
            (kill-buffer chat)))))))

(ert-deftest romacs-agent-before-launch-stop-at-first-enqueue ()
  (romacs-agent-before-launch-tests--with
    (let* (stopped checked
           (romacs-agent-before-launch-functions (list (lambda (_) (setq checked t))))
           (romacs-agent-event-functions
            (cons (lambda (s e)
                    (when (and (not stopped) (eq (plist-get e :type) 'changed) (romacs-agent-queue s))
                      (setq stopped s)
                      (romacs-agent-stop s)))
                  romacs-agent-event-functions)))
      ;; SMELL(test-stub): A simulated Stop has no supervisor to signal.
      (cl-letf (((symbol-function 'romacs-agent--stop-harness) #'ignore))
        (let ((session (romacs-agent-start root "first" nil "claude")))
          (should (eq (romacs-agent-state session) 'unstarted))))
      (should stopped)
      (should-not checked)
      (should-not started)
      (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-queue stopped)) '("first")))
      (romacs-agent--unpublish stopped)
      (let ((loaded (romacs-agent--load (romacs-agent-dir stopped))))
        (romacs-agent--resume-restored loaded)
        (should-not checked)
        (should-not started)))))

(ert-deftest romacs-agent-before-launch-retry-uses-the-new-selection ()
  (dolist (route '(turn persistent message))
    (romacs-agent-before-launch-tests--with
      (let* (models
             (romacs-agent-before-launch-functions
              (list (lambda (s)
                      (push (plist-get (romacs-agent-options s) :model) models)
                      (unless (car models)
                        (setq login (make-process :name "login" :command '("cat") :connection-type 'pipe :noquery t))))))
             (session (if (eq route 'persistent) (romacs-agent-start root "work" nil "codex")
                        (romacs-agent-before-launch-tests--turn root))))
        ;; SMELL(test-stub): No host exists to journal the test selection.
        (cl-letf (((symbol-function 'romacs-agent--note) #'ignore))
          (unless (eq route 'persistent) (romacs-agent-send session "work"))
          (romacs-agent-select session "new" nil)
          (romacs-agent-stop session)
          (should (equal models '(nil)))
          (if (eq route 'message) (romacs-agent-send session "retry" nil nil nil nil t)
            (romacs-agent-resume session)))
        (should (equal models '("new" nil)))
        (should (equal started (list session)))))))

(ert-deftest romacs-agent-before-launch-service-reports-refused-launch ()
  (require 'romacs-agent-service-commands)
  (romacs-agent-before-launch-tests--with
    (let* (answer (romacs-agent-before-launch-functions (list (lambda (_) (user-error "Login required")))))
      (romacs-agent-service--launch (romacs-agent--uuid) root (romacs-agent-rpc-object "provider" "claude")
                                    (lambda (reply) (setq answer reply)))
      (should (equal (nth 2 answer) "not-live"))
      (should (string-match-p "Login required" (nth 3 answer)))
      (should-not started))))

(ert-deftest romacs-agent-before-launch-stop-during-user-send ()
  (dolist (turn '(nil t))
    (romacs-agent-before-launch-tests--with
      (let* (stopped
             (romacs-agent-before-launch-functions
              (list (lambda (_) (setq login (make-process :name "login" :command '("cat") :noquery t)))))
             (session (if turn (romacs-agent-before-launch-tests--turn root)
                        (romacs-agent-start root "first" nil "codex"))))
        (when turn (romacs-agent-send session "first"))
        (let ((romacs-agent-event-functions
               (cons (lambda (s e)
                       (when (and (not stopped) (eq s session) (eq (plist-get e :type) 'changed))
                         (setq stopped t)
                         (romacs-agent-stop s)))
                     romacs-agent-event-functions)))
          (romacs-agent-send session "second" nil nil nil nil t))
        (should stopped)
        (should-not (process-live-p login))
        (should (eq (romacs-agent-state session) 'unstarted))
        (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-queue session)) '("first" "second")))
        (let ((romacs-agent-before-launch-functions nil))
          (romacs-agent-send session "retry" nil nil nil nil t))
        (should (equal started (list session)))))))

(ert-deftest romacs-agent-before-launch-stale-socket-cannot-defer-selection ()
  (dolist (unit '(nil "old.service"))
    (romacs-agent-before-launch-tests--with
      (let* (models
             (romacs-agent-before-launch-functions
              (list (lambda (s)
                      (push (plist-get (romacs-agent-options s) :model) models)
                      (unless (car models)
                        (setq login (make-process :name "login" :command '("sh" "-c" "read answer || exit 7")
                                                  :connection-type 'pipe :noquery t))))))
             (session (romacs-agent-start root "work" nil "claude"))
             (socket (expand-file-name "old.sock" root)))
        (with-temp-file socket)
        (setf (romacs-agent-host-socket session) socket (romacs-agent-unit session) unit)
        ;; SMELL(test-stub): Neither the stale file nor the unit has a real host.
        (cl-letf (((symbol-function 'romacs-agent--note) #'ignore)
                  ;; SMELL(test-stub): No test may ask systemd to stop a unit.
                  ((symbol-function 'romacs-agent--stop-then) (lambda (&rest _) (ert-fail "Stopped a stale host"))))
          (romacs-agent-select session "new" nil)
          (romacs-agent-before-launch-tests--finish login)
          (should (eq (romacs-agent-state session) 'unstarted))
          (romacs-agent-resume session))
        (should (equal models '("new" nil)))
        (should (equal started (list session)))))))

(ert-deftest romacs-agent-before-launch-fork-rechecks-source-after-login ()
  (romacs-agent-before-launch-tests--with
    (let* ((romacs-agent--held-notes (make-hash-table :test #'equal))
           (romacs-agent--notes-host #'ignore)
           (source (romacs-agent--create :id (romacs-agent--uuid) :harness 'claude :provider "claude"
                                         :cwd root :title "Source" :state 'idle :turns 1 :seq 1))
           (romacs-agent-before-launch-functions
            (list (lambda (_) (setq login (make-process :name "login" :command '("cat")
                                                        :connection-type 'pipe :noquery t)))))
           (fork (romacs-agent-fork source)))
      (setf (romacs-agent-seq source) 2)
      (romacs-agent-before-launch-tests--finish login)
      (should (equal started (list fork)))
      (should (= (cadr (romacs-agent--fork-reach fork)) 2))
      (romacs-agent-resume fork)
      (romacs-agent--set-run-state source 'running)
      (romacs-agent-before-launch-tests--finish login)
      (should (eq (romacs-agent-state fork) 'unstarted))
      (romacs-agent--set-run-state source 'idle)
      (romacs-agent-resume fork)
      (let ((romacs-agent-providers (cons (list "claude2" :harness 'claude :config-dir root)
                                          romacs-agent-providers)))
        (setf (romacs-agent-provider source) "claude2" (romacs-agent-config-dir source) root
              (romacs-agent-seq source) 3)
        (romacs-agent-before-launch-tests--finish login)
        (should (eq (romacs-agent-state fork) 'unstarted))
        (romacs-agent-resume fork)
        (romacs-agent-before-launch-tests--finish login)
        (should (eq (romacs-agent-state fork) 'unstarted)))
      (should (= (cadr (romacs-agent--fork-reach fork)) 2))
      (should (equal started (list fork))))))

(ert-deftest romacs-agent-before-launch-resume-uses-refreshed-environment ()
  (romacs-agent-before-launch-tests--with
    (let* (seen (session (romacs-agent--create :id (romacs-agent--uuid) :harness 'codex :provider "codex"
                                               :cwd root :title "Work" :state 'ended))
           (romacs-agent-before-launch-functions
            (list (lambda (_) (setenv "ROMACS_TEST_BEFORE_LAUNCH" "fresh")))))
      (should-not (getenv "ROMACS_TEST_BEFORE_LAUNCH"))
      (romacs-agent--manifest session nil)
      ;; SMELL(test-stub): Read the environment at the supervisor boundary without invoking it.
      (cl-letf (((symbol-function 'romacs-agent--launch)
                 (lambda (&rest _) (setq seen (getenv "ROMACS_TEST_BEFORE_LAUNCH")))))
        (romacs-agent-resume session))
      (should (equal seen "fresh")))))

(ert-deftest romacs-agent-before-launch-adopt-keeps-the-refused-order ()
  (romacs-agent-before-launch-tests--with
    (let* ((path (expand-file-name "thread.jsonl" root))
           (parent (romacs-agent-before-launch-tests--turn root))
           (id (romacs-agent-id parent))
           (args (romacs-mcp--object "cwd" root "resume" (romacs-agent--uuid) "task" "continue"))
           (romacs-agent-before-launch-functions (list (lambda (_) (user-error "Expired")))))
      (with-temp-file path (insert "{}\n"))
      ;; SMELL(test-stub): Use the isolated conversation in place of real account history.
      (cl-letf (((symbol-function 'romacs-agent-history-find) (lambda (&rest _) (list :cwd root :path path))))
        (let ((child (romacs-agent-tools--adopt args "codex" (list :parent id) (romacs-agent-summary-held parent))))
          (should (eq (romacs-agent-state child) 'unstarted))
          (let ((romacs-agent-before-launch-functions nil)) (romacs-agent-resume child))
          (should (equal started (list child)))
          (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-queue child)) '("continue"))))))))

(ert-deftest romacs-agent-before-launch-validates-config-and-cancel-at-approval ()
  (dolist (action '(cancel config))
    (romacs-agent-before-launch-tests--with
      (let* ((romacs-agent-before-launch-functions
              (list (lambda (_) (setq login (make-process :name "login" :command '("cat")
                                                          :connection-type 'pipe :noquery t)))))
             (session (romacs-agent-start root "work" nil "codex"))
             (dir (romacs-agent-dir session)))
        (pcase action
          ('cancel (with-temp-file (expand-file-name "cancelled" dir)))
          ('config (setf (romacs-agent-config-dir session) (expand-file-name "missing" root))))
        (romacs-agent-before-launch-tests--finish login)
        (should-not started)
        (should (eq (romacs-agent-state session) 'unstarted))))))

(ert-deftest romacs-agent-before-launch-expiry-during-environment-blocks-spawn ()
  (romacs-agent-before-launch-tests--with
    (let ((romacs-agent-before-launch-functions '(ignore)))
      ;; SMELL(test-stub): Expire in the environment wait, before the final spawn guard.
      (cl-letf (((symbol-function 'romacs-agent--launch)
                 (lambda (s &rest _)
                   (let ((lease (romacs-agent--lease s)))
                     (romacs-agent--attempt-due s (car (gethash s romacs-agent--attempts)))
                     (romacs-agent--check-launch s lease)
                     (push s started)))))
        (should-error (romacs-agent-start root "hi" nil "codex"))
        (should-not started)))))

(provide 'romacs-agent-before-launch-tests)
;;; romacs-agent-before-launch-tests.el ends here
