;;; romacs-agent-run-state.el --- Decide a session's run state from plain values -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; Purity: core

;;; Commentary:
;; What a session's events and cursors say of the turn it runs.  The callers
;; read the facts, write the session and tell its observers.

;;; Code:
(require 'cl-lib)

(defun romacs-agent--answered (messages)
  "The id of the message among MESSAGES, one input's, its turn answers:
its parent's last, else the first from someone other than itself."
  (plist-get (or (cl-find-if (lambda (m) (equal (plist-get m :kind) "parent")) messages :from-end t)
                 (cl-find-if-not (lambda (m) (equal (plist-get m :kind) "self")) messages))
             :id))

(defconst romacs-agent--limit-continue "limit-continue"
  "The romacsOwn value of the turn that goes on from a turn stopped at
its usage limit, once it has moved or its limit has reset.")

(defconst romacs-agent--fallback-continue "fallback-continue"
  "The romacsOwn value of the turn that goes on, under another harness,
from a turn a cybersecurity filter stopped.")

(defun romacs-agent--continuation-p (own)
  "Whether a turn begun as OWN goes on from the stopped one before it."
  (and (member own (list romacs-agent--limit-continue romacs-agent--fallback-continue)) t))

(defun romacs-agent--forgets-failure-p (own parent)
  "Whether a turn begun as OWN leaves the last one's failure behind.
One that goes on from it does, and any of a task: its PARENT had that end.
A user's own session shows an unseen failure through a retry."
  (and (or parent (romacs-agent--continuation-p own)) t))

(defun romacs-agent--turn-answers (own messages answering)
  "The id of the message a turn begun with MESSAGES answers: a limit's
or fallback's continuation (OWN) still answers ANSWERING, what the turn it
goes on from answered; any other its MESSAGES' own
\=(`romacs-agent--answered')."
  (if (romacs-agent--continuation-p own) answering (romacs-agent--answered messages)))

(defun romacs-agent--compaction-input-p (prompt text)
  "Whether TEXT starts with the compaction PROMPT as a whole command."
  (let ((case-fold-search t))
    (and prompt (string-match-p (concat "\\`[ \t\n]*" (regexp-quote prompt)
                                       "\\(?:[ \t\n]\\|\\'\\)")
                               (or text ""))
         t)))

(defun romacs-agent--input-transition (event input-seq done-seq driver-state compact-prompt answering)
  "Compute input EVENT's changes from the previous turn and driver state.
ANSWERING is what the previous turn answered.  A turn an exit cut is told
as an end (DONE-SEQ), but goes on resumed: EVENT's :steer says it is open."
  (let ((steer (or (plist-get event :steer) (> (or input-seq 0) done-seq))))
    (list :begins (not steer)
          :answering (unless steer (romacs-agent--turn-answers (plist-get event :own) (plist-get event :messages)
                                                              answering))
          :seq (or (plist-get event :seq) input-seq)
          :compact-turn (if (or compact-prompt (plist-member driver-state :compact-turn))
                            (or (and steer (plist-get driver-state :compact-turn))
                                (romacs-agent--compaction-input-p compact-prompt (plist-get event :text)))
                          :absent))))

(defun romacs-agent--written-transition (echoed under-way)
  "What a prompt just written does to the turn it finds: `opens', `steers' or nil.
With no turn UNDER-WAY it opens one, unless it is ECHOED: then the turn it
opened is over already."
  (cond (under-way 'steers)
        ((not echoed) 'opens)))

(defun romacs-agent--session-transition (opens worked interrupted)
  "The state a harness's announcement of itself brings, or nil to keep it.
One that OPENS a turn can come before the first prompt.  It counts once
the run has WORKED, or takes up a turn INTERRUPTED before it."
  (and (or (not opens) worked interrupted) 'running))

(defun romacs-agent--handshake-transition (state turn-open)
  "The state a handshake saying TURN-OPEN brings to STATE, or nil to keep it.
A harness can start a turn with no input from here."
  (and turn-open (eq state 'idle) 'running))

(defun romacs-agent--run-transition (state)
  "What STATE becomes as a new run starts and retires the last one's approvals."
  (if (eq state 'waiting-approval) 'starting state))

(defun romacs-agent--approval-transition (state approvals-p input-seq completed-seq turn-open)
  "What STATE becomes once an approval is answered or withdrawn.
APPROVALS-P says others wait still.  INPUT-SEQ, COMPLETED-SEQ and TURN-OPEN
are as `romacs-agent--attached-state' takes them."
  (if (eq state 'waiting-approval)
      (romacs-agent--attached-state approvals-p input-seq completed-seq turn-open)
    state))

(defun romacs-agent--unstarted-transition (state caught-up)
  "Whether a failed launch `ends' its run or `corrects' an end already told.
A live launch in STATE can fail twice, as by its deadline and then its
host.  Before the session is CAUGHT-UP each is its own launch's."
  (if (and (eq state 'unstarted) caught-up) 'corrects 'ends))

(defun romacs-agent--ready-state (state input-seq completed-seq turn-open)
  "Derive the ready state from STATE, INPUT-SEQ and COMPLETED-SEQ.
TURN-OPEN also counts a replayed turn with no local input."
  (if (and (memq state '(starting running)) (not turn-open) (<= (or input-seq 0) completed-seq))
      'idle
    state))

(defun romacs-agent--attached-state (approvals-p input-seq completed-seq &optional turn-open)
  "Derive state from APPROVALS-P, INPUT-SEQ, COMPLETED-SEQ and TURN-OPEN.
The cursors alone miss harness-initiated turns and writes awaiting echo."
  (cond (approvals-p 'waiting-approval)
        ((or turn-open (> (or input-seq 0) completed-seq)) 'running)
        (t 'idle)))

(defun romacs-agent--resumable-cut-p (renewing per-turn turn-open input-seq completed-seq)
  "Whether ending a run now cuts a turn the next run can take up.
None is while RENEWING, when the turn is the old conversation's, nor in a
PER-TURN harness.  Else TURN-OPEN or an INPUT-SEQ past COMPLETED-SEQ says so."
  (and (not renewing) (not per-turn)
       (or turn-open (> (or input-seq 0) completed-seq))))

(defun romacs-agent--exit-transition (state interrupted cut event)
  "What exit EVENT does to a run in STATE, as before its driver is reset.
INTERRUPTED says an earlier run's turn was still to take up, CUT that this
one's is.  A start that failed has told its own end, and why."
  (list :interrupted (or interrupted cut)
        :failure (unless (memq state '(idle unstarted))
                   (format "the harness exited (%s) before its turn ended" (plist-get event :status)))
        :seq (or (plist-get event :seq) 0)))

(defun romacs-agent--exit-reported-p (parent cancelled renewing restarting work ends-turn)
  "Whether a run's failed exit is told as its turn's end.
A session with no PARENT always tells it.  A delegated one tells it when
the exit ENDS-TURN of its WORK, unless the session was CANCELLED or goes
on by itself: RENEWING, or RESTARTING for a selection."
  (or (not parent)
      (and (not cancelled) (not renewing) (not restarting) work ends-turn)))

(defun romacs-agent--terminal-state (stopped per-turn)
  "The state of a session whose harness ended.
STOPPED is what its stop marker says, which goes first, or nil.  Between
the runs of a PER-TURN harness it is idle."
  (or stopped (if per-turn 'idle 'ended)))

(defun romacs-agent--contact-over-p (event draft settled)
  "Whether EVENT ends the contact that the user's DRAFT granted.
It does when it changes the session's role or starts other work.  SETTLED
says the session is settled now.  A missed steer retried by the driver has
no new queue request."
  (pcase (plist-get event :type)
    ('input (and (plist-get event :request)
                 (not (plist-get event :steer))
                 (not (equal (plist-get event :queued) draft))))
    ('settled settled)
    ((or 'exit 'unstarted 'renewed 'reparented 'rolled-back) t)))

(provide 'romacs-agent-run-state)
;;; romacs-agent-run-state.el ends here
