;;; romacs-agent-relaunch-tests.el --- Relaunch after supervisor and unit stops -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-test-notes)
(require 'romacs-agent-test-attached)

(defconst romacs-agent-relaunch-tests--slow-supervisor
  (mapconcat
   #'identity
   '("import json, os, signal, socket, sys, time"
     "sock, host_file, termed, release, reused = sys.argv[1:6]"
     "srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)"
     "srv.bind(sock); srv.listen(5); srv.settimeout(0.05)"
     "with open(host_file, 'w') as f:"
     "    json.dump({'pid': os.getpid(), 'socket': sock}, f)"
     "clients, got_term, attached = [], [False], 0"
     "def on_term(_sig, _frame):"
     "    got_term[0] = True"
     "    while clients:"
     "        try: clients.pop().close()"
     "        except OSError: pass"
     "    open(termed, 'w').close()"
     "signal.signal(signal.SIGTERM, on_term)"
     "deadline = time.monotonic() + 10.0"
     "while time.monotonic() < deadline:"
     "    if got_term[0] and os.path.exists(release): break"
     "    try:"
     "        conn, _ = srv.accept(); conn.settimeout(0.2)"
     "        try: line = conn.recv(4096)"
     "        except OSError: line = b''"
     "        if b'\"attach\"' in line:"
     "            attached += 1"
     "            if attached > 1: open(reused, 'w').close()"
     "            conn.sendall(b'{\"attached\":\"slow\"}\\n')"
     "            clients.append(conn)"
     "        else: conn.close()"
     "    except socket.timeout: pass"
     "srv.close()")
   "\n")
  "Disposable slow supervisor fixture that closes its client before exiting.")

(defun romacs-agent-relaunch-tests--with-runtime (body)
  "Call BODY with a private runtime root and isolated session table.
A note with no host attached is journaled in-process
\(`romacs-test-notes-host'): no notes-only host process starts."
  (let* ((root (make-temp-file "/var/tmp/relaunch-" t))
         (process-environment (copy-sequence process-environment))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-mcp--listener nil)
         (romacs-mcp--socket nil)
         (romacs-mcp--socket-identity nil)
         (romacs-mcp--starting nil)
         (romacs-agent--pending-routes nil)
         (romacs-mcp--peers nil)
         (romacs-agent--held-notes (make-hash-table :test #'equal))
         (romacs-agent--note-hosts (make-hash-table :test #'equal))
         (romacs-agent--notes-host #'romacs-test-notes-host))
    (setenv "XDG_RUNTIME_DIR" root)
    (setenv "XDG_STATE_HOME" (expand-file-name "state" root))
    (unwind-protect (funcall body root)
      (when romacs-mcp--listener (romacs-mcp-stop))
      (delete-directory root t))))

(defun romacs-agent-relaunch-tests--session (id &optional tracked)
  "Register a detached session ID in the private state directory."
  (let* ((dir (expand-file-name id (romacs-agent--state-root)))
         (session (romacs-agent--make :id id :dir dir :harness 'claude :state 'detached
                                      :seen-seq 0 :host-socket (expand-file-name "host.sock" dir)
                                      :options (and tracked '(:tracked t)))))
    (make-directory dir t)
    (puthash id session romacs-agent--sessions)
    session))

(defun romacs-agent-relaunch-tests--wait (predicate)
  "Service process output until PREDICATE succeeds or time expires."
  (with-timeout (5 (ert-fail "Timed out waiting for relaunch fixture"))
    (while (not (funcall predicate))
      (accept-process-output nil 0.05))))

(defun romacs-agent-relaunch-tests--mock-verified (id &optional tracked)
  "Create session ID with a fake verified host record and dummy socket file."
  (let* ((session (romacs-agent-relaunch-tests--session id tracked))
         (socket (romacs-agent-host-socket session)))
    (with-temp-file socket)
    (romacs-agent--write-json (expand-file-name "host.json" (romacs-agent-dir session))
                              (romacs-mcp--object "pid" 2147483647 "socket" socket))
    session))

(ert-deftest romacs-agent-relaunch-darwin-waits-for-slow-supervisor ()
  (romacs-agent-relaunch-tests--with-runtime
   (lambda (root)
     (let* ((system-type 'darwin)
            (session (romacs-agent-relaunch-tests--session "slow" t))
            (dir (romacs-agent-dir session))
            (socket (romacs-agent-host-socket session))
            (termed (expand-file-name "termed" dir))
            (release (expand-file-name "release" dir))
            (reused (expand-file-name "reused" dir))
            (proc (start-process "slow-supervisor" nil "python3" "-c"
                                 romacs-agent-relaunch-tests--slow-supervisor
                                 socket (expand-file-name "host.json" dir)
                                 termed release reused))
            (resumes 0)
            saw-live-at-resume)
       (setf (romacs-agent-cwd session) root (romacs-agent-provider session) "claude")
       (unwind-protect
           (cl-letf (((symbol-function 'romacs-agent--keep-soon) #'ignore)
                     ((symbol-function 'romacs-agent--reattach-later) #'ignore)
                     ((symbol-function 'romacs-agent--check-resume) #'ignore)
                     ((symbol-function 'romacs-agent--argv) (lambda (&rest _) '("true")))
                     ((symbol-function 'romacs-agent--launch)
                      (lambda (s _argv)
                        (cl-incf resumes)
                        (setq saw-live-at-resume
                              (or (and (romacs-agent--verified-host s) t)
                                  (romacs-agent--listening-p socket))))))
             (romacs-agent-relaunch-tests--wait (lambda () (romacs-agent--verified-host session)))
             (should (process-live-p (romacs-agent--attach session 0)))
             (romacs-agent-relaunch-tests--wait (lambda () (romacs-agent-caught-up session)))
             (romacs-agent--relaunch session)
             (romacs-agent-relaunch-tests--wait
              (lambda () (and (file-exists-p termed) (null (romacs-agent-connection session)))))
             (accept-process-output nil 0.25)
             (should (romacs-agent--verified-host session))
             (should (romacs-agent--listening-p socket))
             (should-not (file-exists-p reused))
             (should (zerop resumes))
             (write-region "" nil release nil 'silent)
             (romacs-agent-relaunch-tests--wait (lambda () (= resumes 1)))
             (should-not saw-live-at-resume)
             (should-not (file-exists-p reused))
             (should-not (romacs-agent--verified-host session))
             (should-not (romacs-agent--listening-p socket))
             (should-not (gethash session romacs-agent--relaunching)))
         (when (file-directory-p dir) (write-region "" nil release nil 'silent))
         (when-let* ((conn (romacs-agent-connection session)))
           (set-process-sentinel conn #'ignore)
           (delete-process conn))
         (when (process-live-p proc) (delete-process proc)))))))

(ert-deftest romacs-agent-relaunch-darwin-timeout-and-cancel ()
  (dolist (mode '(timeout cancelled cleared))
    (romacs-agent-relaunch-tests--with-runtime
     (lambda (_root)
       (let* ((system-type 'darwin)
              (session (romacs-agent-relaunch-tests--mock-verified "stuck" t))
              (socket (romacs-agent-host-socket session))
              timers resumed not-stopped)
         (puthash session t romacs-agent--relaunching)
         (unwind-protect
             (cl-letf (((symbol-function 'signal-process) (lambda (_pid _sig) 0))
                       ((symbol-function 'process-attributes)
                        (lambda (_pid) `((state . "S") (args . ,socket))))
                       ((symbol-function 'run-at-time)
                        (lambda (_time _repeat fn &rest args) (push (cons fn args) timers)))
                       ((symbol-function 'romacs-agent-resume) (lambda (s &optional _) (push s resumed)))
                       ((symbol-function 'romacs-agent--not-stopped) (lambda (s) (push s not-stopped))))
               (romacs-agent--resume-when-gone session 2)
               (should (= (length timers) 1))
               (pcase mode
                 ('cancelled
                  (setf (romacs-agent-cancelled session) t)
                  (let ((tick (pop timers))) (apply (car tick) (cdr tick))))
                 ('cleared
                  (remhash session romacs-agent--relaunching)
                  (let ((tick (pop timers))) (apply (car tick) (cdr tick))))
                 ('timeout
                  (dotimes (_ 2)
                    (should-not resumed)
                    (should (= (length timers) 1))
                    (let ((tick (pop timers))) (apply (car tick) (cdr tick))))))
               (should-not resumed)
               (should-not timers)
               (should-not (gethash session romacs-agent--relaunching))
               (if (eq mode 'timeout)
                   (should (equal not-stopped (list session)))
                 (should-not not-stopped)))
           (remhash session romacs-agent--relaunching)))))))

(ert-deftest romacs-agent-relaunch-gone-preserves-linux-and-untracked ()
  (dolist (case '((gnu/linux nil t) (gnu/linux t t) (darwin nil t) (darwin t nil)))
    (pcase-let ((`(,system ,tracked ,expected) case))
      (romacs-agent-relaunch-tests--with-runtime
       (lambda (_root)
         (let* ((system-type system)
                (session (romacs-agent-relaunch-tests--mock-verified "gone-check" tracked))
                (socket (romacs-agent-host-socket session))
                (alive t))
           (cl-letf (((symbol-function 'signal-process) (lambda (_pid _sig) (if alive 0 1)))
                     ((symbol-function 'process-attributes)
                      (lambda (_pid) (and alive `((state . "S") (args . ,socket))))))
             (should (eq (not (not (romacs-agent--relaunch-gone-p session))) expected))
             (setq alive nil)
             (should (romacs-agent--relaunch-gone-p session)))))))))

;;; A selection's restart shares the relaunch's wait for the old run

(ert-deftest romacs-agent-relaunch-selection-waits-for-slow-supervisor ()
  (romacs-agent-relaunch-tests--with-runtime
   (lambda (root)
     (let* ((system-type 'darwin)
            (session (romacs-agent-relaunch-tests--session "slow-select" t))
            (dir (romacs-agent-dir session))
            (socket (romacs-agent-host-socket session))
            (termed (expand-file-name "termed" dir))
            (release (expand-file-name "release" dir))
            (reused (expand-file-name "reused" dir))
            (proc (start-process "slow-supervisor" nil "python3" "-c"
                                 romacs-agent-relaunch-tests--slow-supervisor
                                 socket (expand-file-name "host.json" dir)
                                 termed release reused))
            (resumes 0)
            saw-live-at-resume)
       (setf (romacs-agent-cwd session) root (romacs-agent-provider session) "claude")
       (unwind-protect
           (cl-letf (((symbol-function 'romacs-agent--keep-soon) #'ignore)
                     ((symbol-function 'romacs-agent--reattach-later) #'ignore)
                     ((symbol-function 'romacs-agent--check-resume) #'ignore)
                     ((symbol-function 'romacs-agent--argv) (lambda (&rest _) '("true")))
                     ((symbol-function 'romacs-agent--launch)
                      (lambda (s _argv)
                        (cl-incf resumes)
                        (setq saw-live-at-resume
                              (or (and (romacs-agent--verified-host s) t)
                                  (romacs-agent--listening-p socket))))))
             (romacs-agent--manifest session nil)
             (romacs-agent-relaunch-tests--wait (lambda () (romacs-agent--verified-host session)))
             (should (process-live-p (romacs-agent--attach session 0)))
             (romacs-agent-relaunch-tests--wait (lambda () (romacs-agent-caught-up session)))
             (setf (romacs-agent-pending-selection session) (list :state 'armed :model "b"))
             (romacs-agent--restart session)
             (romacs-agent-relaunch-tests--wait
              (lambda () (and (file-exists-p termed) (null (romacs-agent-connection session)))))
             (accept-process-output nil 0.25)
             (should (romacs-agent--verified-host session))
             (should (zerop resumes))
             (should (eq (plist-get (romacs-agent-pending-selection session) :state) 'restarting))
             (write-region "" nil release nil 'silent)
             (romacs-agent-relaunch-tests--wait (lambda () (= resumes 1)))
             (accept-process-output nil 0.25)
             (should (= resumes 1))
             (should-not saw-live-at-resume)
             (should-not (file-exists-p reused))
             (should-not (romacs-agent--listening-p socket))
             (should (equal (plist-get (romacs-agent-options session) :model) "b"))
             (should (romacs-agent-relaunch-tests--selection-noted session "b")))
         (when (file-directory-p dir) (write-region "" nil release nil 'silent))
         (when-let* ((conn (romacs-agent-connection session)))
           (set-process-sentinel conn #'ignore)
           (delete-process conn))
         (when (process-live-p proc) (delete-process proc)))))))

(defun romacs-agent-relaunch-tests--selection-wait (system tracked body)
  "Call BODY with a stopped selection restart on SYSTEM, TRACKED or not.
BODY runs for each harness and gets the session, a setter for whether
its host lives, the queued timers, a clearer for them and the resumed
sessions."
  (romacs-agent-relaunch-tests--with-runtime
   (lambda (_root)
    (dolist (harness '(claude codex agy))
     (let* ((system-type system)
            (session (romacs-agent-relaunch-tests--mock-verified (format "select-wait-%s" harness) tracked))
            (socket (romacs-agent-host-socket session))
            (restart (list 'restart))
            (alive t) timers resumed)
       (setf (romacs-agent-harness session) harness (romacs-agent-provider session) (symbol-name harness))
       (romacs-agent--manifest session nil)
       (puthash session restart romacs-agent--relaunching)
       (setf (romacs-agent-pending-selection session)
             (list :state 'restarting :stopped t :restart restart :model "b"))
       (cl-letf (((symbol-function 'signal-process) (lambda (_pid _sig) (if alive 0 1)))
                 ((symbol-function 'process-attributes)
                  (lambda (_pid) (and alive `((state . "S") (args . ,socket)))))
                 ;; Only the exit wait's own looks; a note's host never starts.
                 ((symbol-function 'run-at-time)
                  (lambda (_time _repeat fn &rest args)
                    (when (eq fn #'romacs-agent--when-gone) (push (cons fn args) timers))
                    nil))
                 (romacs-agent--resume-function (lambda (s &optional _) (push s resumed))))
         (funcall body session (lambda (v) (setq alive v))
                  (lambda () timers) (lambda () (setq timers nil))
                  (lambda () resumed))
         (should-not (gethash session romacs-agent--relaunching))))))))

(defun romacs-agent-relaunch-tests--selection-noted (session model)
  "Whether SESSION's journal notes a selection to MODEL."
  (cl-some (lambda (note) (equal (gethash "model" (gethash "to" note)) model))
           (romacs-agent--journal-notes session "selection")))

(defun romacs-agent-relaunch-tests--tick (timers clear)
  "Run the one queued timer in TIMERS, cleared by CLEAR."
  (let ((queued (funcall timers)))
    (should (= (length queued) 1))
    (funcall clear)
    (apply (caar queued) (cdar queued))))

(ert-deftest romacs-agent-relaunch-selection-linux-and-untracked-arm-nothing ()
  (dolist (case '((gnu/linux nil) (gnu/linux t) (darwin nil)))
    (romacs-agent-relaunch-tests--selection-wait
     (car case) (cadr case)
     (lambda (session _alive timers _clear resumed)
       (romacs-agent--restarted session)
       (should-not (funcall timers))
       (should (equal (funcall resumed) (list session)))
       (should (equal (plist-get (romacs-agent-options session) :model) "b"))
       (should (romacs-agent-relaunch-tests--selection-noted session "b"))))))

(ert-deftest romacs-agent-relaunch-selection-one-wait-newest-target ()
  (romacs-agent-relaunch-tests--selection-wait
   'darwin t
   (lambda (session alive timers clear resumed)
     ;; Settled again and again while the old supervisor lingers: one wait.
     (dotimes (_ 3) (romacs-agent--settle session))
     (should (= (length (funcall timers)) 1))
     (should-not (funcall resumed))
     (romacs-agent-relaunch-tests--tick timers clear)
     (should (= (length (funcall timers)) 1))
     ;; Retargeted meanwhile: the newest selection applies.
     (romacs-agent-select session "c" nil)
     (should (equal (plist-get (romacs-agent-pending-selection session) :model) "c"))
     (funcall alive nil)
     (romacs-agent-relaunch-tests--tick timers clear)
     (should (equal (funcall resumed) (list session)))
     (should-not (funcall timers))
     (should (equal (plist-get (romacs-agent-options session) :model) "c")))))

(ert-deftest romacs-agent-relaunch-selection-wait-expires-and-cancels ()
  (dolist (mode '(expired replaced cancelled))
    (romacs-agent-relaunch-tests--selection-wait
     'darwin t
     (lambda (session _alive timers clear resumed)
       (let ((romacs-agent--exit-tries 2) raised)
         (cl-letf (((symbol-function 'romacs-agent--raise)
                    (lambda (_s event) (when (eq (plist-get event :type) 'error) (push event raised)))))
           (romacs-agent--restarted session)
           (pcase mode
             ('expired
              (dotimes (_ 2) (romacs-agent-relaunch-tests--tick timers clear))
              (should (= (length raised) 1))
              (should-not (funcall timers))
              ;; Nothing stranded: it waits armed, as one restored does.
              (should (equal (romacs-agent-pending-selection session) '(:state armed :model "b")))
              (should (equal (gethash "model" (gethash "switch" (romacs-agent--manifest-of session))) "b")))
             ('replaced
              (setf (romacs-agent-pending-selection session)
                    (plist-put (romacs-agent-pending-selection session) :restart (list 'restart)))
              (romacs-agent-relaunch-tests--tick timers clear)
              (should-not (funcall timers)))
             ('cancelled
              (setf (romacs-agent-cancelled session) t)
              (romacs-agent-relaunch-tests--tick timers clear)
              (should-not (funcall timers))))
           (unless (eq mode 'expired) (should-not raised))
           (should-not (funcall resumed))))))))

;; A relaunch whose connection is already gone still waits for the old run.
(ert-deftest romacs-agent-relaunch-darwin-dead-connection-stops-first ()
  (romacs-agent-relaunch-tests--with-runtime
   (lambda (_root)
     (let* ((system-type 'darwin)
            (session (romacs-agent-relaunch-tests--mock-verified "dead-conn" t))
            (socket (romacs-agent-host-socket session))
            (alive t) termed timers resumed)
       (unwind-protect
           (cl-letf (((symbol-function 'signal-process)
                      (lambda (pid sig) (when (eq sig 'TERM) (push pid termed)) (if alive 0 1)))
                     ((symbol-function 'process-attributes)
                      (lambda (_pid) (and alive `((state . "S") (args . ,socket)))))
                     ((symbol-function 'run-at-time)
                      (lambda (_time _repeat fn &rest args) (push (cons fn args) timers) nil))
                     ((symbol-function 'romacs-agent-resume) (lambda (s &optional _) (push s resumed))))
             (romacs-agent--relaunch session)
             (should-not resumed)
             (should termed)
             (should (gethash session romacs-agent--relaunching))
             (setq alive nil)
             (romacs-agent-relaunch-tests--tick (lambda () timers) (lambda () (setq timers nil)))
             (should (equal resumed (list session))))
         (remhash session romacs-agent--relaunching))))))

(ert-deftest romacs-agent-relaunch-host-pid-ignores-zombie ()
  (let ((host (romacs-mcp--object "pid" 2147483647))
        (socket "/tmp/zombie/host.sock"))
    (cl-letf (((symbol-function 'signal-process) (lambda (_pid _sig) 0))
              ((symbol-function 'process-attributes)
               (lambda (_pid) `((state . "Z") (args . ,socket)))))
      (should-not (romacs-agent-tools--host-pid-p 2147483647 host socket)))
    (cl-letf (((symbol-function 'signal-process) (lambda (_pid _sig) 0))
              ((symbol-function 'process-attributes)
               (lambda (_pid) `((state . "S") (args . ,socket)))))
      (should (romacs-agent-tools--host-pid-p 2147483647 host socket)))))

(defun romacs-agent-relaunch-tests--message (session timing refused)
  "Send once to SESSION at TIMING, with a successful or REFUSED stop."
  (let* ((romacs-agent--unit-stops (make-hash-table :test #'equal))
         (romacs-agent--pending-stops (make-hash-table :test #'eq))
         (timer-list nil) done errors written starts
         (romacs-agent-event-functions
          (list (lambda (_ event) (when (eq (plist-get event :type) 'error) (push event errors)))))
         (romacs-agent--resume-function
          (lambda (s &optional _)
            (push t starts)
            (romacs-agent--set-stopped s nil)
            (romacs-agent-test-attach s t)
            (setf (romacs-agent-state s) 'idle)
            (romacs-agent--dispatch s))))
    (cl-letf (((symbol-function 'romacs-agent--line) (lambda (_ obj &rest _) (push obj written)))
              ((symbol-function 'romacs-agent--launch) (lambda (&rest _) (ert-fail "early launch")))
              ((symbol-function 'make-process)
               (lambda (&rest args)
                 (should (equal (plist-get args :command) '("systemctl" "--user" "stop" "fixture.service")))
                 (setq done (plist-get args :sentinel))
                 (make-pipe-process :name "fake-stop" :noquery t))))
      (romacs-agent-stop session (not (eq timing 'retry)))
      (pcase timing
        ('retry (romacs-agent-relaunch-tests--refuse session (lambda () done))
                (should (= (length errors) 1))
                (setq errors nil done nil))
        ('after (romacs-agent-relaunch-tests--drop session)))
      (romacs-agent-send session "words" nil nil nil nil t)
      (should done)
      (when (or (eq timing 'before) (and (eq timing 'retry) (not refused)))
        (romacs-agent-relaunch-tests--drop session))
      (should-not starts)
      (should-not written)
      (if (and refused (eq timing 'retry)) (romacs-agent-relaunch-tests--refuse session (lambda () done))
        (romacs-agent-relaunch-tests--finish session done refused))
      (should (= (length errors) (if refused 1 0)))
      (should (= (length starts) (if refused 0 1)))
      (should (= (length written) (if refused 0 1)))
      (if refused (should (= (length (romacs-agent-queue session)) 1))
        (should (string-search "words" (json-serialize (car written))))))))

(defun romacs-agent-relaunch-tests--finish (session done refused)
  "Complete SESSION's fake stop through DONE with the given REFUSED status."
  (let ((pipe (car (gethash (romacs-agent-unit session) romacs-agent--unit-stops))))
    (delete-process pipe)
    (cl-letf (((symbol-function 'process-exit-status) (lambda (_) (if refused 1 0))))
      (funcall done pipe "finished"))))

(defun romacs-agent-relaunch-tests--refuse (session sentinel)
  "Exhaust SESSION's attempts, obtaining each callback from SENTINEL."
  (dotimes (i 3)
    (when (> i 0) (romacs-agent--stop-when-ready session (gethash session romacs-agent--pending-stops)))
    (romacs-agent-relaunch-tests--finish session (funcall sentinel) t))
  (should-not (gethash session romacs-agent--pending-stops)))

(defun romacs-agent-relaunch-tests--drop (session)
  "Drop SESSION's attachment before systemctl answers."
  (delete-process (romacs-agent-connection session))
  (romacs-agent--connection-closed session))

(defun romacs-agent-relaunch-tests--messages (timings)
  "Check messages at TIMINGS on all persistent drivers."
  (dolist (driver '(claude codex agy))
    (dolist (timing timings)
      (dolist (refused '(nil t))
        (ert-info ((format "%S" (list driver timing refused)))
          (romacs-agent-relaunch-tests--with-runtime
           (lambda (root)
             (let ((session (romacs-agent-relaunch-tests--session (romacs-agent--uuid))))
               (setf (romacs-agent-harness session) driver (romacs-agent-provider session) (symbol-name driver)
                     (romacs-agent-state session) 'idle (romacs-agent-unit session) "fixture.service"
                     (romacs-agent-cwd session) root (romacs-agent-turns session) 2)
               (romacs-agent--manifest session nil)
               (romacs-agent-test-attach session t)
               (unwind-protect (romacs-agent-relaunch-tests--message session timing refused)
                 (when (process-live-p (romacs-agent-connection session))
                   (delete-process (romacs-agent-connection session))))))))))))

(ert-deftest romacs-agent-relaunch-message-retries-refused-stop ()
  (romacs-agent-relaunch-tests--messages '(retry)))

(ert-deftest romacs-agent-relaunch-message-waits-for-unit-stop ()
  (romacs-agent-relaunch-tests--messages '(before after)))

(provide 'romacs-agent-relaunch-tests)
;;; romacs-agent-relaunch-tests.el ends here
