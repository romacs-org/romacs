;;; romacs-agent-delivery.el --- When a harness can take a message  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Queue dispatch, account changes and harness drivers need the same
;; answer.  A hold can admit its own prompt while blocking every other
;; message.  Only the queue decides which item goes first.  When a
;; line goes out, commit the items and their drafts together so a
;; retry after an interrupted write cannot send them twice.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-core)
(require 'romacs-agent-delivery-state)
(require 'romacs-agent-drivers)
(require 'romacs-agent-journal)
(require 'romacs-agent-lease)
(require 'romacs-agent-relay)
(require 'romacs-agent-state)

(defvar romacs-agent-hold-functions nil
  "Functions of a session saying whether something holds its messages:
any true holds them (`romacs-agent--held-p').")

(defun romacs-agent--held-p (session &optional opening)
  "Whether SESSION's messages wait whatever its harness does: a rollback
or a renewal (romacs-agent-renew.el) holds them for the conversation it
leaves them to, a renewal until its new conversation's run starts, and a
relaunch until the run it ends has gone.
When OPENING, allow a stopped session to start its journaled renewal.
Writing still waits for the new run."
  (or (plist-get (romacs-agent-driver-state session) :rolling-back)
      (plist-get (romacs-agent-driver-state session) :relaunching)
      (and (romacs-agent-renewing session)
           (or (not opening) (gethash session romacs-agent--relaunching) (not (romacs-agent-stopped session))))
      (run-hook-with-args-until-success 'romacs-agent-hold-functions session)))

(defun romacs-agent--results-p (item)
  "Whether ITEM delivers delegated tasks' results: its text is theirs."
  (romacs-agent--result-messages-p (romacs-agent-item-messages item)))

(defun romacs-agent--turn-under-way-p (session)
  "Whether SESSION's records, or the message written last, have a turn
under way: a new turn waits for its end."
  (romacs-agent--delivery-turn-p (romacs-agent-state session) (romacs-agent-input-seq session)
                                 (romacs-agent-completed-seq session)))

(defun romacs-agent--steerable-p (session)
  "Whether SESSION's harness takes a message into the turn under way: its
driver's :steerable says, else any turn may be steered."
  (funcall (or (romacs-agent--harness-get session :steerable) #'always) session))

(defun romacs-agent--may-write-p (session item)
  "Whether ITEM may be written to SESSION's harness now: the gate is open
for it (`romacs-agent--open-p') and it goes as a new turn or a steer
\(`romacs-agent--goes-p')."
  (and (romacs-agent--open-p session (romacs-agent-item-token item)) (romacs-agent--goes-p session item)))

(defun romacs-agent--open-p (session token)
  "Whether SESSION's harness takes a message now, whatever it is.  Nothing
goes while a worker folds SESSION, it waits at its usage limit to move
on (its `limited' says `:moving'), its selection changes, or a rollback, a
renewal or a relaunch holds it (but the holder's own prompt, of TOKEN).  A
per-turn harness's starts a turn when none runs.  A persistent harness's
goes on the current attachment only, once it has replayed its records
\(caught up), its driver is ready and the line it wrote last is journaled
back, never to a harness stopped or ended.
Cancellation blocks both kinds of harness even if clearing the queue
or writing the stop marker failed."
  (and (not (romacs-agent--checking-p session))
       (if token (eq token (romacs-agent--held-p session)) (not (romacs-agent--held-p session)))
       (not (plist-get (romacs-agent-limited session) :moving))
       (not (romacs-agent-pending-selection session))
       (not (romacs-agent-cancelled session))
       (if (romacs-agent--per-turn-p session)
           ;; Its last run retired: its supervisor gone.
           (not (or (process-live-p (romacs-agent-connection session))
                    (memq (romacs-agent-state session) '(starting running waiting-approval))))
         (and (process-live-p (romacs-agent-connection session))
              (romacs-agent-caught-up session)
              (not (memq (romacs-agent-state session) '(ended unstarted detached)))
              (romacs-agent--ready-p session)
              (not (romacs-agent-startup-pending session))
              ;; Its mark is a file: asked last.
              (not (romacs-agent-stopped session))))))

(defun romacs-agent--goes-p (session item)
  "Whether ITEM goes to SESSION's open harness now: a new turn when none
is under way, a delegated result for a running turn, any waiting
message when parked on background workers, or an explicit steer of
the turn it was sent into.  The driver decides when it can steer."
  (or (romacs-agent--per-turn-p session)
      (not (romacs-agent--turn-under-way-p session))
      (and (or (romacs-agent--background-waiting-p session)
               (romacs-agent--steer-candidate-p
                (romacs-agent-state session) (romacs-agent-item-messages item)
                (romacs-agent-item-turn item) (romacs-agent-turns session)))
           (not (romacs-agent--compact-command-p (romacs-agent-item-text item)
                                                  (romacs-agent-item-own item) (romacs-agent-item-messages item)))
           (not (romacs-agent--matching-skills session (romacs-agent-item-skills item)))
           (romacs-agent--steerable-p session)
           (not (romacs-agent--cwd-gone-p session)))))

(defun romacs-agent--next-item (session)
  "The first message SESSION may send now, or nil.
One that goes now (`romacs-agent--goes-p') may pass one that waits: a
steer passes a message waiting for a new turn.  A hold's own prompt
waits first.  An automatic renewal supplies a message
to an empty queue."
  (if-let* ((head (car (romacs-agent-queue session))))
      ;; Its gate asked first: a hold predicate may wait, and what waits
      ;; may change meanwhile, so the head is read again after.
      (when (and (romacs-agent--open-p session (romacs-agent-item-token head))
                 (eq head (car (romacs-agent-queue session))))
        (cond ((romacs-agent-item-held head) nil)
              ((romacs-agent--goes-p session head) head)
              ;; The first that goes passes what waits, never what its
              ;; user holds: that and what waits behind it wait.
              (t (cl-loop for item in (cdr (romacs-agent-queue session))
                          until (romacs-agent-item-held item)
                          when (romacs-agent--goes-p session item)
                          return item))))
    ;; Its directory gone, the run that follows takes it (`romacs-agent--stranded-p').
    (unless (romacs-agent--cwd-gone-p session) (romacs-agent--renewal-item session))))

(defun romacs-agent--pending-renewal-input (session)
  "The pending continuation of SESSION's automatic renewal, if any."
  (let ((state (romacs-agent-driver-state session)))
    (when (and (romacs-agent--live-p session) (not (romacs-agent-settled-p session))
               (or (romacs-agent-brief session)
                   (and (plist-get state :checkpoint-ready)
                        (not (romacs-agent--turn-under-way-p session))
                        (not (plist-get state :renew-block)))))
      (plist-get state :renew-continuation))))

(defun romacs-agent--renewal-item (session)
  "The fallback message of SESSION's automatic renewal, when it may go."
  (when-let* ((prompt (romacs-agent--pending-renewal-input session))
              (state (romacs-agent-driver-state session))
              (item (romacs-agent-item
                     prompt :kind 'next :own (or (plist-get state :renew-own) romacs-agent--renew-continuation)
                     :user (plist-get state :renew-user)
                     :messages (plist-get state :renew-messages)
                     :valid (lambda ()
                              (and (not (romacs-agent-queue session))
                                   (equal prompt (romacs-agent--pending-renewal-input session))))))
              ((romacs-agent--may-write-p session item)))
    item))

(defun romacs-agent--ended-text (session)
  "What a refusal of SESSION, its harness ended, says."
  (format "Session %s has ended. Resume it to continue." (romacs-agent-title session)))

(defun romacs-agent--harness-live-p (session)
  "Whether SESSION's persistent harness runs and is attached here."
  (and (not (romacs-agent--per-turn-p session)) (not (eq (romacs-agent-state session) 'ended))
       (process-live-p (romacs-agent-connection session))))

(defun romacs-agent--harness-free-p (session)
  "Whether nothing stands between SESSION's harness and a new selection:
no turn runs, a per-turn harness's run has retired, and a supervisor that
may run has been heard from."
  (let ((live (process-live-p (romacs-agent-connection session))))
    (pcase (romacs-agent-state session)
      ((or 'running 'waiting-approval) nil)
      ;; Waiting for its first message, unless it is taking up a cut turn.
      ('starting (and live (romacs-agent-caught-up session) (not (romacs-agent--per-turn-p session))
                      (not (romacs-agent-interrupted session))))
      ('detached (not (or live (file-exists-p (romacs-agent-host-socket session)))))
      (_ (if live (and (romacs-agent-caught-up session) (not (romacs-agent--per-turn-p session))) t)))))

(defun romacs-agent--control-ready-p (session connection)
  "Whether SESSION still has the caught-up CONNECTION a control line targets."
  (and (romacs-agent--current-connection-p session connection) (romacs-agent-caught-up session)))

(defun romacs-agent--message-ended (session)
  "Refuse a message or a control line to SESSION until its harness is resumed."
  (user-error "%s" (romacs-agent--ended-text session)))

(defun romacs-agent--records-ended-p (session attached)
  "Whether SESSION's records say its harness ended: when ATTACHED, once
the replay has finished."
  (and (memq (romacs-agent-state session) '(ended unstarted))
       (or (not attached) (romacs-agent-caught-up session))))

(defun romacs-agent--after-stop (session function &rest args)
  "Run FUNCTION on SESSION and ARGS after a stop, reporting a refused resume.
The original caller has returned, so the error belongs on SESSION."
  (condition-case err (apply function session args)
    (user-error (romacs-agent--raise session (list :type 'error :text (error-message-string err))))))

(defun romacs-agent--detached-turn-p (session)
  "Whether SESSION's supervisor still has a turn open.
An approval can outlive its turn.  A new supervisor reports a null
turnSeq until its first turn.  Only older reports omit the key."
  (let* ((status (romacs-agent--read-status session))
         (state (and status (gethash "state" status)))
         (turn (if status (gethash "turnSeq" status :missing) :missing))
         (done (and status (gethash "doneSeq" status)))
         (completed (max (romacs-agent-completed-seq session) (if (integerp done) done 0))))
    (and (not (member state '("exited" "unstarted")))
         (cond ((integerp turn) (> turn completed))
               ((eq turn :missing)
                (or (equal state "running") (> (or (romacs-agent-input-seq session) 0) completed)))))))

(defun romacs-agent--live-message-turn-p (session)
  "Whether SESSION can take a message while its current turn finishes."
  (let ((attached (process-live-p (romacs-agent-connection session))))
    (and (not (romacs-agent--records-ended-p session attached))
         (if (eq (romacs-agent-state session) 'detached)
             (romacs-agent--detached-turn-p session)
           (romacs-agent--turn-under-way-p session))
         (or attached (when-let* ((socket (romacs-agent-host-socket session)))
                        (romacs-agent--listening-p socket))))))

(defun romacs-agent--check-message-worktree (session)
  "Check SESSION's worktree before admitting a message for a new run."
  (when (and (plist-get (romacs-agent-options session) :worktree)
             (not (eq (romacs-agent-state session) 'starting))
             (romacs-agent--cwd-gone-p session)
             (not (romacs-agent--live-message-turn-p session)))
    (romacs-agent--check-worktree-cwd session)))

(defun romacs-agent--check-message-run (session attached)
  "Refuse a message to SESSION if its records say its harness ended.
When ATTACHED, let the replay finish before deciding."
  (when (romacs-agent--records-ended-p session attached)
    (romacs-agent--message-ended session)))

(defun romacs-agent--ended-p (session)
  "Whether SESSION's harness has ended, so no message goes until it is
resumed (a new user message resumes it): its records say so, or it
is neither attached, starting, nor has a supervisor's socket to attach
to.  A per-turn harness's or a stopped one's never has: a message starts
or resumes it.  A socket nothing listens on is found only by attaching."
  (and (not (romacs-agent--per-turn-p session))
       (not (romacs-agent-stopped session))
       (not (and (memq (plist-get (romacs-agent-pending-selection session) :state) '(restarting resuming))
                 (romacs-agent--goes-on-p session)
                 (not (eq (romacs-agent-state session) 'unstarted))))
       (let ((attached (process-live-p (romacs-agent-connection session))))
         (or (romacs-agent--records-ended-p session attached)
             (not (or attached (eq (romacs-agent-state session) 'starting)
                      (when-let* ((socket (romacs-agent-host-socket session))) (file-exists-p socket))))))))

;;; Draft identity and delivery status

(defvar romacs-agent--submit-drafts (make-hash-table :test #'equal)
  "Every draft `romacs-agent--submit-draft' took in this run of the
editor, by the id of the queue item it is (`romacs-agent--submit-item-id'):
\(STATE SESSION-ID DIGEST . WAITING).  STATE is `command' for a slash
command that ran (`romacs-agent-slash-command'), WAITING its answer;
`pending' while it is
admitted, WAITING the callbacks of its repeats; `queued' while its
message waits (`romacs-agent--draft-gone' lets it go should it leave the
queue unwritten); `written' once it is (`romacs-agent--draft-written').
A refusal is not kept: it had no effect, so a retry is a fresh attempt.
Nothing is let go otherwise: kept for the editor's run, not across a
restart.")

(defun romacs-agent--submit-digest (session-id intent)
  "What INTENT to SESSION-ID sends, as a hash: its session, text and
attachments.  Its draft id named with another is another draft
\(`conflict'); with another kind, the same, its text gone already."
  (secure-hash 'sha1 (encode-coding-string
                      (let ((print-length nil) (print-level nil))
                        (prin1-to-string (romacs-agent--draft-key session-id intent)))
                      'utf-8)))

(defun romacs-agent--draft-written (id)
  "The message of item ID is written: so is the draft it is, if it is one."
  (when-let* ((draft (and id (gethash id romacs-agent--submit-drafts))))
    (setcar draft 'written)))

(defun romacs-agent--draft-unsure (id)
  "The message of item ID may not have gone, its line cut short: the
draft it is, if it is one, is `unconfirmed', written for a retry, which
goes no second time."
  (when-let* ((draft (and id (gethash id romacs-agent--submit-drafts))))
    (setcar draft 'unconfirmed)))

(defun romacs-agent--draft-gone (item)
  "ITEM left its queue unwritten: the draft it is, queued, goes with it.
One being admitted is the admission's to keep or let go."
  (when-let* ((id (romacs-agent-item-id item))
              (draft (gethash id romacs-agent--submit-drafts))
              ((eq (car draft) 'queued)))
    (remhash id romacs-agent--submit-drafts)))

(defun romacs-agent--draft-edited (session item)
  "ITEM, waiting for SESSION, says what it says now: the draft it is, if
it is one, is that draft now (`romacs-agent-queue-edit'), so a retry of
its new text is answered again."
  (when-let* ((draft (gethash (romacs-agent-item-id item) romacs-agent--submit-drafts)))
    (setf (nth 2 draft) (romacs-agent--submit-digest
                         (romacs-agent-id session) (list :text (romacs-agent-item-text item)
                                                         :attachments (romacs-agent-item-images item))))))

(defun romacs-agent--contact-written (session item)
  "Replace SESSION's permission with that of the user ITEM just written.
An unconfirmed write clears the old permission without granting another."
  (remhash session romacs-agent--contacts)
  (let ((text (romacs-agent-item-text item))
        (draft (gethash (romacs-agent-item-id item) romacs-agent--submit-drafts))
        (case-fold-search nil))
    (save-match-data
      (when-let* (((eq (car draft) 'written))
                  ((equal (cadr draft) (romacs-agent-id session)))
                  ((not (romacs-agent-item-messages item)))
                  ((not (plist-get (romacs-agent-options session) :parent)))
                  ((string-match "^/contact \\([^ \t\n\r]+\\)[ \t\n\r]*\\'" text))
                  (id (match-string 1 text))
                  ((romacs-agent--uuid-p id))
                  ((not (equal id (romacs-agent-id session)))))
        (puthash session (cons (romacs-agent-item-id item) id) romacs-agent--contacts)))))

(defvar romacs-agent--admitting-item nil
  "The item its synchronous sender still owns on failure or quit.")

(defun romacs-agent--commit-admitting (parts)
  "Release `romacs-agent--admitting-item' once PARTS commit its delivery."
  (when (memq romacs-agent--admitting-item parts)
    (setq romacs-agent--admitting-item nil)))

(defvar romacs-agent--dispatch-connection nil
  "The attachment on which the dispatcher chose the message being prepared.")

(defvar romacs-agent--writing nil
  "The (SESSION . ITEMS) being written (`romacs-agent--write-queue-group').")

(defun romacs-agent--answer-gap (session record &optional replayed)
  "Keep SESSION's claims across a replay gap before RECORD.
For an acknowledgement, REPLAYED is the last sequence seen before it."
  (when-let* ((seq (and record (gethash "seq" record)))
              ((and (integerp seq) (> seq (or replayed (1+ (romacs-agent-seq session))))))
              (claims (plist-get (romacs-agent-driver-state session) :answered)))
    (romacs-agent--apply-driver-state session (list :answer-gap claims))))

(defun romacs-agent--settle-replayed-requests (session record)
  "Retire requests the host no longer holds for SESSION at acknowledgement RECORD."
  (when-let* ((record)
              ((eql (gethash "attention" record) 0))
              ((eql (gethash "asksBytes" record) 0))
              (local (romacs-agent--harness-get session :automatic-requests)))
    (dolist (id (hash-table-keys (romacs-agent-approvals session)))
      (romacs-agent--apply-record-event session (list :type 'approval-withdrawn :request-id id)))
    (let ((owed (plist-get (romacs-agent-driver-state session) :owed)))
      (romacs-agent--apply-driver-state session (list :owed (funcall local owed))))))

(defun romacs-agent--reset-after-replay (session record replayed)
  "Reset SESSION for a new attachment after sequence REPLAYED.
Preserve claims across any gap up to the acknowledgement RECORD."
  (romacs-agent--answer-gap session record replayed)
  (let* ((state (romacs-agent-driver-state session))
         (keep (cl-loop for id in (plist-get state :answer-gap)
                        when (and (gethash id (romacs-agent-approvals session)) (memq id (plist-get state :answered)))
                        collect id)))
    (romacs-agent--apply-driver-state
     session (cl-list* :answered keep :answer-gap keep (romacs-agent--harness-get session :reset-on-attach)))))

(defun romacs-agent--allow-tool-calls (session)
  "Answer every request SESSION's harness waits on that no user is asked
\(`romacs-agent--auto-answer-function'), when its records are the live
ones: what came while no editor was attached, or an answer lost with its
connection, is answered on catching up."
  (when (and romacs-agent--auto-answer-function (romacs-agent--live-p session))
    (cl-loop with connection = (romacs-agent-connection session)
             for id in (hash-table-keys (romacs-agent-approvals session))
             while (romacs-agent--same-attachment-p session connection)
             do (funcall romacs-agent--auto-answer-function session id))))

(defun romacs-agent--release-after-replay (session process)
  "Only PROCESS's own replay can release SESSION's observers and writes."
  (cl-flet ((ready () (romacs-agent--control-ready-p session process)))
    (romacs-agent--observe
     (lambda ()
       (run-hook-wrapped 'romacs-agent-caught-up-functions
                         (lambda (observer)
                           (if (ready) (progn (funcall observer session) nil) t)))))
    (when (ready) (romacs-agent--seen-caught-up session))
    (when (ready) (romacs-agent--allow-tool-calls session))
    (when (and (ready) romacs-agent--advance-function)
      (funcall romacs-agent--advance-function session 'attached))
    (when (and (ready) romacs-agent--settle-function (romacs-agent-pending-selection session))
      (funcall romacs-agent--settle-function session))))

(defvar romacs-agent--write-group nil
  "The dispatcher's reservation, retained even after a fast echo retires it.")

(defun romacs-agent--echoed-p ()
  "Whether the group being sent has already had its exact echo."
  (eq (nth 2 romacs-agent--write-group) 'echoed))

(defvar romacs-agent--unconfirmed (make-hash-table :test #'eq :weakness 'key)
  "Groups (PARTS CONNECTION REQUEST BRIEF TURN-OPEN ROUND), newest first.
REQUEST becomes nil on uncertain delivery or `echoed' on confirmation.
ROUND is when the session's round began before the group, and when the
group began one, or nil: (BEFORE . BEGAN).")

(defvar romacs-agent--recover-writes-function nil
  "Function of SESSION reconciling outstanding writes after replay.")

(defvar romacs-agent--input-echo-function nil
  "Function of SESSION and INPUT confirming a queue group's write.")

(defvar romacs-agent--attribution-warnings (make-hash-table :test #'eq :weakness 'key)
  "Sessions already told that the sender could not be recorded.")

(defun romacs-agent--warn-attribution (session)
  "Show one notice in SESSION after a send without its attribution."
  (unless (gethash session romacs-agent--attribution-warnings)
    (puthash session t romacs-agent--attribution-warnings)
    (romacs-agent--raise session '(:type status :text "Romacs could not record who sent your last message. \
It may show under another sender when you reopen the chat."))))

(defun romacs-agent--write-line (session connection line journal)
  "Reserve SESSION's JOURNAL group before sending LINE on CONNECTION.
Its echo may arrive before the send returns."
  (if (not (and journal (eq session (car romacs-agent--writing))
                (memq (cadr romacs-agent--writing) (romacs-agent-queue session))))
      (process-send-string connection line)
    (let ((group (list (cdr romacs-agent--writing) connection (gethash "romacsRequest" journal)
                       (and (gethash "romacsBrief" journal) (romacs-agent-brief session))
                       (plist-get (romacs-agent-driver-state session) :turn-open)
                       (list (romacs-agent-round-at session)))))
      (push group (gethash session romacs-agent--unconfirmed))
      (setq romacs-agent--write-group group))
    (condition-case err (process-send-string connection line)
      (error
       ;; A replacement can already have replayed the line.  Leave its
       ;; reserved group to replay instead of rolling back a failed send.
       (pcase (romacs-agent--write-error-action (romacs-agent--echoed-p)
                                                (eq connection (romacs-agent-connection session)))
         ('confirmed nil)
         ('raise (signal (car err) (cdr err)))
         ('interrupted 'interrupted))))))

(defun romacs-agent--written (unsure)
  "The items being written (`romacs-agent--writing') are: `written',
never sent or restored again, and so are the drafts they are
\(`romacs-agent--draft-written'), or, UNSURE, `unconfirmed' ones: their
line cut short as it went.  Only proof of non-delivery permits a retry."
  (let ((inhibit-quit t))
    (when (romacs-agent--echoed-p) (setq unsure nil))
    ;; Only a replacement ring can prove a cut request missing.
    (when-let* (unsure (group romacs-agent--write-group))
      (unless (and (process-get (cadr group) 'ring-host)
                   (not (eq (cadr group) (romacs-agent-connection (car romacs-agent--writing)))))
        (setf (nth 2 group) nil)))
    ;; Now, not when its observers run: they can wait past a thread's end.
    (when-let* ((began (romacs-agent-round-begin (car romacs-agent--writing) (cdr romacs-agent--writing)))
                (group romacs-agent--write-group))
      (setcdr (nth 5 group) began))
    (dolist (part (cdr romacs-agent--writing))
      (setf (romacs-agent-item-held part) 'written)
      (romacs-agent--draft-written (romacs-agent-item-id part))
      (when unsure (romacs-agent--draft-unsure (romacs-agent-item-id part)))
      (when (romacs-agent-item-user part)
        (romacs-agent--contact-written (car romacs-agent--writing) part)))))

(defun romacs-agent--sent (write &optional persistent)
  "Call WRITE, which sends a line (or starts a turn), and commit what is
written at the moment it returns, nothing quitting between
\(`romacs-agent--written').  For a PERSISTENT harness a quit before the
write reservation leaves the message queued.  A quit during the send or
a per-turn launch commits it unsure."
  (let ((inhibit-quit t))
    (romacs-agent--written
     (eq (condition-case err
             (let ((inhibit-quit nil)) (funcall write))
           (quit
            (when (or (not persistent) romacs-agent--write-group) (romacs-agent--written t))
            (signal (car err) (cdr err))))
         'interrupted))))

(provide 'romacs-agent-delivery)
;;; romacs-agent-delivery.el ends here
