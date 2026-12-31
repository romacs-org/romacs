;;; romacs-agent-session.el --- Start, import, fork and stop agent sessions  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Create a session in its own directory, using the provider selected
;; by the user or a pool. Only an interactive start opens a chat.
;; The full package installs the views and tools when a session starts.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'romacs-mcp)
(require 'romacs-agent-launch)
(require 'romacs-agent-actions)
(require 'romacs-agent-pools)
(require 'romacs-agent-kept)
(require 'romacs-agent-fold)
(require 'romacs-agent-renew)

;; The harnesses Romacs runs.
(require 'romacs-agent-claude)
(require 'romacs-agent-codex)
(require 'romacs-agent-agy)

(autoload 'romacs-agent-watch-stop "romacs-agent-watch")
(autoload 'romacs-agent-show "romacs-agent-log")
(autoload 'romacs-agent-ui--batch "romacs-agent-workers")

(defun romacs-agent-link-open (id)
  "Open recorded session ID in this window, as from the board."
  (let ((session (romacs-agent-get id)))
    (unless (and session (equal id (romacs-agent-id session)))
      (user-error "Unknown conversation: %s" id))
    (romacs-agent-show session '(display-buffer-same-window))))
;;; Lifecycle

(defun romacs-agent--project-default ()
  "The directory a new session works in by default: the current
project's root, else `default-directory'.  The harness's own
configuration directory comes from its instance, never from here."
  (let ((project (project-current nil)))
    (if project (project-root project) default-directory)))

(defun romacs-agent--start-arguments (directory)
  "`romacs-agent-start''s arguments, asked for, DIRECTORY offered.
A chat opens with no initial prompt."
  (let* ((cwd (read-directory-name "Project directory: " directory))
         (selection (romacs-agent--read-selection current-prefix-arg (equal current-prefix-arg '(16)))))
    (list cwd nil nil (car selection) (cdr selection))))

(defun romacs-agent--start-instance (provider &optional model)
  "The instance a session started under PROVIDER for MODEL runs on: PROVIDER an
instance's name, or a harness (a symbol) whose pool picks one
\(`romacs-agent-pool-pick'); nil, `romacs-agent-default-provider', else the
first enabled instance's harness's pool.  A `user-error' says why none can
start there: unknown, disabled, or its configuration directory missing."
  (let* ((name (or provider (romacs-agent--default-provider-name)
                   (plist-get (romacs-agent--configured (romacs-agent--default-provider)) :harness)))
         (pool (and (symbolp name) name))
         (instance (or (and pool (romacs-agent-pool-pick pool nil model))
                       (and pool (romacs-agent-pool pool)
                            (user-error "Every %s account's sign-in is refused: sign in again" pool))
                       (romacs-agent--configured name)
                       (user-error "No agent provider %s; configured: %s" name
                                   (mapconcat #'identity (cl-loop for i in (romacs-agent-instances)
                                                                  when (plist-get i :enabled) collect (plist-get i :name))
                                              ", ")))))
    (unless (plist-get instance :enabled)
      (user-error "Agent provider %s is disabled" (plist-get instance :name)))
    ;; The directory as configured: the harness's default too, when named.
    (romacs-agent--check-config-dir (plist-get instance :name) (plist-get instance :config-dir))
    (romacs-agent--check-companions)
    instance))

;;;###autoload
(defun romacs-agent-start (cwd &optional prompt title provider options known)
  "Start a session working in the project directory CWD under instance
PROVIDER, sending PROMPT when given.  PROVIDER defaults to
`romacs-agent-default-provider'.  OPTIONS may set :model, :effort,
:role, :parent (the delegating session's id), :request (the client's
request id) and :id (a session id chosen in advance).
Call KNOWN with the new session before its harness starts, if given.
Return the session.
Interactively, open the chat without sending an initial prompt."
  (interactive (romacs-agent--start-arguments (romacs-agent--project-default)))
  ;; Starting a live session installs the whole editor bridge. Reading
  ;; a provider or browsing its limits needs only the drivers.
  (require 'romacs-agent)
  (let* ((instance (romacs-agent--start-instance provider (plist-get options :model)))
         ;; A T3 id names its instance.
         (name (plist-get instance :name))
         (session (progn
                    (romacs-agent--create
                     :id (or (plist-get options :id) (romacs-agent--uuid)) :harness (plist-get instance :harness) :provider name
                     :options (romacs-agent--instance-options instance (cl-loop for (key value) on options by #'cddr
                                                                                unless (eq key :id) append (list key value)))
                     :config-dir (romacs-agent--config-dir instance) :cwd (expand-file-name cwd)
                     ;; The project's name until the first prompt names it.
                     :title (or title (file-name-nondirectory (directory-file-name (expand-file-name cwd))))
                     :title-auto (null title)))))
    (when known (funcall known session))
    (condition-case err (romacs-agent--start-prompt session prompt)
      ((error quit)
       (when (and (called-interactively-p 'any) (eq (romacs-agent-state session) 'unstarted))
         (romacs-agent-show session))
       (signal (car err) (cdr err))))
    (when (called-interactively-p 'any) (romacs-agent-show session))
    session))

(defun romacs-agent--start-prompt (session prompt)
  "Start SESSION with its optional first PROMPT."
  (let ((prompt (and prompt (not (string-empty-p prompt)) prompt)))
    (if (romacs-agent--per-turn-p session)
        ;; No harness runs until a prompt starts a turn.
        (progn (romacs-agent--set-run-state session 'idle)
               (romacs-agent--changed session)
               (romacs-agent--manifest session nil)
               (when prompt (romacs-agent-send session prompt)))
      (romacs-agent--first-launch session (lambda () (romacs-agent--argv session nil)) prompt))))

(defun romacs-agent--first-launch (session argv &optional prompt)
  "Launch new SESSION on what ARGV gives.  Queue PROMPT before a check
can wait, otherwise before attaching to the newly started supervisor."
  (romacs-agent--begin-run
   session
   (lambda ()
     (let* ((lease (romacs-agent--lease session))
            (launch (lambda ()
                      (romacs-agent--launch-under session lease (funcall argv))
                      (unwind-protect (when prompt (romacs-agent-send session prompt))
                        (when (romacs-agent--leased-p session lease)
                          (romacs-agent--attach session romacs-agent--launch-tries))))))
       (if (not romacs-agent-before-launch-functions)
           (romacs-agent--launch-attempt session launch)
         (condition-case err
             (progn (romacs-agent--manifest session nil)
                    (romacs-agent--check-launch session lease))
           ((error quit)
            (when (romacs-agent--leased-p session lease) (romacs-agent--launch-failed session err))
            (signal (car err) (cdr err))))
         (romacs-agent--launch-attempt
          session launch
          (lambda ()
            (when prompt
              (romacs-agent--admit session (romacs-agent-item prompt) nil 'pending)
              (setq prompt nil)))))))))

(defun romacs-agent--create (&rest fields)
  "A new session of FIELDS (`romacs-agent--make''s, :id among them),
known, with its private directory."
  (let* ((id (plist-get fields :id)) (now (float-time))
         (session (apply #'romacs-agent--make :created now :round-at now
                         :dir (expand-file-name id (romacs-agent--state-root))
                         :host-socket (romacs-agent--host-socket id)
                         fields)))
    (make-directory (romacs-agent-dir session) t)
    (set-file-modes (romacs-agent-dir session) #o700)
    ;; Preparation can wait.  From registration on, cancellation sees us.
    (when (romacs-agent--cancelled-parent-p (plist-get (romacs-agent-options session) :parent))
      (user-error "Cannot start a task for a cancelled parent"))
    (puthash id session romacs-agent--sessions)
    (romacs-agent--index session)
    session))

(defun romacs-agent--conversation (harness config-dir thread)
  "The session going on with HARNESS's conversation THREAD in CONFIG-DIR,
known or recorded (and loaded then), or nil.  Sessions are named by the
conversation's identity: one directory per conversation, so every server
finds the one that goes on with it.  Sessions imported before took
THREAD itself as their id."
  (let ((legacy (expand-file-name thread (romacs-agent--state-root))))
    (or (romacs-agent--native-session harness config-dir thread)
        ;; Loaded by the name its conversation's identity gave it: still that
        ;; conversation, unless it moved to another instance since.
        (and (romacs-agent--load (expand-file-name (romacs-agent--import-id harness config-dir thread)
                                                   (romacs-agent--state-root)))
             (romacs-agent--native-session harness config-dir thread))
        (and (file-directory-p legacy) (romacs-agent--load legacy)
             (romacs-agent--native-session harness config-dir thread)))))

(defun romacs-agent--import-create (id harness thread transcript cwd title provider config-dir options)
  "Create and launch a newly imported session ID, cleaning up on early failure."
  (require 'romacs-agent-history-scan)
  (let ((info (romacs-agent-history-required-file harness transcript))
        (dir (expand-file-name id (romacs-agent--state-root))) session)
    (make-directory (romacs-agent--state-root) t)
    ;; Made once: a second server importing it meanwhile is told so.
    (condition-case nil (make-directory dir)
      (file-already-exists (user-error "Another Romacs is resuming this conversation: try again")))
    (unwind-protect
        (progn
          (setq session (romacs-agent--create
                         :id id :harness harness :provider provider :config-dir config-dir :cwd cwd :title title
                         :harness-session thread :options options
                         :imported (list :path transcript :size (file-attribute-size (cdr info)))))
          (if (romacs-agent--per-turn-p session)
              (romacs-agent--manifest session nil)
            (let ((argv (unless romacs-agent-before-launch-functions (romacs-agent--argv session t))))
              ;; Its supervisor's from here.
              (setq dir nil)
              (romacs-agent--first-launch session (lambda () (or argv (romacs-agent--argv session t))))))
          (setq dir nil)
          (when (romacs-agent--per-turn-p session)
            (romacs-agent--set-run-state session 'idle)
            (romacs-agent--changed session))
          session)
      ;; Failed before: no session, no request naming it, and no directory claiming one.
      (when dir
        (when session (romacs-agent--unpublish session))
        (delete-directory dir t)))))

(defun romacs-agent-import (harness thread transcript cwd title provider config-dir &optional options)
  "A session going on with HARNESS's own conversation THREAD, kept in its
TRANSCRIPT, in CWD, titled TITLE, under instance PROVIDER run with
CONFIG-DIR (nil: the harness's default), started with OPTIONS as
`romacs-agent-start' takes them (a delegated task's :parent, :wake and
:request among them).  A persistent harness resumes THREAD at once; a
per-turn one with its first message.  Romacs only reads TRANSCRIPT.  A
session already going on with THREAD is continued, OPTIONS unused.  An
import that fails before its supervisor starts leaves nothing behind:
its directory would otherwise tell every later import that another
Romacs is resuming THREAD.  Once started, the supervisor owns it."
  (unless (funcall (or (plist-get (romacs-agent--driver-of harness) :native-id-p) #'stringp) thread)
    (user-error "Not a conversation id: %s" thread))
  ;; Its transcript is what it goes on from: none, nothing is made.
  (unless (stringp transcript)
    (user-error "No transcript of conversation %s to go on from: %s" thread (or transcript "none given")))
  (romacs-agent--check-config-dir provider config-dir)
  (romacs-agent--check-companions)
  (let ((id (romacs-agent--import-id harness config-dir thread))
        (existing (romacs-agent--conversation harness config-dir thread)))
    (if existing
        (romacs-agent--continue existing)
      (romacs-agent--import-create id harness thread transcript cwd title provider config-dir options))))

(defun romacs-agent--check-fork (session)
  "Refuse to fork SESSION unless its native transcript is current."
  (unless (romacs-agent--harness-get session :forks)
    (user-error "%s cannot fork a session" (romacs-agent--harness-get session :display)))
  (unless (and (romacs-agent--harness-free-p session) (not (romacs-agent--held-p session)))
    (user-error "Session %s is busy: fork it when it is idle" (romacs-agent-title session)))
  (when (romacs-agent-interrupted session)
    (user-error "Session %s ended in the middle of a turn: resume it, then fork it when it is idle"
                (romacs-agent-title session)))
  (unless (or (> (romacs-agent-turns session) 0) (romacs-agent-input-seq session) (romacs-agent-imported session))
    (user-error (if (plist-get (romacs-agent-options session) :fork)
                    "Session %s is a fork with nothing of its own yet: send it a message first"
                  "Session %s has no conversation to fork yet")
                (romacs-agent-title session)))
  (when (or (romacs-agent-brief session)
            (when-let* ((needs-input (romacs-agent--harness-get session :fork-needs-input-p)))
              (funcall needs-input session)))
    (user-error "Session %s needs a message before it can be forked" (romacs-agent-title session)))
  (let ((instance (romacs-agent--configured (romacs-agent-provider session))))
    ;; The harness finds the conversation in the directory it was kept in.
    (unless (and instance (equal (romacs-agent--config-dir instance) (romacs-agent-config-dir session)))
      (user-error "Session %s's instance %s no longer keeps its conversations where it did"
                  (romacs-agent-title session) (romacs-agent-provider session)))))

(setq romacs-agent--refresh-fork-function
      (lambda (session) (romacs-agent--refork session #'romacs-agent--check-fork)))

(defun romacs-agent-fork (session)
  "Start a session going on from SESSION's conversation as it stands, in
its directory, with its instance, model, effort and explicit permissions,
by its harness's own fork.  SESSION keeps its transcript and goes
on separately.  The fork records its origin so its chat
shows SESSION's transcript to there.  Refused while SESSION's harness is
busy, after an interrupted turn, or until its native transcript reflects
a rollback or renewal.  A delegating session's fork has none of its tasks: they
go on reporting to SESSION.  A delegated task's fork works in its
directory, the task's worktree, but has no :worktree or :branch of its
own: the task's parent merges the task's.  Return the new session."
  (romacs-agent--check-fork session)
  (romacs-agent-start (romacs-agent-cwd session) nil
                      (format "%s (fork)" (string-remove-suffix " (fork)" (romacs-agent-title session)))
                      (romacs-agent-provider session)
                      (append (romacs-agent--wanted session) (romacs-agent--permission-options session)
                              (list :fork (romacs-agent--native-id session)))
                      ;; Journaled before its supervisor's first record, which follows on from it.
                      (lambda (fork) (romacs-agent--note fork (romacs-agent--fork-note session 0)))))

(defun romacs-agent--revoke (session)
  "Withdraw work that would restart SESSION after an explicit Stop."
  (remhash session romacs-agent--relaunching)
  (when (and (eq (plist-get (romacs-agent-pending-selection session) :state) 'restarting)
             (plist-get (romacs-agent-limited session) :moving))
    (romacs-agent--discard-limit-switch session))
  (when (plist-get (romacs-agent-driver-state session) :relaunching)
    (setf (romacs-agent-driver-state session) (plist-put (romacs-agent-driver-state session) :relaunching nil)))
  (romacs-agent-renew--stop session))

(defun romacs-agent--stop-work-p (session)
  "Whether explicit Stop can end delegated work in SESSION."
  (and (plist-get (romacs-agent-options session) :parent)
       (romacs-agent--work-turn-p (romacs-agent-own-turn session))
       (not (or (romacs-agent-cancelled session) (romacs-agent-renewing session)
                (romacs-agent-queue session) (romacs-agent-pending-selection session)
                (gethash session romacs-agent--relaunching)))))

(defun romacs-agent--stop-marker (session)
  "Identify the run and turn an explicit Stop may cut in SESSION."
  (with-demoted-errors "romacs-agent: could not identify stopped work: %S"
    (when-let* ((status (romacs-agent--read-status session))
                (run (gethash "hostRun" status)) (turn (gethash "turnSeq" status))
                ((and (integerp turn) (> turn (romacs-agent-done-seq session))
                      (> turn (or (gethash "doneSeq" status) 0)))))
      (json-serialize (romacs-mcp--object "run" run "turn" turn)))))

(defun romacs-agent--record-stop (session turn run)
  "After draining SESSION's RUN, record a failed end for its open TURN.
A notes host numbers it after any final records.  A ring has no new
record.  Its turn opening identifies the same end across reloads."
  (let ((ring (romacs-agent--ring-host-p session)))
    (unless ring (romacs-agent--caught-up-p session))
    (when-let* ((status (romacs-agent--read-status session))
                ((and (equal run (gethash "hostRun" status)) (eql turn (gethash "turnSeq" status))
                      (> turn (or (gethash "doneSeq" status) 0))
                      (romacs-agent-stopped session)
                      (< (or (plist-get (romacs-agent-driver-state session) :run) 0) turn)
                      (eq session (romacs-agent-loaded (romacs-agent-id session)))
                      (romacs-agent--stop-work-p session) (not (romacs-agent-connection session))
                      (memq (romacs-agent-state session) '(ended running waiting-approval))
                      (> turn (romacs-agent-done-seq session)))))
      (if ring
          (progn
            (setf (romacs-agent-seq session) (max (romacs-agent-seq session) (gethash "seq" status))
                  (romacs-agent-input-seq session) turn)
            (romacs-agent--raise session (append romacs-agent--stop-exit
                                                 (list :seq turn :time (float-time)))))
        (romacs-agent--note session (romacs-mcp--object "type" "stopped" "turn" turn))))))

(defun romacs-agent--finish-stop (session &optional tries)
  "Recheck SESSION's explicit stop after attachment drain and death.
Wait TRIES more tenths of a second for proof.  The marker also survives
a restart before the turn end could be recorded."
  (when-let* (((eq (romacs-agent-state session) 'ended))
              ((romacs-agent--stop-work-p session))
              (marker (romacs-agent--stopped-work session))
              (run (gethash "run" marker)) (turn (gethash "turn" marker))
              ((> turn (romacs-agent-done-seq session))))
    (cond ((and (not (romacs-agent-connection session)) (romacs-agent--host-dead-p session))
           (romacs-agent--record-stop session turn run))
          ((> (or tries romacs-agent--exit-tries) 0)
           (run-at-time 0.1 nil #'romacs-agent--finish-stop session (1- (or tries romacs-agent--exit-tries))))
          (t (message "romacs-agent: cannot confirm stop of %s" (romacs-agent-id session))))))

(defun romacs-agent--stop-event (session event)
  "Reconcile a stopped SESSION on load or on its last attachment EVENT."
  (when (or (hash-table-p event)
            (and (eq (plist-get event :type) 'status) (equal (plist-get event :text) "stopped")))
    (romacs-agent--finish-stop session)))

(add-hook 'romacs-agent-event-functions #'romacs-agent--stop-event)
(add-hook 'romacs-agent-loaded-functions #'romacs-agent--stop-event 20)

(defun romacs-agent-stop (session &optional reaped)
  "End SESSION: its unit stops, ending the harness and everything it started.
It reads ended, not detached: its supervisor, stopped too, journals no end.
REAPED: its task is done and it only sleeps (`romacs-agent-reaped-p'); it
reads idle, and its next message resumes it."
  (if (romacs-agent--checking-p session)
      (let ((lease (romacs-agent--lease session)))
        (romacs-agent--attempt-over session)
        (unwind-protect
            (progn (romacs-agent--revoke session) (romacs-agent-watch-stop session))
          (when (romacs-agent--leased-p session lease)
            (romacs-agent--fail-check session "Stopped during a before-launch check"))))
    (romacs-agent--stop-run session reaped)))

(defun romacs-agent--stop-run (session reaped)
  "Stop SESSION's supervisor, marking REAPED when put to sleep."
  (romacs-agent--void-run session)
  (condition-case err
      (if reaped (romacs-agent--set-stopped session 'reaped)
        (let ((work (romacs-agent--stop-work-p session)))
          (romacs-agent--revoke session)
          (romacs-agent-watch-stop session)
          (unless (romacs-agent--stopped-work session)
            (romacs-agent--set-stopped session (or (and work (romacs-agent--stop-marker session)) t)))))
    ((error quit)
     (when (romacs-agent-cancelled session) (romacs-agent--stop-harness session))
     (signal (car err) (cdr err))))
  (prog1 (romacs-agent--stop-harness session)
    (unless (or reaped (process-live-p (romacs-agent-connection session))
                (eq (romacs-agent-state session) 'starting))
      (romacs-agent--set-run-state session 'ended)
      (romacs-agent--raise session (list :type 'status :text "stopped")))))

;;; One-shot sessions

(defvar romacs-agent--asks (make-hash-table :test #'equal)
  "A one-shot session's id to its `romacs-agent-ask' handler.")

(defun romacs-agent-ask (prompt resolve reject &rest options)
  "Ask PROMPT of a one-shot session; call RESOLVE with its reply, or
REJECT with why it has none, once.  OPTIONS: :provider (an instance of
`romacs-agent-providers'), :model and :effort (the instance's and the
harness's own defaults when absent), :cwd (default a private empty
directory, removed after) and :title.  The session stops once its first
turn ends.  Return a function that cancels: it stops the session, and
neither callback runs after it."
  (let* ((own (not (plist-get options :cwd)))
         (cwd (or (plist-get options :cwd) (make-temp-file "romacs-agent-ask-" t)))
         (session nil) (settled nil) (starting t) (unstarted nil))
    (cl-flet ((settle (function value)
                (unless settled
                  (setq settled t)
                  (when session
                    (remhash (romacs-agent-id session) romacs-agent--asks)
                    (ignore-errors (romacs-agent-stop session)))
                  (when own (ignore-errors (delete-directory cwd t)))
                  (when function (funcall function value)))))
      (let ((handler (lambda (event)
                       (pcase (plist-get event :type)
                         ('done (if (or (plist-get event :error) (not (stringp (plist-get event :text))))
                                    (settle reject (or (plist-get event :text) "the harness answered nothing"))
                                  (settle resolve (plist-get event :text))))
                         ('unstarted
                          ;; A synchronous launch failure signals to the caller itself.
                          (setq unstarted (plist-get event :text))
                          (unless starting (settle reject unstarted)))
                         ('exit (settle reject (format "the harness exited (%s) before answering"
                                                       (plist-get event :status))))))))
        (condition-case err
            (romacs-agent-start cwd prompt (or (plist-get options :title) "ask") (plist-get options :provider)
                                (list :model (plist-get options :model) :effort (plist-get options :effort)
                                      :role "ask")
                                ;; Known before it launches: a fast run's end is not missed.
                                (lambda (new)
                                  (setq session new)
                                  (puthash (romacs-agent-id new) handler romacs-agent--asks)))
          (error (settle nil nil) (signal (car err) (cdr err))))
        (setq starting nil)
        (when unstarted (settle reject unstarted)))
      (lambda () (settle nil nil)))))

(defun romacs-agent--ask-event (session event)
  "Forward EVENT to SESSION's one-shot `romacs-agent-ask' handler, if any."
  (when-let* (((not (romacs-agent--late-p session event)))
              (handler (gethash (romacs-agent-id session) romacs-agent--asks)))
    (funcall handler event)))

;; Finish one-shot sessions after ordinary observers, before launch cleanup.
(add-hook 'romacs-agent-event-functions #'romacs-agent--ask-event 1)

;;; Session metadata and settlement

(defun romacs-agent-rename (id title)
  "Name session ID TITLE, its own name from now on, in its manifest and
its row too; its views follow."
  (let ((session (or (romacs-agent-get id) (user-error "No session %s" id))))
    (setf (romacs-agent-title session) title (romacs-agent-title-auto session) nil)
    ;; Those of a session not loaded read its row: drawn again once it says it.
    (romacs-agent--update-manifest session #'romacs-agent-ui--batch)
    (romacs-agent--changed session)
    (romacs-agent-ui--batch)))

(provide 'romacs-agent-session)
;;; romacs-agent-session.el ends here
