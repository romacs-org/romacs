;;; romacs-agent-state.el --- Session event folding, state transitions and replay -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Hold and release observers, look up sessions, and fold journal records
;; into session state for live events and replay.

;;; Code:
(require 'cl-lib)
(require 'json)
(require 'romacs-mcp)
(require 'romacs-agent-core)
(require 'romacs-agent-drivers)
(require 'romacs-agent-providers)
(require 'romacs-agent-room)
(require 'romacs-agent-transport)
(require 'romacs-agent-ends)
(require 'romacs-agent-journal)
(require 'romacs-agent-checkpoint)
(require 'romacs-agent-status)
(require 'romacs-agent-index)
(require 'romacs-agent-relay)

(autoload 'romacs-agent-load-session "romacs-agent-fold")

(declare-function romacs-agent-skills-invalidate "romacs-agent-skills" (session))

;;; Upper-layer dispatch seams

(defvar romacs-agent--record-before-function nil
  "Function called with (SESSION RECORD) before folding RECORD in
`romacs-agent--record'.")

(defvar romacs-agent--advance-function nil
  "Drive a live SESSION after each record or with a second argument
`attached' when replay finishes.  Nil for standalone replay.")

(defvar romacs-agent--selection-ack-function nil
  "Function called with SESSION and a `selection-ack' record event.")

(defvar romacs-agent--auto-answer-function nil
  "Function called with (SESSION REQUEST-ID) to answer an unasked approval.")

(defvar romacs-agent--forget-ask-function nil
  "Function called with (SESSION REQUEST-ID) to forget a parent approval notice.")

(defvar romacs-agent--delivered-seq-function (lambda (_session) 0)
  "Function called with (SESSION) for the seq of its last end its parent got.")

(defvar romacs-agent-echo-functions nil
  "Functions called with (SESSION) after an echoed harness input record.")

;;; Held-observer release and change notifications

(defun romacs-agent--release-later ()
  "Set the hold's release timer (`romacs-agent--held'), unless it has one,
due or running (`romacs-agent--releasing'): one a hold, however many
admissions end in it.  One dropped unfired, as with `timer-list' bound
around it, is set again."
  (let ((timer (romacs-agent--hold-timer romacs-agent--held)))
    (unless (and timer (or (eq romacs-agent--releasing romacs-agent--held) (memq timer timer-list)))
      (setf (romacs-agent--hold-timer romacs-agent--held)
            (run-at-time 0 nil #'romacs-agent--release)))))

(defun romacs-agent--hand-out (held)
  "Call each callback HELD answers with its answer, oldest first, and
those answered meanwhile after them, each one's error or quit said, not
passed on.  Should a callback leave by a throw, the answers after it
stay held, before those that came meanwhile."
  (while (romacs-agent--hold-answers held)
    (let ((answers (reverse (romacs-agent--hold-answers held))))
      (setf (romacs-agent--hold-answers held) nil)
      (unwind-protect
          (while answers
            (let ((each (pop answers)))
              (romacs-agent--call-guarded "an answer" (car each) (cdr each))))
        (cl-callf nconc (romacs-agent--hold-answers held) (nreverse answers))))))

(defun romacs-agent--release ()
  "Let the hold go (`romacs-agent--held'), from its one timer, unless an
admission is under way (the outermost one's end sets it again).  First
every answer, in the order its admission ended, so an outer draft whose
line admits inner ones is answered after them (`romacs-agent--hand-out'):
a callback's throw, error or quit touches its own answer alone, and
should one leave by a throw, a timer goes on with the rest.  The hold
keeps its timer meanwhile, so what the callbacks set off waits behind
it.  After the last answer, the observers' calls are made, and each
session told it changed, in order (`romacs-agent--run-held')."
  (when-let* ((held romacs-agent--held))
    (let ((romacs-agent--releasing held) (done nil))
      (unwind-protect
          (when (zerop romacs-agent--admitting)
            (romacs-agent--hand-out held)
            (setq romacs-agent--held nil done t)
            (romacs-agent--run-held
             (append (reverse (romacs-agent--hold-observers held))
                     (mapcar (lambda (session) (lambda () (romacs-agent--changed session)))
                             (reverse (romacs-agent--hold-sessions held))))))
        (unless done
          (let ((inhibit-quit t))
            (setf (romacs-agent--hold-timer held) nil)
            (when (zerop romacs-agent--admitting) (romacs-agent--release-later))))))))

(defun romacs-agent--changed (session)
  "Tell SESSION's views its state changed where no harness event says so
\(a turn launched, a selection armed or in effect, its options set, its
connection gone, its last turn seen): a `changed' event, as settling is
a `settled' one, so every view follows one stream of events.  Whatever
writes a field a view shows outside `romacs-agent--raise' calls this
after the write.  While drafts are admitted and answered, it is said
once, after their answers (`romacs-agent--held'); its summary is stale
at once."
  (romacs-agent--summary-stale (romacs-agent-id session))
  (if romacs-agent--held
      (cl-pushnew session (romacs-agent--hold-sessions romacs-agent--held))
    (romacs-agent--raise session (list :type 'changed))))

;;; Session lookup, options and state queries

(defun romacs-agent--recorded-dir (id)
  "Return the existing session directory for ID, or nil."
  (and (stringp id) (string-match-p "\\`[0-9a-f]\\{8\\}-[^/]*\\'" id)
       (let ((dir (expand-file-name id (romacs-agent--state-root))))
         (and (file-directory-p dir) dir))))

(defun romacs-agent-get (id &optional row-only)
  "Return the session named by ID, or nil if none is recorded.
For an unloaded session, restore its records and attach if possible.
With ROW-ONLY, read just its index row instead."
  (cond ((gethash id romacs-agent--sessions))
        (row-only (romacs-agent-index-session id))
        ((or (featurep 'romacs-agent-fold) (romacs-agent--recorded-dir id))
         (romacs-agent-load-session id))))

(defun romacs-agent--reparent (session parent wake)
  "Make session id PARENT SESSION's parent, its ends waking it by WAKE:
in memory and the lookup tables before saving the options.
The old parent's client request id goes."
  (romacs-agent--unindex session)
  (romacs-agent--take-options
   session (append (list :parent parent :wake wake)
                   (romacs-agent--without (romacs-agent-options session) '(:parent :wake :request))))
  (romacs-agent--index session)
  (romacs-agent--save-options session))

(defun romacs-agent-requested (parent request)
  "The session PARENT started with client request id REQUEST, or nil;
loaded if a start left it a row."
  (let* ((key (cons parent request))
         (disk (unless (gethash key romacs-agent--requests)
                 (run-hook-with-args-until-success 'romacs-agent-requested-functions parent request))))
    ;; Another turn may have started this request while the disk lookup parked.
    (when-let* ((id (or (gethash key romacs-agent--requests) disk)))
      (romacs-agent-get id))))

(defun romacs-agent--take-options (session options)
  "Apply OPTIONS to SESSION in memory without waiting."
  (setf (romacs-agent-options session) options)
  (unless (plist-get options :plan) (setf (romacs-agent-plan-offer session) nil)))

(defun romacs-agent--save-options (session)
  "Save SESSION's current options and announce the change."
  ;; The write can wait while the harness refuses the mode: save until current.
  (let ((saved 'none))
    (while (not (eq saved (setq saved (romacs-agent-options session))))
      (romacs-agent--manifest-put session "options" (romacs-agent--options-object saved))))
  (romacs-agent--changed session))

(defun romacs-agent--set-options (session options)
  "Make OPTIONS SESSION's, in its manifest too."
  (romacs-agent--take-options session options)
  (romacs-agent--save-options session))

(defun romacs-agent--mode-seen (session mode)
  "SESSION's harness says it is in permission MODE.  Live only (on a
replay the options are already the last word): gone into plan mode of
its own, the session is in plan mode; in plan mode, the mode to go back
to is first known."
  (let ((before (romacs-agent-permission-mode session)) (options (romacs-agent-options session)))
    (setf (romacs-agent-permission-mode session) mode)
    (when (romacs-agent--live-p session)
      (cond ((and (equal mode "plan") (not (plist-get options :plan)))
             (romacs-agent--set-options
              session (append (list :plan t) (and before (not (equal before "plan")) (list :plan-from before)) options)))
            ((and (plist-get options :plan) (not (plist-get options :plan-from)) mode (not (equal mode "plan")))
             (romacs-agent--set-options session (append (list :plan-from mode) options)))))))

(defun romacs-agent-doing (session)
  "What SESSION does now, from its own facts: `waiting' while it says so
or a live request of it is its user's to answer
\(`romacs-agent--user-answers-p'), `working' while it starts or runs a
turn (unless parked waiting on background workers), `failed' when idle
after a turn that failed (until the next), else `idle'.  A chat's
separator says it (`romacs-agent-log--doing')."
  (let ((state (romacs-agent-state session)))
    (cond ((or (eq state 'waiting-approval)
               (cl-loop for id being the hash-keys of (romacs-agent-approvals session)
                        thereis (romacs-agent--user-answers-p session id)))
           'waiting)
          ((and (memq state '(starting running)) (not (romacs-agent--background-waiting-p session))) 'working)
          ((and (eq state 'idle) (romacs-agent-failed session)) 'failed)
          (t 'idle))))

;;; Event application

(defun romacs-agent--apply-input-event (session event)
  "Apply input EVENT to SESSION before telling its observers."
  (let* ((state (romacs-agent-driver-state session))
         (transition (romacs-agent--input-transition event (romacs-agent-input-seq session)
                                                    (romacs-agent-done-seq session) state
                                                    (romacs-agent--idle-compact-prompt session)
                                                    (romacs-agent-answering session)))
         (compacting (plist-get transition :compact-turn))
         (own (plist-get event :own)))
    (unless (eq compacting :absent)
      (setf (romacs-agent-driver-state session) (plist-put state :compact-turn compacting)))
    (when-let* ((messages (plist-get event :messages)))
      (romacs-agent--received session messages (plist-get transition :seq)))
    (when (plist-get transition :begins)
      (setf (romacs-agent-answering session) (plist-get transition :answering)
            (romacs-agent-own-turn session) own))
    (setf (romacs-agent-state session) 'running
          (romacs-agent-activity session) nil
          (romacs-agent-turn-start session) (plist-get event :time)
          (romacs-agent-input-seq session) (plist-get transition :seq))
    (unless own
      (setf (romacs-agent-brief session) nil (romacs-agent-plan-offer session) nil)
      (when (eq (romacs-agent-title-auto session) t)
        (romacs-agent--title-from session (plist-get event :text))))))

(defun romacs-agent--apply-completed-turn (session completed &optional told)
  "Apply COMPLETED to SESSION and keep its outcome for its parent, TOLD
when its parent has it already."
  (let ((seq (plist-get completed :seq)))
    (setf (romacs-agent-state session) 'idle
          (romacs-agent-activity session) nil
          (romacs-agent-reply session) (plist-get completed :reply)
          (romacs-agent-failed session) (plist-get completed :failed)
          (romacs-agent-limited session) (plist-get completed :limited)
          (romacs-agent-turns session) (plist-get completed :turns)
          (romacs-agent-done-seq session) seq
          (romacs-agent-completed-seq session) seq
          (romacs-agent-interrupted session) nil
          (romacs-agent-context-window session) (plist-get completed :context-window)
          (romacs-agent-cost session) (plist-get completed :cost))
    (romacs-agent--note-end session told)))

(defun romacs-agent--cut-end-told-p (session event)
  "Whether EVENT is a resumed harness ending the turn SESSION's last run was
cut in, that run's end told already: known here, or, by an editor before
this one, given to its parent."
  (and (plist-get event :interrupted) (romacs-agent-interrupted session)
       ;; A stopped ring has only its opening record to name the end.
       (>= (max (romacs-agent-done-seq session)
                (if (romacs-agent--live-p session) (funcall romacs-agent--delivered-seq-function session) 0))
           (max 1 (or (romacs-agent-input-seq session) 0)))))

(defun romacs-agent--complete-turn (session event)
  "Finish SESSION's turn from EVENT, then schedule any waiting work."
  (let* ((provider (romacs-agent-provider session))
         (room (and (plist-get event :limit) (not (romacs-agent--replay-copy-p session))
                    (romacs-agent-room-of provider)))
         (before (list :turns (romacs-agent-turns session) :provider provider :model (romacs-agent-model session)
                       :context-window (romacs-agent-context-window session)
                       :cost (romacs-agent-cost session) :limited (romacs-agent-limited session)
                       :attempt-provider (romacs-agent--attempt-provider session))))
    (romacs-agent--apply-driver-state session (if (plist-get event :keep-asks) '(:turn-open nil)
                                                '(:asks nil :questions nil :turn-open nil)))
    (romacs-agent--apply-completed-turn session (romacs-agent--completed-turn before event room)
                                        (romacs-agent--cut-end-told-p session event))
    ;; Seen live only: a replay's, a copy's or a worker's fold says nothing now.
    (when (romacs-agent--live-p session)
      (romacs-agent--sign-in-seen session event)))
  ;; In a persistent harness the selection applies before the queued message.
  (when (and romacs-agent--settle-function
             (or (romacs-agent-queue session) (romacs-agent-pending-selection session))
             (not (romacs-agent--per-turn-p session))
             (process-live-p (romacs-agent-connection session)))
    (run-at-time 0 nil romacs-agent--settle-function session)))

(defun romacs-agent--sign-in-seen (session event)
  "A live turn end (EVENT) says whether the instance SESSION's run was
launched on (`romacs-agent--attempt-provider') takes the login it was
launched with (`romacs-agent--attempt-stamp'; an unknown one says
nothing): refused, it is kept so (`romacs-agent-sign-in-refuse'); gone
through, a refusal of that login is kept no more
\(`romacs-agent-sign-in-holds')."
  (let ((provider (romacs-agent--attempt-provider session)) (stamp (romacs-agent--attempt-stamp session)))
    (when stamp
      (cond ((eq (plist-get event :failure) 'authentication)
             (romacs-agent-sign-in-refuse provider stamp (or (plist-get event :reason) (plist-get event :text))))
            ((not (plist-get event :error))
             (romacs-agent-sign-in-holds provider stamp))))))

(defun romacs-agent--apply-session-event (session event)
  "Apply the harness identity and permission mode in EVENT to SESSION."
  (let ((native (plist-get event :harness-session))
        (before (romacs-agent-harness-session session))
        (driver (romacs-agent-driver-state session))
        (opens (plist-get event :turn-open)))
    (setf (romacs-agent-model session) (or (plist-get event :model) (romacs-agent-model session))
          (romacs-agent-harness-session session) native)
    ;; Claude can send init before the first prompt.  A resumed interrupted
    ;; turn already has work even when this run has received no prompt.
    (when (or (not opens)
              (plist-get driver :spoken) (plist-get driver :worked)
              (romacs-agent-interrupted session))
      (setf (romacs-agent-state session) 'running)
      (when opens (romacs-agent--apply-driver-state session '(:turn-open t))))
    (when (and native (not (equal native before)))
      ;; Replayed, its segments are kept now and its manifest once caught up.
      (if (romacs-agent--manifest-later session)
          (romacs-agent--note-segment session native)
        (romacs-agent--keep-harness-session session))))
  (when-let* ((mode (plist-get event :permission-mode)))
    (romacs-agent--mode-seen session mode)))

(defun romacs-agent--keep-harness-session (session)
  "Write SESSION's harness conversation and segments to its manifest; a
failed write is said, not signalled.  Non-nil unless it failed."
  (condition-case err
      (progn (when-let* ((native (romacs-agent-harness-session session)))
               (romacs-agent--put-harness-session session native))
             t)
    (file-error (message "Could not keep the harness session for %s: %s"
                         (romacs-agent-id session) (error-message-string err))
                nil)))

(defvar romacs-agent--manifest-owed (make-hash-table :test #'eq :weakness 'key)
  "The sessions whose replay put off a manifest write
\(`romacs-agent--manifest-later').")

(defun romacs-agent--manifest-later (session)
  "Whether SESSION replays (`romacs-agent--replaying-p'): its manifest is
then written once, as it is when its replay ends
\(`romacs-agent--manifest-caught-up'), not a record at a time."
  (when (romacs-agent--replaying-p session)
    (puthash session t romacs-agent--manifest-owed)))

(defun romacs-agent--manifest-caught-up (session)
  "Write what SESSION's replay put off of its manifest, its harness
conversation, segments and title as the replay left them; each field
only when it changed (`romacs-agent--manifest-put').  A failed write is
said, and owed still: written at its next catching up."
  (when (gethash session romacs-agent--manifest-owed)
    (let* ((connection (romacs-agent-connection session))
           (kept (romacs-agent--keep-harness-session session))
           (titled (and (romacs-agent--same-attachment-p session connection)
                        (condition-case err (progn (romacs-agent--update-manifest session) t)
                          (file-error (message "Could not update the manifest for %s: %s"
                                               (romacs-agent-id session) (error-message-string err))
                                      nil)))))
      (when (and kept titled (romacs-agent--same-attachment-p session connection))
        (remhash session romacs-agent--manifest-owed)))))

(add-hook 'romacs-agent-caught-up-functions #'romacs-agent--manifest-caught-up)
(add-hook 'romacs-agent-replay-aborted-functions #'romacs-agent--manifest-caught-up)

(defun romacs-agent--selection (session)
  "SESSION's model, effort and instance now, as a plist."
  (let ((options (romacs-agent-options session)))
    (list :model (plist-get options :model) :effort (plist-get options :effort)
          :provider (romacs-agent-provider session))))

(defun romacs-agent--cancel-select (session)
  "Cancel any pending selection timeout timer for SESSION."
  (when-let* ((timer (plist-get (romacs-agent-pending-selection session) :timer)))
    (cancel-timer timer)))

(defun romacs-agent--apply-selection-event (session event)
  "Apply the selection in EVENT to SESSION: another account leaves its limit."
  (let* ((before (plist-get event :from))
         (after (plist-get event :to))
         (model (plist-get after :model)))
    (unless (equal model (plist-get before :model))
      (setf (romacs-agent-context-window session) nil)
      (when (plist-get (romacs-agent-driver-state session) :window)
        (romacs-agent--apply-driver-state session '(:window nil))))
    (unless (equal (plist-get after :provider) (plist-get before :provider))
      (setf (romacs-agent-limited session) nil))
    (when model (setf (romacs-agent-model session) model))))

(defun romacs-agent--run-attempt (_session event)
  "What the run EVENT starts knows of its attempt's sign-in: its note's
instance and credentials stamp (`romacs-agent--run-note'), else nothing."
  (when-let* ((credentials (plist-get event :credentials))
              ((stringp credentials))
              (time (romacs-agent--time-of-text (plist-get event :stamp))))
    (list :credentials-stamp (cons credentials time) :credentials-provider (plist-get event :provider))))

(defun romacs-agent--clear-approvals (session)
  "Forget and clear SESSION's pending approvals, asks and questions."
  (when romacs-agent--forget-ask-function
    (maphash (lambda (id _) (funcall romacs-agent--forget-ask-function session id))
             (romacs-agent-approvals session)))
  (clrhash (romacs-agent-approvals session))
  (romacs-agent--apply-driver-state session '(:asks nil :questions nil :turn-open nil)))

(defun romacs-agent--apply-run-event (session event)
  "Start SESSION's run from EVENT on the currently defined driver: its
harness's, the one EVENT names when it does (`romacs-agent-switch-harness').
Approvals belong to one run, even on a turn the harness started itself.
A new run can be the first evidence that the earlier supervisor died."
  (when (or (plist-get event :resume-turn) (romacs-agent--run-cut-p session))
    (setf (romacs-agent-interrupted session) t))
  (romacs-agent--clear-approvals session)
  (when (eq (romacs-agent-state session) 'waiting-approval)
    (setf (romacs-agent-state session) 'starting))
  (when-let* ((harness (plist-get event :harness))) (setf (romacs-agent-harness session) harness))
  (setf (romacs-agent-driver session) nil
        (romacs-agent-renewing session) nil
        (romacs-agent-driver-state session)
        (apply #'romacs-agent--driver-anew session :run (plist-get event :seq)
               (append (and (plist-get event :for-message) '(:for-message t)) (romacs-agent--run-attempt session event)))
        (romacs-agent-permission-mode session) nil
        (romacs-agent-startup-pending session) nil))

(defun romacs-agent--ask-says (event)
  "What EVENT, a request, asks in a line, as (TOOL . TEXT): the call it
wants to make, by what it acts on; TOOL nil for a question or a plan."
  (let ((input (plist-get event :input)) (questions (plist-get event :questions)))
    (cond (questions (cons nil (car (split-string (or (caar questions) "") "\n" t))))
          ((plist-get event :plan) (cons nil nil))
          (t (cons (plist-get event :tool)
                   (when-let* (((hash-table-p input))
                               (text (cl-loop for key in '("command" "file_path" "path" "url" "query" "description")
                                              for value = (gethash key input)
                                              when (and (stringp value) (not (string-blank-p value))) return value)))
                     (car (split-string text "\n" t))))))))

(defun romacs-agent--apply-approval-event (session event)
  "Register what the user must answer in EVENT or arrange the policy reply."
  (let ((id (plist-get event :request-id)))
    (if (romacs-agent--auto-answer-p session event)
        (when (and romacs-agent--auto-answer-function (romacs-agent--live-p session))
          (run-at-time 0 nil romacs-agent--auto-answer-function session id))
      (romacs-agent--set-asks session (cons id (romacs-agent-asks session)))
      (romacs-agent--apply-driver-state session (list :ask-says (cons id (romacs-agent--ask-says event))))
      (when (plist-get event :questions)
        (romacs-agent--set-questions session (cons id (romacs-agent-questions session))))
      (setf (romacs-agent-state session) 'waiting-approval))))

(defun romacs-agent--apply-answered-event (session id)
  "Remove request ID from SESSION's pending user answers."
  (let ((remaining (remove id (romacs-agent-asks session))))
    (romacs-agent--set-asks session remaining)
    (romacs-agent--set-questions session (remove id (romacs-agent-questions session)))
    (when (eq (romacs-agent-state session) 'waiting-approval)
      (setf (romacs-agent-state session)
            (romacs-agent--attached-state remaining (romacs-agent-input-seq session) (romacs-agent-completed-seq session)
                                          (plist-get (romacs-agent-driver-state session) :turn-open))))))

(defun romacs-agent--finish-selection-resume (session)
  "Clear SESSION's wait for the replacement host, leaving later selections alone."
  (when (eq (plist-get (romacs-agent-pending-selection session) :state) 'resuming)
    (setf (romacs-agent-pending-selection session) nil)
    t))

(defun romacs-agent--apply-unstarted-event (session event)
  "Record the failure to launch SESSION from EVENT."
  (romacs-agent--finish-selection-resume session)
  (let ((new (romacs-agent--take-launch-end session event)))
    (setf (romacs-agent-state session) 'unstarted (romacs-agent-failed session) t
          (romacs-agent-reply session) (plist-get event :text))
    (when new (romacs-agent--note-end session))))

(defun romacs-agent--apply-exit-event (session event)
  "End SESSION's run from EVENT and keep any failed turn for its parent."
  (let ((transition (romacs-agent--exit-transition session event))
        (open (romacs-agent--unfinished-run-p session)))
    (setf (romacs-agent-interrupted session) (plist-get transition :interrupted)
          (romacs-agent-driver-state session) (romacs-agent--driver-anew session)
          (romacs-agent-startup-pending session) nil)
    (romacs-agent--clear-approvals session)
    (when-let* ((failure (plist-get transition :failure))
                ((or (not (plist-get (romacs-agent-options session) :parent))
                     (and (not (romacs-agent-cancelled session))
                          (not (romacs-agent-renewing session))
                          (not (eq (plist-get (romacs-agent-pending-selection session) :state) 'restarting))
                          (romacs-agent--work-turn-p (romacs-agent-own-turn session))
                          open))))
      (setf (romacs-agent-failed session) t
            (romacs-agent-reply session) (if (plist-get event :stopped) (plist-get event :status) failure)
            (romacs-agent-done-seq session) (plist-get transition :seq))
      (romacs-agent--note-end session)))
  (setf (romacs-agent-state session) (romacs-agent--ended-state session)))

(defun romacs-agent--apply-mode-refused (session event)
  "Clear a refused plan or permission mode from SESSION's options when live."
  (when (romacs-agent--live-p session)
    (let ((options (romacs-agent-options session)))
      (pcase (plist-get event :type)
        ('plan-refused (romacs-agent--set-options session (romacs-agent--without options '(:plan :plan-from))))
        ('mode-refused
         (let ((refused (plist-get event :mode)))
           (when (or (null refused) (equal (plist-get options :mode) refused))
             (romacs-agent--set-options session (romacs-agent--without options '(:mode))))))))))

(defun romacs-agent--apply-renewed-event (session event)
  "Apply a `renewed' EVENT to SESSION and discard the old turn."
  (when (or (romacs-agent-interrupted session) (romacs-agent--run-cut-p session))
    (romacs-agent--apply-driver-state session '(:turn-open nil))
    (setf (romacs-agent-input-seq session) nil (romacs-agent-interrupted session) nil))
  (setf (romacs-agent-harness-session session) (plist-get event :to)
        ;; A cleared conversation has no brief to carry.
        (romacs-agent-brief session) (let ((brief (plist-get event :brief)))
                                       (and (stringp brief) (not (string-empty-p brief)) brief))
        (romacs-agent-renewing session) (or (plist-get event :seq) t)))

(defun romacs-agent--apply-event (session event)
  "Apply a public EVENT to SESSION."
  (when (memq (plist-get event :type) '(checkpoint maintenance handshake done input exit run settled rolled-back))
    (romacs-agent-checkpoint-fold session event))
  (when (and (memq (plist-get event :type) '(compacted done error exit))
             (plist-get (romacs-agent-driver-state session) :compaction))
    (romacs-agent--apply-driver-state session '(:compaction nil)))
  (pcase (plist-get event :type)
    ('session (romacs-agent--apply-session-event session event))
    ('usage (setf (romacs-agent-context-used session) (plist-get event :context-used)))
    ('incoming (setf (romacs-agent-incoming session)
                     (list :text (plist-get event :text) :prompt (plist-get event :prompt)
                           :messages (plist-get event :messages))))
    ('cache (romacs-agent--apply-driver-state
             session (list :cache-expires
                           (and (plist-get event :ttl) (plist-get event :time)
                                (+ (plist-get event :time) (plist-get event :ttl))))))
    ('renewed (romacs-agent--apply-renewed-event session event))
    ('forked (setf (romacs-agent-options session)
                   (plist-put (copy-sequence (romacs-agent-options session))
                              :forked (list (plist-get event :from) (plist-get event :seq-from)))))
    ('selection (romacs-agent--apply-selection-event session event))
    ('run (romacs-agent--apply-run-event session event))
    ('handshake (romacs-agent--apply-handshake session (plist-get event :state)))
    ('input (romacs-agent--apply-input-event session event))
    ;; A plan offered to proceed with is a fact of the session, kept with
    ;; it: a replayed one counts, as a restart brings it back.
    ('plan (when (and (plist-get event :proceed) (plist-get (romacs-agent-options session) :plan))
             (setf (romacs-agent-plan-offer session) (plist-get event :seq))))
    ('plan-switch (unless (plist-get event :on) (setf (romacs-agent-plan-offer session) nil)))
    ;; A rollback takes the offered plan back with its turns.
    ('rolled-back (setf (romacs-agent-plan-offer session) nil))
    ('approval (romacs-agent--apply-approval-event session event))
    ('mode (romacs-agent--mode-seen session (plist-get event :permission-mode)))
    ('title (romacs-agent--apply-title-event session event))
    ('tool (when (and (eq (plist-get event :state) 'started) (not (plist-get event :parent)))
             (setf (romacs-agent-activity session) (plist-get event :name))))
    ((or 'plan-refused 'mode-refused) (romacs-agent--apply-mode-refused session event))
    ('answered (romacs-agent--apply-answered-event session (plist-get event :request-id)))
    ('rate-limit (when (romacs-agent-caught-up session) (romacs-agent--note-room session event)))
    ('done (romacs-agent--complete-turn session event))
    ('unstarted (romacs-agent--apply-unstarted-event session event))
    ('exit (romacs-agent--apply-exit-event session event))))

(defun romacs-agent--expire-contact (session event)
  "Forget SESSION's contact when EVENT changes its role or starts other work.
A missed steer retried by the driver has no new queue request."
  (when (pcase (plist-get event :type)
          ('input (and (plist-get event :request)
                       (not (plist-get event :steer))
                       (not (equal (plist-get event :queued) (car (gethash session romacs-agent--contacts))))))
          ('settled (romacs-agent-settled-p session))
          ((or 'exit 'unstarted 'renewed 'reparented 'rolled-back) t))
    (remhash session romacs-agent--contacts)))

(defvar romacs-agent--journal-replay nil
  "Session reading missing records off disk, even after an earlier attach.")

(defvar romacs-agent--deferred-state nil
  "While delivering a held event, its (EVENT KEY LIVE) at the time raised.")

(defun romacs-agent--event-live-p (session event)
  "Whether SESSION raised EVENT outside journal and supervisor replay."
  (if (eq event (car romacs-agent--deferred-state))
      (nth 2 romacs-agent--deferred-state)
    (and (not (eq session romacs-agent--journal-replay))
         (or (romacs-agent-caught-up session)
             (and (eq (plist-get event :type) 'unstarted) (not (romacs-agent--replaying-p session)))))))

(defun romacs-agent--transition-key (session)
  "Distinguish a retry showing the previous unseen failure from a new failure."
  (let ((key (romacs-agent-ui--state-key session)))
    (if (and (eq key 'failed) (memq (romacs-agent-state session) '(starting running)))
        'retrying
      key)))

(defun romacs-agent--event-state-key (session event)
  "Return SESSION's transition key at EVENT, or its current one for nil."
  (if (and event (eq event (car romacs-agent--deferred-state)))
      (cadr romacs-agent--deferred-state)
    (romacs-agent--transition-key session)))

(defun romacs-agent--hold-event (session event)
  "Preserve SESSION's transition through EVENT until admission releases it."
  (let ((state (list event (romacs-agent--transition-key session) (romacs-agent--event-live-p session event))))
    (romacs-agent--observe
     (lambda ()
       (let ((romacs-agent--deferred-state state))
         (romacs-agent--run-hook 'romacs-agent-event-functions session event))))))

(defun romacs-agent--raise (session event)
  "Apply EVENT to SESSION's state and give it to the event functions.
A usage report is no activity of SESSION's: a session asked its
account's usage while idle stays as idle (its reaper, its place on the
board).  SESSION's summary is made again when next read, except after a
stream's increment (`romacs-agent--increments'), which only retimes it."
  (when-let* ((time (plist-get event :time))
              ((not (eq (plist-get event :type) 'rate-limit))))
    (setf (romacs-agent-last-time session) time))
  ;; A held observer can run after a new prompt has already been written.
  (when (memq (plist-get event :type) '(run exit unstarted))
    (setq event (cons :request-cutoff (cons (romacs-agent-requests session) event))))
  (romacs-agent--expire-contact session event)
  (romacs-agent--apply-event session event)
  (if (memq (plist-get event :type) romacs-agent--increments)
      (romacs-agent-summary--retime session)
    (romacs-agent--summary-stale (romacs-agent-id session)))
  (if (and romacs-agent--held (not (memq (plist-get event :type) romacs-agent--increments)))
      (romacs-agent--hold-event session event)
    (romacs-agent--run-hook 'romacs-agent-event-functions session event)))

(setq romacs-agent--stop-event-function #'romacs-agent--raise)

(defun romacs-agent--title-from (session text)
  "Name SESSION, whose title was generated, after its first prompt TEXT."
  (let ((line (romacs-agent--task-line text)))
    (unless (string-empty-p line)
      (setf (romacs-agent-title session) (truncate-string-to-width line 60 nil nil t)
            (romacs-agent-title-auto session) 'prompt)
      (unless (romacs-agent--manifest-later session) (romacs-agent--update-manifest session)))))

(defun romacs-agent--apply-title-event (session event)
  "Apply a harness-supplied title in EVENT when SESSION's title is automatic."
  (when (romacs-agent-title-auto session)
    (let* ((raw (plist-get event :title))
           (line (and (stringp raw) (romacs-agent--task-line raw))))
      (when (and line (not (string-empty-p line)))
        (let ((title (truncate-string-to-width line 60 nil nil t)))
          (unless (and (equal title (romacs-agent-title session))
                       (eq (romacs-agent-title-auto session) 'harness))
            (setf (romacs-agent-title session) title
                  (romacs-agent-title-auto session) 'harness)
            (unless (romacs-agent--manifest-later session) (romacs-agent--update-manifest session))))))))

(defun romacs-agent-mark-seen (session)
  "SESSION's last turn end has been shown, in its manifest too."
  (unless (eql (romacs-agent-seen-seq session) (romacs-agent-done-seq session))
    (setf (romacs-agent-seen-seq session) (romacs-agent-done-seq session))
    (romacs-agent--manifest-put session "seenSeq" (romacs-agent-seen-seq session))
    (romacs-agent--changed session)))

(defun romacs-agent--seen-caught-up (session)
  "SESSION was recorded before its turn ends were kept as seen: what it
caught up with counts as seen, not news."
  (unless (romacs-agent-seen-seq session) (romacs-agent-mark-seen session)))

;;; Journal record folding and replay

(defun romacs-agent--update-inventory (session event)
  "Apply a discovery notification from SESSION's harness."
  (pcase (plist-get event :type)
    ('skills-changed
     (when (fboundp 'romacs-agent-skills-invalidate) (romacs-agent-skills-invalidate session)))
    ('model-inventory
     (when (romacs-agent--live-p session)
       (romacs-agent--keep-models (romacs-agent--instance (romacs-agent-provider session)
                                                         (romacs-agent-harness session))
                                  (plist-get event :models))))))

(defun romacs-agent--apply-record-event (session event &optional next)
  "Apply EVENT's bookkeeping and return its public event, if any.
SESSION owns the bookkeeping.  NEXT names the parent of a streamed delta."
  (pcase (plist-get event :type)
    ('record-state (romacs-agent--apply-record-state session (plist-get event :state) (plist-get next :parent)) nil)
    ('stopped (romacs-agent--stop-note session (plist-get event :turn)))
    ('record-status (list :type 'status :text (romacs-agent--format-record-status event)))
    ('cwd (romacs-agent--apply-cwd-event session event))
    ('selection-ack
     (when romacs-agent--selection-ack-function
       (funcall romacs-agent--selection-ack-function session event))
     nil)
    ((or 'skills-changed 'model-inventory)
     (romacs-agent--update-inventory session event)
     nil)
    ('approval
     (if-let* ((wire (plist-get event :approval-wire)))
         (progn
           (puthash (plist-get event :request-id) wire (romacs-agent-approvals session))
           (romacs-agent--without event '(:approval-wire)))
       event))
    ((or 'approval-withdrawn 'answered)
     (let ((id (plist-get event :request-id)) (silent (eq (plist-get event :type) 'approval-withdrawn))
           (claims (plist-get (romacs-agent-driver-state session) :answered)))
       (remhash id (romacs-agent-approvals session))
       (when (or silent (eq (plist-get event :how) 'harness))
         (romacs-agent--apply-driver-state session (list :answered (remove id claims))))
       (if (not silent) event
         (romacs-agent--apply-answered-event session id)
         (when romacs-agent--forget-ask-function (funcall romacs-agent--forget-ask-function session id))
         nil)))
    ('tool
     (when (eq (plist-get event :state) 'started)
       (puthash (plist-get event :id) (or (plist-get event :parent) t) (romacs-agent-tools session)))
     event)
    ((or 'done 'exit)
     (romacs-agent--retire-parser-ids session (eq (plist-get event :type) 'exit))
     event)
    (_ event)))

(defun romacs-agent--apply-record-events (session events)
  "Apply EVENTS' bookkeeping before notifying SESSION's observers.
Return the public events in their original order."
  (cl-loop for (event . rest) on events
           for public = (romacs-agent--apply-record-event session event (car rest))
           when public collect public))

(defun romacs-agent--deliver-record-events (session events seq time)
  "Deliver EVENTS in order, annotated with record SEQ and TIME."
  (cl-loop for (event . rest) on events
           do (romacs-agent--raise session (append event (list :seq seq :last (null rest) :time time)))))

(defun romacs-agent--record-from-disk (session record)
  "Fold RECORD from disk into SESSION without announcing old activity."
  (let ((romacs-agent--journal-replay session))
    (romacs-agent--record session record)))

(defun romacs-agent--fold-unseen (session)
  "Fold SESSION's journal past the last record seen here.
A note the host wrote before exiting is applied and acknowledged once."
  (romacs-agent--read-on-from-seen session)
  (romacs-agent--read-journal session (lambda (record) (romacs-agent--record-from-disk session record))
                              (romacs-agent-journal-start session)))

(defun romacs-agent--record (session record)
  "Apply one journal RECORD of SESSION.
The original session acknowledges held notes during catch-up."
  (when romacs-agent--record-before-function
    (funcall romacs-agent--record-before-function session record))
  (let ((seq (gethash "seq" record)))
    (when (and (integerp seq) (gethash session romacs-agent--unplaced))
      (romacs-agent--place session (romacs-agent--harness-at session seq)))
    (when (and (integerp seq) (> seq (romacs-agent-seq session)))
      ;; Turns counted with no record folded may be among those to come: count again when asked.
      (when (and (zerop (romacs-agent-seq session)) (> (romacs-agent-turns session) 0))
        (romacs-agent--turns-counted session 0)
        (puthash session 0 romacs-agent--turns-partial))
      (setf (romacs-agent-seq session) seq)
      (let ((cursor (romacs-agent--record-cursor record))
            (input (gethash "in" record :absent)))
        (when cursor
          (romacs-agent--apply-driver-state session cursor))
        (unless (eq input :absent)
          (romacs-agent--record-echo session input))
        (let* ((decoded (romacs-agent--record-events session record input))
               (events (romacs-agent--apply-record-events session decoded))
               (time (gethash "t" record)))
          ;; Its bookkeeping (a request withdrawn) raises no event.
          (unless (romacs-agent--increments-only-p record cursor decoded)
            (romacs-agent--summary-stale (romacs-agent-id session)))
          (romacs-agent--deliver-record-events session events seq time)
          (when (romacs-agent-caught-up session)
            (when romacs-agent--advance-function
              (funcall romacs-agent--advance-function session))
            (unless (eq input :absent)
              (romacs-agent--run-hook 'romacs-agent-echo-functions session))))))))

(defun romacs-agent-replay-copy (session from &optional harness)
  "A copy of SESSION to replay its records from place FROM into
\(`romacs-agent--scratch'), its harness's run as it was at FROM: the
seq of the last run note before it in the store, else the live
session's.  HARNESS, when given, is the one its first record ran under,
not looked for in its records (`romacs-agent--harness-at').  Every
reader of a session's history replays into one."
  (let ((scratch (romacs-agent--scratch session)))
    (when harness (romacs-agent--place scratch harness))
    (setf (romacs-agent-driver-state scratch)
          (list :run (or (and from (romacs-agent-events-p session) (romacs-agent-events-note-seq session "run" from))
                         (plist-get (romacs-agent-driver-state session) :run))))
    scratch))

(defun romacs-agent-replay-record (copy record)
  "Fold RECORD into COPY (`romacs-agent-replay-copy'), as a view's replay
does: nothing of the live session's is written (its manifest), nor, as
for any copy, let go (`romacs-agent--held-echoed')."
  (unless (romacs-agent--replay-copy-p copy)
    (error "Replay requires a copy of the session"))
  (romacs-agent--record copy record))

(defconst romacs-agent--events-page 2000
  "The seqs of SQLite's records `romacs-agent-events' reads at a time: each
page a short read, so a long replay holds no snapshot of the store.")

(defun romacs-agent-events (session &optional end from)
  "SESSION's journal as the events it raised, in order, replayed on a
copy (`romacs-agent--scratch'): SESSION is left as it is.  From place
FROM to place END (`romacs-agent--journal-end'), each when given.
Records in SQLite are read a page of seqs at a time
\(`romacs-agent--events-page')."
  (let* ((scratch (romacs-agent--scratch session)) (events nil)
         (romacs-agent-event-functions (list (lambda (_ event) (push event events))))
         (fold (lambda (record) (romacs-agent--record scratch record))))
    (if (not (romacs-agent-events-p session))
        (romacs-agent--read-journal session fold from end)
      ;; Its journal's records past them read at once.
      (let ((end (or end (romacs-agent--journal-end session))) (seam (car (romacs-agent-events-seam session))))
        (cl-loop for page from (or from 0) below (min end seam) by romacs-agent--events-page
                 do (romacs-agent--read-journal session fold page (min end seam (+ page romacs-agent--events-page))))
        (when (< (max (or from 0) seam) end)
          (romacs-agent--read-journal session fold (max (or from 0) seam) end))))
    (nreverse events)))

(provide 'romacs-agent-state)
;;; romacs-agent-state.el ends here
