;;; romacs-agent-relay-tests.el --- Attachment and relay routing -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-board-mode)

(ert-deftest romacs-agent-relay-catalog ()
  (let ((romacs-mcp-tools nil) (romacs-mcp--peers nil)
        (schema (romacs-mcp--object "type" "object")))
    (romacs-mcp-register-tool "first" "One" schema #'ignore)
    (romacs-mcp-register-tool "second" "Two" schema #'ignore)
    (let ((catalog (romacs-mcp-tool-catalog)))
      (setq romacs-mcp-tools (reverse romacs-mcp-tools))
      (romacs-mcp-register-tool "first" "Updated description" schema #'identity)
      (should (equal catalog (romacs-mcp-tool-catalog)))
      (romacs-mcp-register-tool "first" "One"
                                (romacs-mcp--object "type" "object" "additionalProperties" :false)
                                #'ignore)
      (should-not (equal catalog (romacs-mcp-tool-catalog))))))

(defun romacs-agent-relay-tests--resume (session)
  "Check SESSION resumes its own conversation with a Romacs relay."
  (let ((native (romacs-agent-harness-session session)))
    (pcase (romacs-agent-harness session)
      ('codex
       (let ((request (romacs-agent--codex-thread session 1)))
         (should (equal "thread/resume" (gethash "method" request)))
         (should (equal native (gethash "threadId" (gethash "params" request))))
         (should (member "--reconnect" (romacs-agent--relay-args session)))))
      ('claude
       (let ((argv (romacs-agent--claude-argv session t)))
         (should (equal native (cadr (member "--resume" argv))))
         (should (member "--mcp-config" argv))))
      ('agy
       (let* ((request (romacs-agent--agy-session-request session 1))
              (params (gethash "params" request)))
         (should (equal "session/resume" (gethash "method" request)))
         (should (equal native (gethash "sessionId" params)))
         (should (equal "romacs" (gethash "name" (aref (gethash "mcpServers" params) 0)))))))))

(defun romacs-agent-relay-tests--busy (session item)
  "Keep SESSION's live work when refresh would stop a worker."
  (setf (romacs-agent-subagents session) (make-hash-table :test #'equal))
  (puthash "child" '(:state "running") (romacs-agent-subagents session))
  (romacs-agent--dispatch session)
  (clrhash (romacs-agent-subagents session))
  (puthash "approval" t (romacs-agent-approvals session))
  (romacs-agent--dispatch session)
  (clrhash (romacs-agent-approvals session))
  (setf (romacs-agent-item-held item) t)
  (romacs-agent--dispatch session)
  (setf (romacs-agent-item-held item) nil))

(defun romacs-agent-relay-tests--tools (harness root)
  "Restore HARNESS under ROOT and change its advertised tools."
  (let* ((name (symbol-name harness))
         (original (romacs-agent-relay-tests--session name))
         (dir (romacs-agent-dir original))
         (romacs-mcp-tools nil)
         (romacs-mcp--peers nil))
    (setf (romacs-agent-harness original) harness
          (romacs-agent-provider original) name
          (romacs-agent-cwd original) root
          (romacs-agent-harness-session original) "conversation")
    (romacs-agent--manifest original (list name))
    (let* ((manifest (romacs-agent--manifest-of original))
           (session (romacs-agent--of-manifest dir manifest))
           (item (romacs-agent-item "next"))
           (connection (make-pipe-process :name "tool-test" :noquery t))
           (starts 0))
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-agent--relaunch)
                     (lambda (s) (should (eq session s)) (cl-incf starts)))
                    ((symbol-function 'romacs-agent--dispatch-one) #'ignore))
            (setf (romacs-agent-connection session) connection
                  (romacs-agent-caught-up session) t
                  (romacs-agent-driver-state session) (list :ready t)
                  (romacs-agent-state session) 'idle
                  (romacs-agent-queue session) (list item))
            (romacs-agent--dispatch session)
            (should (zerop starts))
            (romacs-mcp-register-tool "added" "New tool" (romacs-mcp--object "type" "object") #'ignore)
            (romacs-agent-relay-tests--busy session item)
            (should (zerop starts))
            (dolist (state '(running waiting-approval idle))
              (setf (romacs-agent-state session) state)
              (romacs-agent--dispatch session)
              (should (= starts (if (eq state 'idle) 1 0))))
            (should (eq item (car (romacs-agent-queue session))))
            (romacs-agent-relay-tests--resume session)
            (remhash "toolCatalog" manifest)
            (should (eq 'unknown (romacs-agent-restored-tools (romacs-agent--of-manifest dir manifest)))))
        (delete-process connection)))))

(ert-deftest romacs-agent-relay-restored-tools ()
  (dolist (harness '(codex claude agy))
    (romacs-agent-relay-tests--with-runtime
     (lambda (root) (romacs-agent-relay-tests--tools harness root)))))

(defun romacs-agent-relay-tests--with-runtime (body)
  "Call BODY with the path of a private runtime and session state."
  (let* ((root (make-temp-file "/var/tmp/p2-" t))
         (process-environment (copy-sequence process-environment))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-mcp--listener nil)
         (romacs-mcp--socket nil)
         (romacs-mcp--socket-identity nil)
         (romacs-mcp--starting nil)
         (romacs-agent--pending-routes nil)
         (romacs-mcp--peers nil))
    (setenv "XDG_RUNTIME_DIR" root)
    (setenv "XDG_STATE_HOME" (expand-file-name "state" root))
    (unwind-protect (funcall body root)
      (when romacs-mcp--listener (romacs-mcp-stop))
      (delete-directory root t))))

(defun romacs-agent-relay-tests--session (id)
  "Register a detached session with ID in the private state directory."
  (let* ((dir (expand-file-name id (romacs-agent--state-root)))
         (session (romacs-agent--make :id id :dir dir :harness 'claude :state 'detached
                                      :seen-seq 0 :host-socket (expand-file-name "host.sock" dir))))
    (make-directory dir t)
    (puthash id session romacs-agent--sessions)
    session))

(defun romacs-agent-relay-tests--wait (predicate)
  "Service process output until PREDICATE succeeds or time expires."
  (with-timeout (5 (ert-fail "Timed out waiting for fixture process output"))
    (while (not (funcall predicate))
      (accept-process-output nil 0.05))))

(defun romacs-agent-relay-tests--with-peers (route id body)
  "Call BODY with two ID peers and one other peer connected via ROUTE."
  (let (clients peers)
    (unwind-protect
        (progn
          (dolist (session-id (list id id "other"))
            (let ((count (length romacs-mcp--peers)))
              (push (make-network-process :name "relay-client" :family 'local :service route
                                          :noquery t :sentinel #'ignore)
                    clients)
              (romacs-agent-relay-tests--wait (lambda () (> (length romacs-mcp--peers) count)))
              (let ((peer (car romacs-mcp--peers)))
                (process-put peer 'romacs-agent-session session-id)
                (push peer peers))))
          (apply body (nreverse peers)))
      (mapc #'delete-process clients))))

(defun romacs-agent-relay-tests--check-detach (session detach)
  "Invoke DETACH and check that only SESSION's MCP peers close."
  (let ((route (romacs-agent--route session)))
    (should (equal (file-symlink-p route) (romacs-agent--own-socket)))
    (romacs-agent-relay-tests--with-peers
     route (romacs-agent-id session)
     (lambda (first second other)
       (should (cl-every #'process-live-p (list first second other)))
       (funcall detach)
       (should-not (process-live-p first))
       (should-not (process-live-p second))
       (should (process-live-p other))
       (should (equal romacs-mcp--peers (list other)))))))

(defun romacs-agent-relay-tests--with-supervisor (session body)
  "Connect SESSION to a fake supervisor, then call BODY with its accepted peer."
  (let* ((socket (romacs-agent-host-socket session))
         (request "")
         peer
         (listener (make-network-process
                    :name "relay-supervisor" :family 'local :service socket :server t
                    :noquery t :log (lambda (_listener accepted _message) (setq peer accepted))
                    :filter (lambda (_process chunk) (setq request (concat request chunk))))))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--keep-soon) #'ignore)
                  ((symbol-function 'romacs-agent--reattach-later) #'ignore))
          (should (process-live-p (romacs-agent--attach session 0)))
          (romacs-agent-relay-tests--wait (lambda () (and peer (string-search "\n" request))))
          (should (hash-table-p (gethash "attach" (json-parse-string request))))
          (funcall body peer))
      (when peer (delete-process peer))
      (when-let* ((connection (romacs-agent-connection session)))
        (set-process-sentinel connection #'ignore)
        (delete-process connection))
      (delete-process listener))))

(ert-deftest romacs-agent-relay-supervisor-kept-then-detached ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let* ((session (romacs-agent-relay-tests--session "kept"))
            (route (romacs-agent--route session)))
       (romacs-agent-relay-tests--with-supervisor
        session
        (lambda (peer)
          (should-not (file-symlink-p route))
          (process-send-string peer "{\"attached\":\"kept\"}\n")
          (romacs-agent-relay-tests--wait (lambda () (romacs-agent-caught-up session)))
          (romacs-agent-relay-tests--check-detach
           session (lambda ()
                     (delete-process peer)
                     (romacs-agent-relay-tests--wait
                      (lambda () (null (romacs-agent-connection session))))))))))))

(ert-deftest romacs-agent-relay-cancel-spares-reused-pids ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let* ((task (romacs-agent-relay-tests--session "reused"))
            (socket (romacs-agent-host-socket task))
            (start 41) (command socket) signals)
       (setf (romacs-agent-cancelled task) t)
       (with-temp-file socket)
       (romacs-agent--write-json (expand-file-name "host.json" (romacs-agent-dir task))
                                 (romacs-mcp--object "pid" 2147483647 "startTime" 40 "harness" 2147483646))
       (cl-letf (((symbol-function 'signal-process)
                  (lambda (pid sig) (unless (equal sig 0) (push (list pid sig) signals)) 0))
                 ((symbol-function 'romacs-agent-tools--start-time) (lambda (_pid) start))
                 ((symbol-function 'process-attributes)
                  (lambda (_pid) `((args . ,command) (ppid . 1)))))
         (romacs-agent--stop-harness task)
         (should-not signals)
         (setq start 40 command "another host")
         (romacs-agent--stop-harness task)
         (should-not signals)
         (setq command socket)
         (romacs-agent--stop-harness task)
         (should (equal signals '((2147483647 TERM)))))))))

(ert-deftest romacs-agent-relay-stop-retry-spares-a-new-connection ()
  (let* ((old (start-process "old" nil "cat"))
         (new (start-process "new" nil "cat"))
         (task (romacs-agent--make :id "restart" :connection old))
         retry attempts)
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (_time _repeat fn &rest args) (setq retry (cons fn args))))
                  ((symbol-function 'romacs-agent--stop-detached)
                   (lambda (session _relaunch) (push (romacs-agent-connection session) attempts) nil)))
          (romacs-agent--stop-harness task)
          (should retry)
          (setf (romacs-agent-connection task) new)
          (apply (car retry) (cdr retry))
          (should (equal attempts (list old))))
      (delete-process old)
      (delete-process new))))

(ert-deftest romacs-agent-relay-stop-action ()
  (should (eq (romacs-agent--stop-action nil t 'running nil) 'stop))
  (should (eq (romacs-agent--stop-action nil nil 'starting nil) 'wait))
  (should-not (romacs-agent--stop-action nil nil 'detached nil))
  (should-not (romacs-agent--stop-action nil nil 'starting 2))
  (should (eq (romacs-agent--stop-action t nil 'starting nil) 'stop))
  (should (eq (romacs-agent--stop-action t nil 'detached 0) 'stop)))

(ert-deftest romacs-agent-relay-stop-retry-budget ()
  (should-not (romacs-agent--next-stop-retry nil nil 5))
  (should (eql (romacs-agent--next-stop-retry nil t 5) 4))
  (should (eql (romacs-agent--next-stop-retry 2 nil 5) 1))
  (should (eql (romacs-agent--next-stop-retry 1 t 5) 0))
  (should (eq (romacs-agent--next-stop-retry 0 nil 5) 'exhausted))
  (should (eq (romacs-agent--next-stop-retry 0 t 5) 'exhausted)))

(defun romacs-agent-relay-tests--check-exhaustion (cancelled)
  "Check the retry budget and final report for Stop or a CANCELLED task."
  (let ((task (romacs-agent--make :id "missing" :state 'detached :cancelled cancelled))
        (romacs-agent--launch-tries 2)
        timers reports)
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_time _repeat fn &rest args) (push (cons fn args) timers)))
              ((symbol-function 'message)
               (lambda (fmt &rest args) (push (apply #'format fmt args) reports))))
      (romacs-agent--stop-harness task)
      (should-not timers)
      (setf (romacs-agent-state task) 'starting)
      (romacs-agent--stop-harness task)
      (when cancelled (setf (romacs-agent-state task) 'ended))
      (dotimes (_ 2)
        (should-not reports)
        (should (= (length timers) 1))
        (let ((timer (pop timers))) (apply (car timer) (cdr timer))))
      (should-not timers)
      (should-not (gethash task romacs-agent--pending-stops))
      (should (equal reports '("Could not verify or stop supervisor for session missing"))))))

(ert-deftest romacs-agent-relay-cancel-retries-until-exhausted ()
  (romacs-agent-relay-tests--check-exhaustion t))

(ert-deftest romacs-agent-relay-stop-waits-until-exhausted ()
  (romacs-agent-relay-tests--check-exhaustion nil))

(ert-deftest romacs-agent-relay-stop-expires-on-next-attempt ()
  (dolist (cancelled '(nil t))
    (let ((task (romacs-agent--make :state 'starting :cancelled cancelled))
          (new (make-pipe-process :name "later" :noquery t))
          timer stopped)
      (unwind-protect
          (cl-letf (((symbol-function 'run-at-time)
                     (lambda (_time _repeat fn &rest args) (setq timer (cons fn args))))
                    ((symbol-function 'romacs-agent--stop-detached)
                     (lambda (session _relaunch) (setq stopped (romacs-agent-connection session)))))
            (romacs-agent--attempt task)
            (romacs-agent--stop-harness task)
            (should timer)
            (romacs-agent--attempt task)
            (setf (romacs-agent-connection task) new)
            (apply (car timer) (cdr timer))
            (should-not stopped))
        (romacs-agent--attempt-over task)
        (delete-process new)))))

(ert-deftest romacs-agent-relay-stop-waits-for-first-attachment ()
  (let ((task (romacs-agent--make :state 'starting))
        (connection (make-pipe-process :name "starting" :noquery t))
        timer stopped)
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (_time _repeat fn &rest args) (setq timer (cons fn args))))
                  ((symbol-function 'romacs-agent--stop-detached)
                   (lambda (session _relaunch) (push session stopped))))
          (romacs-agent--stop-harness task)
          (should-not stopped)
          (should timer)
          (setf (romacs-agent-connection task) connection)
          (apply (car timer) (cdr timer))
          (should (equal stopped (list task))))
      (delete-process connection))))

(ert-deftest romacs-agent-relay-only-cancellation-retries-after-detach ()
  (dolist (cancelled '(nil t))
    (let* ((connection (make-pipe-process :name "stop-test" :noquery t))
           (task (romacs-agent--make :state 'starting :connection connection :cancelled cancelled))
           timers attempts)
      (unwind-protect
          (cl-letf (((symbol-function 'run-at-time)
                     (lambda (_time _repeat fn &rest args) (push (cons fn args) timers)))
                    ((symbol-function 'romacs-agent--stop-detached)
                     (lambda (session _relaunch)
                       (push (romacs-agent-connection session) attempts)
                       (null (romacs-agent-connection session)))))
            (romacs-agent--stop-harness task)
            (setf (romacs-agent-connection task) nil)
            (let ((retry (pop timers)))
              (should (eq (car retry) 'romacs-agent--stop-when-ready))
              (apply (car retry) (cdr retry)))
            (should (equal attempts (if cancelled (list nil connection) (list connection))))
            (should-not timers))
        (delete-process connection)))))

(defun romacs-agent-relay-tests--host (task)
  (start-process "cancel-host" nil (romacs-agent--program "romacs-agent-host")
                 "--dir" (romacs-agent-dir task) "--socket" (romacs-agent-host-socket task)
                 "--" "cat"))

(defun romacs-agent-relay-tests--wait-for-stop (task host &optional ordinary)
  (if ordinary (should-not (romacs-agent-cancelled task))
    (should (romacs-agent-cancelled task)))
  (should (romacs-agent-stopped task))
  (romacs-agent-relay-tests--wait (lambda () (not (process-live-p host))))
  (let ((pid (romacs-agent-harness-pid task)))
    (should (integerp pid))
    (romacs-agent-relay-tests--wait
     (lambda () (member (alist-get 'state (process-attributes pid)) '(nil "Z"))))))

(ert-deftest romacs-agent-relay-darwin-tracked-exit ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (root)
     (let* ((system-type 'darwin)
            (session (romacs-agent-relay-tests--session "once"))
            (runs (expand-file-name "runs" root)))
       (setf (romacs-agent-cwd session) root (romacs-agent-provider session) "claude"
             (romacs-agent-options session) '(:tracked t))
       (cl-letf (((symbol-function 'romacs-agent--route-here) #'ignore))
         (romacs-agent--launch session '("/bin/sh" "-c" "echo run >> runs"))
         (romacs-agent-relay-tests--wait
          (lambda () (and (file-exists-p runs) (romacs-agent--host-pid-gone-p session))))
         (should-not (romacs-agent-unit session))
         (should-not (romacs-agent--verified-host session))
         (with-temp-buffer
           (insert-file-contents runs)
           (should (equal (buffer-string) "run\n"))))))))

(ert-deftest romacs-agent-relay-darwin-tracked-supervisor ()
  (require 'romacs-agent-service-commands)
  (romacs-agent-relay-tests--with-runtime
   (lambda (root)
     (let* ((system-type 'darwin)
            (id "tracked")
            (session (romacs-agent-relay-tests--session id))
            (dir (romacs-agent-dir session)))
       (setf (romacs-agent-host-socket session) (romacs-agent--host-socket id)
             (romacs-agent-cwd session) root (romacs-agent-provider session) "claude"
             (romacs-agent-options session) '(:tracked t) (romacs-agent-state session) 'starting)
       (cl-letf (((symbol-function 'romacs-agent--route-here) #'ignore)
                 ((symbol-function 'romacs-agent--keep-soon) #'ignore))
         (should (eq (romacs-agent-service--launch-state session) 'waiting))
         (unwind-protect
             (progn
               (romacs-agent--launch session '("/bin/cat"))
               (romacs-agent-relay-tests--wait (lambda () (romacs-agent--verified-host session)))
               (let* ((manifest (romacs-agent--manifest-of session))
                      (restored (romacs-agent--of-manifest dir manifest))
                      (host (romacs-agent--verified-host restored))
                      (pid (gethash "pid" host)))
                 (should-not (romacs-agent-unit restored))
                 (should (equal (gethash "state" (romacs-agent-service--launch-state restored)) "written"))
                 (should (equal (romacs-agent-tools--host-of id host manifest)
                                (list nil pid (gethash "harness" host))))
                 (romacs-agent-stop restored)
                 (romacs-agent-relay-tests--wait (lambda () (not (romacs-agent--verified-host restored))))
                 (should (romacs-agent-stopped restored))))
           (romacs-agent--stop-detached session t)))))))

(ert-deftest romacs-agent-relay-board-stop-before-socket-opens ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let ((task (romacs-agent-relay-tests--session "board")) host)
       (unwind-protect
           (cl-letf (((symbol-function 'romacs-agent-board--session) (lambda () task))
                     ((symbol-function 'yes-or-no-p) #'always)
                     ((symbol-function 'romacs-agent--keep-soon) #'ignore))
             (setf (romacs-agent-state task) 'starting)
             (romacs-agent-board-stop)
             (should-not (romacs-agent--attach task romacs-agent--launch-tries))
             (should (eq (romacs-agent-state task) 'ended))
             (let ((first (gethash task romacs-agent--pending-stops)))
               (romacs-agent-relay-tests--wait
                (lambda () (not (eq first (gethash task romacs-agent--pending-stops))))))
             (setq host (romacs-agent-relay-tests--host task))
             (romacs-agent-relay-tests--wait-for-stop task host t)
             (should-not (gethash task romacs-agent--pending-stops))
             (should-not (romacs-agent-connection task)))
         (when (process-live-p host) (delete-process host)))))))

(defun romacs-agent-relay-tests--resume-host (session)
  "Resume SESSION with the fixture host in place of the configured harness."
  (let (host)
    (cl-letf (((symbol-function 'romacs-agent--check-resume) #'ignore)
              ((symbol-function 'romacs-agent--argv) #'ignore)
              ((symbol-function 'romacs-agent--attach) #'ignore)
              ((symbol-function 'romacs-agent--launch)
               (lambda (task _argv)
                 (romacs-agent--before-launch task)
                 (setq host (romacs-agent-relay-tests--host task)))))
      (unwind-protect (romacs-agent-resume session)
        (romacs-agent--attempt-over session)))
    host))

(defun romacs-agent-relay-tests--other-editor-resumes (attached)
  "Resume in another editor after Stop, optionally already ATTACHED on retry."
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let ((task (romacs-agent-relay-tests--session "resume")) host target)
       (unwind-protect
           (cl-letf (((symbol-function 'romacs-agent--keep-soon) #'ignore))
             (setf (romacs-agent-state task) 'starting)
             (cl-letf (((symbol-function 'run-at-time) #'ignore))
               (romacs-agent-stop task)
               (if attached
                   (setf (romacs-agent-connection task) (make-pipe-process :name "first" :noquery t))
                 (should-not (romacs-agent--attach task romacs-agent--launch-tries))
                 (should (eq (romacs-agent-state task) 'ended)))
               (romacs-agent--stop-when-ready task (should (gethash task romacs-agent--pending-stops))))
             (should (romacs-agent-stopped task))
             (setq host (romacs-agent-relay-tests--resume-host (romacs-agent-relay-tests--session "resume")))
             (should-not (romacs-agent-stopped task))
             (romacs-agent-relay-tests--wait (lambda () (romacs-agent-harness-pid task)))
             (should (eql (process-id host) (romacs-agent--host-pid task)))
             (cl-letf (((symbol-function 'romacs-agent--term-detached)
                        (lambda (pid _child) (setq target pid))))
               (romacs-agent--stop-when-ready task (should (gethash task romacs-agent--pending-stops))))
             (should-not target)
             (should-not (gethash task romacs-agent--pending-stops)))
         (dolist (process (list host (romacs-agent-connection task)))
           (when (process-live-p process) (delete-process process))))))))

(ert-deftest romacs-agent-relay-stop-expires-on-other-editor-resume ()
  (romacs-agent-relay-tests--other-editor-resumes nil))

(ert-deftest romacs-agent-relay-attached-stop-expires-on-other-editor-resume ()
  (romacs-agent-relay-tests--other-editor-resumes t))

(ert-deftest romacs-agent-relay-stop-rechecks-marker-after-host-verification ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let* ((task (romacs-agent-relay-tests--session "recheck"))
            (verify (symbol-function 'romacs-agent-tools--host-pid-p))
            (host (romacs-agent-relay-tests--host task))
            target)
       (unwind-protect
           (progn
             (romacs-agent-relay-tests--wait (lambda () (romacs-agent-harness-pid task)))
             (setf (romacs-agent-state task) 'starting)
             (cl-letf (((symbol-function 'run-at-time) #'ignore)
                       ((symbol-function 'romacs-agent-tools--host-pid-p)
                        (lambda (pid record socket)
                          (should (funcall verify pid record socket))
                          (should (romacs-agent--set-stopped task nil))))
                       ((symbol-function 'romacs-agent--term-detached)
                        (lambda (pid _child) (setq target pid))))
               (romacs-agent-stop task)
               (should (romacs-agent-stopped task))
               (romacs-agent--stop-when-ready task (should (gethash task romacs-agent--pending-stops)))
               (should-not (romacs-agent-stopped task))
               (should-not target)
               (should-not (gethash task romacs-agent--pending-stops))))
         (when (process-live-p host) (delete-process host)))))))

(ert-deftest romacs-agent-relay-markerless-retries-for-relaunch-and-cancellation ()
  (dolist (cancelled '(nil t))
    (romacs-agent-relay-tests--with-runtime
     (lambda (_root)
       (let ((task (romacs-agent-relay-tests--session "markerless")) host)
         (unwind-protect
             (progn
               (setf (romacs-agent-state task) 'starting
                     (romacs-agent-connection task) (make-pipe-process :name "starting" :noquery t)
                     (romacs-agent-cancelled task) cancelled)
               (if cancelled
                   (cl-letf (((symbol-function 'romacs-agent--set-stopped)
                              (lambda (&rest _) (signal 'file-error '("Marker unavailable")))))
                     (should-error (romacs-agent-stop task) :type 'file-error))
                 (romacs-agent--stop-then task #'ignore))
               (should-not (romacs-agent-stopped task))
               (should (gethash task romacs-agent--pending-stops))
               (setq host (romacs-agent-relay-tests--host task))
               (romacs-agent-relay-tests--wait (lambda () (not (process-live-p host))))
               (should (integerp (romacs-agent-harness-pid task)))
               (should-not (gethash task romacs-agent--pending-stops)))
           (dolist (process (list host (romacs-agent-connection task)))
             (when (process-live-p process) (delete-process process)))))))))

(ert-deftest romacs-agent-relay-cancel-before-socket-opens ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let ((task (romacs-agent-relay-tests--session "late")) host)
       (unwind-protect
           (cl-letf (((symbol-function 'romacs-mcp-check-instance) #'ignore)
                     ((symbol-function 'romacs-agent--keep-soon) #'ignore))
             (setf (romacs-agent-state task) 'starting)
             (romacs-agent-tools--cancel (romacs-mcp--object "taskId" "late"))
             (should-not (romacs-agent--attach task romacs-agent--launch-tries))
             (should (eq (romacs-agent-state task) 'ended))
             (setq host (romacs-agent-relay-tests--host task))
             (romacs-agent-relay-tests--wait-for-stop task host)
             (should-not (romacs-agent-connection task)))
         (when (process-live-p host) (delete-process host)))))))

(ert-deftest romacs-agent-relay-cancel-after-stop-before-socket-opens ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let ((task (romacs-agent-relay-tests--session "waiting")) host)
       (unwind-protect
           (cl-letf (((symbol-function 'romacs-mcp-check-instance) #'ignore)
                     ((symbol-function 'romacs-agent--keep-soon) #'ignore))
             (setf (romacs-agent-state task) 'starting)
             (romacs-agent-stop task)
             (should-not (romacs-agent--attach task romacs-agent--launch-tries))
             (should (eq (romacs-agent-state task) 'ended))
             (romacs-agent-tools--cancel (romacs-mcp--object "taskId" "waiting"))
             (setq host (romacs-agent-relay-tests--host task))
             (romacs-agent-relay-tests--wait-for-stop task host)
             (should-not (romacs-agent-connection task)))
         (when (process-live-p host) (delete-process host)))))))

(ert-deftest romacs-agent-relay-cancel-before-host-record-is-published ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let* ((task (romacs-agent-relay-tests--session "publish"))
            (file (expand-file-name "host.json" (romacs-agent-dir task)))
            (host (romacs-agent-relay-tests--host task))
            (other (start-process "other" nil "cat")))
       (unwind-protect
           (cl-letf (((symbol-function 'romacs-mcp-check-instance) #'ignore)
                     ((symbol-function 'romacs-agent--keep-soon) #'ignore))
             (romacs-agent-relay-tests--wait (lambda () (romacs-agent-harness-pid task)))
             (let ((record (romacs-agent--read-json file)))
               (romacs-agent--write-json file (romacs-mcp--object "pid" (process-id other)))
               (setf (romacs-agent-state task) 'starting)
               (should (process-live-p (romacs-agent--attach task 0)))
               (romacs-agent-tools--cancel (romacs-mcp--object "taskId" "publish"))
               (romacs-agent--write-json file record))
             (romacs-agent-relay-tests--wait-for-stop task host)
             (should (process-live-p other)))
         (dolist (process (list other host))
           (when (process-live-p process) (delete-process process))))))))

(ert-deftest romacs-agent-relay-cancel-detached-before-host-record-is-published ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let* ((task (romacs-agent-relay-tests--session "detached"))
            (file (expand-file-name "host.json" (romacs-agent-dir task)))
            (host (romacs-agent-relay-tests--host task)))
       (unwind-protect
           (cl-letf (((symbol-function 'romacs-mcp-check-instance) #'ignore)
                     ((symbol-function 'romacs-agent--keep-soon) #'ignore))
             (romacs-agent-relay-tests--wait (lambda () (romacs-agent-harness-pid task)))
             (let ((record (romacs-agent--read-json file)))
               (delete-file file)
               (romacs-agent-tools--cancel (romacs-mcp--object "taskId" "detached"))
               (romacs-agent--write-json file record))
             (romacs-agent-relay-tests--wait-for-stop task host))
         (when (process-live-p host) (delete-process host)))))))

(ert-deftest romacs-agent-relay-cancel-stops-disconnected-supervisor ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let* ((task (romacs-agent-relay-tests--session "cancel"))
            (romacs-agent--reattach-delays nil)
            (host (romacs-agent-relay-tests--host task)))
       (unwind-protect
           (cl-letf (((symbol-function 'romacs-mcp-check-instance) #'ignore)
                     ((symbol-function 'romacs-agent--keep-soon) #'ignore))
             (romacs-agent-relay-tests--wait (lambda () (romacs-agent-harness-pid task)))
             (let ((pid (romacs-agent-harness-pid task)))
               (should (eql (romacs-agent--host-pid task) (process-id host)))
               (should (eql (alist-get 'ppid (process-attributes pid)) (process-id host)))
               (should (process-live-p (romacs-agent--attach task 0)))
               (romacs-agent-relay-tests--wait (lambda () (romacs-agent-caught-up task)))
               (delete-process (romacs-agent-connection task))
               (romacs-agent-relay-tests--wait (lambda () (null (romacs-agent-connection task))))
               (should (eq (romacs-agent-state task) 'detached))
               (should (process-live-p host))
               (romacs-agent-tools--cancel (romacs-mcp--object "taskId" (romacs-agent-id task)))
               (romacs-agent-relay-tests--wait-for-stop task host)))
         (when (process-live-p host) (delete-process host)))))))

(ert-deftest romacs-agent-relay-attach-and-detach-by-id ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let ((session (romacs-agent-relay-tests--session "by-id")))
       (romacs-agent-relay-tests--session "other")
       (should-not (romacs-agent-connection session))
       (funcall 'romacs-agent-relay-attached "by-id")
       (romacs-agent-relay-tests--check-detach
        session (lambda () (funcall 'romacs-agent-relay-detached "by-id")))))))

(defun romacs-agent-relay-tests--wrong-callers (form owner)
  "Return calls in FORM that bypass the public relay entry points in OWNER."
  (when (consp form)
    (pcase form
      (`(,(or 'defun 'cl-defun 'defsubst) ,name . ,body)
       (romacs-agent-relay-tests--wrong-callers-in body name))
      ((or `(romacs-agent--route-here . ,_)
           `(,(or 'function 'quote) romacs-agent--route-here))
       (unless (memq owner '(romacs-agent-relay-attached romacs-agent-relay-claimed))
         (list (list owner form))))
      ((or `(romacs-agent--drop-relays . ,_)
           `(,(or 'function 'quote) romacs-agent--drop-relays))
       (unless (eq owner 'romacs-agent-relay-detached)
         (list (list owner form))))
      (`(quote ,_) nil)
      (_ (romacs-agent-relay-tests--wrong-callers-in form owner)))))

(defun romacs-agent-relay-tests--wrong-callers-in (forms owner)
  "Find disallowed relay calls in the list or dotted pair FORMS under OWNER."
  (cl-loop while (consp forms)
           append (romacs-agent-relay-tests--wrong-callers (pop forms) owner)))

(defun romacs-agent-relay-tests--scan (file)
  "Find disallowed calls in FILE, recording their enclosing definitions."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (let (violations)
      (condition-case nil
          (while t
            (let ((calls (romacs-agent-relay-tests--wrong-callers (read (current-buffer)) nil)))
              (dolist (call calls)
                (push (cons (file-name-nondirectory file) call) violations))))
        (end-of-file (nreverse violations))))))

(ert-deftest romacs-agent-relay-routing-has-only-id-entry-points ()
  (let* ((directory (file-name-directory (locate-library "romacs-agent")))
         (files (directory-files-recursively directory "\\.el\\'")))
    (should files)
    (should-not (apply #'append (mapcar #'romacs-agent-relay-tests--scan files))))
  (with-temp-buffer
    (insert-file-contents (locate-library "romacs-agent-relay.el"))
    (goto-char (point-min))
    (should (re-search-forward "^(defun romacs-agent--route-attached\\_>" nil t))
    (goto-char (match-beginning 0))
    (let ((body (flatten-tree (nthcdr 3 (read (current-buffer))))))
      (should (memq 'romacs-agent--attached-p body))
      (should-not (memq 'romacs-agent-connection body))
      (should-not (seq-some (lambda (form)
                              (and (symbolp form) (string-prefix-p "process-" (symbol-name form))))
                            body)))))

(ert-deftest romacs-agent-relay-endpoint-change-uses-current-attachment-by-id ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (root)
     (let* ((kept (romacs-agent-relay-tests--session "kept"))
            (pending (romacs-agent-relay-tests--session "pending"))
            (draining (romacs-agent-relay-tests--session "draining"))
            (elsewhere (romacs-agent-relay-tests--session "elsewhere"))
            (live (make-pipe-process :name "relay-kept" :noquery t))
            (unacknowledged (make-pipe-process :name "relay-pending" :noquery t))
            (dead (make-pipe-process :name "relay-draining" :noquery t))
            (old (romacs-agent--own-socket))
            (other (expand-file-name "other.sock" root))
            (listener (make-network-process :name "another-editor" :family 'local :service other
                                            :server t :noquery t))
            (new (expand-file-name "named.sock" root)))
       (unwind-protect
           (progn
             (setf (romacs-agent-connection kept) live
                   (romacs-agent-connection pending) unacknowledged
                   (romacs-agent-connection draining) dead)
             (romacs-agent--kept kept live)
             (romacs-agent-relay-claimed "pending")
             (romacs-agent--kept draining dead)
             (process-put dead 'draining t)
             (delete-process dead)
             (make-symbolic-link other (romacs-agent--route elsewhere))
             (should (equal (seq-filter #'romacs-agent--attached-p '("kept" "pending" "draining" "elsewhere"))
                            '("kept")))
             (romacs-mcp-stop)
             (romacs-mcp-start new)
             (romacs-agent--route-attached)
             (should (equal (mapcar (lambda (session) (file-symlink-p (romacs-agent--route session)))
                                    (list kept pending draining elsewhere))
                            (list new old old other))))
         (mapc #'delete-process (list live unacknowledged dead listener)))))))

(ert-deftest romacs-agent-relay-hello-ensures-attachment-by-id ()
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let* ((session (romacs-agent-relay-tests--session "hello"))
            (peer (make-pipe-process :name "relay-hello" :noquery t))
            calls)
       (unwind-protect
           (cl-letf (((symbol-function 'romacs-agent--ensure-attached)
                      (lambda (id) (push id calls) nil))
                     ((symbol-function 'romacs-agent--attach) #'ignore))
             (write-region "" nil (romacs-agent-host-socket session) nil 'silent)
             (funcall (gethash "romacs/hello" romacs-mcp-methods)
                      peer (romacs-mcp--object "session" "hello" "relay" "r1"))
             (should (equal calls '("hello")))
             (should (process-get peer 'romacs-mcp-owned)))
         (delete-process peer))))))

(defun romacs-agent-relay-tests--legacy (kind &optional route)
  "Check the old per-editor relay path in state KIND.
ROUTE (default `romacs-agent--route-here') leads the session here."
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let* ((session (romacs-agent-relay-tests--session "legacy"))
            (directory (expand-file-name "session-2147483647/" (romacs-agent--sessions-base)))
            (socket (expand-file-name "server.sock" directory))
            listener)
       (should-not (process-attributes 2147483647))
       (romacs-agent--private-directory directory)
       (with-temp-file (expand-file-name "mcp.json" (romacs-agent-dir session))
         (insert (json-serialize (romacs-mcp--object "args" (vector "--socket" socket)))))
       (unwind-protect
           (progn
             (unless (eq kind 'absent)
               (setq listener (make-network-process :name "relay-legacy" :family 'local
                                                    :service socket :server t :noquery t))
               (when (eq kind 'stale) (delete-process listener))
               (should (string-prefix-p "s" (file-attribute-modes (file-attributes socket)))))
             (let ((identity (romacs-mcp--socket-id socket)))
               (funcall (or route #'romacs-agent--route-here) session)
               (if (eq kind 'live)
                   (progn
                     (should-not (file-symlink-p socket))
                     (should (equal identity (romacs-mcp--socket-id socket)))
                     (should (romacs-agent--listening-p socket)))
                 (should (equal (file-symlink-p socket) (romacs-agent--own-socket)))
                 (should (romacs-agent--listening-p socket)))))
         (when listener (delete-process listener)))))))

(ert-deftest romacs-agent-relay-legacy-path-leads-here ()
  (romacs-agent-relay-tests--legacy 'absent))

(ert-deftest romacs-agent-relay-legacy-stale-socket-is-replaced ()
  (romacs-agent-relay-tests--legacy 'stale))

(ert-deftest romacs-agent-relay-legacy-live-listener-is-preserved ()
  (romacs-agent-relay-tests--legacy 'live))

(provide 'romacs-agent-relay-tests)
;;; romacs-agent-relay-tests.el ends here
