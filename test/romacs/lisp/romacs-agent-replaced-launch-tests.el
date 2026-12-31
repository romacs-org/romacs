;;; romacs-agent-replaced-launch-tests.el --- A launch and what comes as its host starts -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A host runs before the launch that started it has returned.  What it says,
;; and a stop asked for, in that time are the launched run's.  What the host
;; before it still says is not, whichever waiter it would answer.

;;; Code:

(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-replaced-tests))
(require 'romacs-agent-rollback)

(defun romacs-agent-replaced-launch-tests--within (session where action)
  "Resume SESSION, its host started for real but for the process, and call
ACTION once as it is started (WHERE `spawn'), or as the manifest is written
after (`manifest').  Return how many hosts were started."
  (let ((hosts 0) (acted nil) (manifest (symbol-function 'romacs-agent--manifest)))
    (cl-flet ((act (at) (when (and (eq at where) (= hosts 1) (not acted)) (setq acted t) (funcall action))))
      (cl-letf (((symbol-function 'run-at-time) (lambda (&rest _) (timer-create)))
                ;; SMELL(test-stub): there is no unit to stop.
                ((symbol-function 'romacs-agent--stop-harness) #'ignore)
                ;; SMELL(test-stub): no service manager is asked, whatever the system has.
                ((symbol-function 'romacs-agent--session-host-tracking) (lambda (_) 'unit))
                ;; SMELL(test-stub): it would start a process; another turn runs in its wait.
                ((symbol-function 'romacs-agent--launch-unit) (lambda (&rest _) (cl-incf hosts) (act 'spawn) t))
                ;; SMELL(test-stub): called as ever, once another turn has run in its write.
                ((symbol-function 'romacs-agent--manifest) (lambda (&rest args) (act 'manifest) (apply manifest args))))
        (romacs-agent-replaced-tests--resume session (symbol-function 'romacs-agent--launch))))
    (should acted)
    hosts))

(ert-deftest romacs-agent-replaced-launch-notes-its-run-before-it-returns ()
  "The host's first note, read before its launch has returned, begins the
run launched, and nothing of the run before it."
  (dolist (where '(manifest spawn))
    (ert-info ((format "%s" where))
      (romacs-agent-replaced-tests--call
       (lambda (session)
         (let ((romacs-agent-event-functions (list #'romacs-agent--attempt-ended)) (attempt nil))
           (romacs-agent-replaced-tests--leave session (list romacs-agent-replaced-tests--run))
           (romacs-agent-replaced-launch-tests--within
            session where
            (lambda ()
              (romacs-agent-replaced-tests--leave
               session `(("journal.jsonl" . ,(concat (cdr romacs-agent-replaced-tests--run)
                                                     (format "{\"seq\":2,\"t\":2,\"note\":{\"type\":\"run\",\"hostRun\":\"%s\"}}\n"
                                                             (romacs-agent-lease-host-run (romacs-agent--lease session)))))))
              (romacs-agent--fold-unseen session)
              (setq attempt (gethash session romacs-agent--attempts))))
           (let ((lease (romacs-agent--lease session)))
             (should (eq (romacs-agent-lease-phase lease) 'begun))
             (should-not (romacs-agent-lease-predecessor lease)))
           (should (eql (plist-get (romacs-agent-driver-state session) :run) 2))
           (should (= (romacs-agent-seq session) 2))
           ;; Its deadline waits for it to come up now.
           (should (nth 2 attempt))))
       :state 'detached :seq 1 :driver-state (list :run 1)))))

(ert-deftest romacs-agent-replaced-launch-stopped-as-its-host-starts ()
  "A host started is there to end: a stop come before its launch has returned
leaves its run awaited, and it alone is attached."
  (dolist (where '(manifest spawn))
    (ert-info ((format "%s" where))
      (romacs-agent-replaced-tests--call
       (lambda (session)
         (romacs-agent-replaced-tests--owning
          (lambda (own)
            (let ((host (romacs-agent-replaced-tests--host session own)))
              (should (= (romacs-agent-replaced-launch-tests--within
                          session where (lambda () (romacs-agent-stop session)))
                         1))
              (funcall own (romacs-agent-connection session))
              (let ((lease (romacs-agent--lease session)))
                (should (eq (romacs-agent-lease-phase lease) 'awaited))
                (should (equal (romacs-agent-replaced-tests--run-of (funcall host)) (romacs-agent-lease-host-run lease))))
              (should (romacs-agent-stopped session))))))
       :state 'detached))))

(ert-deftest romacs-agent-replaced-launch-hears-no-complaint-of-its-last-host ()
  "What the host before it says of its own attachment, read once another took
the session, is neither told, retried nor kept."
  (dolist (frame '("{\"storage\":\"gap\"}" "{\"refused\":\"attached\"}" "{\"attached\":1,\"notesOnly\":true}"))
    (dolist (how '(attached resumed))
      (ert-info ((format "%s %s" frame how))
        (romacs-agent-replaced-tests--call
         (lambda (session)
           (romacs-agent-replaced-tests--owning
            (lambda (own)
              (romacs-agent-replaced-tests--listen session own)
              (let ((last (romacs-agent--attach session 0)))
                (funcall own last)
                (set-process-sentinel last #'ignore)
                (delete-process last)
                ;; Sent with a turn's end, whose observer takes the session.
                (romacs-agent-replaced-tests--check
                 session how '(event . done) nil '(done)
                 (lambda ()
                   (romacs-agent--filter
                    last (list "{\"seq\":2,\"t\":2,\"out\":{\"type\":\"result\",\"subtype\":\"success\",\"result\":\"ok\"}}" frame))))
                (should-not (process-get last 'refused))))))
         :state 'running :seq 1 :input-seq 1 :driver-state (list :run 1))))))

(defun romacs-agent-replaced-launch-tests--late (harness function line)
  "Call FUNCTION with a session of HARNESS resumed and idle again, and one
that has it handle LINE, sent by the host before."
  (romacs-agent-replaced-tests--call
   (lambda (session)
     (let ((last (romacs-agent--lease session)))
       (cl-letf (((symbol-function 'run-at-time) #'ignore))
         (romacs-agent-replaced-tests--resume session))
       (setf (romacs-agent-caught-up session) t)
       (romacs-agent--set-run-state session 'idle)
       (funcall function session (lambda () (romacs-agent--record session (json-parse-string line) last)))))
   :harness harness :provider (symbol-name harness) :state 'idle :seq 1 :driver-state (list :run 1)))

(ert-deftest romacs-agent-replaced-launch-rolls-back-by-its-own-answer ()
  "The answer to a rollback the last run was asked for notes none of the next's."
  (romacs-agent-replaced-launch-tests--late
   'codex
   (lambda (session late)
     (let ((token (cons 1 "note")) (noted 0) (told nil))
       (romacs-agent-rollback--hold session token)
       ;; SMELL(test-stub): the harness is asked, and answers here.
       (cl-letf (((symbol-function 'romacs-agent--codex-rollback) (lambda (&rest _) (romacs-mcp--object)))
                 ;; SMELL(test-stub): what it is asked goes nowhere.
                 ((symbol-function 'romacs-agent--line) #'ignore)
                 ;; SMELL(test-stub): the note would start a host to journal it.
                 ((symbol-function 'romacs-agent--note) (lambda (&rest _) (cl-incf noted))))
         (romacs-agent-rollback--commit session token nil 1 '(1) "one" nil (lambda (outcome) (setq told outcome)))
         (add-hook 'romacs-agent-event-functions (lambda (_ event) (push (plist-get event :type) told)))
         (funcall late)
         (should (equal told '(reverted)))
         (should (= noted 0))
         (should (eq (romacs-agent-rollback--holder session) token))
         (romacs-agent--raise session (list :type 'reverted))
         (should (= noted 1)))))
   "{\"seq\":2,\"t\":2,\"out\":{\"id\":\"thread/revert:2\",\"result\":{}}}"))

(ert-deftest romacs-agent-replaced-launch-is-renewed-by-its-own-note ()
  "A note's prompt the last run read back begins none of the next's note turn."
  (romacs-agent-replaced-launch-tests--late
   'claude
   (lambda (session late)
     (let* ((token (romacs-agent-renew--make)) (noted nil) (romacs-agent-renew-summary 'note)
            (romacs-agent-renew--holds (make-hash-table :test #'eq :weakness 'key))
            (romacs-agent-renew--written (make-hash-table :test #'eq :weakness 'key)))
       (romacs-agent-renew--hold session token)
       ;; SMELL(test-stub): there is no harness to ask.
       (cl-letf (((symbol-function 'romacs-agent--harness-live-p) #'always)
                 ;; SMELL(test-stub): nor one to be ready.
                 ((symbol-function 'romacs-agent--ready-p) #'always)
                 ;; SMELL(test-stub): what it is asked goes nowhere.
                 ((symbol-function 'romacs-agent--admit) #'ignore)
                 ((symbol-function 'run-at-time) (lambda (_ _ then &rest args) (apply then args))))
         (romacs-agent-renew--with-note session token nil (lambda (&rest note) (push note noted)))
         (funcall late)
         ;; The turn under way as it was asked ends first.
         (setf (romacs-agent-own-turn session) "renew-note")
         (romacs-agent--raise session (list :type 'done :seq 3 :text "Not a note"))
         (should-not noted)
         (romacs-agent--raise session (list :type 'input :text "note?" :own "renew-note" :seq 4))
         (romacs-agent--raise session (list :type 'done :seq 5 :text "The note"))
         (should (equal noted '(("The note" "note")))))))
   "{\"seq\":2,\"t\":2,\"in\":{\"type\":\"user\",\"romacsBrief\":true,\"romacsOwn\":\"renew-note\",\"message\":{\"content\":\"note?\"}}}"))

(ert-deftest romacs-agent-replaced-launch-is-not-attached-by-an-old-retry ()
  "A retry of the attachment before it, due as its host is still to come, makes
none and changes nothing."
  (romacs-agent-replaced-tests--call
   (lambda (session)
     (let ((timers nil))
       (cl-letf (((symbol-function 'run-at-time) (lambda (&rest args) (push args timers))))
         (romacs-agent--attach session 1)
         (let ((retry (cddr (car timers))) (facts nil) (armed nil))
           (should (eq (car retry) #'romacs-agent--attach))
           (romacs-agent-replaced-tests--resume session)
           (setq facts (romacs-agent-replaced-tests--facts session) armed timers)
           (should-not (apply retry))
           (should (equal (romacs-agent-replaced-tests--facts session) facts))
           (should (eq timers armed))))))
   :state 'starting))

(ert-deftest romacs-agent-replaced-one-tries-no-more ()
  "A resume asked for before the next run is not made in it."
  (romacs-agent-replaced-tests--call
   (lambda (session)
     (write-region "" nil (romacs-agent-host-socket session) nil 'silent) ; Nothing listens at it.
     (let ((resume (symbol-function 'romacs-agent-resume)) (calls 0))
       ;; SMELL(test-stub): a second would run a harness.
       (cl-letf (((symbol-function 'romacs-agent-resume) (lambda (&rest args) (when (= (cl-incf calls) 1) (apply resume args)))))
         (romacs-agent-replaced-tests--check session 'resumed '(romacs-agent--read-status . 1) nil nil
                                             (lambda () (romacs-agent--continue session))))
       (should (= calls 1))))
   :state 'detached))

(ert-deftest romacs-agent-replaced-launch-is-not-the-one-never-heard-of ()
  "What a first launch given up wrote after is its own, whoever reads it: the
next is awaited still, until its own first note."
  (dolist (how '(disk attachment))
    (ert-info ((format "%s" how))
      (romacs-agent-replaced-tests--call
       (lambda (session)
         (romacs-agent-replaced-tests--owning
          (lambda (own)
            (cl-letf (((symbol-function 'run-at-time) #'ignore))
              (let ((romacs-agent-event-functions (list #'romacs-agent--attempt-ended)) (lines nil) (run nil))
                (romacs-agent-replaced-tests--resume session)
                (setq lines (list (format "{\"seq\":1,\"t\":1,\"note\":{\"type\":\"run\",\"hostRun\":\"%s\"}}"
                                          (romacs-agent--awaited-run session))
                                  "{\"seq\":2,\"t\":2,\"exit\":1}"))
                (romacs-agent--attempt-due session (car (gethash session romacs-agent--attempts)))
                (should (eq (romacs-agent-state session) 'unstarted))
                (romacs-agent-replaced-tests--leave
                 session `(("journal.jsonl" . ,(concat (string-join lines "\n") "\n"))
                           ("status.json" . "{\"state\":\"exited\",\"seq\":2}")))
                (romacs-agent-replaced-tests--resume session)
                (puthash (romacs-agent-id session) 2 romacs-agent--launched)
                (setq run (romacs-agent--awaited-run session))
                (if (eq how 'disk) (should-not (romacs-agent--attach session 1))
                  (romacs-agent-replaced-tests--listen session own)
                  (funcall own (romacs-agent--attach session 0))
                  (romacs-agent--filter (romacs-agent-connection session) lines))
                (should (= (romacs-agent-seq session) 2))
                (should (eq (romacs-agent-state session) 'starting))
                (should (equal (romacs-agent--awaited-run session) run))
                (should-not (nth 2 (gethash session romacs-agent--attempts)))
                (romacs-agent--record
                 session (json-parse-string
                          (format "{\"seq\":3,\"t\":3,\"note\":{\"type\":\"run\",\"hostRun\":\"%s\"}}" run)))
                (should (eq (romacs-agent-lease-phase (romacs-agent--lease session)) 'begun))
                (should (eql (plist-get (romacs-agent-driver-state session) :run) 3))
                (should (nth 2 (gethash session romacs-agent--attempts))))))))
       :state 'detached))))

(ert-deftest romacs-agent-replaced-launch-hears-no-failing-disk-of-its-last-host ()
  "That the host before it cannot save is no error of the run that took the
session, and stops nothing it does."
  (dolist (how '(attached resumed))
    (ert-info ((format "%s" how))
      (romacs-agent-replaced-tests--call
       (lambda (session)
         (romacs-agent-replaced-tests--owning
          (lambda (own)
            (cl-letf (((symbol-function 'run-at-time) #'ignore))
              (romacs-agent-replaced-tests--listen session own)
              (let ((last (romacs-agent--attach session 0)) (told nil))
                (funcall own last)
                (set-process-sentinel last #'ignore)
                (delete-process last)
                (if (eq how 'attached) (funcall own (romacs-agent--attach session 0))
                  (romacs-agent-replaced-tests--resume session))
                (romacs-agent--apply-driver-state session '(:compaction t))
                (let ((romacs-agent-event-functions (list (lambda (_ event) (push event told)))))
                  ;; Handled in the batch in which the session was taken.
                  (romacs-agent--apply-attachment-record session last (json-parse-string "{\"storage\":\"failing\"}")))
                (should-not told)
                (should (eq (plist-get (romacs-agent-driver-state session) :compaction) t)))))))
       :state 'running :seq 1 :driver-state (list :run 1)))))

(ert-deftest romacs-agent-replaced-launch-is-not-the-one-before-this-editor ()
  "A run launched before this editor started, and heard of only once the next
is awaited, is told from it by its note."
  (dolist (how '(disk attachment))
    (ert-info ((format "%s" how))
      (romacs-agent-replaced-tests--call
       (lambda (session)
         (romacs-agent-replaced-tests--owning
          (lambda (own)
            (cl-letf (((symbol-function 'run-at-time) #'ignore))
              (let ((romacs-agent-event-functions (list #'romacs-agent--attempt-ended)) (run nil)
                    (lines '("{\"seq\":1,\"t\":1,\"note\":{\"type\":\"run\",\"hostRun\":\"run-old\"}}"
                             "{\"seq\":2,\"t\":2,\"exit\":1}")))
                (romacs-agent-replaced-tests--resume session)
                (puthash (romacs-agent-id session) 0 romacs-agent--launched)
                (setq run (romacs-agent--awaited-run session))
                (should-not (romacs-agent-lease-predecessor (romacs-agent--lease session)))
                ;; It writes them only now.
                (romacs-agent-replaced-tests--leave
                 session `(("journal.jsonl" . ,(concat (string-join lines "\n") "\n"))
                           ("status.json" . "{\"state\":\"exited\",\"seq\":2,\"hostRun\":\"run-old\"}")))
                (if (eq how 'disk) (should-not (romacs-agent--attach session 1))
                  (romacs-agent-replaced-tests--listen session own)
                  (funcall own (romacs-agent--attach session 0))
                  (romacs-agent--filter (romacs-agent-connection session) lines))
                (should (= (romacs-agent-seq session) 2))
                (should (eq (romacs-agent-state session) 'starting))
                (should (equal (romacs-agent--awaited-run session) run))
                (should-not (nth 2 (gethash session romacs-agent--attempts)))
                (romacs-agent--record
                 session (json-parse-string
                          (format "{\"seq\":3,\"t\":3,\"note\":{\"type\":\"run\",\"hostRun\":\"%s\"}}" run)))
                (should (eq (romacs-agent-lease-phase (romacs-agent--lease session)) 'begun))
                (should (eql (plist-get (romacs-agent-driver-state session) :run) 3))
                (should (nth 2 (gethash session romacs-agent--attempts))))))))
       :state 'detached))))

(ert-deftest romacs-agent-replaced-launch-is-not-met-by-an-ended-notes-host ()
  "What a notes-only host sent before it was let go, read once the next
supervisor is awaited, neither meets that launch nor is told of the session."
  (dolist (frame '("{\"attached\":1,\"notesOnly\":true}" "{\"storage\":\"failing\"}" "{\"storage\":\"gap\"}"))
    (ert-info (frame)
      (romacs-agent-replaced-tests--call
       (lambda (session)
         (romacs-agent-replaced-tests--owning
          (lambda (own)
            (let* ((id (romacs-agent-id session)) (timers nil) (told nil) (hosts 0) (notes nil) (server nil)
                   (romacs-agent--notes-host (lambda (_) (cl-incf hosts)))
                   (romacs-agent-event-functions (list (lambda (_ event) (push (plist-get event :type) told)))))
              (cl-letf (((symbol-function 'run-at-time) (lambda (&rest args) (push args timers) (timer-create))))
                (romacs-agent-replaced-tests--leave ; An older host's status names no run.
                 session (list romacs-agent-replaced-tests--run '("status.json" . "{\"state\":\"exited\",\"seq\":1}")))
                (puthash id (list (romacs-mcp--object "type" "plan" "on" :false "romacsNote" "n1")) romacs-agent--held-notes)
                (romacs-agent-replaced-tests--listen session (lambda (process) (setq server process) (funcall own process)))
                (setq notes (romacs-agent--dial session "notes" #'romacs-agent--notes-sentinel 'notes-only t))
                (funcall own notes)
                (delete-process server)
                (puthash id notes romacs-agent--note-hosts)
                (romacs-agent--end-notes-host session)
                (romacs-agent-replaced-tests--resume session)
                (puthash id 1 romacs-agent--launched)
                (setq told nil timers nil)
                (romacs-agent--filter notes (list frame))
                (should-not told)
                (should (eql (gethash id romacs-agent--launched) 1))
                ;; Its supervisor does not listen yet: it is looked for again.
                (romacs-agent--attach session 1)
                (should (eq (romacs-agent-state session) 'starting))
                (should (eq (nth 2 (car timers)) #'romacs-agent--attach))
                (should (= hosts 0)))))))
       :state 'detached :seq 1 :driver-state (list :run 1)))))

(ert-deftest romacs-agent-replaced-launch-notes-host-is-the-one-connected ()
  "While the next notes-only host starts, the one before it says nothing of
the session; the next speaks for it from the moment it is asked."
  (romacs-agent-replaced-tests--call
   (lambda (session)
     (romacs-agent-replaced-tests--owning
      (lambda (own)
        (let* ((id (romacs-agent-id session)) (timers nil) (told nil) (old nil) (new nil)
               (attached "{\"attached\":1,\"notesOnly\":true}") (send (symbol-function 'process-send-string))
               (romacs-agent-event-functions (list (lambda (_ event) (push (plist-get event :type) told)))))
          (cl-letf (((symbol-function 'run-at-time) (lambda (&rest args) (push args timers) (timer-create))))
            (puthash id (list (romacs-mcp--object "type" "plan" "on" :false "romacsNote" "n1")) romacs-agent--held-notes)
            (romacs-agent-replaced-tests--listen session own)
            (puthash id t romacs-agent--note-hosts)
            (romacs-agent--notes-connect session 0)
            (funcall own (setq old (gethash id romacs-agent--note-hosts)))
            (romacs-agent--end-notes-host session)
            (puthash id t romacs-agent--note-hosts)
            (setq told nil timers nil)
            (romacs-agent--filter old (list "{\"storage\":\"failing\"}" "{\"storage\":\"gap\"}" attached))
            (should-not told)
            (should-not (process-get old 'attached))
            (should (eq (gethash id romacs-agent--note-hosts) t))
            ;; The answer comes as the ask waits.
            (cl-letf (((symbol-function 'process-send-string)
                       (lambda (process string)
                         (funcall send process string)
                         (unless new (setq new process) (romacs-agent--filter process (list attached))))))
              (romacs-agent--notes-connect session 0))
            (funcall own new)
            (should (eq (gethash id romacs-agent--note-hosts) new))
            (should (eq (romacs-agent--notes-attached session) new))
            ;; One let go as it is asked is not looked for again.
            (romacs-agent--end-notes-host session)
            (puthash id t romacs-agent--note-hosts)
            (setq timers nil)
            (cl-letf (((symbol-function 'process-send-string)
                       (lambda (process _) (funcall own process) (romacs-agent--end-notes-host session) (error "Gone"))))
              (romacs-agent--notes-connect session 1))
            (should-not (gethash id romacs-agent--note-hosts))
            (should-not timers)
            ;; One that ends as it is asked, unnoticed, is let go once.
            (puthash id t romacs-agent--note-hosts)
            (cl-letf (((symbol-function 'process-send-string) (lambda (process _) (delete-process process))))
              (romacs-agent--notes-connect session 1))
            (should-not (gethash id romacs-agent--note-hosts))
            (should (= (length timers) 1))
            (remhash id romacs-agent--notes-retrying)
            (setq timers nil)
            ;; One that cannot be asked is looked for again, once.
            (puthash id t romacs-agent--note-hosts)
            (cl-letf (((symbol-function 'process-send-string) (lambda (process _) (funcall own process) (error "Gone"))))
              (romacs-agent--notes-connect session 1))
            (should (equal (mapcar #'cl-third timers) '(romacs-agent--notes-connect)))
            (should (eq (gethash id romacs-agent--note-hosts) t)))))))
   :state 'detached :seq 1 :driver-state (list :run 1)))

(provide 'romacs-agent-replaced-launch-tests)
;;; romacs-agent-replaced-launch-tests.el ends here
