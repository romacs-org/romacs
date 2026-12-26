;;; romacs-agent-driver-tests.el --- Harness drivers and what their children inherit -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

;; Loading romacs-agent installs romacs-agent-tools: the endpoint's
;; registrations are left as they were.
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-store))
(require 'romacs-agent-test-attached)

(defmacro romacs-agent-driver-test--registry (&rest body)
  "BODY with the driver registry its own: what it defines goes with it."
  `(let ((romacs-agent--drivers (copy-alist romacs-agent--drivers))
         (romacs-agent--driver-table (make-hash-table :test #'eq)))
     (dolist (cell romacs-agent--drivers) (puthash (car cell) cell romacs-agent--driver-table))
     ,@body))

(ert-deftest romacs-agent-driver-per-turn-interrupt-during-replay ()
  (romacs-agent-driver-test--registry
    (romacs-agent-define-harness 'testdrv :lifetime 'per-turn :interrupt (lambda (_) 'signal))
    (let ((session (romacs-agent-test-attach (romacs-agent--make :id "signal" :harness 'testdrv)))
          sent)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-agent-harness-pid) (lambda (_) 123))
                    ((symbol-function 'signal-process) (lambda (pid sig) (setq sent (list pid sig)))))
            (setf (romacs-agent-caught-up session) nil)
            (romacs-agent-interrupt session)
            (should (equal sent '(123 TERM))))
        (delete-process (romacs-agent-connection session))))))

(ert-deftest romacs-agent-driver-registry ()
  (romacs-agent-driver-test--registry
    (romacs-agent-define-harness 'testdrv :lifetime 'per-turn :config-variable "TESTDRV_HOME"
                                 :config-default "~/.testdrv" :scrub '("TESTDRV_CHILD"))
    ;; The last defined first; defining it again replaces it.
    (should (eq (car (car romacs-agent--drivers)) 'testdrv))
    (romacs-agent-define-harness 'testdrv :lifetime 'persistent :config-variable "TESTDRV_HOME")
    (should (= (cl-count 'testdrv romacs-agent--drivers :key #'car) 1))
    (should (eq (plist-get (romacs-agent--driver-of 'testdrv) :lifetime) 'persistent))
    ;; Its variables join what no harness inherits.
    (should (member "TESTDRV_HOME" (romacs-agent--dropped-variables)))
    ;; A session looks its driver up once.
    (let ((session (romacs-agent--make :id "x" :harness 'testdrv)))
      (should-not (romacs-agent--per-turn-p session))
      (should (eq (romacs-agent-driver session) (romacs-agent--driver-of 'testdrv)))
      (setf (alist-get 'testdrv romacs-agent--drivers) '(:lifetime per-turn))
      (should-not (romacs-agent--per-turn-p session)))
    (should-error (romacs-agent--driver-of 'nosuch) :type 'user-error)))

(ert-deftest romacs-agent-driver-decodes-records-with-explicit-context ()
  (romacs-agent-driver-test--registry
    (let* ((session (romacs-agent--make :id "decoded" :harness 'read-only-fixture))
           (input (romacs-mcp--object "body" "question"))
           (output (romacs-mcp--object "body" "answer"))
           (seen nil)
           (romacs-agent-event-functions (list (lambda (_ event) (push event seen)))))
      (romacs-agent-define-harness
       'read-only-fixture
       :decode-context (lambda (state direction _object)
                         (list (romacs-agent-inputs state) direction))
       :decode (lambda (direction object context)
                 (should (equal context (list 1 direction)))
                 (list (list :type (if (eq direction 'in) 'input 'done)
                             :text (gethash "body" object)))))
      (romacs-agent--record session (romacs-mcp--object "seq" 1 "in" input))
      (romacs-agent--record session (romacs-mcp--object "seq" 2 "out" output))
      (should (equal (mapcar (lambda (event) (plist-get event :text)) seen) '("answer" "question")))
      (should (equal (romacs-agent-reply session) "answer"))
      (should (romacs-agent--turn-free-records-p session (romacs-agent--scratch session)
                                                (list (romacs-mcp--object "out" output)) nil)))))

(ert-deftest romacs-agent-import-ids-are-conversation-identities ()
  ;; The same conversation id in two configuration directories is two
  ;; conversations; a default spelled out is the default.
  (let ((a (romacs-agent--import-id 'claude "/home/x/.claude-a" "11111111-2222-4333-8444-555555555555"))
        (b (romacs-agent--import-id 'claude "/home/x/.claude-b" "11111111-2222-4333-8444-555555555555")))
    (should-not (equal a b))
    (should (string-match-p "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{12\\}\\'" a))
    (should (equal (romacs-agent--import-id 'codex nil "t") (romacs-agent--import-id 'codex "~/.codex" "t")))))

(ert-deftest romacs-agent-driver-advertises-its-effort-option ()
  (romacs-agent-driver-test--registry
    (let ((romacs-agent--driver-generation romacs-agent--driver-generation))
      (romacs-agent-define-harness 'testdrv :effort-option "reasoningEffort")
      (let* ((model (romacs-agent-tools--model '(:harness testdrv) '("model" :efforts ("high"))))
             (option (aref (gethash "options" model) 0)))
        (should (equal (gethash "id" option) "reasoningEffort"))))))

(defmacro romacs-agent-driver-test--launched (systemd &rest body)
  "BODY with `call-process' recording each call as (PROGRAM ARGS
ENVIRONMENT) in `calls'; SYSTEMD nil makes systemd-run fail (the
detached fallback)."
  (declare (indent 1))
  `(let* ((calls nil) (root (make-temp-file "romacs-agent-driver-" t))
          (process-environment
           (append (list "CLAUDECODE=1" "CLAUDE_CODE_SESSION_ID=parent" "CLAUDE_CONFIG_DIR=/parent/claude"
                         "T3CODE_THREAD_ID=thread" "CODEX_HOME=/parent/codex" "CODEX_THREAD_ID=parent"
                         "ROMACS_USAGE_LOG=/stale" "KEEP_ME=editor")
                   process-environment)))
     (unwind-protect
         (cl-letf (((symbol-function 'call-process)
                    (lambda (program _infile _destination _display &rest args)
                      (push (list program args (copy-sequence process-environment)) calls)
                      (if (and (equal program "systemd-run") (not ,systemd)) 1 0)))
                   ((symbol-function 'romacs-agent--route-here) #'ignore))
           ,@body)
       (delete-directory root t))))

(defun romacs-agent-driver-test--session (root harness config-dir)
  (let ((dir (expand-file-name (symbol-name harness) root)))
    (make-directory dir t)
    (romacs-agent--make :id "11111111-2222-4333-8444-555555555555" :harness harness :provider (symbol-name harness)
                        :config-dir config-dir :cwd root :dir dir :title "t"
                        :host-socket (expand-file-name (concat (symbol-name harness) "-run/host.sock") root))))

(defun romacs-agent-driver-test--check (calls harness config-dir)
  "The harness HARNESS's launch in CALLS: its environment holds no parent
harness's, orchestrator's or editor launch variable, and its command
line's `env' sets only its own configuration variable."
  (let* ((launch (cl-find-if (lambda (call)
                               (member (file-name-nondirectory (car call))
                                       '("setsid" "systemd-run" "romacs-agent-host")))
                             calls))
         (environment (nth 2 launch))
         (args (nth 1 launch))
         (env-words (let ((tail (member "env" args))) (seq-take tail 3)))
         (variable (plist-get (romacs-agent--driver-of harness) :config-variable)))
    (dolist (name '("CLAUDECODE" "CLAUDE_CODE_SESSION_ID" "CLAUDE_CONFIG_DIR" "T3CODE_THREAD_ID"
                    "CODEX_HOME" "CODEX_THREAD_ID" "ROMACS_USAGE_LOG"))
      (should-not (let ((process-environment environment)) (getenv name))))
    (should (equal (let ((process-environment environment)) (getenv "KEEP_ME")) "editor"))
    (if config-dir
        (should (equal (seq-take env-words 2) (list "env" (concat variable "=" config-dir))))
      (should (equal env-words (list "env" "-u" variable))))
    launch))

(ert-deftest romacs-agent-children-inherit-no-harness-variables ()
  (dolist (systemd '(t nil darwin darwin-tracked))
    (dolist (case '((claude nil) (codex "/home/x/.codex-second") (agy "/home/x/.gemini")))
      (romacs-agent-driver-test--launched systemd
        (let* ((system-type (if (memq systemd '(darwin darwin-tracked)) 'darwin 'gnu/linux))
               (harness (car case)) (config-dir (cadr case))
               (session (romacs-agent-driver-test--session root harness config-dir)))
          (when (eq systemd 'darwin-tracked)
            (setf (romacs-agent-options session) '(:tracked t)))
          (romacs-agent--launch session (romacs-agent--argv session nil))
          (when (eq systemd 'darwin-tracked)
            (should-not (romacs-agent-unit session))
            (should (= (length calls) 1)))
          (let* ((launch (romacs-agent-driver-test--check calls harness config-dir))
                 (args (nth 1 launch)))
            (should (equal (file-name-nondirectory (car launch))
                           (cond ((eq system-type 'darwin) "romacs-agent-host")
                                 (systemd "systemd-run") (t "setsid"))))
            (when (eq systemd t)
              ;; The unit unsets them from the user manager's environment
              ;; too, and is given none of them by name.
              (let ((unset (cl-find-if (lambda (a) (string-prefix-p "--property=UnsetEnvironment=" a)) args)))
                (dolist (name '("CLAUDECODE" "CLAUDE_CONFIG_DIR" "T3CODE_THREAD_ID" "CODEX_HOME" "ROMACS_USAGE_LOG"))
                  (should (member name (split-string (substring unset (length "--property=UnsetEnvironment=")))))
                  (should-not (member (concat "--setenv=" name) args)))))))))))

(ert-deftest romacs-agent-linux-tracked-launch-requires-unit ()
  (romacs-agent-driver-test--launched nil
    (let ((system-type 'gnu/linux)
          (session (romacs-agent-driver-test--session root 'claude nil)))
      (setf (romacs-agent-options session) '(:tracked t))
      (should-error (romacs-agent--launch session (romacs-agent--argv session nil)))
      (should-not (romacs-agent-unit session))
      (should-not (cl-find-if (lambda (call) (member (file-name-nondirectory (car call))
                                                     '("setsid" "romacs-agent-host")))
                              calls)))))

(defconst romacs-agent-driver-test--fakerpc
  (expand-file-name "../../../crates/romacs-vm-gui/harness/fakerpc.el"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defun romacs-agent-driver-test--feed (session seq key object)
  "Journal record SEQ of SESSION: OBJECT under KEY (\"in\" or \"out\")."
  (let ((record (make-hash-table :test #'equal)))
    (puthash "seq" seq record)
    (puthash key (json-parse-string (json-serialize object) :object-type 'hash-table) record)
    (romacs-agent--record session record)))

(ert-deftest romacs-agent-record-delivers-all-events-before-stepping ()
  (let* ((session (romacs-agent--make :id "journal-test" :harness 'claude))
         (seen nil)
         (romacs-agent-event-functions (list (lambda (_session event) (push event seen))))
         (note (romacs-mcp--object "type" "plan" "on" t)))
    (cl-letf (((symbol-function 'romacs-agent--step) (lambda (_) (push 'step seen))))
      (romacs-agent-driver-test--feed session 1 "note" note)
      (romacs-agent-driver-test--feed session 1 "note" note)
      (should (equal (mapcar (lambda (e) (plist-get e :type)) (reverse seen))
                     '(plan-switch status)))
      (should (equal (mapcar (lambda (e) (plist-get e :last)) (reverse seen)) '(nil t)))
      (setq seen nil)
      (setf (romacs-agent-caught-up session) t)
      (romacs-agent-driver-test--feed session 2 "note" note)
      (should (eq (pop seen) 'step))
      (should (equal (mapcar (lambda (e) (plist-get e :seq)) seen) '(2 2))))))

(ert-deftest romacs-agent-startup-step-directly-enforces-catch-up ()
  (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
         (session (romacs-agent-test-attach
                   (romacs-agent--make :id "startup-replay" :harness 'claude)))
         (written nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--line)
                   (lambda (_ object &optional _) (push object written))))
          (puthash (romacs-agent-id session) session romacs-agent--sessions)
          (setf (romacs-agent-caught-up session) nil)
          (romacs-agent--step session)
          (should-not written)
          (should (zerop (romacs-agent-requests session)))
          (setf (romacs-agent-caught-up session) t)
          (romacs-agent--step session)
          (should (= (length written) 1))
          (should (equal (gethash "request_id" (car written)) (romacs-agent-startup-pending session))))
      (delete-process (romacs-agent-connection session)))))

(defun romacs-agent-driver-test--reconnect (session request echo)
  "Replace SESSION's pipe and replay REQUEST and any ECHO before catch-up."
  (delete-process (romacs-agent-connection session))
  (romacs-agent-test-attach session)
  (setf (romacs-agent-caught-up session) nil (romacs-agent-state session) 'detached)
  (when request (romacs-agent-driver-test--feed session 1 "out" request))
  (when echo (romacs-agent-driver-test--feed session 2 "in" echo))
  (let ((ack (romacs-mcp--object "attached" 1)))
    (when (eq (romacs-agent-harness session) 'claude)
      (setq ack (romacs-mcp--object "attached" 1 "ring" t "state" "idle" "seq" (romacs-agent-seq session)
                                     "attention" 0 "asksBytes" (if (and request (not echo)) 123 0))))
    (romacs-agent--supervisor-attached session (romacs-agent-connection session) ack)))

(ert-deftest romacs-agent-driver-retries-unwritten-steps-only-on-replacement ()
  (dolist (case '((claude reply) (codex reply) (agy reply) (claude mode) (agy config)
                  (claude startup) (codex startup) (agy startup)))
    (ert-info ((format "%S" case))
      (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
             (romacs-agent-caught-up-functions nil)
             (session (romacs-agent-test-attach (romacs-agent--make :id "retry" :harness (car case) :state 'idle)))
             (request (when (eq (cadr case) 'reply)
                        (if (eq (car case) 'claude)
                            (romacs-mcp--object "type" "control_request" "request_id" "e"
                                                "request" (romacs-mcp--object "subtype" "elicitation"))
                          (romacs-mcp--object "jsonrpc" "2.0" "id" "e" "method" "fs/read_text_file"
                                              "params" (romacs-mcp--object)))))
             sent)
        (puthash "retry" session romacs-agent--sessions)
        (setf (romacs-agent-driver-state session)
              (pcase (cadr case)
                ('reply (list :ready t :spoken t :session "s" :thread "t"))
                ('mode (list :spoken t :owed '((:line "m" "default"))))
                ('config (list :session "s" :owed '((:config "mode" "default"))))))
        (unwind-protect
            (cl-letf (((symbol-function 'process-send-string)
                       (lambda (process text)
                         (should (romacs-agent-caught-up session))
                         (should (eq process (romacs-agent-connection session)))
                         (push (json-parse-string (gethash "write" (json-parse-string text))) sent))))
              (if request (romacs-agent-driver-test--feed session 1 "out" request)
                (romacs-agent--step session))
              (should (= (length sent) 1))
              (dotimes (_ 2)
                (setq sent nil)
                (romacs-agent-driver-test--reconnect session request nil)
                (should (= (length sent) 1))
                (romacs-agent--step session)
                (should (= (length sent) 1))
                (when request (should (equal "e" (romacs-agent--step-id (car sent))))))
              (let ((echo (pop sent)))
                (romacs-agent-driver-test--reconnect session request echo)
                (should-not sent)))
          (delete-process (romacs-agent-connection session)))))))

(defun romacs-agent-driver-test--preparing (harness)
  "Driver state for a hook or a startup line needing directory instructions."
  (pcase harness
    ('claude (let* ((input (romacs-mcp--object "hook_event_name" "PreToolUse" "tool_name" "Edit"
                                                "tool_input" (romacs-mcp--object "file_path" "/tmp/edit.el")))
                    (hook (romacs-mcp--object "subtype" "hook_callback" "input" input)))
               (list :spoken t :ready t :owed (list (list :hook "h" hook)))))
    ('codex (list :sent "initialized"))
    ('agy (list :sent "initialize" :initialized t))))

(defun romacs-agent-driver-test--lose-connection (session replacement ack)
  "Lose SESSION's connection, taking its REPLACEMENT as far as ACK."
  (delete-process (romacs-agent-connection session))
  (unless (eq replacement 'gone)
    (romacs-agent-test-attach session)
    (setf (romacs-agent-caught-up session) nil)
    (when (eq replacement 'caught-up)
      (romacs-agent--supervisor-attached session (romacs-agent-connection session) ack))))

(defun romacs-agent-driver-test--lose-replay (harness replacement wait)
  "Disconnect HARNESS at WAIT and check no later stage runs on REPLACEMENT."
  (let* ((session (romacs-agent-test-attach
                   (romacs-agent--make :id "race" :state 'detached :harness harness
                                       :pending-selection '(:state armed) :startup-pending "step")))
         (old (romacs-agent-connection session))
         (stage (lambda (where)
                  (should (process-live-p old))
                  (when (eq where wait)
                    (romacs-agent-driver-test--lose-connection session replacement nil)
                    (setf (romacs-agent-caught-up session) nil))
                  nil))
         (romacs-agent--unconfirmed (make-hash-table :test #'eq))
         (romacs-agent--recover-writes-function (lambda (_) (funcall stage 'recover)))
         (romacs-agent-caught-up-functions
          (list #'romacs-agent--finish-reap (lambda (_) (funcall stage 'hook))
                (lambda (_) (funcall stage 'next))))
         (romacs-agent--advance-function (lambda (&rest _) (funcall stage 'advance)))
         (romacs-agent--settle-function (lambda (_) (funcall stage 'settle))))
    (puthash session t romacs-agent--unconfirmed)
    (setf (romacs-agent-caught-up session) nil)
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--read-status) (lambda (_) (funcall stage 'read)))
                  ((symbol-function 'romacs-agent--cold-attach-host-p) (lambda (_) (funcall stage 'ring)))
                  ((symbol-function 'romacs-agent--kept) (lambda (&rest _) (funcall stage 'kept)))
                  ((symbol-function 'romacs-agent--send-held) (lambda (&rest _) (funcall stage 'held)))
                  ((symbol-function 'romacs-agent--raise) (lambda (_ event) (funcall stage (plist-get event :type))))
                  ((symbol-function 'romacs-agent-reaped-p) (lambda (_) (funcall stage 'marker) (eq wait 'marker)))
                  ((symbol-function 'romacs-agent--stop-harness) (lambda (_) (funcall stage 'stop)))
                  ((symbol-function 'romacs-agent--seen-caught-up) (lambda (_) (funcall stage 'seen)))
                  ((symbol-function 'romacs-agent--allow-tool-calls) (lambda (_) (funcall stage 'answers))))
          (romacs-agent--supervisor-attached session old (romacs-mcp--object "ring" t))
          (should-not (process-live-p old))
          (when (eq wait 'ring) (should (equal (romacs-agent-startup-pending session) "step")))
          (should-not (romacs-agent-caught-up session)))
      (delete-process (romacs-agent-connection session)))))

(ert-deftest romacs-agent-driver-disconnect-finishing-replay ()
  (dolist (harness '(claude codex agy))
    (dolist (replacement '(gone replay))
      (dolist (wait '(held ring read kept recover status ring-reattach marker hook seen answers advance))
        (ert-info ((format "%S %S %S" harness replacement wait))
          (romacs-agent-driver-test--lose-replay harness replacement wait))))))

(ert-deftest romacs-agent-driver-disconnect-reading-replay-files ()
  (require 'romacs-agent-agy)
  (dolist (replacement '(gone replay))
    (dolist (wait '(manifest title seen retired))
      (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
             (romacs-agent--manifest-owed (make-hash-table :test #'eq))
             (session (romacs-agent-test-attach
                       (romacs-agent--make :id "race" :harness 'agy :harness-session "brain")))
             (old (romacs-agent-connection session))
             (pause (lambda (stage)
                      (should (process-live-p old))
                      (when (eq wait stage)
                        (romacs-agent-driver-test--lose-connection session replacement nil))
                      t)))
        (puthash "race" session romacs-agent--sessions)
        (puthash session t romacs-agent--manifest-owed)
        (unwind-protect
            (cl-letf (((symbol-function 'romacs-agent--keep-harness-session) (lambda (_) (funcall pause 'manifest)))
                      ((symbol-function 'romacs-agent--update-manifest) (lambda (_) (funcall pause 'title)))
                      ((symbol-function 'romacs-agent--agy-existing-subagent-ids) (lambda (_) (funcall pause 'seen) nil))
                      ((symbol-function 'romacs-agent--agy-resumable-subagents) (lambda (_) (funcall pause 'retired) nil)))
              (if (memq wait '(manifest title))
                  (progn (romacs-agent--manifest-caught-up session)
                         (should (gethash session romacs-agent--manifest-owed)))
                (romacs-agent--agy-caught-up session)
                (should-not (plist-get (romacs-agent-driver-state session) :seen-seeded)))
              (should-not (process-live-p old)))
          (delete-process (romacs-agent-connection session)))))))

(ert-deftest romacs-agent-driver-disconnect-while-preparing-step ()
  (dolist (harness '(claude codex agy))
    (dolist (replacement '(gone replay caught-up))
      (ert-info ((format "%S %S" harness replacement))
        (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
               (romacs-agent-caught-up-functions nil)
               (session (romacs-agent-test-attach
                         (romacs-agent--make :id "race" :harness harness :state 'idle :cwd "/tmp/"
                                             :driver-state (romacs-agent-driver-test--preparing harness))))
               (old (romacs-agent-connection session))
               (ack (romacs-mcp--object "attached" 2 "ring" t "state" "idle" "seq" 1
                                         "attention" 0 "asksBytes" 123))
               (pause (lambda (&rest _)
                        (when (process-live-p old)
                          (romacs-agent-driver-test--lose-connection session replacement ack))
                        "checked"))
               sent)
          (puthash "race" session romacs-agent--sessions)
          (unwind-protect
              (cl-letf (((symbol-function 'romacs-agent-gate-check) pause)
                        ((symbol-function 'romacs-agent--instructions) pause)
                        ((symbol-function 'romacs-agent--agy-mcp-servers) (lambda (_) []))
                        ((symbol-function 'romacs-agent--attach) (lambda (&rest _) (ert-fail "Implicit attach")))
                        ((symbol-function 'romacs-agent-host-socket) (lambda (_) temporary-file-directory))
                        ((symbol-function 'process-send-string)
                         (lambda (process text)
                           (should (romacs-agent-caught-up session))
                           (should (eq process (romacs-agent-connection session)))
                           (push (json-parse-string (gethash "write" (json-parse-string text))) sent))))
                (romacs-agent--step session)
                (unless (eq replacement 'caught-up)
                  (should-not (or sent (romacs-agent-startup-pending session)))
                  (when (eq replacement 'gone)
                    (romacs-agent-test-attach session)
                    (setf (romacs-agent-caught-up session) nil))
                  (romacs-agent--supervisor-attached session (romacs-agent-connection session) ack))
                (should (= (length sent) 1))
                (should (equal (romacs-agent--step-id (car sent)) (romacs-agent-startup-pending session))))
            (delete-process (romacs-agent-connection session))))))))

(ert-deftest romacs-agent-startup-step-waits-for-its-own-echo ()
  ;; An interrupt written while a startup step is out (its echo first)
  ;; does not count as that step's: one session/new, not two.
  (romacs-agent-driver-test--registry
   (let ((romacs-agent--sessions (make-hash-table :test #'equal))
         (written nil))
    (load romacs-agent-driver-test--fakerpc nil t)
    (let ((session (romacs-agent--make :id "rpc-test" :harness 'fakerpc :cwd "/tmp")))
      (puthash "rpc-test" session romacs-agent--sessions)
      (cl-letf (((symbol-function 'romacs-agent--line) (lambda (_ object &optional _journal) (push object written)))
                ((symbol-function 'process-live-p) (lambda (_) t)))
        (setf (romacs-agent-caught-up session) t)
        (romacs-agent--step session)
        (let ((initialize (car written)))
          (should (equal (gethash "method" initialize) "initialize"))
          (romacs-agent-driver-test--feed session 1 "in" initialize)
          (romacs-agent-driver-test--feed session 2 "out" (romacs-mcp--object "jsonrpc" "2.0" "id" (gethash "id" initialize)
                                                                               "result" (romacs-mcp--object)))
          (should (equal (gethash "method" (car written)) "session/new"))
          ;; The interrupt written before session/new: its echo comes first.
          (romacs-agent-driver-test--feed session 3 "in" (romacs-mcp--object "jsonrpc" "2.0" "method" "session/cancel"))
          (romacs-agent-driver-test--feed session 4 "in" (car written))
          (romacs-agent-driver-test--feed session 5 "out" (romacs-mcp--object "jsonrpc" "2.0" "id" (gethash "id" (car written))
                                                                               "result" (romacs-mcp--object "sessionId" "rpc-x")))
          (should (= (cl-count "session/new" written :key (lambda (o) (gethash "method" o)) :test #'equal) 1))
          (should (romacs-agent--ready-p session))
          (should (equal (romacs-agent-harness-session session) "rpc-x"))))))))

(ert-deftest romacs-agent-per-turn-prompt-recovery-is-applied-at-the-journal ()
  (let* ((incoming (list :text "original" :prompt (secure-hash 'sha1 "wrapped")
                         :messages '((:id "from-parent" :kind "parent"))))
         (session (romacs-agent--make :id "per-turn" :harness 'claude :incoming incoming))
         (input (romacs-mcp--object "prompt" "wrapped"))
         (seen nil)
         (romacs-agent-event-functions
          (list (lambda (state event)
                  (should-not (romacs-agent-incoming state))
                  (push event seen)))))
    (romacs-agent--record-input-events session input)
    (should (eq (romacs-agent-incoming session) incoming))
    (romacs-agent-driver-test--feed session 1 "in" input)
    (should (= (length seen) 1))
    (let ((event (car seen)))
      (should (eq (plist-get event :type) 'input))
      (should (equal (plist-get event :text) "original"))
      (should (equal (plist-get event :messages) (plist-get incoming :messages)))
      (should (plist-get event :last)))
    (should (equal (romacs-agent-answering session) "from-parent"))))

(ert-deftest romacs-agent-input-commits-before-notifying-the-sender ()
  (let* ((session (romacs-agent--make :id "sent" :harness 'claude :state 'idle :brief "Handoff\n"))
         (written nil)
         (observed nil)
         (romacs-agent-event-functions nil)
         (romacs-agent-input-functions
          (list (lambda (state id)
                  (push (list id (romacs-agent-state state) (romacs-agent-brief state)) observed)
                  (error "Observer failed")))))
    (cl-letf (((symbol-function 'romacs-agent--line)
               (lambda (_ wire record) (push (cons wire record) written))))
      (romacs-agent--input session "go" nil nil nil "queued"))
    (should (= (length written) 1))
    (let ((wire (caar written)) (record (cdar written)))
      (should (equal (gethash "content" (gethash "message" wire)) "Handoff\ngo"))
      (should (equal (gethash "content" (gethash "message" record)) "go"))
      (should (equal (gethash "romacsQueued" record) "queued"))
      (should (equal observed (list (list (gethash "romacsRequest" record) 'running nil)))))))

(ert-deftest romacs-agent-a-message-sent-is-a-turn-under-way ()
  ;; A message written to an idle harness's session: running at once, not
  ;; idle until its record comes back (a caller waiting for the turn's end
  ;; would take that idle for it).
  (romacs-agent-driver-test--registry
   (load romacs-agent-driver-test--fakerpc nil t)
   (let ((romacs-agent--sessions (make-hash-table :test #'equal)) (written nil))
     (let ((session (romacs-agent--make :id "rpc-sent" :harness 'fakerpc :cwd "/tmp" :state 'idle)))
       (puthash "rpc-sent" session romacs-agent--sessions)
       (setf (romacs-agent-driver-state session) (list :ready t))
       (cl-letf (((symbol-function 'romacs-agent--line) (lambda (_ object &rest _) (push object written)))
                 ((symbol-function 'romacs-agent--fold-now) #'ignore)
                 ((symbol-function 'romacs-agent--changed) #'ignore)
                 ((symbol-function 'process-live-p) (lambda (_) t)))
         (setf (romacs-agent-caught-up session) t)
         (romacs-agent-send session "hello")
         (should written)
         (should (eq (romacs-agent-state session) 'running)))))))

(ert-deftest romacs-agent-a-message-sent-begins-its-own-turn ()
  ;; Running from its write, a message begins a turn of its own: its
  ;; record, come back, is no steer into the turn before (a compaction's
  ;; mark is not carried over), and the turn answers this message, so an
  ;; exit before its record comes ends this turn, not the one before.
  (romacs-agent-driver-test--registry
   (load romacs-agent-driver-test--fakerpc nil t)
   (let ((romacs-agent--sessions (make-hash-table :test #'equal)) (written nil))
     (let ((session (romacs-agent--make :id "rpc-own" :harness 'fakerpc :cwd "/tmp" :state 'idle
                                        :input-seq 3 :done-seq 4 :completed-seq 4 :own-turn "renew-note")))
       (puthash "rpc-own" session romacs-agent--sessions)
       (setf (romacs-agent-driver-state session) (list :ready t :compact-turn t))
       (cl-letf (((symbol-function 'romacs-agent--line) (lambda (_ object &rest _) (push object written)))
                 ((symbol-function 'romacs-agent--fold-now) #'ignore)
                 ((symbol-function 'romacs-agent--changed) #'ignore)
                 ((symbol-function 'process-live-p) (lambda (_) t)))
         (setf (romacs-agent-caught-up session) t)
         (romacs-agent-send session "hello")
         (should (eq (romacs-agent-state session) 'running))
         (should-not (romacs-agent-own-turn session))
         (romacs-agent-driver-test--feed session 5 "in" (car written))
         (should-not (plist-get (romacs-agent-driver-state session) :compact-turn)))))))

(ert-deftest romacs-agent-a-message-sent-while-replaying-waits ()
  ;; Sent before its attachment caught up with its records: the turn they
  ;; may yet end (an exit replayed) is not this message's, so it waits,
  ;; the session as its records leave it, the message's asker unclaimed;
  ;; caught up, it goes.
  (romacs-agent-driver-test--registry
   (load romacs-agent-driver-test--fakerpc nil t)
   (let ((romacs-agent--sessions (make-hash-table :test #'equal)) (written nil))
     (let ((session (romacs-agent--make :id "rpc-replay" :harness 'fakerpc :cwd "/tmp" :state 'idle
                                        :answering "earlier")))
       (puthash "rpc-replay" session romacs-agent--sessions)
       (setf (romacs-agent-driver-state session) (list :ready t))
       (cl-letf (((symbol-function 'romacs-agent--line) (lambda (_ object &rest _) (push object written)))
                 ((symbol-function 'romacs-agent--fold-now) #'ignore)
                 ((symbol-function 'romacs-agent--changed) #'ignore)
                 ((symbol-function 'process-live-p) (lambda (_) t)))
         (romacs-agent-send session "hello")
         (should-not written)
         (should (eq (romacs-agent-state session) 'idle))
         (should (equal (romacs-agent-answering session) "earlier"))
         (setf (romacs-agent-caught-up session) t)
         (romacs-agent--dispatch session)
         (should written)
         (should (eq (romacs-agent-state session) 'running)))))))

(ert-deftest romacs-agent-ready-with-a-prompt-waiting-is-never-idle ()
  ;; Ready with its first prompt waiting: the prompt goes, and the session
  ;; never reads idle before its turn starts (a prompt in hand is no
  ;; finished turn).  Ready with none, one no longer wanted, or one held
  ;; for a selection to confirm: idle, the held one sent as the hold ends.
  (romacs-agent-driver-test--registry
   (load romacs-agent-driver-test--fakerpc nil t)
   (dolist (case '(prompt none unwanted held))
     (let ((romacs-agent--sessions (make-hash-table :test #'equal))
           (written nil) (states nil))
       (let ((session (romacs-agent--make :id "rpc-ready" :harness 'fakerpc :cwd "/tmp" :state 'starting)))
         (puthash "rpc-ready" session romacs-agent--sessions)
         (pcase case
           ('prompt (romacs-agent--enqueue session (romacs-agent-item "hello")))
           ('unwanted (romacs-agent--enqueue session (romacs-agent-item "hello" :valid #'ignore)))
           ('held (romacs-agent--enqueue session (romacs-agent-item "hello"))
                  (setf (romacs-agent-pending-selection session) '(:model "m"))))
         (cl-letf (((symbol-function 'romacs-agent--line) (lambda (_ object &rest _) (push object written)))
                   ((symbol-function 'romacs-agent--fold-now) #'ignore)
                   ((symbol-function 'romacs-agent--changed)
                    (lambda (s &rest _) (push (romacs-agent-state s) states)))
                   ((symbol-function 'process-live-p) (lambda (_) t)))
           (setf (romacs-agent-caught-up session) t)
           (romacs-agent--step session)
           (let ((initialize (car written)))
             (romacs-agent-driver-test--feed session 1 "in" initialize)
             (romacs-agent-driver-test--feed session 2 "out" (romacs-mcp--object "jsonrpc" "2.0" "id" (gethash "id" initialize)
                                                                                  "result" (romacs-mcp--object))))
           (let ((new (car written)))
             (romacs-agent-driver-test--feed session 3 "in" new)
             (romacs-agent-driver-test--feed session 4 "out" (romacs-mcp--object "jsonrpc" "2.0" "id" (gethash "id" new)
                                                                                  "result" (romacs-mcp--object "sessionId" "rpc-y"))))
           (should (romacs-agent--ready-p session))
           (pcase case
             ('prompt
              ;; Written after its two startup lines.
              (should (= (length written) 3))
              (should (= (romacs-agent-queue-length session) 0))
              (should-not (memq 'idle states))
              (should-not (eq (romacs-agent-state session) 'idle)))
             ('held
              (should (eq (romacs-agent-state session) 'idle))
              (should (= (romacs-agent-queue-length session) 1))
              ;; The hold ended: the waiting prompt goes.
              (setf (romacs-agent-pending-selection session) nil)
              (romacs-agent--dispatch session)
              (should (= (length written) 3))
              (should (= (romacs-agent-queue-length session) 0)))
             (_ (should (eq (romacs-agent-state session) 'idle))))))))))

(ert-deftest romacs-agent-driver-shared-helpers-and-features ()
  ;; JSON-RPC request/notification/refusal/method/error helpers.
  (let ((req (romacs-agent-driver-rpc-request "session/new" 7 (romacs-mcp--object "a" 1) "2.0"))
        (plain (romacs-agent-driver-rpc-request "turn/start" 3 (romacs-mcp--object)))
        (notif (romacs-agent-driver-rpc-notification "session/cancel" (romacs-mcp--object) "2.0"))
        (refuse (romacs-agent-driver-rpc-refuse "u-1" "fs/read" "2.0")))
    (should (equal (gethash "jsonrpc" req) "2.0"))
    (should (equal (gethash "id" req) "session/new:7"))
    (should-not (gethash "jsonrpc" plain))
    (should (equal (romacs-agent-driver-rpc-method (gethash "id" req)) "session/new"))
    (should-not (gethash "id" notif))
    (should (= (romacs-agent-driver-rpc-error-code refuse) -32601))
    (should (string-match-p "fs/read" (romacs-agent-driver-rpc-error refuse))))
  ;; Approval handle, owed payment, mode kind, and image MIME.
  (should (equal (romacs-agent-driver-approval-id 4 "p-1") "4:p-1"))
  (should (equal (romacs-agent-driver-paid '((:reply "a" "m") (:reply "b" "m"))
                                           (lambda (x) (equal (cadr x) "a")))
                 '((:type handshake :state (:owed ((:reply "b" "m")))))))
  (should (eq (romacs-agent-driver-mode-kind '(("auto" :kind auto) ("default" :kind ask)) "auto") 'auto))
  (should (equal (romacs-agent-driver-image-mime "/tmp/x.JPEG") "image/jpeg"))
  (should (equal (romacs-agent-driver-image-mime "/tmp/x.png") "image/png"))
  ;; Image MIME sniffing prefers magic bytes over a misleading file extension,
  ;; limited to attachment-allowlisted formats (PNG, JPEG, GIF, WebP).
  (let ((fake-png (make-temp-file "romacs-img-" nil ".png"))
        (fake-jpg (make-temp-file "romacs-img-" nil ".jpg"))
        (fake-bmp (make-temp-file "romacs-img-" nil ".png")))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'no-conversion))
            (write-region "\xff\xd8\xff\xe0" nil fake-png nil 'silent)
            (write-region "RIFF\x00\x00\x00\x00WEBP" nil fake-jpg nil 'silent)
            (write-region "BM\x00\x00\x00\x00" nil fake-bmp nil 'silent))
          (should (equal (romacs-agent-driver-image-mime fake-png) "image/jpeg"))
          (should (equal (romacs-agent-driver-image-mime fake-jpg) "image/webp"))
          (should (equal (romacs-agent-driver-image-mime fake-bmp) "image/png")))
      (delete-file fake-png)
      (delete-file fake-jpg)
      (delete-file fake-bmp)))
  ;; Dynamic driver feature discovery includes all built-in drivers.
  (let ((features (romacs-agent--driver-features)))
    (should (memq 'romacs-agent-claude features))
    (should (memq 'romacs-agent-codex features))
    (should (memq 'romacs-agent-agy features))))

(ert-deftest romacs-agent-driver-adhoc-path-omitted-from-features-kept-in-sources ()
  (let ((file (make-temp-file "romacs-adhoc-drv-" nil ".el")))
    (unwind-protect
        (romacs-agent-driver-test--registry
          (romacs-agent-define-harness 'adhoc :file file)
          (let ((feat (intern (file-name-base file))))
            (should-not (memq feat (romacs-agent--driver-features)))
            (should (member file (plist-get (romacs-agent--driver-sources) :files)))
            (should (member file (plist-get (alist-get 'romacs-agent--fold-drivers
                                                       (romacs-agent--fold-bindings (mapcar #'car romacs-agent--drivers)))
                                            :files)))))
      (delete-file file))))

(ert-deftest romacs-agent-driver-decoupled-hooks ()
  ;; Claude normalizes <tool_use_error> and subagent tool metadata upstream.
  (let* ((err-line (romacs-mcp--object
                    "type" "user"
                    "message" (romacs-mcp--object
                               "role" "user"
                               "content" (vector (romacs-mcp--object
                                                  "type" "tool_result" "tool_use_id" "t1"
                                                  "is_error" t
                                                  "content" "<tool_use_error>boom</tool_use_error>")))))
         (err-ev (car (romacs-agent--claude-user-events err-line nil nil)))
         (sub-msg (romacs-mcp--object
                   "id" "m1"
                   "content" (vector (romacs-mcp--object
                                      "type" "tool_use" "id" "a1" "name" "Agent"
                                      "input" (romacs-mcp--object "description" "audit" "subagent_type" "explore")))))
         (sub-ev (car (romacs-agent--claude-message-events sub-msg nil nil))))
    (should (equal (plist-get err-ev :output) "boom"))
    (should (equal (plist-get sub-ev :subagent) '(:title "audit" :type "explore"))))
  ;; External reply line and sender fields dispatch through the driver registry.
  (romacs-agent-driver-test--registry
    (romacs-agent-define-harness
     'custom-peer
     :sender-fields '((:peer-token . "peerToken"))
     :external-reply-line (lambda (addr) (format "PeerReply(%s)" addr))
     :subagent-tool (lambda (name input)
                      (when (equal name "Spawn") (list :title (and (hash-table-p input) (gethash "label" input)))))
     :history '(:unavailable-note "Custom history missing"))
    (let* ((custom (romacs-agent--make :id "cp" :harness 'custom-peer))
           (codex (romacs-agent--make :id "cx" :harness 'codex))
           (msg (romacs-agent-make-message "m-1" "external" '(:name "ext" :address "peer-1" :peer-token "tok-9")))
           (json (romacs-agent--message-json msg))
           (round-trip (romacs-agent--message-of
                        (json-parse-string (json-serialize json) :object-type 'hash-table
                                           :null-object :null :false-object :false)
                        (romacs-agent--driver-sender-fields)))
           (legacy (romacs-agent--message-of
                    (json-parse-string "{\"id\":\"m-0\",\"kind\":\"external\",\"from\":{\"session\":null,\"name\":\"old\",\"claudeSession\":\"cs-1\"}}"
                                       :object-type 'hash-table :null-object :null :false-object :false)
                    (romacs-agent--driver-sender-fields))))
      (should (equal (gethash "peerToken" (gethash "from" json)) "tok-9"))
      (should (equal (plist-get (plist-get round-trip :from) :peer-token) "tok-9"))
      (should (equal (plist-get (plist-get legacy :from) :claude-session) "cs-1"))
      (should (equal (romacs-agent--message-reply-line msg custom) "PeerReply(peer-1)"))
      (should (string-search "has no reply route" (romacs-agent--message-reply-line msg codex)))
      (should (equal (romacs-agent-ui--subagent-meta
                      custom (list :type 'tool :state 'started :id "s1" :name "Spawn"
                                   :input (romacs-mcp--object "label" "worker")))
                     '(:title "worker")))
      (romacs-agent--set-segments custom '((:harness custom-peer :id "seg-1")))
      (require 'romacs-agent-history)
      (should (equal (romacs-agent-history-unavailable-note custom) "Custom history missing")))))

;; A driver that decodes messages itself must pass the peers' fields on.
(ert-deftest romacs-agent-driver-keeps-a-peers-own-fields-under-every-harness ()
  (romacs-agent-driver-test--registry
    (romacs-agent-define-harness 'custom-peer :sender-fields '((:peer-token . "peerToken")))
    (let* ((from '(:name "ext" :address "peer-1" :peer-token "tok-9"))
           (messages (vector (romacs-agent--message-json (romacs-agent-make-message "m-1" "external" from))))
           (params (romacs-mcp--object "input" [] "prompt" [])))
      (cl-flet ((token (events)
                  (cl-loop for event in events
                           ;; Written during a reply of Agy's, it is kept until its turn.
                           for input = (or (car (plist-get (plist-get event :state) :deferred-steers)) event)
                           for message = (car (plist-get input :messages))
                           when message return (plist-get (plist-get message :from) :peer-token))))
        (pcase-dolist (`(,harness ,state . ,fields)
                       `((claude nil "type" "user" "message" ,(romacs-mcp--object "content" "hi"))
                         (codex nil "id" 1 "method" "turn/start" "params" ,params)
                         (agy nil "id" 1 "method" "session/prompt" "params" ,params)
                         (agy (:prompt 1 :msg-open t) "id" 2 "method" "session/prompt" "params" ,params)))
          (let* ((session (romacs-agent--make :id "s" :harness harness :driver-state state))
                 (input (apply #'romacs-mcp--object "romacsMessages" messages fields)))
            (should (equal (list harness (token (romacs-agent--record-events session (romacs-mcp--object "in" input) input)))
                           (list harness "tok-9")))))
        (should (equal (token (romacs-agent--decode-note (romacs-mcp--object "type" "messages" "messages" messages)))
                       "tok-9"))))))

(ert-deftest romacs-agent-driver-historical-claude-subagent-in-codex-session ()
  ;; Replaying a historical Claude Agent call in a session now running Codex
  ;; retains :subagent on the call block so --goes-on-p and --task keep it open
  ;; and render its task notification as a subagent.
  (require 'romacs-agent-log)
  (let* ((claude (romacs-agent--make :id "c" :harness 'claude :state 'running))
         (codex (romacs-agent--make :id "x" :harness 'codex :state 'running
                                    :tools (make-hash-table :test #'equal)
                                    :streamed (make-hash-table :test #'equal)))
         (start-events (romacs-agent--decode-driver-record
                        claude 'out
                        (json-parse-string
                         "{\"type\":\"assistant\",\"message\":{\"id\":\"m1\",\"content\":[{\"type\":\"tool_use\",\"id\":\"a1\",\"name\":\"Agent\",\"input\":{\"description\":\"audit\"}}]}}"
                         :null-object :null :false-object :false)))
         (end-events (romacs-agent--decode-driver-record
                      claude 'out
                      (json-parse-string
                       "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"a1\",\"content\":\"report body\",\"is_error\":false}]}}"
                       :null-object :null :false-object :false)))
         (task-events (romacs-agent--decode-driver-record
                       claude 'out
                       (json-parse-string
                        "{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"tk1\",\"tool_use_id\":\"a1\",\"status\":\"completed\",\"summary\":\"done\"}"
                        :null-object :null :false-object :false))))
    (with-temp-buffer
      (romacs-agent-log-mode)
      (setq romacs-agent-log--session codex
            romacs-agent-log--end (point-min-marker)
            romacs-agent-log--input (point-min-marker))
      (set-marker-insertion-type romacs-agent-log--end t)
      (dolist (ev start-events) (romacs-agent-log-draw codex ev))
      (dolist (ev end-events) (romacs-agent-log-draw codex ev))
      ;; Subagent block stays open after tool_result even though session is Codex.
      (let ((block (romacs-agent-log--block "a1")))
        (should block)
        (should (romacs-agent-log--block-subagent block))
        (should (romacs-agent-log-call-ended block)))
      (dolist (ev task-events) (romacs-agent-log-draw codex ev))
      ;; Task notification closes the block and omits duplicate summary (subagent semantics).
      (should-not (romacs-agent-log--block "a1"))
      (let ((text (buffer-substring-no-properties (point-min) romacs-agent-log--end)))
        (should (string-search "│ completed\n" text))
        (should-not (string-search "completed: done" text))))))

(ert-deftest romacs-agent-claude-title-events ()
  (let ((session (romacs-agent--make :id "cl-title" :harness 'claude :title "proj cl" :title-auto 'prompt)))
    (should (equal (romacs-agent--decode-driver-record session 'out (romacs-mcp--object "type" "custom-title" "customTitle" "Custom Name"))
                   '((:type title :title "Custom Name"))))
    (should (equal (romacs-agent--decode-driver-record session 'out (romacs-mcp--object "type" "ai-title" "aiTitle" "Generated Name"))
                   '((:type title :title "Generated Name"))))
    (should (equal (romacs-agent--decode-driver-record session 'out (romacs-mcp--object "type" "summary" "summary" "Summary Name"))
                   '((:type title :title "Summary Name"))))
    (cl-letf (((symbol-function 'romacs-agent--update-manifest) #'ignore))
      (romacs-agent--apply-event session '(:type title :title "Generated Name"))
      (should (equal (romacs-agent-title session) "Generated Name"))
      (should (eq (romacs-agent-title-auto session) 'harness))
      (setf (romacs-agent-title-auto session) nil)
      (romacs-agent--apply-event session '(:type title :title "Ignored Name"))
      (should (equal (romacs-agent-title session) "Generated Name")))))

(provide 'romacs-agent-driver-tests)
;;; romacs-agent-driver-tests.el ends here
