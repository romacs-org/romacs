;;; romacs-agent-status.el --- State and rank of sessions and their workers  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The board, chat header and task summaries all classify sessions here.
;; Read worker rows as the last event batch left them: a session's crew.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-drivers)
(require 'romacs-agent-ends)
(require 'romacs-agent-watch-state)

(defvar romacs-agent-ui--unloaded-waiting (make-hash-table :test #'equal)
  "Persisted session IDs with live descendants, updated by the worker batch.")

(defun romacs-agent-ui--put-unloaded-waiting (id live)
  "Say whether session ID, not loaded, waits on a worker LIVE
\(`romacs-agent-ui--unloaded-waiting'): its summary's state follows."
  (if live (puthash id t romacs-agent-ui--unloaded-waiting) (remhash id romacs-agent-ui--unloaded-waiting))
  (romacs-agent--summary-stale id))

(defconst romacs-agent-ui--states
  (seq-map-indexed
   (lambda (state rank) (append state (list rank)))
   '((approval approval "Needs approval" romacs-working-waiting)
     (question question "Asks you" romacs-working-waiting)
     (failed failure "Failed" romacs-agent-error)
     (working working "Working" romacs-agent-running)
     (waiting waiting "Waiting on its workers" romacs-agent-running)
     (queued queued "Waiting on its queued messages" romacs-agent-running)
     (watching watching "Waiting on job" romacs-agent-running)
     (limited limited "At its usage limit" romacs-agent-limited)
     (completed completed "Completed" romacs-agent-done)
     ;; Nothing to say: no glyph.
     (idle nil "Idle" romacs-agent-dim)
     (detached detached "Detached" romacs-agent-dim)
     (unstarted failure "Never started" romacs-agent-error)
     (ended ended "Ended" romacs-agent-dim)
     (history history "History" romacs-agent-dim)
     (settled nil "Settled" romacs-agent-dim)))
  "Every state a session or its worker is in, as (KEY GLYPH WORD FACE
RANK), GLYPH its mark's role (`romacs-agent-glyph-alist'), RANK its
place here.")

(defconst romacs-agent-ui--live-keys '(approval question working waiting queued watching)
  "The states something still goes on in.")

(defun romacs-agent-ui--state-of (key &optional unit)
  "The state KEY names, with words for UNIT when watching it."
  (let ((state (assq key romacs-agent-ui--states)))
    (if (and (eq key 'watching) unit)
        (pcase-let ((`(,name ,glyph ,_ ,face ,rank) state))
          (list name glyph (romacs-agent-watch-label unit) face rank))
      state)))

(defun romacs-agent-ui--rank (key)
  (nth 4 (romacs-agent-ui--state-of key)))

(defun romacs-agent-ui--news-p (key)
  "Whether state KEY reports news about a turn or its workers."
  (and (not (memq key '(queued watching)))
       (< (romacs-agent-ui--rank key) (romacs-agent-ui--rank 'idle))))

;;; A session's workers
;;
;; What a worker does is one new row and a new count, however many others
;; there are.  A list of them all, by rank, is made for who asks.

(cl-defstruct (romacs-agent-crew (:constructor romacs-agent-crew--make) (:copier nil))
  "The workers under a session: their ROWS (`romacs-agent-ui--child-row',
or a harness's task's) by key (`romacs-agent-crew-key'), never changed once
here, and how many there are of each kind (COUNTS,
`romacs-agent-crew--kinds').  VERSION is another number each time they
change, and no other crew's.  CHANGES is (VERSION . ((OLD . NEW) ...)),
what changed since that version, or nil when all were read anew.  RANKED
is (VERSION . ROWS), the list last made.  PENDING are the delegated
sessions heard of since their rows were made.  HOLDER is the key of the
worker that last held the session up (`romacs-agent-crew-held-p')."
  (rows (make-hash-table :test #'equal)) (counts (make-hash-table :test #'eq))
  (version 0) changes ranked (pending (make-hash-table :test #'eq)) holder)

(defvar romacs-agent-crew--versions 0
  "How many versions of crews there were.")

(defun romacs-agent-crew-key (row)
  "The key of worker ROW: a delegated session's, or its tool's id."
  (if-let* ((id (plist-get row :id))) (cons 'session id) (plist-get row :tool)))

(defun romacs-agent-crew--kinds (row)
  "The kinds worker ROW, or nil, counts as: what it wants of the user or
that it `failed', whether it is one of the `threads' or `subagents' at
work, and whether it is `live'."
  (let* ((key (plist-get row :key)) (live (memq key romacs-agent-ui--live-keys)))
    (delq nil (list (and (memq key '(approval question failed)) key)
                    (cond ((plist-get row :id) (and live 'threads))
                          ;; A command the harness runs is no subagent.
                          ((and (eq key 'working) (plist-get row :subagent)) 'subagents))
                    (and live 'live)))))

(defun romacs-agent-crew--tally (counts old row)
  "Count ROW in COUNTS where OLD was, or nil for none.
Whether that changed any."
  (let ((was (romacs-agent-crew--kinds old)) (is (romacs-agent-crew--kinds row)))
    (unless (equal was is)
      (dolist (kind was) (cl-decf (gethash kind counts)))
      (dolist (kind is) (cl-incf (gethash kind counts 0)))
      t)))

(defun romacs-agent-crew-count (crew kind)
  "How many of CREW, or nil, are of KIND."
  (if crew (gethash kind (romacs-agent-crew-counts crew) 0) 0))

(defun romacs-agent-crew--now (crew changes)
  "Give CREW its next version, which has CHANGES, or nil for all."
  (setf (romacs-agent-crew-version crew) (cl-incf romacs-agent-crew--versions)
        (romacs-agent-crew-changes crew) changes
        (romacs-agent-crew-ranked crew) nil)
  (clrhash (romacs-agent-crew-pending crew))
  crew)

(defun romacs-agent-crew-fill (crew rows)
  "Have CREW be ROWS alone, and return it."
  (let ((table (romacs-agent-crew-rows crew)) (counts (romacs-agent-crew-counts crew)))
    (clrhash table)
    (clrhash counts)
    (dolist (row rows)
      (puthash (romacs-agent-crew-key row) row table)
      (romacs-agent-crew--tally counts nil row))
    (romacs-agent-crew--now crew nil)))

(defun romacs-agent-crew-change (crew news)
  "Say NEWS in CREW, each (KEY . ROW), ROW nil for one not shown yet.
Whether that changed any count.  Only a full read finds a worker gone."
  (let ((table (romacs-agent-crew-rows crew)) (changes nil) (counted nil))
    (pcase-dolist (`(,key . ,row) news)
      (when row
        (let ((old (gethash key table)))
          (when (romacs-agent-crew--tally (romacs-agent-crew-counts crew) old row) (setq counted t))
          (puthash key row table)
          (push (cons old row) changes))))
    (when changes (romacs-agent-crew--now crew (cons (romacs-agent-crew-version crew) changes)))
    counted))

(defun romacs-agent-crew-all (crew)
  "The rows of CREW, or nil, in no order."
  (and crew (hash-table-values (romacs-agent-crew-rows crew))))

(defun romacs-agent-crew-held-p (crew holds)
  "Whether HOLDS, called with a row, is true of any of CREW, or nil.
The one it was true of last is asked first: the others, those live before
the rest, only once it is no more, and only until one is."
  (when crew
    (let ((last (gethash (romacs-agent-crew-holder crew) (romacs-agent-crew-rows crew))))
      (or (and last (funcall holds last) t)
          (let* ((rows (romacs-agent-crew-all crew))
                 (found (cl-loop for live in '(t nil)
                                 thereis (seq-find (lambda (row)
                                                     (and (eq live (and (memq (plist-get row :key) romacs-agent-ui--live-keys) t))
                                                          (funcall holds row)))
                                                   rows))))
            (setf (romacs-agent-crew-holder crew) (and found (romacs-agent-crew-key found)))
            (and found t))))))

(defun romacs-agent-crew--place (row)
  "What ROW is ranked by: its state, the last heard of first, then a
delegated session before a harness's task, and their ids."
  (let ((id (plist-get row :id)))
    (list (romacs-agent-ui--row-rank row) (- (or (plist-get row :time) 0)) (if id 0 1) (or id (plist-get row :tool)))))

(defun romacs-agent-crew-list (crew)
  "The rows of CREW as the header and menu rank them, not to be changed.
Sorted when asked, once for each version of them."
  (let ((version (romacs-agent-crew-version crew)))
    (cdr (if (eql version (car (romacs-agent-crew-ranked crew))) (romacs-agent-crew-ranked crew)
           (setf (romacs-agent-crew-ranked crew)
                 (cons version (sort (romacs-agent-crew-all crew) :key #'romacs-agent-crew--place :lessp #'value<)))))))

(defun romacs-agent-children-rows (session)
  "The ranked rows of SESSION's workers (`romacs-agent-crew-list')."
  (when-let* ((crew (romacs-agent-crew session))) (romacs-agent-crew-list crew)))

(defun romacs-agent-ui--workers-live-p (session)
  "Whether one of SESSION's workers still goes on."
  (or (> (romacs-agent-crew-count (romacs-agent-crew session) 'live) 0)
      (and (not (gethash (romacs-agent-id session) romacs-agent--sessions))
           (gethash (romacs-agent-id session) romacs-agent-ui--unloaded-waiting))))

(defun romacs-agent-ui--state-key (session)
  "SESSION's state key (`romacs-agent-ui--states'), from its data alone:
its workers' as their rows were last made.  What goes on comes first,
then a settled session says nothing more.  A delegated session's
completion went to its parent: not news to the user."
  (let* ((state (romacs-agent-state session))
         (next (not (or (eq state 'ended) (romacs-agent-failed session) (romacs-agent-cancelled session)))))
    (cond ((eql (romacs-agent-settled-seq session) romacs-agent--inactive-settlement) 'settled)
          ((eq state 'waiting-approval)
           (let ((questions (romacs-agent-questions session)))
             (if (and questions (not (seq-difference (romacs-agent-asks session) questions))) 'question 'approval)))
          ((romacs-agent--going-on-p session) 'working)
          ;; Its turn ended failed at the limit: the limit says more.
          ((and (romacs-agent-limited session) (not (memq state '(starting running)))
                (not (romacs-agent-cancelled session)) (not (romacs-agent-settled-p session)))
           'limited)
          ;; Cancelled, its failure is the user's own doing.
          ((and (romacs-agent-failed session) (romacs-agent-unseen-p session) (not (romacs-agent-cancelled session)))
           'failed)
          ((and (memq state '(starting running)) (romacs-agent--background-waiting-p session))
           (if (romacs-agent-watch-unit session) 'watching 'waiting))
          ((memq state '(starting running)) 'working)
          ((romacs-agent-plan-offer-waits session) 'question)
          ((eq state 'history) 'history)
          ;; Failed or cancelled, what its next turns wait on says less.
          ((and next (> (or (romacs-agent-queue-length session) 0) 0)) 'queued)
          ((and next (romacs-agent-watch-waits session)) 'watching)
          ((romacs-agent-ui--workers-live-p session) 'waiting)
          ((romacs-agent-settled-p session) 'settled)
          ((romacs-agent-cancelled session) 'ended)
          ((eq state 'detached) 'detached)
          ((eq state 'unstarted) 'unstarted)
          ((and (romacs-agent-unseen-p session) (not (romacs-agent-failed session))
                (not (plist-get (romacs-agent-options session) :parent)))
           'completed)
          ((eq state 'ended) 'ended)
          (t 'idle))))

(defun romacs-agent-ui--shown-doing (session doing)
  "What SESSION is DOING (`romacs-agent-doing') as every view shows it: one
whose stopped turn goes on elsewhere is at work, as its state key says."
  (if (and (memq doing '(failed idle)) (romacs-agent--going-on-p session)) 'working doing))

(defun romacs-agent-ui--shown-key (key parent done failed)
  "A session's state KEY (`romacs-agent-ui--state-key') as every view shows
it: a delegated one whose PARENT is known and whose turn ended well
\(DONE past 0, not FAILED) is done, where its parent's user reads it.
PARENT is `settled' when nothing is left to read there: what ended with no
failure is settled with it."
  (cond ((or failed (null parent)) key)
        ((and (eq parent 'settled) (memq key '(idle completed ended))) 'settled)
        ((and (eq key 'idle) (> done 0)) 'completed)
        (t key)))

;; Work goes on until its end is told.  That nothing was heard of it says
;; nothing about its health: only that there is nothing to see move.
(defconst romacs-agent-ui--silent-after 30
  "Seconds after which work that told of itself and fell silent is shown quiet.")

(defun romacs-agent-ui-silent-p (time)
  "Whether work that last told of itself at TIME is silent now.
With no such time it never did, and most never do: it works until its end."
  (and (numberp time) (>= (- (float-time) time) romacs-agent-ui--silent-after)))

(defun romacs-agent-ui--status-key (word)
  "A task's status WORD, as `romacs-agent-tools--status' or a harness
task's row says it, as a state key."
  (pcase word
    ((or "running" "starting") 'working)
    ("waiting" 'approval)
    ("limited" 'limited)
    ("failed" 'failed)
    ("completed" 'completed)
    ((or "idle" "detached") (intern word))
    (_ 'ended)))

;; A row's :key is its state's (`romacs-agent-ui--states'), made with
;; the rows: drawing, ranking and its parent's state only read it.

(defun romacs-agent-ui--child-row (child)
  "Delegated session CHILD as a row: its :id, its state's :key, and the one it
shows once nothing goes on in it, :inactive.  Its :harness and :model
are those it runs on now.  Settled while something goes on in it, :going is
that state.  :started, :ended and :resets are times, if known."
  (let* ((state (romacs-agent-ui--state-key child))
         (settled (romacs-agent-settled-p child))
         (key (if settled 'settled state))
         (unit (and (eq key 'watching) (romacs-agent-watch-unit child))))
    (list :session child :id (romacs-agent-id child) :key key :inactive (romacs-agent-ui--inactive-key child key)
          :going (and settled (memq state romacs-agent-ui--live-keys) state)
          :started (romacs-agent-created child) :ended (romacs-agent-ended-at child)
          :resets (and (eq key 'limited) (plist-get (romacs-agent-limited child) :resets))
          :title (romacs-agent-title child) :time (romacs-agent-last-time child)
          :harness (romacs-agent-harness child)
          :model (or (romacs-agent-model child) (plist-get (romacs-agent-options child) :model))
          :unit unit :activity (and unit (nth 2 (romacs-agent-ui--state-of key unit))))))

(defun romacs-agent-ui--inactive-key (session key)
  "The state SESSION, whose state is KEY, shows once nothing goes on in it."
  (cond ((or (memq key '(failed unstarted)) (romacs-agent-failed session)) 'failed)
        ((> (romacs-agent-done-seq session) 0) 'completed)
        (t 'idle)))

(defun romacs-agent-ui--row-key (row)
  "Harness task ROW's state key, by its status: a failure is news until a
turn of its session starts, a completion never (its session's turn tells it)."
  (let ((key (romacs-agent-ui--status-key (plist-get row :state))))
    (if (or (eq key 'completed) (and (eq key 'failed) (not (plist-get row :unseen)))) 'idle key)))

(defun romacs-agent-ui--row-rank (row)
  (romacs-agent-ui--rank (plist-get row :key)))

(provide 'romacs-agent-status)
;;; romacs-agent-status.el ends here
