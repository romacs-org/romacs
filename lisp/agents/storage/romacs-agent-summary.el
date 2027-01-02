;;; romacs-agent-summary.el --- A session's state as plain data  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a session's views read of it, as plain data: its store row's
;; fields and what goes on in it now, from the session's own facts, never
;; a chat's.  A session's owner publishes it, and the board, menus,
;; switcher, MCP tools and agents service read it rather than the live
;; `romacs-agent' record, which holds processes, buffers and timers.  A
;; tool that names a session by id asks its owner for it first, loaded
;; (`romacs-agent-tools--resolve'): a row alone has no turns or reply.  A
;; tagged list of strings without text properties, so `prin1' and `read',
;; or any message between VMs, carry it whole.  Each slot is read
;; through the live computation that already makes it: no rule is
;; restated here.
;;
;; A view of another machine's sessions reads them from its source
;; (`romacs-agent-log--source'), whose methods here say what it knows.
;;
;; A summary is made once and kept (`romacs-agent--summaries') while what
;; it is made from holds, as an owner publishes it on change: a loaded
;; session's until a fact of it changes (`romacs-agent--summary-stale'),
;; one not loaded while its store row is the same, a remote one while its
;; service's row is.  Views read the kept one.

;;; Code:

(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-agent-status)
(require 'romacs-agent-summary-cache)
(require 'romacs-agent-source)
(require 'romacs-agent-store)
(require 'romacs-agent-pools)
(require 'romacs-agent-index)
(require 'romacs-agent-sent)
(require 'romacs-agent-ends)
(require 'romacs-agent-now)

(defun romacs-agent-summary--plain (value)
  "VALUE with every string in it, at any depth, without text properties:
no live object rides in a property (a closure, a buffer)."
  (cond ((stringp value) (substring-no-properties value))
        ((consp value)
         (let* ((copy (list nil)) (end copy))
           (while (consp value)
             (let ((item (pop value)))
               ;; Most of a summary is numbers, symbols and nil.
               (setq end (setcdr end (list (if (or (stringp item) (consp item) (vectorp item))
                                               (romacs-agent-summary--plain item)
                                             item))))))
           (setcdr end (romacs-agent-summary--plain value))
           (cdr copy)))
        ((vectorp value) (vconcat (mapcar #'romacs-agent-summary--plain value)))
        (t value)))

(defun romacs-agent-summary--shared (text)
  "TEXT as a summary carries it: TEXT itself when no text property rides
on it, as a long reply is not copied each time its summary is made; else
a copy without them (`romacs-agent-summary--plain')."
  (if (or (not (stringp text)) (string-empty-p text)
          (and (null (text-properties-at 0 text)) (null (next-property-change 0 text))))
      text
    (substring-no-properties text)))

(defun romacs-agent-summary-said (summary)
  "The first line of SUMMARY's last reply, as written, or nil: a list
asks for it at each draw, so a long one is cut, and no more of it read."
  (let ((reply (romacs-agent-summary-reply summary)))
    (when (and reply (string-match "[^ \t\n]" reply))
      (let* ((start (match-beginning 0))
             (cut (substring reply start (min (length reply) (+ start 256)))))
        (substring cut 0 (string-search "\n" cut))))))

(defun romacs-agent-summary-alternatives (summary)
  "The enabled instances the session SUMMARY says could go on under, with
room (`romacs-agent-alternatives'): read when asked, as room comes back
when a limit resets, with no write to say so."
  (romacs-agent--alternatives (romacs-agent-summary-harness summary)
                              (romacs-agent-summary-provider summary)))

(defun romacs-agent-summary-default-effort (summary)
  "The default effort of the model SUMMARY runs, while it names no effort
of its own: read when asked, never kept, as the model catalogue and
inherited program options can change with no session event
\(`romacs-agent-summary-alternatives')."
  (unless (romacs-agent-summary-effort summary)
    (or (romacs-agent-summary-reported-effort summary)
        (romacs-agent--instance-default-effort
         (romacs-agent-summary-harness summary)
         (romacs-agent-summary-provider summary)
         (or (romacs-agent-summary-model summary)
             (romacs-agent-summary-selected-model summary))))))

(defun romacs-agent-summary--worker (row settled)
  "Worker ROW (`romacs-agent-crew-rows') as data: a
delegated session's by its id, settled with its parent when that is
SETTLED (`romacs-agent-ui--shown-key')."
  (if-let* ((child (plist-get row :session)))
      (let ((data (romacs-agent--without row '(:session))))
        (if (not (and settled (eq (romacs-agent-summary--known 'settled (romacs-agent-summary--owes-p child)) 'settled)))
            data
          (plist-put data :key (romacs-agent-ui--shown-key (plist-get row :key) 'settled (romacs-agent-done-seq child)
                                                           (romacs-agent-failed child)))))
    row))

(defvar romacs-agent-summary--worker-rows (make-hash-table :test #'eq :weakness 'key)
  "Each worker's row as data, by the row, which never changes.")

(defun romacs-agent-summary--workers (rows settled)
  "Worker ROWS as plain data, their session SETTLED or not."
  (mapcar (lambda (row)
            ;; Settled leads also consult the children's current delivery state.
            (if settled (romacs-agent-summary--plain (romacs-agent-summary--worker row t))
              (with-memoization (gethash row romacs-agent-summary--worker-rows)
                (romacs-agent-summary--plain (romacs-agent-summary--worker row nil)))))
          rows))

(defun romacs-agent-summary--crew (summary session)
  "The workers of SESSION, SUMMARY's, counted, whose rows are read when asked."
  (when-let* ((crew (romacs-agent-crew session)) (all (hash-table-count (romacs-agent-crew-rows crew))) ((> all 0)))
    (puthash summary (list crew) romacs-agent-summary--crews)
    (list :all all :live (romacs-agent-crew-count crew 'live) :threads (romacs-agent-crew-count crew 'threads))))

(defun romacs-agent-summary-count (summary kind)
  "How many workers SUMMARY counts of KIND, `:all', `:live', or `:threads'
\(those live a session delegated)."
  (or (plist-get (romacs-agent-summary-crew summary) kind) 0))

(defun romacs-agent-summary-children-rows (summary)
  "SUMMARY's workers as rows of plain data, ranked, a delegated session's by
its :id: as they are now, read once for each version of them."
  (when-let* ((kept (gethash summary romacs-agent-summary--crews)) (rows (romacs-agent-crew-list (car kept))))
    (unless (eq rows (cadr kept))
      (setcdr kept (cons rows (romacs-agent-summary--workers rows (eq (romacs-agent-summary-state-key summary) 'settled)))))
    (cddr kept)))

(cl-defgeneric romacs-agent-summary--entries (source id)
  "SOURCE's session ID, nil when none is known by ID, else with ID nil
every session SOURCE shows, as a list of (ID STAMP KNOWN . MAKE): STAMP
what its summary is made from, the same while it holds; KNOWN what is
known of its parent, which its key reads (`romacs-agent-summary--key')
and no fact of its own says: nil for nothing, `settled' when it is and
the session owes it no end, else t; MAKE a function giving its record or
a `romacs-agent-summary' directly, nil when STAMP is that record.")

(defun romacs-agent-summary--owes-p (session)
  "Whether an end SESSION keeps for its parent is still to be given to it:
as its record says when loaded, else as its row does."
  (if (romacs-agent-loaded (romacs-agent-id session))
      (and (not (romacs-agent-cancelled session))
           (cl-some (lambda (end) (romacs-agent--unacknowledged-p session (car end))) (romacs-agent-ends session)))
    (when-let* ((row (romacs-agent-index-one (romacs-agent-id session)))) (romacs-agent-store-row-owed-p row))))

(defun romacs-agent-summary--known (parent owes)
  "What is known of a session's PARENT (`romacs-agent-summary--parent-known')
as its entry says it, OWES whether the session owes it an end."
  (if (and owes (eq parent 'settled)) t parent))

(defun romacs-agent-summary--loaded-entry (session parent)
  "Loaded SESSION as an entry (`romacs-agent-summary--entries'), stamped by
its record, which its events change (`romacs-agent--summary-stale'), and
made from it: no MAKE.  PARENT is what is known of its parent."
  (list (romacs-agent-id session) session
        (romacs-agent-summary--known parent (and (eq parent 'settled) (romacs-agent-summary--owes-p session)))))

(defun romacs-agent-summary--row-entry (row parent)
  "Session ROW as an entry (`romacs-agent-summary--entries'), stamped by
itself, its record made from it alone (`romacs-agent-store--row-of').
PARENT is what is known of its parent."
  (cl-list* (car row) row (romacs-agent-summary--known parent (romacs-agent-store-row-owed-p row))
            (lambda () (romacs-agent-store--row-of row))))

(defvar romacs-agent-summary--asking nil
  "The sessions whose parents are being asked of: a link back to one asks no more.")

(defun romacs-agent-summary--parent-known (parent)
  "What is known of session PARENT, loaded or by its row, as
`romacs-agent-get' finds it: nil for nothing or no PARENT, `settled' when
its summary says that, else t."
  (cond ((null parent) nil)
        ((member parent romacs-agent-summary--asking) t)
        (t (let ((romacs-agent-summary--asking (cons parent romacs-agent-summary--asking)))
             (when-let* ((summary (romacs-agent-summary parent)))
               (if (eq (romacs-agent-summary-state-key summary) 'settled) 'settled t))))))

(defun romacs-agent-summary--entries-of (sessions rows)
  "Build summary entries for loaded SESSIONS and unloaded ROWS."
  (let ((parents (make-hash-table :test #'equal)))
    (cl-flet ((known (parent)
                (and parent
                     (with-memoization (gethash parent parents) (romacs-agent-summary--parent-known parent)))))
      (append (mapcar (lambda (session)
                        (romacs-agent-summary--loaded-entry
                         session (known (plist-get (romacs-agent-options session) :parent))))
                      sessions)
              (mapcar (lambda (row)
                        (romacs-agent-summary--row-entry row (known (romacs-agent-store-row-parent row))))
                      rows)))))

(defun romacs-agent-summary--own (id)
  "This editor's own entries (`romacs-agent-summary--entries'), the loaded
ones first, as the registry holds them, then those not loaded."
  (if id
      (if-let* ((session (romacs-agent-loaded id)))
          (list (romacs-agent-summary--loaded-entry
                 session (romacs-agent-summary--parent-known (plist-get (romacs-agent-options session) :parent))))
        (and-let* ((row (romacs-agent-index-one id)))
          (list (romacs-agent-summary--row-entry
                 row (romacs-agent-summary--parent-known (romacs-agent-store-row-parent row))))))
    (let ((rows (romacs-agent-index-unloaded)))
      ;; Read after the rows, which may wait.
      (romacs-agent-summary--entries-of (hash-table-values romacs-agent--sessions) rows))))

(cl-defmethod romacs-agent-summary--entries (_source id)
  "This editor's own (`romacs-agent-summary--own')."
  (romacs-agent-summary--own id))

(cl-defgeneric romacs-agent-summary--key (source session known)
  "SESSION's state key (`romacs-agent-ui--states') as SOURCE says it, as
every view of it shows it, KNOWN what is known of its parent.")

(cl-defmethod romacs-agent-summary--key (_source session known)
  "As this editor says it, from SESSION's data (`romacs-agent-ui--shown-key')."
  (romacs-agent-ui--shown-key (romacs-agent-ui--state-key session) known
                              (romacs-agent-done-seq session) (romacs-agent-failed session)))

(defun romacs-agent-summary--user-waits (session doing key offer)
  "What waits on SESSION's user, as (KIND . COUNT): its requests the user
answers (`romacs-agent--user-answers-p'), a `question' when its state
KEY says so, else `approval', while it is DOING `waiting'; and the plan
it OFFERs to proceed with while that waits on the user
\(`romacs-agent-plan-offer-waits'), else `queue-edit' when an edit
holds the head of an idle session's queue."
  (let ((asks (cl-loop for id being the hash-keys of (romacs-agent-approvals session)
                       count (romacs-agent--user-answers-p session id)))
        (editing (and (eq (romacs-agent-state session) 'idle)
                      (eq (romacs-agent-item-held (car (romacs-agent-queue session))) t))))
    (cons (cond ((eq doing 'waiting) (if (eq key 'question) 'question 'approval))
                (offer 'plan)
                (editing 'queue-edit))
          (+ asks (if offer 1 0) (if editing 1 0)))))

(defun romacs-agent-summary--reported-effort (session)
  "The effort SESSION's harness reported for its running model, or nil."
  (when-let* ((reported (plist-get (romacs-agent-driver-state session) :reported-effort))
              ((equal (romacs-agent-model session) (car reported))))
    (cdr reported)))

(defun romacs-agent-summary--turn-confirmed (session)
  "Return t or :false for a loaded turn with an acknowledgment protocol, else nil."
  (when-let* (((memq (romacs-agent-state session) '(running waiting-approval)))
              ((romacs-agent-driver-state session))
              (confirmed (plist-get (romacs-agent--known-driver session) :turn-confirmed)))
    (or (funcall confirmed session) :false)))

(defun romacs-agent-summary--of (source session known)
  "SOURCE's SESSION as a summary (`romacs-agent-summary'), KNOWN what is
known of its parent."
  (let* ((id (romacs-agent-id session))
         (options (romacs-agent-options session))
         (doing (romacs-agent-ui--shown-doing session (romacs-agent-doing session)))
         (key (romacs-agent-summary--key source session known))
         (offer (romacs-agent-plan-offer-waits session))
         (waits (romacs-agent-summary--user-waits session doing key offer))
         (selection (romacs-agent--selection session))
         (summary
          (romacs-agent-summary--plain
           (romacs-agent-summary--new
            :id id :dir (romacs-agent-dir session)
            :harness (romacs-agent-harness session) :provider (romacs-agent-provider session)
            :model (romacs-agent-model session) :title (romacs-agent-title session)
            :cwd (romacs-agent-cwd session) :parent (plist-get options :parent)
            :effort (plist-get options :effort) :plan (plist-get options :plan)
            :resume-at (romacs-agent-resume-time session) :state (romacs-agent-state session)
            :last-time (romacs-agent-last-time session) :cost (romacs-agent-cost session)
            :input-seq (romacs-agent-input-seq session) :done-seq (romacs-agent-done-seq session)
            :seen-seq (romacs-agent-seen-seq session) :settled-seq (romacs-agent-settled-seq session)
            :failed (unless (romacs-agent--going-on-p session) (romacs-agent-failed session))
            :permission-mode (romacs-agent-permission-mode session)
            :context-used (romacs-agent-context-used session)
            :context-window (romacs-agent-context-window session)
            :turn-confirmed (romacs-agent-summary--turn-confirmed session)
            :activity doing :turn-start (romacs-agent-turn-start session)
            :children-summary (romacs-agent-children-summary session)
            :pending-selection (romacs-agent--without (romacs-agent-pending-selection session) '(:timer))
            :waiting-count (hash-table-count (romacs-agent-approvals session))
            :queue-length (romacs-agent-queue-length session)
            :messages (romacs-agent-sent-of session) :queued (romacs-agent-sent-queued session)
            :attached (romacs-agent--attached-p id)
            :plan-offer (romacs-agent-plan-offered session)
            :user-wait-kind (car waits) :user-wait-count (cdr waits)
            :state-key key :watch-unit (romacs-agent-watch-unit session)
            :active-tool (romacs-agent-activity session)
            :selected-model (or (plist-get selection :model) (romacs-agent-model session))
            :reported-effort (romacs-agent-summary--reported-effort session)))))
    (romacs-agent-summary--task summary session (and offer t))))

(defun romacs-agent-tools--wanted-p (session seq &optional summary)
  "Whether SESSION's turn end SEQ is still to be given to its parent: it
is not cancelled, as its SUMMARY says (read when not given), and the end
is not delivered or answered yet."
  (and (not (romacs-agent-summary-cancelled (or summary (romacs-agent-summary-held session))))
       (romacs-agent--unacknowledged-p session seq)))

(defun romacs-agent-tools--any-wanted-p (session &optional summary)
  "Whether any recorded turn end of SESSION is still due to its parent.
When building SUMMARY, pass it with its cancellation flag already set
to avoid recursively building the same summary."
  (cl-some (lambda (end) (romacs-agent-tools--wanted-p session (car end) summary))
           (romacs-agent-ends session)))

(defun romacs-agent-summary--task (summary session offer)
  "SUMMARY of SESSION with what a task record says of it
\(`romacs-agent-tools--task'), OFFER whether the plan it offers waits on
its user: as data, its reply shared, not copied
\(`romacs-agent-summary--shared')."
  (let ((options (romacs-agent-options session)))
    (setf (romacs-agent-summary-plan-offer-waits summary) offer
          (romacs-agent-summary-turns summary) (romacs-agent-turns session)
          (romacs-agent-summary-turns-uncounted summary) (and (gethash session romacs-agent--turns-partial) t)
          (romacs-agent-summary-cancelled summary) (romacs-agent-cancelled session)
          (romacs-agent-summary-crew summary) (romacs-agent-summary--crew summary session)
          (romacs-agent-summary-round-at summary) (romacs-agent-round-at session)
          (romacs-agent-summary-call summary) (romacs-agent-summary--plain (romacs-agent-now session))
          (romacs-agent-summary-objective summary) (romacs-agent-summary--plain (plist-get options :objective))
          (romacs-agent-summary-ask summary)
          (when-let* ((says (plist-get (romacs-agent-driver-state session) :ask-says))
                      ((equal (car says) (car (romacs-agent-asks session)))))
            (romacs-agent-summary--plain says))
          (romacs-agent-summary-role summary) (romacs-agent-summary--plain (plist-get options :role))
          (romacs-agent-summary-worktree summary) (romacs-agent-summary--plain (plist-get options :worktree))
          (romacs-agent-summary-branch summary) (romacs-agent-summary--plain (plist-get options :branch))
          (romacs-agent-summary-conversation summary) (romacs-agent-summary--plain (romacs-agent--native-id session))
          (romacs-agent-summary-requested-model summary) (romacs-agent-summary--plain (plist-get options :model))
          (romacs-agent-summary-wake-rule summary) (romacs-agent-summary--plain (romacs-agent-tools--wake-rule session))
          (romacs-agent-summary-limited summary)
          (romacs-agent-summary--plain (romacs-agent--without (romacs-agent-limited session) '(:moving :moving-since)))
          (romacs-agent-summary-reply summary) (romacs-agent-summary--shared (romacs-agent-reply session))
          (romacs-agent-summary-watches summary) (romacs-agent-summary--plain (romacs-agent-watch-waits session)))
    (cond ((and (plist-get options :parent) (romacs-agent--damaged-ends-p session))
           (setf (romacs-agent-summary-failed summary) t (romacs-agent-summary-reply summary) nil))
          ;; With no parent too, a stopped turn that goes on is no result.
          ((or (romacs-agent--going-on-p session)
               (and (plist-get options :parent)
                    (or (romacs-agent--partial-ends-p session)
                        (and (eq (romacs-agent-state session) 'ended) (not (romacs-agent-cancelled session))
                             (romacs-agent--open-work-p session) (romacs-agent--stopped-work session))
                        (and (eq (romacs-agent-state session) 'idle) (not (romacs-agent-failed session))
                             (romacs-agent-live-subagent-p session t)))))
           (setf (romacs-agent-summary-state summary) 'running (romacs-agent-summary-reply summary) nil)))
    (setf (romacs-agent-summary-undelivered summary)
          (and (plist-get options :parent) (romacs-agent-tools--any-wanted-p session summary)))
    summary))

(defun romacs-agent-summary--remote-doing (state failed asks)
  "What a remote session in STATE (with FAILED and user-answered ASKS) does."
  (cond ((or (eq state 'waiting-approval) (> asks 0)) 'waiting)
        ((memq state '(starting running)) 'working)
        ((and (eq state 'idle) failed) 'failed)
        (t 'idle)))

(defun romacs-agent-summary-from-remote-row (row &optional approvals)
  "Build a `romacs-agent-summary' directly from a service JSON ROW.
APPROVALS, when non-nil, is the live pending approvals hash table for
this remote session."
  (cl-flet ((field (key) (romacs-agent--value (gethash key row))))
    (let* ((id (gethash "id" row))
           (harness (when-let* ((name (field "harness"))) (intern name)))
           (model (field "model"))
           (state (intern (or (field "state") "detached")))
           (key (let ((k (gethash "key" row))) (if (stringp k) (intern k) 'idle)))
           (failed (or (eq (gethash "failed" row) t) (equal (gethash "key" row) "failed")))
           (waiting-count (if approvals (hash-table-count approvals) 0))
           (asks (if (eq romacs-agent-approval-policy 'allow) 0 waiting-count))
           (doing (romacs-agent-summary--remote-doing state failed asks))
           (summary
            (romacs-agent-summary--plain
             (romacs-agent-summary--new
              :id id :harness harness :provider (field "provider")
              :model model :title (field "title") :cwd (field "cwd")
              :parent (field "parent") :effort (field "effort")
              :state state :last-time (field "last_time") :cost (field "cost")
              :input-seq (field "input_seq") :done-seq (or (field "done_seq") 0)
              :seen-seq (field "seen_seq") :settled-seq (field "settled_seq")
              :failed failed
              :context-used (field "context_used")
              :context-window (field "context_window")
              :activity doing :turn-start (field "turn_start")
              :waiting-count waiting-count :queue-length 0
              :user-wait-kind (when (eq doing 'waiting) (if (eq key 'question) 'question 'approval))
              :user-wait-count asks :state-key key
              :active-tool (field "activity") :selected-model model
              :turns 0 :conversation id :wake-rule "end" :objective (field "objective")))))
      (setf (romacs-agent-summary-reply summary) (romacs-agent-summary--shared (field "reply")))
      summary)))

(defun romacs-agent-summary--kept (source entry cache)
  "ENTRY's summary (`romacs-agent-summary--entries'), SOURCE's in CACHE,
kept while its stamp, and what is known of its parent, hold; else made
and kept, as (STAMP KNOWN . SUMMARY)."
  (pcase-let* ((`(,id ,stamp ,known . ,make) entry)
               (kept (gethash id cache)))
    (if (and kept (or (eq (car kept) stamp) (and (consp stamp) (equal (car kept) stamp)))
             (eq (cadr kept) known))
        (cddr kept)
      (let* ((built (if make (funcall make) stamp))
             (summary (if (romacs-agent-summary-p built) built
                        (romacs-agent-summary--of source built known))))
        (cddr (puthash id (cl-list* stamp known summary) cache))))))

(defun romacs-agent-summary-held (session)
  "SESSION's summary (`romacs-agent-summary'), by its id; for a record
held of a session neither loaded nor in the store any more (one gone),
made from that record as it was."
  (or (romacs-agent-summary (romacs-agent-id session))
      (romacs-agent-summary--of nil session (and (plist-get (romacs-agent-options session) :parent) t))))

(defun romacs-agent-summary (id &optional source)
  "Session ID's summary (the `romacs-agent-summary' type), or nil when no
session is known by ID; with ID nil, a list of every session's.  The
sessions are SOURCE's (`romacs-agent-log--source'), by default this
editor's own: one not loaded is read from its row alone, as
`romacs-agent-index-session' makes it, and stays unloaded.
Each is made once, and kept while what it was made from holds.  A list of
every session costs what was ever recorded: `romacs-agent-summary-window',
`romacs-agent-summaries-under' and `romacs-agent-summaries-newest' cost
what they list."
  (romacs-agent-summary--still)
  ;; This editor's own read without a generic's dispatch: views and tools
  ;; read a summary often.
  (let ((cache (romacs-agent-summary--cache source))
        (entries (if (and source (not (romacs-agent-log-local-source-p source)))
                     (romacs-agent-summary--entries source id)
                   (romacs-agent-summary--own id))))
    (if id
        (and entries (romacs-agent-summary--kept source (car entries) cache))
      (mapcar (lambda (entry) (romacs-agent-summary--kept source entry cache)) entries))))

(defun romacs-agent-summary--loaded (&optional parent)
  "The loaded sessions as the registry holds them, or when given PARENT's
children alone (`romacs-agent--children', not to be changed), newest first."
  (if parent (gethash parent romacs-agent--children) (hash-table-values romacs-agent--sessions)))

(defun romacs-agent-summary--listed (sessions rows)
  "The summaries of the loaded SESSIONS, then of the ROWS of others."
  (romacs-agent-summary--still)
  (mapcar (lambda (entry) (romacs-agent-summary--kept nil entry romacs-agent--summaries))
          (romacs-agent-summary--entries-of sessions rows)))

(defun romacs-agent-summaries-under (parent)
  "This editor's summaries of session PARENT's direct children, in the
order `romacs-agent-summary' lists them: the loaded ones, then those
known by their rows, newest first."
  ;; The loaded read after the rows, which may wait.
  (let ((rows (romacs-agent-index-unloaded parent)))
    (romacs-agent-summary--listed (romacs-agent-summary--loaded parent) rows)))

(defun romacs-agent-summaries-newest (limit)
  "This editor's summaries of every loaded session and, newest first, of
the LIMIT newest of the others."
  (let ((rows (romacs-agent-index-unloaded nil limit)))
    (romacs-agent-summary--listed (romacs-agent-summary--loaded) rows)))

(defun romacs-agent-summary-window (limit &optional group words)
  "This editor's summaries of every loaded session and of the unloaded
ones `romacs-agent-index-window' gives for LIMIT, GROUP and WORDS, as
\(:summaries LIST :more MORE :total N :unread UNREAD).  UNREAD is its
STALE; when held (`romacs-agent-index-held') before the store was ever
read, the loaded are listed alone and it is `reading'."
  (let ((window (condition-case err (romacs-agent-index-window limit group words)
                  (romacs-agent-store-unread
                   (if romacs-agent-index-held '(:more 0 :total 0 :stale reading) (signal (car err) (cdr err)))))))
    (list :summaries (romacs-agent-summary--listed (romacs-agent-summary--loaded) (plist-get window :rows))
          :more (plist-get window :more) :total (plist-get window :total) :unread (plist-get window :stale))))

;;; A task's status, as its tools say it
;;
;; Running, waiting with what it waits on (its user, the units and files
;; it watches, its queued messages), limited at its account's usage limit
;; with the reset, failed, cancelled, and completed only when nothing
;; remains: romacs_task_status, romacs_task_list and a wait read it here.

(defun romacs-agent-summary-parent-messages (summary)
  "Return the messages SUMMARY's current parent sent to this session."
  (when-let* ((parent (romacs-agent-summary-parent summary)))
    (seq-filter (lambda (entry) (equal (plist-get entry :from) parent))
                (romacs-agent-summary-messages summary))))

(defun romacs-agent-tools--status (summary)
  "The task status of the session SUMMARY says (`romacs-agent-summary'), in
T3 Code's words: a plan it offers waits on its user as an approval does.
Stopped at its account's usage limit it is limited; idle with what it
waits on (`romacs-agent-tools--waits') it is waiting, not completed."
  (let ((state (romacs-agent-summary-state summary)))
    ;; Another instance can cancel an ended session still loaded here.
    (cond ((or (romacs-agent-summary-cancelled summary)
               (and (eq state 'ended) (romacs-agent--cancelled-on-disk-p (romacs-agent-summary-dir summary))))
           "cancelled")
          ((romacs-agent-tools--asks-user-p summary) "waiting")
          ;; Never started: failed, whatever waits for it, its state saying
          ;; so (not detached).
          ((eq state 'unstarted) "failed")
          ((memq state '(starting running)) "running")
          ;; A limit's stop ends its turn failed: the limit says more, till
          ;; its user settles it.
          ((and (romacs-agent-summary-limited summary) (not (romacs-agent-tools--settled-p summary))) "limited")
          ((romacs-agent-summary-failed summary) "failed")
          ;; Its turn over, the tasks it delegated still at work: its own
          ;; task is not done (T3 Code's waiting_for_children), whatever
          ;; else it waits on.
          ((romacs-agent-tools--delegates-working-p summary) "running")
          ((romacs-agent-tools--waits summary) "waiting")
          ((or (> (romacs-agent-summary-turns summary) 0)
               ;; Not counted: a turn's end says there was one.
               (and (romacs-agent-summary-turns-uncounted summary) (> (romacs-agent-summary-done-seq summary) 0)))
           "completed")
          ((eq state 'ended) "failed")
          (t (symbol-name state)))))

(defun romacs-agent-tools--delegates-working-p (summary &optional sessions-only)
  "Whether a task the session SUMMARY says delegated will yet wake that
session with its end: it is at work, or its end waits to be delivered.
A turn of the session's ending then is not its own task's end.  Only a
task whose every end wakes it (rule end or all) counts: one that wakes
it only on failure, or never, may end and leave it asleep.  A harness
subagent counts while its own background task is still running, unless
SESSIONS-ONLY (an older end with no such worker of its own)."
  (romacs-agent-crew-held-p
   (car (gethash summary romacs-agent-summary--crews))
   (lambda (row)
     (if (plist-get row :subagent)
         (and (not sessions-only)
              (> (or (romacs-agent--subagent-expiry row (romacs-agent-summary-last-time summary) t) 0)
                 (float-time)))
       (when-let* ((id (plist-get row :id)) (child (romacs-agent-summary id)))
         (and (member (or (romacs-agent-summary-wake-rule child) "end") '("end" "all"))
              (or (romacs-agent-tools--at-work-p child)
                  ;; Ended, its end not yet in this session's harness.
                  (romacs-agent-summary-undelivered child))))))))

(defun romacs-agent-tools--waits (summary)
  "What the task SUMMARY says waits on besides its user, as (:units UNITS
:files FILES :queued COUNT), each key only with some: the units and files
it watches (`romacs-agent-watch-waits') and its queued messages.  Nil
when nothing does."
  (let ((queued (or (romacs-agent-summary-queue-length summary) 0)))
    (append (romacs-agent-summary-watches summary) (and (> queued 0) (list :queued queued)))))

(defun romacs-agent-tools--settled-p (summary)
  "Whether the session SUMMARY says is settled (`romacs-agent-settled-p')."
  (when-let* ((settled (romacs-agent-summary-settled-seq summary)))
    (or (eql settled romacs-agent--inactive-settlement)
        (>= settled (max (or (romacs-agent-summary-input-seq summary) 0)
                         (or (romacs-agent-summary-done-seq summary) 0))))))

(defun romacs-agent-tools--asks-user-p (summary)
  "Whether SUMMARY waits on approval, a plan decision or a queue edit."
  (or (eq (romacs-agent-summary-state summary) 'waiting-approval)
      (eq (romacs-agent-summary-user-wait-kind summary) 'queue-edit)
      (and (romacs-agent-summary-plan-offer-waits summary) t)))

(defun romacs-agent-tools--goes-by-itself-p (summary status)
  "Whether the task SUMMARY says, its status STATUS, goes on with no one
acting: running, or waiting not on its user with messages queued, which
run before any watch of its fires."
  (or (equal status "running")
      (and (equal status "waiting") (not (romacs-agent-tools--asks-user-p summary))
           (plist-get (romacs-agent-tools--waits summary) :queued) t)))

(defun romacs-agent-tools--at-work-p (summary)
  "Whether the task SUMMARY says is still at its turn's work: it goes by
itself (`romacs-agent-tools--goes-by-itself-p') or waits on its user.  An
\"all\" task that is holds its parent's wake.  Waiting on its watches
alone, its turn is over: its end went to its parent, and a watch that
fires wakes it anew."
  (let ((status (romacs-agent-tools--status summary)))
    (or (romacs-agent-tools--goes-by-itself-p summary status)
        (and (equal status "waiting") (romacs-agent-tools--asks-user-p summary)))))

(defun romacs-agent-tools--waiting-on (summary status)
  "What the task SUMMARY says, its status STATUS, waits on, as a task
record says it: user (approval, question, plan or queue-edit), units, files and
queuedMessages, each only when it waits on some; null unless waiting."
  (if (not (equal status "waiting")) :null
    (let ((waits (romacs-agent-tools--waits summary)) (object (romacs-mcp--object)))
      (when (romacs-agent-tools--asks-user-p summary)
        (puthash "user" (symbol-name (or (romacs-agent-summary-user-wait-kind summary) 'approval)) object))
      (pcase-dolist (`(,key . ,name) '((:units . "units") (:files . "files")))
        (when-let* ((values (plist-get waits key))) (puthash name (vconcat values) object)))
      (when-let* ((queued (plist-get waits :queued))) (puthash "queuedMessages" queued object))
      object)))

(defconst romacs-agent-tools--wake-limit 16000
  "Maximum result length in a wake.  romacs_task_status has the rest.")

(defun romacs-agent-tools--wake-result (id result)
  "RESULT, of task ID, as a wake carries it: whole, or its start and where
the rest is."
  (if (<= (length result) romacs-agent-tools--wake-limit) result
    (format "%s\n[Result cut at %d of %d characters: romacs_task_status with taskId %s has it whole.]"
            (substring result 0 romacs-agent-tools--wake-limit) romacs-agent-tools--wake-limit (length result) id)))

(defun romacs-agent-tools--limit-note (summary)
  "What a wake adds to the end at its usage limit of the session SUMMARY
says: where it could go on."
  (when-let* ((limited (romacs-agent-summary-limited summary)))
    (let ((alternatives (romacs-agent-summary-alternatives summary))
          (model (plist-get limited :model)))
      (format "\n[Usage limit %s%s. %s]"
              (if model (format "for %s on %s" model (plist-get limited :provider))
                (format "on %s" (plist-get limited :provider)))
              (if (plist-get limited :resets)
                  (format-time-string " (resets %b %-d %H:%M)" (seconds-to-time (plist-get limited :resets))) "")
              (if model
                  (let ((lossless (cl-remove-if-not (lambda (a) (plist-get a :lossless)) alternatives))
                        (handoffs (cl-remove-if (lambda (a) (plist-get a :lossless)) alternatives)))
                    (format "Its other models run: romacs_task_switch with taskId and model goes on in place, \
the same conversation%s%s."
                            (if lossless
                                (format ", or with provider (%s) on %s"
                                        (mapconcat (lambda (a) (plist-get a :provider)) lossless ", ") model) "")
                            (if handoffs
                                (format "; %s take a handoff on a brief, on a model of their own"
                                        (mapconcat (lambda (a) (plist-get a :provider)) handoffs ", ")) "")))
              (if alternatives
                  (concat "With room: "
                          (mapconcat (lambda (a) (format "%s (%s)" (plist-get a :provider)
                                                         (if (plist-get a :lossless) "the same conversation moves" "a handoff on a brief")))
                                     alternatives ", ")
                          ". romacs_task_switch with that provider goes on there.")
                "No instance has room."))))))

(defun romacs-agent-summary--stored-failure-reason (summary)
  "Read host failure reason for an unloaded failed SUMMARY, or nil."
  (when-let* ((dir (romacs-agent-summary-dir summary))
              (status (romacs-agent--dir-status dir)))
    (romacs-agent--host-failure-reason (romacs-agent--value (gethash "failed" status)))))

(defun romacs-agent-summary-failure-reason (summary)
  "Short reason SUMMARY's last turn failed, or nil.
Usage limits and interruptions return nil here."
  (and (not (romacs-agent-summary-limited summary))
       (not (romacs-agent-summary-cancelled summary))
       (let ((failed (romacs-agent-summary-failed summary)))
         (cond ((and (stringp failed) (not (string-blank-p failed))) failed)
               ((and failed (eq (romacs-agent-summary-state summary) 'unstarted))
                (or (romacs-agent--failure-reason (romacs-agent-summary-reply summary))
                    (and (eq failed 'stored) (romacs-agent-summary--stored-failure-reason summary))))
               ((eq failed 'stored) (romacs-agent-summary--stored-failure-reason summary))))))

(defun romacs-agent-tools--failure-in-reply-p (reason reply)
  "Whether REPLY already states failure REASON (or its truncated prefix)."
  (or (string-search reason reply)
      (and (string-suffix-p "…" reason)
           (> (length reason) 1)
           (string-search (substring reason 0 (1- (length reason))) reply))))

(defun romacs-agent-tools--failure-note (summary end)
  "Leading failure-reason line for END of SUMMARY, or nil."
  (when-let* (((not (romacs-agent-summary-limited summary)))
              (reason (nth 2 end))
              ((and (stringp reason) (not (string-blank-p reason))))
              ((not (romacs-agent-tools--failure-in-reply-p reason (or (nth 1 end) "")))))
    (format "[Failed: %s]" reason)))

(defun romacs-agent-tools--wake-result-of (summary end)
  "What the wake of the turn END of the session SUMMARY says, says of its
result: with its failure reason or where it could go on at a limit, then,
never cut, which of its parent's messages its turn had
\(`romacs-agent-sent-read-note')."
  (let* ((reply (or (nth 1 end) ""))
         (note (romacs-agent-tools--failure-note summary end))
         (body (cond ((and note (not (string-empty-p reply))) (concat note "\n" reply))
                     (note)
                     (t (concat reply (and (nth 2 end) (romacs-agent-tools--limit-note summary)))))))
    (concat (romacs-agent-tools--wake-result (romacs-agent-summary-id summary) body)
            (romacs-agent-sent-read-note (romacs-agent-summary-parent-messages summary) (car end)))))

(defun romacs-agent-tools--end-state (summary end)
  "What a wake says of the turn END, (SEQ RESULT FAILED), of the session
SUMMARY says, as its status says it: failed; waiting, its last end while
the plan it offers waits on its user; else completed."
  (cond ((nth 2 end) "failed")
        ((and (romacs-agent-summary-plan-offer-waits summary)
              (eql (car end) (romacs-agent-summary-done-seq summary))) "waiting")
        (t "completed")))

(defun romacs-agent-tools--limit-object (summary)
  "The last end at its instance's usage limit of the session SUMMARY says,
with when it resets, when it resumes by itself (resumesAt, null when it
does not) and the instances that have room, as a task record says it; or
null."
  (if-let* ((limited (romacs-agent-summary-limited summary)))
      (romacs-mcp--object
       "provider" (plist-get limited :provider) "model" (or (plist-get limited :model) :null)
       "text" (or (plist-get limited :text) :null)
       "window" (or (plist-get limited :window) :null) "resets" (or (plist-get limited :resets) :null)
       "resumesAt" (or (romacs-agent-summary-resume-at summary) :null)
       "alternatives" (vconcat (mapcar (lambda (a) (romacs-mcp--object "provider" (plist-get a :provider)
                                                                       "lossless" (if (plist-get a :lossless) t :false)))
                                       (romacs-agent-summary-alternatives summary))))
    :null))

(defun romacs-agent-summary--project-directory (cwd)
  "A project's abbreviated directory for CWD."
  (abbreviate-file-name (directory-file-name (expand-file-name (or cwd "~")))))

(provide 'romacs-agent-summary)
;;; romacs-agent-summary.el ends here
