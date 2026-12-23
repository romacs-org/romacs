;;; romacs-agent-actions.el --- Modes, approvals and settlement  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A command and a followed chat act on the same recorded session.
;; Check a plan or approval again at the moment of answering.

;;; Code:

(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-agent-selection)
(require 'romacs-agent-launch)
(require 'romacs-agent-queue)
(require 'romacs-agent-fold)
(require 'romacs-agent-index)
(require 'romacs-agent-renew)

(defun romacs-agent--check-mode-switch (session)
  "Keep SESSION's translated permissions until it runs the new harness."
  (when (and (romacs-agent-renewing session) (romacs-agent-renew--pending-target session))
    (user-error "A harness switch is pending. Change permissions after the new harness starts")))

(defun romacs-agent--check-mode-relaunch (session mode)
  "Refuse a mode relaunch of SESSION to MODE while held, selecting, or busy."
  (when (or (romacs-agent--held-p session) (romacs-agent-pending-selection session))
    (user-error "Session %s is switching, rolling back, or renewing: switch mode after" (romacs-agent-title session)))
  (unless (romacs-agent--harness-free-p session)
    (user-error "Session %s is busy: switch to %s once this turn ends" (romacs-agent-title session) mode)))

(defun romacs-agent--mode-action (session builder &rest args)
  "Build SESSION's mode action with BUILDER and ARGS, reserving no id on refusal."
  (let* ((requests (romacs-agent-requests session))
         (action (apply builder session args)))
    (when (and (hash-table-p action) (process-live-p (romacs-agent-connection session))
               (not (romacs-agent-caught-up session)))
      (setf (romacs-agent-requests session) requests)
      (user-error "Try changing mode again once the session catches up"))
    action))

(defun romacs-agent--change-mode (session options action note)
  "Apply OPTIONS and ACTION to SESSION, journal NOTE and save the result.
ACTION is a live mode line, `restart', or nil for a change by options alone."
  (let* ((connection (romacs-agent-connection session))
         (live (process-live-p connection))
         (line (and live (hash-table-p action) action))
         (restart (and live (eq action 'restart))))
    (when restart (romacs-agent--check-mode-relaunch session (plist-get options :mode)))
    ;; A mode report during the send can fill in :plan-from.  The manifest
    ;; write can wait for a reattachment, so save the current options last.
    (romacs-agent--take-options session options)
    (unwind-protect
        (progn
          (when line (romacs-agent--line session line))
          (if (and line (not (eq connection (romacs-agent-connection session))))
              (message "Connection changed while sending the mode. Check the running harness")
            (romacs-agent--note session note))
          (when restart
            (if (eq connection (romacs-agent-connection session))
                (romacs-agent--relaunch session)
              (message "Mode saved, not applied to the running harness"))))
      (romacs-agent--save-options session))))

(defun romacs-agent-set-mode (session mode)
  "Switch SESSION to harness permission MODE (one of `romacs-agent-modes').
Switching to \"plan\" delegates to `romacs-agent-set-plan' so the prior
mode is kept; any other mode leaves plan mode and asks the driver's
`:set-mode' to apply it live, relaunch the harness when required, or take
effect on the next turn."
  (romacs-agent--check-mode-switch session)
  (let* ((modes (romacs-agent-modes session))
         (entry (and modes (assoc mode modes))))
    (when (and modes (not entry))
      (user-error "Mode %s is not offered by %s" mode (romacs-agent-harness session)))
    (if (equal mode "plan")
        (romacs-agent-set-plan session t)
      (let* ((options (romacs-agent-options session))
             (was-plan (plist-get options :plan))
             (now (romacs-agent-permission-mode session)))
        (unless (and (not was-plan) (equal mode now) (equal mode (plist-get options :mode)))
          (romacs-agent--check-note session)
          (let* ((setter (romacs-agent--harness-get session :set-mode))
                 (plan-fn (and was-plan (not setter) (romacs-agent--harness-get session :plan)))
                 (action (cond (setter (romacs-agent--mode-action session setter mode))
                               (plan-fn (romacs-agent--mode-action session plan-fn nil mode))))
                 (label (or (plist-get (cdr entry) :label) mode)))
            (romacs-agent--change-mode
             session (append (list :mode mode) (romacs-agent--without options '(:plan :plan-from :mode)))
             action (romacs-mcp--object "type" "mode" "mode" mode "label" label))))))))

(defun romacs-agent-set-plan (session on)
  "Put SESSION in its harness's own plan mode when ON, else back in the
mode it had: what plan mode lets it do is the harness's to say.  A
harness running takes it now (its driver's :plan), else at its next
launch."
  (romacs-agent--check-mode-switch session)
  (let* ((options (romacs-agent-options session))
         (now (romacs-agent-permission-mode session))
         ;; The mode to go back to: never plan itself, unknown till the
         ;; harness says (`mode' events fill it in).
         (from (or (plist-get options :plan-from) (and now (not (equal now "plan")) now)
                   (plist-get options :mode))))
    (unless (eq (and (plist-get options :plan) t) (and on t))
      (romacs-agent--check-note session)
      (romacs-agent--change-mode
       session (append (and on (list :plan t)) (and on from (list :plan-from from))
                       (romacs-agent--without options '(:plan :plan-from)))
       (when-let* ((line (romacs-agent--harness-get session :plan))
                   ((process-live-p (romacs-agent-connection session))))
         (romacs-agent--mode-action session line on from))
       (romacs-mcp--object "type" "plan" "on" (if on t :false))))))

(defun romacs-agent-proceed (id seq)
  "Proceed with the plan session ID offers, its event's SEQ: it leaves
plan mode (`romacs-agent-set-plan'), and its next message carries the
plan out.  Refused unless SEQ is the plan it offers
\(`romacs-agent-plan-offered'): asked first of its row while it is not
loaded, so a stale SEQ loads nothing, then of its loaded record once
every record of it is folded in (`romacs-agent--read-through-p'): an offer
its row or kept state still names may since be replaced, proceeded with
or taken back."
  (cl-flet ((offered (session)
              (unless (and seq session (eql seq (romacs-agent-plan-offered session)))
                (user-error "That plan is no longer offered"))
              session))
    (offered (romacs-agent-get id t))
    (let ((session (romacs-agent-get id)))
      (unless (and session (romacs-agent--read-through-p session))
        (user-error "Its records are still being read: try again once it has caught up"))
      (romacs-agent-set-plan (offered session) nil))))

(defun romacs-agent--answer-unasked (session id)
  "Allow SESSION's request ID that no user is asked, under the `allow'
policy: only while it still waits.  Romacs denies nothing on its user's
behalf: what it does not allow waits on the user."
  (when (and (romacs-agent--live-p session) (gethash id (romacs-agent-approvals session))
             (not (romacs-agent--user-answers-p session id)))
    (condition-case err
        (romacs-agent-respond session id t nil 'policy)
      (error (message "Romacs could not answer %s: %s" id (error-message-string err))))))

(setq romacs-agent--auto-answer-function #'romacs-agent--answer-unasked)

(define-error 'romacs-agent-answer-not-sent "Answer not sent" 'user-error)

(defun romacs-agent-respond (session request-id allow &optional message by)
  "Answer SESSION's approval REQUEST-ID: ALLOW, as a driver's :respond
takes it, allows (t, or a plist of :answers or :always), else it is denied
with MESSAGE.  BY is who answered: `user' or `policy' (this editor's), or
an actor, a plist of :kind (`user' or `policy'), :login and :client.  A
note says so in SESSION's records first, so every view shows who decided
\(doc/agent-protocol.org, Attribution).  A request is
answered once in its run, by whoever answers first: an editor's user,
its policy, or another machine's through its service."
  (let ((request (gethash request-id (romacs-agent-approvals session)))
        (connection (romacs-agent-connection session)))
    (unless request (user-error "No such approval request"))
    (when (member request-id (plist-get (romacs-agent-driver-state session) :answered))
      (user-error "That request is answered"))
    ;; A new attachment may replay another run with the same harness id.
    (unless (process-live-p connection)
      (let ((socket (romacs-agent-host-socket session)))
        (unless (and socket (file-exists-p socket) (processp (romacs-agent--attach session 0)))
          (signal 'romacs-agent-answer-not-sent (list (romacs-agent--ended-text session)))))
      (signal 'romacs-agent-answer-not-sent '("Try again once the session reconnects and catches up")))
    (unless (romacs-agent-caught-up session)
      (signal 'romacs-agent-answer-not-sent '("Try again once the session catches up")))
    (let* ((plan (when-let* ((plan-p (romacs-agent--harness-get session :presented-plan-p)))
                   (funcall plan-p session request-id)))
           (allow (if (and plan allow) t allow))
           (line (funcall (romacs-agent--harness-get session :respond) session request-id allow message))
           (actor (romacs-agent--actor by))
           (note (and actor (romacs-agent--answer-note request-id allow message actor)))
           (turn-uuid (gethash session romacs-agent--turn-uuids)))
      (unless (eq request (gethash request-id (romacs-agent-approvals session)))
        (user-error "Answer not sent. That request has expired"))
      (unless (romacs-agent--control-ready-p session connection)
        (signal 'romacs-agent-answer-not-sent '("Check the request again once the session catches up")))
      (let ((claim (romacs-agent--answer session request-id connection line note)))
        (when (and plan allow (romacs-agent--answer-current-p session connection claim request))
          (romacs-agent-set-plan session nil))
        (when (and note turn-uuid (romacs-agent--answer-current-p session connection claim request))
          (puthash "turnUuid" turn-uuid note)
          (romacs-agent--romacs-log session note))))))

(defun romacs-agent--answer-current-p (session connection claim request)
  "Whether SESSION still owns CLAIM for REQUEST on CONNECTION after a wait.
An echo removes the request.  Cancellation or a new run also removes the claim."
  (and (romacs-agent--control-ready-p session connection)
       (memq claim (plist-get (romacs-agent-driver-state session) :answered))
       (eq request (gethash claim (romacs-agent-approvals session) request))))

(defun romacs-agent--answer-note (request-id allow message actor)
  "Build ACTOR's attribution note for REQUEST-ID, ALLOW and MESSAGE."
  (let ((answers (romacs-mcp--object)))
    (pcase-dolist (`(,question . ,answer) (and (consp allow) (plist-get allow :answers)))
      (puthash question answer answers))
    (romacs-mcp--object
     "type" "answer" "request" request-id "by" (symbol-name (plist-get actor :kind))
     "login" (or (plist-get actor :login) :null) "client" (or (plist-get actor :client) :null)
     "decision" (if allow "allow" "deny")
     "scope" (if (and (consp allow) (plist-get allow :always)) "session" "once")
     "reason" (or message :null) "answers" answers)))

(defun romacs-agent--answer (session request-id connection line note)
  "Return SESSION's claim for REQUEST-ID after writing LINE and NOTE to CONNECTION."
  ;; Sending can park.  A failed send must not release a newer run's claim.
  (let ((claim (copy-sequence request-id)))
    (setf (romacs-agent-driver-state session)
          (plist-put (romacs-agent-driver-state session) :answered
                     (cons claim (plist-get (romacs-agent-driver-state session) :answered))))
    (condition-case err
        (progn (romacs-agent--send-answer connection line note) claim)
      ;; A quit leaves queued bytes for the next send on this connection.
      (quit
       (message "The answer may still be delivered")
       (signal (car err) (cdr err)))
      (error
       (setf (romacs-agent-driver-state session)
             (plist-put (romacs-agent-driver-state session) :answered
                        (delq claim (plist-get (romacs-agent-driver-state session) :answered))))
       (signal (car err) (cdr err))))))

(defun romacs-agent--send-answer (connection line note)
  "Send NOTE, if any, and LINE together.  Neither may follow a reattachment."
  (process-send-string
   connection
   (concat (when note (concat (json-serialize (romacs-mcp--object "note" note)) "\n"))
           (json-serialize (romacs-mcp--object "write" (romacs-agent--json line))) "\n")))

(defun romacs-agent-settle-recorded (id &optional undo)
  "Settle the thread ID without loading it, or bring it back with UNDO.
What is asked is done, whatever the thread says now: a view passes what
the user saw, never a toggle of state that may be a moment ahead of its
draw.  Return nil when the thread is gone."
  (let* ((live (gethash id romacs-agent--sessions))
         (session (or live (romacs-agent-index-session id))))
    (when (and session (or live (file-readable-p (expand-file-name "manifest.json" (romacs-agent-dir session)))))
      (if live (romacs-agent-settle live undo)
        (romacs-agent--keep-settlement session undo)
        (unless undo (remhash id romacs-agent--quiet))
        (romacs-agent--raise session (list :type 'settled))
        (when (and undo (not (gethash id romacs-agent--sessions)))
          (romacs-agent--unloaded-p (romacs-agent-dir session))))
      t)))

(provide 'romacs-agent-actions)
;;; romacs-agent-actions.el ends here
