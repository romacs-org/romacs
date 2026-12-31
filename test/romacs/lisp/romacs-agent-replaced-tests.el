;;; romacs-agent-replaced-tests.el --- An attachment that ends as another is made -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What an ended or failed attachment left is read and told in steps, and
;; another turn can attach the session, or resume it, at each.  Here one does:
;; what the session does now is then its alone.  romacs-agent.el is not loaded:
;; the editor's tools stay as they are.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state)
  (require 'romacs-test-socket))
(require 'romacs-agent-session)

;;; A session and the attachment that replaces its last

(defun romacs-agent-replaced-tests--left (before)
  "What the machine has more of than BEFORE, what this returned for nil:
timers, processes, buffers and calls waiting for an answer."
  (let ((now (list (append timer-list timer-idle-list nil) (process-list) (buffer-list)
                   (append romacs-mcp--deferred nil) (list kill-emacs-hook romacs-agent-event-functions))))
    (if before (cl-mapcar (lambda (had has) (seq-difference has had #'eq)) before now) now)))

(defun romacs-agent-replaced-tests--call (function &rest fields)
  "Call FUNCTION with a session of FIELDS, its files, tables and hooks its own.
It runs as in an editor in use, and leaves nothing in it."
  (let ((before (romacs-agent-replaced-tests--left nil)) (noninteractive nil))
    (apply #'romacs-agent-replaced-tests--call-alone function fields)
    (should (equal (romacs-agent-replaced-tests--left before) '(nil nil nil nil nil)))))

(defun romacs-agent-replaced-tests--call-alone (function &rest fields)
  "Call FUNCTION with a session of FIELDS (`romacs-agent-replaced-tests--call')."
  (let* ((dir (romacs-test-socket-directory "romacs-replaced-"))
         (process-environment (cons (concat "XDG_STATE_HOME=" (expand-file-name "state" dir)) process-environment))
         (session (apply #'romacs-agent--make
                         (append (copy-tree fields) (list :id "replaced" :harness 'claude :provider "claude" :title "t"
                                                          :dir dir :cwd dir :host-socket (expand-file-name "host.sock" dir)
                                                          :journal-start 0))))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent--summaries (make-hash-table :test #'equal))
         (romacs-agent--children (make-hash-table :test #'equal))
         (romacs-agent--contacts (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--pending-stops (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--attempts (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--segments (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--resuming (make-hash-table :test #'equal)) (romacs-agent--notes-retrying (make-hash-table :test #'equal))
         (romacs-agent--launched (make-hash-table :test #'equal)) (romacs-agent--notes-tried (make-hash-table :test #'equal))
         (romacs-agent--leading (make-hash-table :test #'equal))
         (romacs-agent--copies (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--turns-partial (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--reattaching (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--ends-partial (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--manifest-owed (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--held-notes (make-hash-table :test #'equal)) (romacs-agent--note-hosts (make-hash-table :test #'equal))
         (romacs-agent--relaunching (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent-event-functions nil) (romacs-agent-hold-functions nil) (romacs-agent-caught-up-functions nil)
         ;; A replay cut short writes the manifest it owed.
         (romacs-agent-replay-aborted-functions (list #'romacs-agent--manifest-caught-up))
         (romacs-agent--record-before-function nil) (romacs-agent--advance-function nil)
         (romacs-agent--forget-ask-function nil) (romacs-agent--settle-function nil)
         (romacs-agent--held nil) (romacs-agent--write-group nil) (romacs-mcp--catalog-cache nil)
         (undo-auto-current-boundary-timer t) (romacs-agent--drain-turn 3600)) ; No boundary asked for, no batch cut by a busy machine.
    (puthash (romacs-agent-id session) session romacs-agent--sessions)
    ;; SMELL(test-stub): each would start this editor's own endpoint for its relays.
    (cl-letf (((symbol-function 'romacs-agent-relay-attached) #'ignore)
              ((symbol-function 'romacs-agent-relay-claimed) #'ignore))
      (unwind-protect (funcall function session)
        (delete-directory dir t)))))

(defun romacs-agent-replaced-tests--leave (session files)
  "Write FILES, (NAME . TEXT), as SESSION's last supervisor left them."
  (pcase-dolist (`(,name . ,text) files)
    (write-region text nil (expand-file-name name (romacs-agent-dir session)) nil 'silent)))

(defun romacs-agent-replaced-tests--listen (session own &optional heard)
  "Have a supervisor of SESSION listen at its socket, telling HEARD what comes.
OWN is called with each process this makes."
  (funcall own (make-network-process :name "supervisor" :family 'local :server t :noquery t
                                     :service (romacs-agent-host-socket session)
                                     :filter (lambda (_ text) (when heard (funcall heard text)))
                                     :log (lambda (_server accepted _message) (funcall own accepted)))))

(defun romacs-agent-replaced-tests--attach (session own)
  "Attach SESSION, as its user interrupts it, to a supervisor that starts now
unless one listens.  OWN is called with each process this makes."
  (unless (file-exists-p (romacs-agent-host-socket session)) (romacs-agent-replaced-tests--listen session own))
  (if (romacs-agent--per-turn-p session) (romacs-agent--attach session 0)
    ;; It asks to try again once caught up.
    (should-error (romacs-agent-interrupt session) :type 'user-error))
  (funcall own (romacs-agent-connection session))
  (romacs-agent--set-run-state session 'starting)
  (puthash (romacs-agent-id session) 7 romacs-agent--launched)
  (puthash session (list (list 'attempt) nil t) romacs-agent--attempts)
  ;; What its replay says of the run it found.
  (setf (romacs-agent-driver-state session) (list :run 9 :turn-open t :compaction t) (romacs-agent-startup-pending session) t)
  (puthash "asked" t (romacs-agent-approvals session)))

(defun romacs-agent-replaced-tests--resume (session &optional launch)
  "Run SESSION's harness again, by a supervisor that does not listen yet, by
LAUNCH, then looked for, when given."
  ;; SMELL(test-stub): no harness is installed here.
  (cl-letf (((symbol-function 'romacs-agent--check-resume) #'ignore)
            ;; SMELL(test-stub): nor has it a configuration.
            ((symbol-function 'romacs-agent--check-session-config) #'ignore)
            ;; SMELL(test-stub): nor a command.
            ((symbol-function 'romacs-agent--argv) #'ignore)
            ;; SMELL(test-stub): it would start a process.
            ((symbol-function 'romacs-agent--launch)
             (or launch (lambda (session &rest _) (puthash (romacs-agent-id session) 7 romacs-agent--launched))))
            ;; SMELL(test-stub): the look for its socket that finds none yet.
            ((symbol-function 'romacs-agent--attach) (if launch (symbol-function 'romacs-agent--attach) #'ignore)))
    (if (romacs-agent--per-turn-p session) (romacs-agent--turn session "next")
      (romacs-agent-resume session))))

(defun romacs-agent-replaced-tests--take (session how own)
  "Take SESSION anew: `attached', or `resumed' with its host still to listen.
OWN is called with each process this makes."
  (pcase how
    ('attached (romacs-agent-replaced-tests--attach session own))
    ('resumed (romacs-agent-replaced-tests--resume session)))
  ;; A tool of its harness asks for a route meanwhile.
  (puthash (romacs-agent-id session) t romacs-agent--leading)
  ;; Its user writes to it.
  (puthash session (list "draft") romacs-agent--contacts))

(defun romacs-agent-replaced-tests--facts (session)
  "What work left of an earlier attachment or run of SESSION's must not touch.
That the run it served failed is still so, as before the new one."
  (list (romacs-agent-connection session) (romacs-agent-state session)
        (gethash (romacs-agent-id session) romacs-agent--launched) (gethash (romacs-agent-id session) romacs-agent--leading)
        (romacs-agent-pending-selection session) (gethash session romacs-agent--reattaching) (gethash session romacs-agent--ends-partial)
        (gethash session romacs-agent--turns-partial) (gethash session romacs-agent--attempts)
        (copy-sequence (romacs-agent-driver-state session)) (romacs-agent-interrupted session)
        (romacs-agent-startup-pending session) (hash-table-keys (romacs-agent-approvals session))
        (romacs-agent-activity session) (romacs-agent-permission-mode session)
        (gethash session romacs-agent--contacts)))

(defun romacs-agent-replaced-tests--at (where action function)
  "Call FUNCTION, with ACTION called as it comes to WHERE.
WHERE is (FUNCTION . N), as it is called an Nth time, or (event . TYPE), as
the observers are told of an event of TYPE."
  (if (eq (car where) 'event)
      (let* ((told nil)
             (romacs-agent-event-functions
              (cons (lambda (_ event)
                      (when (and (not told) (eq (plist-get event :type) (cdr where))) (setq told t) (funcall action)))
                    romacs-agent-event-functions)))
        (funcall function))
    (let ((calls 0) (real (symbol-function (car where))))
      ;; SMELL(test-stub): called as ever, once another turn has run in the wait it is for.
      (cl-letf (((symbol-function (car where))
                 (lambda (&rest args)
                   (when (= (cl-incf calls) (cdr where)) (funcall action))
                   (apply real args))))
        (funcall function)))))

(defun romacs-agent-replaced-tests--owning (function)
  "Call FUNCTION with one that keeps a process, and end those kept after."
  (let ((owned nil))
    (unwind-protect (funcall function (lambda (process) (push process owned)))
      ;; Their end is the test's: nobody hears of it.
      (dolist (process owned)
        (set-process-sentinel process #'ignore)
        (delete-process process)
        (when (buffer-live-p (process-buffer process)) (kill-buffer (process-buffer process)))))))

(defun romacs-agent-replaced-tests--wait (done)
  "Handle what processes send until DONE returns non-nil, ten seconds at most.
On a busy machine what was sent comes late: silence says nothing."
  (let ((end (+ (float-time) 10)))
    (while (not (or (funcall done) (> (float-time) end))) (accept-process-output nil 0.02))))

(defun romacs-agent-replaced-tests--check (session how where late told ending)
  "Call ENDING, SESSION taken HOW (`romacs-agent-replaced-tests--take') at WHERE.
WHERE is as `romacs-agent-replaced-tests--at' takes it.  LATE files are
written by then, and TOLD are the events told from then on.  Return ENDING's
value, after checking that all the new attachment or run has is its."
  (let ((facts nil) (heard nil) (timers nil) (armed nil))
    (romacs-agent-replaced-tests--owning
     (lambda (own)
       (cl-letf (((symbol-function 'run-at-time) (lambda (&rest args) (push args timers))))
         (let ((romacs-agent-event-functions
                (list (lambda (_ event) (when facts (push (plist-get event :type) heard))) #'romacs-agent--attempt-ended)))
           (prog1 (romacs-agent-replaced-tests--at
                   where (lambda ()
                           (unless facts
                             (romacs-agent-replaced-tests--leave session late)
                             (romacs-agent-replaced-tests--take session how own)
                             (setq facts (romacs-agent-replaced-tests--facts session) armed timers)))
                   ending)
             (should (and facts (eq (and (process-live-p (car facts)) t) (eq how 'attached))))
             (should (equal (romacs-agent-replaced-tests--facts session) facts))
             (should (equal (reverse heard) told))
             (should (eq timers armed)))))))))

;;; What supervisors leave

(defconst romacs-agent-replaced-tests--run '("journal.jsonl" . "{\"seq\":1,\"t\":1,\"note\":{\"type\":\"run\"}}\n")
  "The journal of a run that began and said nothing more.")
(defconst romacs-agent-replaced-tests--exit (cons "journal.jsonl" (concat (cdr romacs-agent-replaced-tests--run) "{\"seq\":2,\"t\":2,\"exit\":0}\n"))
  "The journal of a run that exited.")
(defconst romacs-agent-replaced-tests--exited '("status.json" . "{\"state\":\"exited\",\"seq\":2}")
  "The status of a run that exited.")
(defconst romacs-agent-replaced-tests--open '("status.json" . "{\"state\":\"running\",\"seq\":1,\"turnSeq\":1}")
  "The status of a run in the middle of a turn.")

(defconst romacs-agent-replaced-tests--failures
  (let ((run romacs-agent-replaced-tests--run) (exit romacs-agent-replaced-tests--exit) (exited romacs-agent-replaced-tests--exited)
        (open romacs-agent-replaced-tests--open)
        (ring '(("host.json" . "{\"ring\":true}") ("status.json" . "{\"state\":\"exited\",\"seq\":2,\"doneSeq\":0,\"exitCode\":1}")))
        ;; What a notes-only host writes: the supervisor before it is dead.
        (dead '("host.json" . "{\"notesOnly\":true}")))
    `((marked (romacs-agent-stopped . 1) nil nil nil ("stopped" . "") ,exit)
      (stopped (romacs-agent--read-status . 1) nil nil nil ("stopped" . "") ,run)
      (stopped-told (event . changed) nil nil (changed) ("stopped" . "") ,run)
      (journaled (romacs-agent--read-lines . 1) nil nil nil ,exit)
      (replayed (romacs-agent--stopped-state . 1) nil nil (exit) ,exit)
      ;; Its exit tells first of a message its turn never took.
      (untaken (event . input) nil nil (input exit) ("journal.jsonl" . "{\"seq\":2,\"t\":2,\"exit\":0}\n"))
      (round (romacs-agent--keep-round . 1) nil nil (exit) ,exit)
      (exited (romacs-agent--read-status . 1) 0 nil nil ,run ,exited)
      (exiting (romacs-agent--read-status . 1) 0 (,exit) nil ,run ,exited)
      ;; Whether an older host counted its turns is read last.
      (applied (romacs-agent--cold-attach-host-p . 1) nil nil nil ,run ,exited)
      ;; Its last records came between the two reads of its journal.
      (unseen (romacs-agent--read-on-from-seen . 1) 0 (,exit) nil ,run ,exited)
      (ring (romacs-agent--ring-host-p . 1) 0 nil nil ,run ,@ring)
      (retried (romacs-agent--read-status . 1) nil nil nil ,run)
      (never-ran (romacs-agent--recorded-p . 1) nil nil nil)
      (never-ran-told (event . unstarted) nil nil (unstarted))
      (dead (romacs-agent--read-status . 3) nil nil nil ,run ,dead ,open)
      (dead-told (event . exit) nil nil (exit) ,run ,dead ,open)
      (detached (romacs-agent--read-status . 2) nil nil nil ,run)
      (detached-told (event . status) nil nil (status) ,run)
      ;; A turn was under way, so it is looked for again, its socket there or not.
      (cut (romacs-agent--cut-turn . 2) nil nil nil ,run ,open)))
  "Where a failed attachment waits: (CASE WHERE LAUNCHED LATE TOLD . FILES).
LAUNCHED is the seq its launch was at.  FILES are there from the start, the
rest as `romacs-agent-replaced-tests--check' takes it.")

;;; Tests

(ert-deftest romacs-agent-replaced-as-its-last-closes ()
  "What is read, written and told as it closes lets another turn attach."
  (pcase-dolist
      (`(,where ,told ,caught-up . ,files)
       `(((romacs-agent--read-status . 1) nil t ,romacs-agent-replaced-tests--exit ,romacs-agent-replaced-tests--exited)
         ((romacs-agent--read-status . 2) nil t ,romacs-agent-replaced-tests--run ,romacs-agent-replaced-tests--exited)
         ((romacs-agent--read-lines . 1) nil t ,romacs-agent-replaced-tests--exit ,romacs-agent-replaced-tests--exited)
         ((romacs-agent--manifest-caught-up . 1) nil nil)
         ((romacs-agent-stopped . 1) nil t)
         ((romacs-agent--stopped-state . 1) nil t ("stopped" . ""))
         ((romacs-agent-reaped-p . 1) nil t)
         ;; A turn was under way, so its supervisor would be looked for.
         ((event . status) (status) t ,romacs-agent-replaced-tests--open)))
    (dolist (how '(attached resumed))
      (ert-info ((format "%s %s" where how))
        (romacs-agent-replaced-tests--call
         (lambda (session)
           (setf (romacs-agent-connection session) (make-pipe-process :name "gone" :noquery t :buffer nil))
           (delete-process (romacs-agent-connection session))
           (puthash (romacs-agent-id session) 0 romacs-agent--launched)
           (romacs-agent-replaced-tests--leave session files)
           (romacs-agent-replaced-tests--check session how where nil told
                                               (lambda () (romacs-agent--connection-closed session))))
         :state 'running :caught-up caught-up)))))

(ert-deftest romacs-agent-replaced-as-its-last-fails ()
  "Each look at what a supervisor left, and each event it ends in, lets
another turn attach.  The failure returns that attachment."
  (pcase-dolist (`(,case ,where ,launched ,late ,told . ,files) romacs-agent-replaced-tests--failures)
    (dolist (how '(attached resumed))
      (ert-info ((format "%s %s" case how))
        (romacs-agent-replaced-tests--call
         (lambda (session)
           (romacs-agent-replaced-tests--leave session files)
           (when launched
             (setf (romacs-agent-queue session) (list (romacs-agent-item "next")))
             (puthash (romacs-agent-id session) launched romacs-agent--launched))
           (should (eq (romacs-agent-replaced-tests--check
                        session how where late told
                        ;; Taking an attachment over is tried again over none but the one it was asked for.
                        (lambda () (romacs-agent--connect-failed session (if (eq case 'retried) 3 0) t)))
                       (romacs-agent-connection session))))
         :state (if launched 'starting 'detached)
         :driver-state (and (eq case 'untaken) (list :deferred-steers '((:type input :text "and this" :steer t))))
         ;; A delegated session's round is kept as it ends.
         :options (and (eq case 'round) '(:parent "p")))))))

(ert-deftest romacs-agent-replaced-by-one-that-died-is-ended-as-ever ()
  "One made and lost meanwhile has taken the session: its own end, no
earlier failure, says what became of it."
  (romacs-agent-replaced-tests--call
   (lambda (session)
     (romacs-agent-replaced-tests--leave session (list romacs-agent-replaced-tests--run romacs-agent-replaced-tests--exited))
     (romacs-agent-replaced-tests--owning
      (lambda (own)
        (let ((lost nil))
          (should-not (romacs-agent-replaced-tests--at
                       '(romacs-agent--read-status . 1)
                       (lambda ()
                         (unless lost
                           (romacs-agent-replaced-tests--attach session own)
                           (setq lost (romacs-agent-connection session))
                           (puthash (romacs-agent-id session) 0 romacs-agent--launched)
                           (set-process-sentinel lost #'ignore) (delete-process lost)))
                       (lambda () (romacs-agent--connect-failed session 0 nil))))
          (should (eq (romacs-agent-connection session) lost))
          (should (eq (romacs-agent-state session) 'starting))
          (should (gethash (romacs-agent-id session) romacs-agent--launched))
          (romacs-agent--sentinel lost nil)
          (should-not (romacs-agent-connection session))
          (should (eq (romacs-agent-state session) 'ended))
          (should-not (gethash (romacs-agent-id session) romacs-agent--launched))))))
   :state 'starting))

(ert-deftest romacs-agent-replaced-as-a-launch-is-said-to-have-failed ()
  "The next launch keeps its attempt, and so its deadline."
  (dolist (how '(attached resumed))
    (ert-info ((format "%s" how))
      (romacs-agent-replaced-tests--call
       (lambda (session)
         (romacs-agent-replaced-tests--check session how '(event . unstarted) nil '(unstarted)
                                             (lambda () (romacs-agent--unstarted session "no host"))))
       :state 'starting)))
  ;; It began as the launch before it was still to signal.
  (romacs-agent-replaced-tests--call
   (lambda (session)
     (romacs-agent-replaced-tests--check
      session 'resumed '(romacs-agent--seq-floor . 1) nil nil
      (lambda ()
        (should-error (romacs-agent--launch-attempt
                       session (lambda () (romacs-agent--seq-floor session) (error "No unit")))))))
   :state 'starting))

(defun romacs-agent-replaced-tests--drain (session lines &optional begun)
  "Attach SESSION, have its supervisor end and its harness run again, and
only then read LINES, the last that supervisor sent.  Return the events told.
BEGUN is called first with SESSION, run again."
  (romacs-agent-replaced-tests--owning
   (lambda (own)
     (cl-letf (((symbol-function 'run-at-time) #'ignore))
       (let* ((told nil) (last nil) (facts nil)
              (romacs-agent-event-functions
               (list #'romacs-agent--attempt-ended (lambda (_ event) (when facts (push (plist-get event :type) told))))))
         (romacs-agent-replaced-tests--listen session own)
         (setq last (romacs-agent--attach session 0))
         (funcall own last)
         (set-process-sentinel last #'ignore)
         (delete-process last)
         (romacs-agent-replaced-tests--take session 'resumed own)
         (when begun (funcall begun session))
         (setq facts (romacs-agent-replaced-tests--facts session))
         (let ((real (symbol-function 'romacs-agent--record-events)))
           ;; SMELL(test-stub): called as ever, once another turn has looked: a driver can read files in it.
           (cl-letf (((symbol-function 'romacs-agent--record-events)
                      (lambda (&rest args)
                        (should (equal (romacs-agent-replaced-tests--facts session) facts))
                        (apply real args))))
             (romacs-agent--filter last lines)))
         (should (equal (romacs-agent-replaced-tests--facts session) facts))
         ;; Its end comes after them.
         (prog1 (reverse told)
           (romacs-agent--sentinel last nil)
           (should (equal (romacs-agent-replaced-tests--facts session) facts))))))))

(defun romacs-agent-replaced-tests--lines (records)
  "The lines of RECORDS, from seq 2 on: each what its record holds as JSON."
  (cl-loop for record in records for seq from 2 collect (format "{\"seq\":%d,\"t\":%d,%s}" seq seq record)))

(ert-deftest romacs-agent-replaced-one-is-judged-as-it-stood ()
  "What the last supervisor sent late is heard as its own run stood: whether
its end cut a turn, and an answer it awaited, are never asked of the next."
  (let ((exit "\"exit\":9") (run "\"note\":{\"type\":\"run\"}") (stopped "\"note\":{\"type\":\"stopped\",\"turn\":2}")
        (input "\"in\":{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"and\"}}")
        (init "\"out\":{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"s\",\"permissionMode\":\"plan\"}")
        (mode "\"out\":{\"type\":\"system\",\"subtype\":\"status\",\"permissionMode\":\"plan\"}")
        (tool "\"out\":{\"type\":\"assistant\",\"uuid\":\"u\",\"message\":{\"id\":\"m\",\"content\":[{\"type\":\"tool_use\",\"id\":\"b\",\"name\":\"Bash\",\"input\":{}}]}}")
        (ask "\"out\":{\"type\":\"control_request\",\"request_id\":\"r1\",\"request\":{\"subtype\":\"can_use_tool\",\"tool_name\":\"Bash\",\"input\":{}}}")
        (answer "\"in\":{\"type\":\"control_response\",\"response\":{\"request_id\":\"r1\",\"response\":{\"behavior\":\"allow\"}}}")
        (result "\"out\":{\"type\":\"result\",\"subtype\":\"success\",\"result\":\"ok\"}")
        (steer '((:type input :text "and this" :steer t))))
    (pcase-dolist (`(,records ,told ,end ,handover . ,fields)
                   `(;; Its run had begun, with no input yet.
                     ((,exit) (exit) 2 nil :driver-state (:run 1))
                     ((,init ,exit) (session exit) 3 nil :driver-state (:run 1))
                     ((,run ,exit) (run exit) 3 nil :state detached :done-seq 1)
                     ;; Nothing was left of it to end.
                     ((,exit) (exit) nil nil :state idle :driver-state (:run 1) :done-seq 1)
                     ((,result ,exit) (handshake done exit) 2 nil :driver-state (:run 1 :turn-open t))
                     ((,exit) (exit) 2 cut :driver-state (:run 1 :turn-open t) :done-seq 1)
                     ((,result ,init ,exit) (handshake done session exit) (4 2) cut :driver-state (:run 1))
                     ((,init ,exit) (session exit) 3 cut :state idle :driver-state (:run 1 :spoken t) :done-seq 1)
                     ((,input ,exit) (input handshake exit) 3 cut :state idle :driver-state (:run 1) :done-seq 1)
                     ;; Another run of it was unread too.
                     ((,exit ,run ,exit) (exit run exit) 4 nil :state idle :driver-state (:run 1) :done-seq 1)
                     ((,stopped) (exit) 2 cut :driver-state (:run 1 :turn-open t) :done-seq 1)
                     ((,result ,stopped) (handshake done) 2 nil :driver-state (:run 1) :input-seq 1)
                     ;; A steer its turn never took is told of.
                     ((,exit) (input exit) 2 nil :driver-state (:run 1 :deferred-steers ,steer))
                     ((,tool ,exit) (tool exit) 3 cut :driver-state (:run 1) :input-seq 1)
                     ((,mode) (mode) nil nil :driver-state (:run 1) :input-seq 1)
                     ;; Nobody is asked for one that is gone.
                     ((,ask ,exit) (exit) 3 cut :driver-state (:run 1) :input-seq 1)
                     ((,ask ,answer) (answered) nil nil :driver-state (:run 1) :input-seq 1)))
      (ert-info ((format "%s %s" records fields))
        (apply #'romacs-agent-replaced-tests--call
               (lambda (session)
                 (let ((ends (ensure-list end)) (done (romacs-agent-done-seq session)))
                   (should (equal (romacs-agent-replaced-tests--drain session (romacs-agent-replaced-tests--lines records)) told))
                   (should (= (romacs-agent-done-seq session) (or (car ends) done)))
                   (should (equal (mapcar #'car (romacs-agent-ends session)) ends))
                   (should (eq (romacs-agent-ended-at session) (car ends)))
                   (should (eq (romacs-agent-handover session) handover))))
               (append fields (list :state 'running :seq 1 :options (list :parent "p"))))))))

(ert-deftest romacs-agent-replaced-one-leaves-the-next-what-is-its ()
  "An approval of the last run is over with it, and what the next is to be
told is only what its last has not been, but that it was cut."
  (romacs-agent-replaced-tests--call
   (lambda (session)
     (puthash "r0" t (romacs-agent-approvals session))
     (romacs-agent-replaced-tests--drain session (romacs-agent-replaced-tests--lines '("\"exit\":9")))
     (should (zerop (hash-table-count (romacs-agent-approvals session)))))
   :state 'waiting-approval :seq 1 :input-seq 1 :driver-state (list :run 1 :asks (list "r0")))
  ;; An id its last used too is the next's: withdrawn or answered late, it waits still.
  (dolist (record '("\"out\":{\"type\":\"control_cancel_request\",\"request_id\":\"r1\"}"
                    "\"in\":{\"type\":\"control_response\",\"response\":{\"request_id\":\"r1\",\"response\":{\"behavior\":\"allow\"}}}"))
    (ert-info (record)
      (romacs-agent-replaced-tests--call
       (lambda (session)
         ;; Told of it, a view would close what the next asks.
         (should-not (romacs-agent-replaced-tests--drain
                      session (romacs-agent-replaced-tests--lines (list record))
                      (lambda (session)
                        (puthash "r1" t (romacs-agent-approvals session))
                        (romacs-agent--set-run-state session 'waiting-approval)
                        (setf (romacs-agent-driver-state session) (list :run 2 :asks (list "r1") :answered (list "r1"))))))
         (should (gethash "r1" (romacs-agent-approvals session))))
       :state 'waiting-approval :seq 1 :input-seq 1 :driver-state (list :run 1 :asks (list "r1")))))
  (dolist (record '("\"in\":{\"type\":\"user\",\"romacsBrief\":true,\"romacsOwn\":\"renew\",\"message\":{\"content\":\"and\"}}"
                    "\"in\":{\"type\":\"user\",\"message\":{\"content\":\"and\"}}"))
    (ert-info (record)
      (romacs-agent-replaced-tests--call
       (lambda (session)
         ;; SMELL(test-stub): it is resumed for a message, and none is queued here.
         (cl-letf (((symbol-function 'romacs-agent--message-resume-p) #'always))
           (romacs-agent-replaced-tests--drain session (romacs-agent-replaced-tests--lines (list record))))
         (should (equal (romacs-agent-brief session) (list :cut romacs-agent--cut-note))))
       :state 'running :seq 1 :input-seq 1 :driver-state (list :run 1) :brief (list :brief "before")))))

(ert-deftest romacs-agent-replaced-twice-is-judged-as-its-last-stood ()
  "A run that began before it came up is the last, whatever ran before it."
  (pcase-dolist (`(,driver ,ends) '(((:run 4) (5)) (nil nil)))
    (ert-info ((format "%s" driver))
      (romacs-agent-replaced-tests--call
       (lambda (session)
         (cl-letf (((symbol-function 'run-at-time) #'ignore))
           (romacs-agent-replaced-tests--resume session)
           (setf (romacs-agent-driver-state session) (copy-sequence driver))
           (romacs-agent-replaced-tests--resume session)
           (puthash (romacs-agent-id session) 5 romacs-agent--launched)
           (romacs-agent--record session (json-parse-string "{\"seq\":5,\"t\":5,\"exit\":9}"))
           (should (eq (romacs-agent-state session) 'starting))
           (should (equal (mapcar #'car (romacs-agent-ends session)) ends))))
       :state 'idle :seq 3 :done-seq 3 :driver-state (list :run 1) :options '(:parent "p")))))

(ert-deftest romacs-agent-replaced-one-left-records-its-next-reads ()
  "Records written before a launch are the run's before it, whoever reads
them: the launch awaited is `starting' still, with its deadline."
  (let ((refused "{\"seq\":2,\"t\":2,\"out\":{\"id\":\"thread/resume:2\",\"error\":{\"message\":\"no thread\"}}}\n")
        (exit "{\"seq\":3,\"t\":3,\"exit\":1}\n"))
    (dolist (how '(disk attachment))
      (pcase-dolist (`(,lines ,done ,seq ,parent)
                     `((,(concat refused exit) 2 3 "p") (,(string-replace ":3," ":2," exit) 2 2 "p")
                       ;; With no parent, an exit is told but where the start had failed.
                       (,(concat refused exit) 2 3 nil)))
        (ert-info ((format "%s %s %s" how lines parent))
          (romacs-agent-replaced-tests--call
           (lambda (session)
             (romacs-agent-replaced-tests--leave
              session `(("journal.jsonl" . ,(concat (cdr romacs-agent-replaced-tests--run) lines))
                        ("status.json" . ,(format "{\"state\":\"exited\",\"seq\":%d}" seq))))
             (romacs-agent-replaced-tests--owning
              (lambda (own)
                (cl-letf (((symbol-function 'run-at-time) #'ignore))
                  (let ((romacs-agent-event-functions (list #'romacs-agent--attempt-ended)) (facts nil))
                    (romacs-agent-replaced-tests--resume session)
                    (puthash (romacs-agent-id session) seq romacs-agent--launched)
                    (setf (romacs-agent-pending-selection session) '(:state resuming))
                    (setq facts (romacs-agent-replaced-tests--facts session))
                    (if (eq how 'disk) (should-not (romacs-agent--attach session 1))
                      (romacs-agent-replaced-tests--listen session own)
                      (funcall own (romacs-agent--attach session 0))
                      (setf (car facts) (romacs-agent-connection session))
                      (romacs-agent--filter (car facts) (split-string lines "\n" t)))
                    (should (equal (romacs-agent-replaced-tests--facts session) facts))
                    (should (gethash session romacs-agent--attempts))
                    (should (= (romacs-agent-seq session) seq))
                    (should (= (romacs-agent-done-seq session) done))
                    (should (equal (mapcar #'car (romacs-agent-ends session)) (and parent (list done))))
                    ;; Its exit says no more than why it could not start.
                    (should (string-search (if (= done seq) "exited" "no thread") (romacs-agent-reply session))))))))
           :harness 'codex :provider "codex" :state 'detached :seq 1 :driver-state (list :run 1) :options (and parent (list :parent parent))))))))

(ert-deftest romacs-agent-replaced-one-left-is-read-as-its-next-launches ()
  "What the last run left, read before the next's supervisor runs, is its own:
the next goes on, or keeps why it could not."
  (let ((refused "{\"seq\":2,\"t\":2,\"out\":{\"id\":\"thread/resume:2\",\"error\":{\"message\":\"no thread\"}}}\n")
        (exit "{\"seq\":3,\"t\":3,\"exit\":1}\n"))
    (dolist (where '((event . changed) (romacs-agent--project-environment . 1) (romacs-agent--launch-unit . 1) nil))
      (ert-info ((format "%s" where))
        (romacs-agent-replaced-tests--call
         (lambda (session)
           (romacs-agent-replaced-tests--leave ; Its status alone can say it exited.
            session `(("journal.jsonl" . ,(concat (cdr romacs-agent-replaced-tests--run) refused (unless (eq (car where) 'event) exit)))
                      ("status.json" . "{\"state\":\"exited\",\"seq\":3}")))
           (cl-letf (((symbol-function 'run-at-time) (lambda (&rest _) (timer-create)))
                     ;; SMELL(test-stub): no service manager is asked, whatever the system has.
                     ((symbol-function 'romacs-agent--session-host-tracking) (lambda (_) 'unit))
                     ;; SMELL(test-stub): it would start a process, which says it runs.
                     ((symbol-function 'romacs-agent--launch-unit)
                      (lambda (&rest _) (romacs-agent-replaced-tests--leave session '(("status.json" . "{\"state\":\"running\",\"seq\":4}"))) t))
                     ;; SMELL(test-stub): the wait another turn runs in, or a launch that fails.
                     ((symbol-function 'romacs-agent--project-environment) (lambda (it) (if where it (error "No room")))))
             (let ((romacs-agent-event-functions (list #'romacs-agent--attempt-ended))
                   (resume (lambda () (romacs-agent-replaced-tests--resume session (symbol-function 'romacs-agent--launch)))))
               (if (not where) (progn (should-error (funcall resume)) (romacs-agent--fold-unseen session))
                 (romacs-agent-replaced-tests--at
                  where (lambda ()
                          (let ((facts (romacs-agent-replaced-tests--facts session)))
                            (should-error (romacs-agent-interrupt session) :type 'user-error)
                            (should (equal (romacs-agent-replaced-tests--facts session) facts))))
                  resume))
               (should (eq (romacs-agent-state session) (if where 'starting 'unstarted)))
               (dolist (said (list (romacs-agent-reply session) (nth 1 (car (romacs-agent-ends session)))))
                 (should (string-search (if where "no thread" "No room") said)))
               (should (equal (mapcar #'car (romacs-agent-ends session)) '(2))))))
         :harness 'codex :provider "codex" :state 'detached :seq 1 :driver-state (list :run 1) :options '(:parent "p")
         :pending-selection '(:state resuming))))))

(ert-deftest romacs-agent-replaced-one-ends-after-its-next-failed ()
  "An end told late is kept for its parent, and is no more the last outcome.
A launch that fails twice ends once, for the reason its harness gave."
  (let ((ok "{\"seq\":2,\"t\":2,\"out\":{\"type\":\"result\",\"subtype\":\"success\",\"result\":\"ok\"}}")
        (refused "{\"seq\":2,\"t\":2,\"out\":{\"id\":\"thread/resume:2\",\"error\":{\"message\":\"no thread\"}}}")
        (exit "{\"seq\":2,\"t\":2,\"exit\":9}") (cut "the harness exited (9) before its turn ended") (why "Codex could not start: no thread"))
    (pcase-dolist (`(,how ,harness ,line . ,ends)
                   `(,@(cl-loop for how in '(live replayed decoded stopped halted)
                                collect `(,how claude ,ok (3 "why" t) (2 "ok" nil)) collect `(,how codex ,refused (3 "why" t) (2 ,why t))
                                collect `(,how claude ,exit (3 "why" t) ,@(unless (memq how '(stopped halted)) `((2 ,cut t)))))
                     (due codex ,refused (3 ,why t))))
      (ert-info ((format "%s %s" how line))
        (romacs-agent-replaced-tests--call
         (lambda (session)
           (cl-letf (((symbol-function 'run-at-time) #'ignore))
             (romacs-agent-replaced-tests--at
              (cons (if (memq how '(decoded halted)) 'romacs-agent--record-events 'romacs-agent--keep-round) 1)
              (lambda ()
                (unless (memq how '(stopped halted due)) (romacs-agent-replaced-tests--resume session))
                (romacs-agent--raise session (if (memq how '(stopped halted)) '(:type exit :seq 3 :status "why" :stopped t) '(:type unstarted :seq 3 :text "why")))
                (setf (romacs-agent-limited session) 'its))
              (lambda () (funcall (if (eq how 'replayed) #'romacs-agent--record-from-disk #'romacs-agent--record) session (json-parse-string line)))))
           (should (eq (romacs-agent-state session) (if (memq how '(stopped halted)) 'ended 'unstarted)))
           (should (equal (list (romacs-agent-done-seq session) (romacs-agent-reply session) (romacs-agent-failed session)) (car ends)))
           (should (eq (romacs-agent-limited session) 'its))
           (should (= (romacs-agent-completed-seq session) (if (eq line ok) 2 0)))
           (unless (eq how 'replayed) (should (> (romacs-agent-ended-at session) 2)))
           (should (equal (mapcar (lambda (end) (take 3 end)) (romacs-agent-ends session)) ends)))
         :harness harness :provider (symbol-name harness) :state 'running :seq 1 :input-seq 1 :caught-up (not (eq how 'replayed))
         :driver-state (list :run 1) :options '(:parent "p"))))))

(ert-deftest romacs-agent-replaced-one-ended-before-its-last ()
  "The end of the last run, told late, takes no cursor back."
  (romacs-agent-replaced-tests--call
   (lambda (session)
     (cl-letf (((symbol-function 'run-at-time) #'ignore))
       (romacs-agent-replaced-tests--at
        '(romacs-agent--keep-round . 1)
        (lambda ()
          (romacs-agent-replaced-tests--resume session)
          (romacs-agent--attempt-due session (car (gethash session romacs-agent--attempts))))
        (lambda () (romacs-agent--record session (json-parse-string "{\"seq\":2,\"t\":2,\"exit\":9}")))))
     (should (eq (romacs-agent-state session) 'unstarted))
     (should (= (romacs-agent-done-seq session) 3)))
   :state 'running :seq 1 :input-seq 1 :options '(:parent "p"))
  ;; A cold summary names an end past the records read.
  (romacs-agent-replaced-tests--call
   (lambda (session)
     (romacs-agent--unstarted session "no host")
     (should (= (romacs-agent-done-seq session) 5)))
   :state 'starting :seq 2 :done-seq 5))

(ert-deftest romacs-agent-replaced-as-its-host-is-reached ()
  "The connection made for an earlier attachment is let go, unasked."
  (dolist (where '((romacs-agent--attach-from . 1) (romacs-agent--dial . 1)))
    (pcase-dolist (`(,how ,listens) '((attached t) (resumed t) (resumed nil)))
      (dolist (steal '(nil t))
        (ert-info ((format "%s %s %s %s" where how listens steal))
          (romacs-agent-replaced-tests--call
           (lambda (session)
             (let ((asked "") (before (process-list)))
               (romacs-agent-replaced-tests--owning
                (lambda (own)
                  (when listens
                    (romacs-agent-replaced-tests--listen session own (lambda (text) (setq asked (concat asked text)))))
                  (should (eq (romacs-agent-replaced-tests--check
                               session how where nil nil (lambda () (romacs-agent--attach session 0 steal)))
                              (and (eq how 'attached) (romacs-agent-connection session))))
                  (when (eq how 'attached) (romacs-agent-replaced-tests--wait (lambda () (string-search "\n" asked))))
                  (accept-process-output nil 0.05)))
               (should-not (seq-difference (process-list) before))
               ;; Whoever is attached asked, once.
               (should (= (cl-count ?\n asked) (if (eq how 'attached) 1 0)))))
           :state 'detached))))))

;;; Which run a host is of

(defun romacs-agent-replaced-tests--host (session own)
  "Have a host listen for SESSION.  Return a function: called with lines, it
sends them to who attached last and ends that; with none, what was asked.
OWN is called with each process this makes."
  (let ((asked "") (last nil) (seen nil) (from 0))
    (romacs-agent-replaced-tests--listen
     session (lambda (process) (setq last process) (funcall own process)) (lambda (text) (setq asked (concat asked text))))
    (lambda (&optional lines)
      (let ((attached (romacs-agent-connection session)))
        ;; One attached since the last look has asked.
        (when (and (process-live-p attached) (not (eq attached seen)))
          (romacs-agent-replaced-tests--wait (lambda () (> (length asked) from))))
        (while (accept-process-output nil 0.02))
        (setq seen attached from (length asked))
        (when lines
          (process-send-string last (apply #'concat lines))
          (delete-process last)
          (romacs-agent-replaced-tests--wait (lambda () (not (process-live-p attached))))
          (while (accept-process-output nil 0.02))))
      asked)))

(defun romacs-agent-replaced-tests--awaiting (function &rest fields)
  "Call FUNCTION with a session of FIELDS resumed, its host, and its retries.
The host is as `romacs-agent-replaced-tests--host' has it, and the retries a
function returning the timers set, the last first."
  (apply #'romacs-agent-replaced-tests--call
         (lambda (session)
           (romacs-agent-replaced-tests--owning
            (lambda (own)
              (let ((host (romacs-agent-replaced-tests--host session own)) (timers nil))
                (cl-letf (((symbol-function 'run-at-time) (lambda (&rest args) (push args timers) (timer-create))))
                  (romacs-agent-replaced-tests--resume
                   session (lambda (session &rest _) (puthash (romacs-agent-id session) 2 romacs-agent--launched)))
                  (funcall own (romacs-agent-connection session))
                  (funcall function session host (lambda () timers)))))))
         (append fields (list :state 'detached :seq 2 :input-seq 1 :driver-state (list :run 1) :options '(:parent "p")))))

(defun romacs-agent-replaced-tests--run-of (asked)
  "The run the last attachment in ASKED, what a host was sent, was for."
  (let ((all (split-string asked "\n" t)))
    (gethash "run" (gethash "attach" (json-parse-string (car (last all)))) "none")))

(ert-deftest romacs-agent-replaced-one-listens-still-as-its-next-is-awaited ()
  "Neither a host of another run, nor one that ends with no word, is the one
awaited: it is looked for again, and nothing is said of the session."
  (dolist (answer '("{\"refused\":\"run\",\"hostRun\":\"run-old\"}\n" "" "{\"storage\":\"failing\"}\n"))
    (ert-info (answer)
      (romacs-agent-replaced-tests--awaiting
       (lambda (session host retries)
         (let ((told nil) (id (romacs-agent-id session)))
           (let ((romacs-agent-event-functions
                  (list (lambda (_ event) (unless (string-search "cannot save" (or (plist-get event :text) "")) (push event told))))))
             (funcall host (list answer)))
           (should-not told)
           (should (eq (romacs-agent-state session) 'starting))
           (should (eql (gethash id romacs-agent--launched) 2))
           (should (gethash session romacs-agent--attempts))
           (should-not (romacs-agent-connection session))
           (let ((retry (car (funcall retries))))
             (should (eq (nth 2 retry) #'romacs-agent--attach))
             (should (= (nth 4 retry) (1- romacs-agent--launch-tries))))
           ;; Each attachment names the run launched, one its editor made.
           (should (string-prefix-p "run-" (romacs-agent-replaced-tests--run-of (funcall host))))))))))

(ert-deftest romacs-agent-replaced-one-unanswered-ended-by-its-files ()
  "One that ended before it answered is ended by what it left, and is
awaited no more.  What the run before it left says nothing of it."
  (dolist (own '(t nil))
    (ert-info ((format "%s" own))
      (romacs-agent-replaced-tests--awaiting
       (lambda (session host _)
         (let ((run (if own (romacs-agent-replaced-tests--run-of (funcall host)) "run-old")) (id (romacs-agent-id session)))
           ;; It never wrote its note: its status alone tells.
           (romacs-agent-replaced-tests--leave
            session `(("journal.jsonl" . "{\"seq\":3,\"t\":3,\"note\":{\"type\":\"plan\",\"on\":false}}\n")
                      ("status.json" . ,(format "{\"state\":\"exited\",\"seq\":4,\"hostRun\":\"%s\"}" run))))
           (funcall host (list ""))
           (should (eq (romacs-agent-state session) (if own 'ended 'starting)))
           (should (eql (gethash id romacs-agent--launched) (if own nil 2)))
           (unless own
             ;; Its host died as it began: its deadline says so.
             (romacs-agent--attempt-due session (car (gethash session romacs-agent--attempts)))
             (should (eq (romacs-agent-state session) 'unstarted))
             (should-not (gethash id romacs-agent--launched)))))))))

(ert-deftest romacs-agent-replaced-by-an-attachment-to-its-own-run ()
  "A turn's end being told as its session is attached anew is the run's still
when its host is of that run, and else of one gone by."
  (pcase-dolist (`(,run ,state) '(("run-a" idle) ("run-b" running)))
    (ert-info (run)
      (romacs-agent-replaced-tests--call
       (lambda (session)
         (romacs-agent-replaced-tests--owning
          (lambda (own)
            (cl-letf (((symbol-function 'run-at-time) #'ignore))
              (romacs-agent-replaced-tests--listen session own)
              (cl-flet ((attach (run)
                          (let ((process (romacs-agent--attach session 0 t)))
                            (funcall own process)
                            (romacs-agent--filter process (list (format "{\"attached\":1,\"hostRun\":\"%s\"}" run))))))
                (attach "run-a")
                (romacs-agent-replaced-tests--at
                 '(romacs-agent--keep-round . 1)
                 (lambda () (attach run) (romacs-agent--set-run-state session 'running))
                 (lambda ()
                   (romacs-agent--filter
                    (romacs-agent-connection session)
                    (list "{\"seq\":2,\"t\":2,\"out\":{\"type\":\"result\",\"subtype\":\"success\",\"result\":\"ok\"}}"))))
                (should (eq (romacs-agent-state session) state))
                (should (= (romacs-agent-turns session) 1))
                (should (equal (mapcar #'car (romacs-agent-ends session)) '(2))))))))
       :state 'running :seq 1 :input-seq 1 :driver-state (list :run 1) :options '(:parent "p")))))

;;; A launch stopped, failed or replaced

(ert-deftest romacs-agent-replaced-one-stopped-as-it-is-prepared ()
  "A stop asked for before its host is started starts none, and stays."
  (romacs-agent-replaced-tests--call
   (lambda (session)
     (let ((hosts 0))
       (cl-letf (((symbol-function 'run-at-time) (lambda (&rest _) (timer-create)))
                 ;; SMELL(test-stub): there is no unit to stop.
                 ((symbol-function 'romacs-agent--stop-harness) #'ignore)
                 ;; SMELL(test-stub): no service manager is asked, whatever the system has.
                 ((symbol-function 'romacs-agent--session-host-tracking) (lambda (_) 'unit))
                 ;; SMELL(test-stub): it would start a process.
                 ((symbol-function 'romacs-agent--launch-unit) (lambda (&rest _) (cl-incf hosts))))
         (romacs-agent-replaced-tests--at
          '(event . changed) (lambda () (romacs-agent-stop session))
          (lambda ()
            (should (string-search "stopped before it started"
                                   (cadr (should-error (romacs-agent-replaced-tests--resume session (symbol-function 'romacs-agent--launch)))))))))
       (should (= hosts 0))
       (should (romacs-agent-stopped session))
       (should-not (gethash (romacs-agent-id session) romacs-agent--launched))
       (should (eq (romacs-agent-state session) 'unstarted))))
   :state 'detached))

(ert-deftest romacs-agent-replaced-one-per-turn-fails-to-launch ()
  "A harness run once a turn has no deadline: what it could not start for is
its end, told once, and its next turn runs."
  (romacs-agent-replaced-tests--call
   (lambda (session)
     (let* ((told nil) (romacs-agent-event-functions (list (lambda (_ event) (push (plist-get event :type) told)))))
       (should-error (romacs-agent-replaced-tests--resume session (lambda (&rest _) (error "No room"))))
       (should (eq (romacs-agent-state session) 'unstarted))
       (should (string-search "No room" (romacs-agent-reply session)))
       (should (= (cl-count 'unstarted told) 1))
       (romacs-agent-replaced-tests--resume session)
       (should (eq (romacs-agent-state session) 'starting))))
   :driver '(:lifetime per-turn) :state 'idle :seq 3 :done-seq 3))

(ert-deftest romacs-agent-replaced-as-it-is-prepared-is-still-prepared ()
  "A launch that returns once another began leaves that one no host yet: it is
not attached until it has its own."
  (should (fboundp 'romacs-agent--begin-run))
  (romacs-agent-replaced-tests--call
   (lambda (session)
     (romacs-agent-replaced-tests--owning
      (lambda (own)
        (let ((host (romacs-agent-replaced-tests--host session own)))
          (should (eq (romacs-agent--begin-run
                       session (lambda ()
                                 ;; The next, in the wait its host is prepared in: no turn
                                 ;; here can return while one within it waits.
                                 (puthash session (romacs-agent--lease-make :phase 'preparing) romacs-agent--leases)
                                 'returned))
                      'returned))
          (should-not (romacs-agent--attach session 0))
          (should (equal (funcall host) ""))
          (romacs-agent--run-launched session)
          (funcall own (romacs-agent--attach session 0))
          (should (= (cl-count ?\n (funcall host)) 1))))))
   :state 'starting))

(provide 'romacs-agent-replaced-tests)
;;; romacs-agent-replaced-tests.el ends here
