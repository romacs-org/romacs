;;; romacs-agent-workers.el --- Track work under a session and refresh its rows  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A worker event changes one session. At the end of the batch refresh
;; its rows, then tell its parent and the views that follow them.
;; romacs-agent-ui.el connects these handlers to the session hooks.

;;; Code:

(require 'cl-lib)
(require 'keymap-popup)
(require 'subr-x)
(require 'seq)
(require 'romacs-agent-status)
(require 'romacs-agent-summary)
(require 'romacs-agent-rows)
(require 'romacs-agent-index)
(require 'romacs-agent-fold)
(require 'romacs-agent-log-core)
(require 'romacs-agent-notify)
(require 'romacs-agent-log-blocks)
(require 'romacs-agent-log-header)
(require 'romacs-agent-ui-marks)
(require 'romacs-agent-glyphs)

;;; What runs under a session
;;
;; A session's delegated tasks and its harness's own subagents, as rows for
;; the actions menu and a line for the header.  Both are made here, once per
;; batch of the events that change them: drawing only reads them.

(defvar romacs-agent-ui--children-changed (make-hash-table :test #'eq)
  "Sessions to refresh, each with (ORIGIN . WORKER).
WORKER is the one tool id or child that changed, nil for a full refresh.")
(defvar romacs-agent-ui--flushing nil
  "The batch being drawn, separate from changes queued while drawing.")
(defvar romacs-agent-ui--children-timer nil)

(defvar romacs-agent-ui-changed-hook nil
  "Run once per batch of events that may change sessions' states.
The agent board and chat headers follow.")

(defun romacs-agent-ui--batch ()
  "At the end of a batch, refresh changed rows and run
`romacs-agent-ui-changed-hook'."
  (unless romacs-agent-ui--children-timer
    (setq romacs-agent-ui--children-timer (run-at-time 0 nil #'romacs-agent-ui--children-flush))))

(defvar romacs-agent-ui--live-change nil
  "Non-nil while following a live event, including its later row updates.")

(defvar romacs-agent-ui--announced (make-hash-table :test #'eq :weakness 'key)
  "Each session's last transition key, including a retry of an unseen failure.")

(defun romacs-agent-ui--children-changed (session &optional reset worker)
  "Refresh SESSION's rows at batch end, after any replay catches up.
RESET starts a silent `baseline' on restore or catch-up, or marks a
subsequent completion `live' before that first row refresh.
Otherwise a live change takes precedence over a sibling's catch-up.
Give WORKER only when the change is confined to that tool or child."
  (unless (or (romacs-agent--replaying-p session)
              (eq romacs-agent-event-functions romacs-agent-replay-worker-functions))
    (let* ((pending (gethash session romacs-agent-ui--children-changed))
           (origin (cond (reset reset)
                         ((eq (car pending) 'baseline) 'baseline)
                         ((or romacs-agent-ui--live-change (eq (car pending) 'live)) 'live)
                         (t 'silent)))
           (one (or (not pending) (eq worker (cdr pending))
                    (and (stringp worker) (equal worker (cdr pending))))))
      (puthash session (cons origin (and one worker)) romacs-agent-ui--children-changed))
    (romacs-agent-ui--batch)))

(defun romacs-agent-ui--children-flush ()
  (setq romacs-agent-ui--children-timer nil)
  (let ((romacs-agent-ui--flushing (copy-hash-table romacs-agent-ui--children-changed))
        live silent)
    (maphash (lambda (session change)
               (if (eq (car change) 'live) (push session live) (push session silent)))
             romacs-agent-ui--children-changed)
    (clrhash romacs-agent-ui--children-changed)
    (when silent
      (let ((romacs-agent-ui--live-change nil))
        (romacs-agent-ui--flush-rows silent)))
    (when live
      (let ((romacs-agent-ui--live-change t))
        (romacs-agent-ui--flush-rows live)))
    ;; While a start restores, its views are told once, by the batch its
    ;; end runs (`romacs-agent-restored-hook'): not a turn of its loading
    ;; at a time, each redrawing every row.
    (unless romacs-agent--restoring (romacs-agent--run-hook 'romacs-agent-ui-changed-hook))))

(defun romacs-agent-ui--flush-rows (sessions)
  "Make SESSIONS' rows again; their headers and an open actions menu
follow, and the parent of one whose state that changed, in the next batch."
  (dolist (session sessions)
    (let* ((owner (or (romacs-agent-loaded (romacs-agent-id session)) session))
           (romacs-agent-ui--live-change (and romacs-agent-ui--live-change (eq session owner))))
      (romacs-agent-ui--summarize-children owner)
      (when (eq owner session)
        (romacs-agent--run-hook 'romacs-agent-worker-rows-functions owner))
      (when (romacs-agent-ui--worker-state-moved-p owner)
        (romacs-agent-ui--parent-changed owner))
      (romacs-agent-ui--header-refresh owner)
      ;; Its chat's actions menu, when open, lists its workers as they are.
      (when-let* ((buffer (gethash (romacs-agent-id owner) romacs-agent-log--chats))
                  ((buffer-live-p buffer))
                  ((buffer-live-p keymap-popup--buffer))
                  ((eq buffer (plist-get (keymap-popup--session-state keymap-popup--buffer) :source))))
        (keymap-popup--refresh keymap-popup--buffer)))))

(defun romacs-agent-ui--parent-changed (session &optional event)
  "Queue SESSION's parent, including a parent known only to the store: not
while SESSION replays, as its catching up does (`romacs-agent-ui--caught-up')."
  (when-let* (((not (romacs-agent--replaying-p session)))
              (id (plist-get (romacs-agent-options session) :parent))
              (parent (romacs-agent-get id t)))
    ;; After attach, the old rows can still say waiting even if the child
    ;; finished during replay.  Only a live completion can end that wait.
    (romacs-agent-ui--children-changed
     parent (and romacs-agent-ui--live-change (eq (plist-get event :type) 'done)
                 (eq (gethash parent romacs-agent-ui--announced) 'waiting) 'live)
     session)))

(defun romacs-agent-ui--worker-state-moved-p (session)
  "Announce SESSION's state or update its persisted projection's liveness."
  (let ((id (romacs-agent-id session)))
    (if (eq (gethash id romacs-agent--sessions) session)
        (progn
          (romacs-agent-ui--put-unloaded-waiting id nil)
          (romacs-agent-ui--announce session))
      (let ((previous (gethash id romacs-agent-ui--unloaded-waiting))
            (live (and (romacs-agent-ui--live-rows-p (romacs-agent-children-rows session)) t)))
        (romacs-agent-ui--put-unloaded-waiting id live)
        (not (eq previous live))))))

(defun romacs-agent-ui--track-subagent (session event)
  "Keep what tool EVENT says of SESSION's harness's own subagents."
  (let* ((id (plist-get event :id)) (row (romacs-agent-ui-worker session id))
         (parent (plist-get event :parent))
         (name (plist-get event :name)) (time (plist-get event :time)))
    (pcase (plist-get event :state)
      ('started
       (cond ((plist-get (romacs-agent-ui-worker session parent) :subagent)
              (romacs-agent-ui--track-task
               session (list :id parent :state 'progress :activity name :time time
                             :name name :input (plist-get event :input))))
             ((and (stringp id) (not row) (not parent))
              (when-let* ((meta (romacs-agent-ui--subagent-meta session event)))
                (romacs-agent-ui--track-task
                 session (list :id id :state 'started :subagent t :time time :seq (plist-get event :seq)
                               :title (plist-get meta :title)))))))
      ;; A background task ends by its own notice.
      ((or 'completed 'failed)
       (when (and row (plist-get row :subagent) (not (plist-get row :task)))
         (romacs-agent-ui--track-task session event))))))

(defun romacs-agent-ui--task-state (state)
  "A harness task's end STATE in a card's words."
  (pcase state ('completed "completed") ('failed "failed") (_ "cancelled")))

(defvar romacs-agent-ui--task-tools (make-hash-table :test #'eq :weakness 'key)
  "Each session's running harness tasks: a table of task id to the tool id
whose row runs it.  A task's event finds its row by it, not by a scan.")

(defun romacs-agent-ui--task-tools (session)
  "SESSION's table of running harness tasks (`romacs-agent-ui--task-tools')."
  (or (gethash session romacs-agent-ui--task-tools)
      (let ((tasks (make-hash-table :test #'equal)))
        (when-let* ((rows (romacs-agent-subagents session)))
          (maphash (lambda (id row)
                     (when-let* ((task (plist-get row :task))) (puthash task id tasks)))
                   rows))
        (puthash session tasks romacs-agent-ui--task-tools))))

(defun romacs-agent-ui--forget-task (session row)
  "ROW no longer runs its task: SESSION's index forgets it."
  (when-let* ((task (plist-get row :task)))
    (remhash task (romacs-agent-ui--task-tools session))))

(defun romacs-agent-ui--progress-row (row event)
  "Keep EVENT's plain activity on ROW and draw any tool like a chat call."
  (let* ((name (plist-get event :name))
         (input (plist-get event :input))
         (text (and name (hash-table-p input)
                    (romacs-agent-log--call-row (romacs-agent-rows-name name) input))))
    (setq row (plist-put row :activity-row text))
    (setq row (plist-put row :activity (plist-get event :activity)))
    (plist-put row :time (or (plist-get event :time) (plist-get row :time)))))

(defun romacs-agent-ui--task-row (row event)
  "Return worker ROW with the lifecycle change described by EVENT.
A row that starts keeps the record it started at, :since.  An end only
inferred (:inferred, `romacs-agent-ui-end-workers-but') gives way to the
harness's own report of it."
  (let ((row (copy-sequence row))
        (state (plist-get event :state)))
    (pcase state
      ('started
       (when (plist-get event :subagent)
         (setq row (plist-put (plist-put row :subagent t) :hidden nil)))
       (unless (equal (plist-get row :state) "running")
         (setq row (plist-put row :activity-row nil))
         (setq row (plist-put (plist-put (plist-put (plist-put row :activity nil) :started (plist-get event :time))
                                         :since (plist-get event :seq))
                              :inferred nil)))
       (when (and (not (plist-get row :title)) (plist-get event :title))
         (setq row (plist-put row :title (plist-get event :title))))
       (setq row (plist-put row :state "running"))
       (setq row (plist-put row :unseen nil))
       (plist-put row :task (plist-get event :task)))
      ('backgrounded (plist-put row :hidden nil))
      ('progress
       (if (equal (plist-get row :state) "running")
           (romacs-agent-ui--progress-row row event)
         row))
      ;; Ended once: a second notice of its end (its status update, then
      ;; its notification) leaves it as it ended.
      ((or 'completed 'failed 'stopped)
       (if (or (equal (plist-get row :state) "running") (plist-get row :inferred))
           (plist-put (plist-put (plist-put (plist-put (plist-put row :task nil) :inferred nil)
                                            :state (romacs-agent-ui--task-state state))
                                 :unseen (eq state 'failed))
                      :time (or (plist-get event :time) (plist-get row :time)))
         row))
      (_ row))))

(defun romacs-agent-ui--track-task (session event)
  "Keep what task EVENT says of the work SESSION's harness runs under a tool
call: its subagents, and commands.  The task's row is its tool's, made
here for a tool that is not a subagent's: hidden while it runs in the
foreground, as the tool's own card shows it."
  (let* ((table (romacs-agent-subagents session))
         (task (plist-get event :task))
         (id (or (plist-get event :id) (and task (gethash task (romacs-agent-ui--task-tools session)))))
         (old (and id table (gethash id table)))
         (state (plist-get event :state)))
    (when (and id (or old (memq state '(started completed failed stopped))))
      (let ((row (romacs-agent-ui--task-row
                  (or old (list :tool id :state "running" :since (plist-get event :seq)
                                :time (plist-get event :time) :started (plist-get event :time)
                                :title (plist-get event :title) :subagent (plist-get event :subagent)
                                :hidden (not (plist-get event :background))))
                  event)))
        (unless (equal old row)
          (unless table (setq table (setf (romacs-agent-subagents session) (make-hash-table :test #'equal))))
          (when (and old (not (equal (plist-get old :task) (plist-get row :task))))
            (romacs-agent-ui--forget-task session old))
          (when (and (eq state 'started) task) (puthash task id (romacs-agent-ui--task-tools session)))
          (puthash id row table)
          (romacs-agent-ui--children-changed session nil id))))))

(defun romacs-agent-ui--end-subagents (session next gone time)
  "End SESSION's foreground workers at TIME, and background ones when GONE.
When NEXT starts a new turn, discard the rows of finished workers."
  (when-let* ((table (romacs-agent-subagents session)))
    (maphash (lambda (id row)
               (let ((running (equal (plist-get row :state) "running")))
                 (cond (next (unless running
                               (romacs-agent-ui--forget-task session row)
                               (remhash id table)))
                       ((and running (or gone (not (plist-get row :task))))
                        (romacs-agent-ui--forget-task session row)
                        (puthash id (romacs-agent-ui--task-row row (list :state 'stopped :time time)) table)))))
             table)
    (when (zerop (hash-table-count table)) (setf (romacs-agent-subagents session) nil))
    (romacs-agent-ui--children-changed session)))

(defconst romacs-agent-ui--state-statuses
  '("detached" "attached" "stopped" "asleep" "supervisor not reachable" "cancelled")
  "The `status' events that change what a session's state reads.")

(defun romacs-agent-ui--state-event-p (event)
  "Whether EVENT may change its session's state (`romacs-agent-ui--state-key'):
a plan only when it is offered to proceed with (`romacs-agent-plan-offer')."
  (or (memq (plist-get event :type)
            '(run session selection input approval answered done exit unstarted settled watch-changed rolled-back title))
      (and (eq (plist-get event :type) 'plan) (plist-get event :proceed))
      (and (eq (plist-get event :type) 'status) (member (plist-get event :text) romacs-agent-ui--state-statuses))))

(defun romacs-agent-ui--view-key (key)
  (if (eq key 'retrying) 'failed key))

(defun romacs-agent-ui--announce (session &optional event)
  "Note SESSION's state key at EVENT or now and return whether it moved."
  (let ((key (romacs-agent--event-state-key session event))
        (previous (gethash session romacs-agent-ui--announced)))
    (unless (eq key previous)
      (puthash session key romacs-agent-ui--announced)
      (when (and romacs-agent-ui--live-change (not romacs-agent--restoring)
                 (not (romacs-agent--replaying-p session))
                 (eq (gethash (romacs-agent-id session) romacs-agent--sessions) session))
        (romacs-agent-notify--transition session key))
      (not (eq (romacs-agent-ui--view-key key) (romacs-agent-ui--view-key previous))))))

(defvar romacs-agent-ui--aims (make-hash-table :test #'eq :weakness 'key)
  "The objective each session's views were last drawn with.")

(defun romacs-agent-ui--aim-moved-p (session)
  "Note SESSION's objective and return whether it is another than before."
  (let ((aim (plist-get (romacs-agent-options session) :objective)))
    (unless (equal aim (gethash session romacs-agent-ui--aims))
      (puthash session aim romacs-agent-ui--aims)
      t)))

(defun romacs-agent-ui--state-moved-p (session event)
  "Whether EVENT may have changed what SESSION's views show.
For `changed', `handshake' or a settled session going to sleep, redraw
only if its state key or objective moved.  Other state events can change
row contents."
  (let ((type (plist-get event :type)) (aimed (romacs-agent-ui--aim-moved-p session)))
    (if (or (memq type '(changed handshake))
            (and (eq type 'status) (equal (plist-get event :text) "asleep") (romacs-agent-settled-p session)))
        (or (romacs-agent-ui--announce session event) aimed)
      (and (romacs-agent-ui--state-event-p event)
           (progn (romacs-agent-ui--announce session event) t)))))

(defconst romacs-agent-ui--gone-statuses '("asleep" "stopped")
  "The `status' events that say this editor stopped a session's harness:
put to sleep, or ended.  Its supervisor journals no exit then.")

(defun romacs-agent-ui--harness-gone-p (event)
  "Whether EVENT says its session's harness is gone, and the work it ran
in the background with it: its exit, a stop here
\(`romacs-agent-ui--gone-statuses'), or a new run (a resume, a renewal,
a switch of harness), which the run before it may have left unjournaled."
  (pcase (plist-get event :type)
    ((or 'exit 'run) t)
    ('status (and (member (plist-get event :text) romacs-agent-ui--gone-statuses) t))))

(defun romacs-agent-ui-track-workers (session event)
  "Update SESSION's harness workers from EVENT, for local or remote views."
  (pcase (plist-get event :type)
    ('tool (romacs-agent-ui--track-subagent session event))
    ;; A harness's notice of a task's end alone (`romacs-agent--claude-task-update').
    ((or 'task 'task-end) (romacs-agent-ui--track-task session event))
    ('input (romacs-agent-ui--end-subagents session t nil nil))
    ('done (romacs-agent-ui--end-subagents session nil nil (plist-get event :time)))
    (_ (when (romacs-agent-ui--harness-gone-p event)
         (romacs-agent-ui--end-subagents session nil t (plist-get event :time))))))

(add-hook 'romacs-agent-replay-worker-functions #'romacs-agent-ui-track-workers)

(defun romacs-agent-ui-running-workers (session)
  "The tool ids of SESSION's harness's workers that run, as rows say."
  (when-let* ((table (romacs-agent-subagents session)))
    (cl-loop for id being the hash-keys of table using (hash-values row)
             when (equal (plist-get row :state) "running") collect id)))

(defun romacs-agent-ui-end-workers-but (session seq ids)
  "End SESSION's workers that run here, started by its record SEQ, but are
not among IDS: those its own editor says ran once it had applied its
records through SEQ (its service's row).  A stop, a reap or another
harness there ended them, and no record says so: their end is inferred
\(:inferred), and the harness's own report of it, should it come, says
how they ended (`romacs-agent-ui--task-row')."
  (when-let* ((table (romacs-agent-subagents session)))
    (let ((gone nil))
      (maphash (lambda (id row)
                 (when (and (equal (plist-get row :state) "running") (not (member id ids))
                            (integerp (plist-get row :since)) (<= (plist-get row :since) seq))
                   (push id gone)))
               table)
      (dolist (id gone)
        (puthash id (plist-put (plist-put (copy-sequence (gethash id table)) :state "cancelled") :inferred t)
                 table))
      (when gone (romacs-agent-ui--children-changed session)))))

(defun romacs-agent-ui-reset-workers (session)
  "Forget SESSION's worker state before replaying it from a fresh snapshot."
  (remhash session romacs-agent-ui--task-tools)
  (setf (romacs-agent-subagents session) nil)
  (romacs-agent-ui--children-changed session))

(defun romacs-agent-ui--stopped-p (session)
  "Whether SESSION's harness surely runs no more: nothing attaches it, and
it ended, never started, or was stopped here (`romacs-agent-stopped')."
  (and (not (process-live-p (romacs-agent-connection session)))
       (or (memq (romacs-agent-state session) '(ended unstarted))
           (romacs-agent-stopped session))))

(defun romacs-agent-ui--restore-workers (session _manifest)
  "Refresh the worker rows of SESSION, now that its saved state is loaded.
Its harness gone (`romacs-agent-ui--stopped-p'), what it still ran ended
with it.  One a supervisor still runs keeps its workers."
  (let ((romacs-agent-ui--live-change nil))
    (when (and (romacs-agent-subagents session) (romacs-agent-ui--stopped-p session))
      (romacs-agent-ui--end-subagents session nil t nil))
    (romacs-agent-ui--children-changed session 'baseline)
    (romacs-agent-ui--parent-changed session)))

(defun romacs-agent-ui--track-children (session event)
  "Track EVENT for SESSION's workers and parent.
Return whether the event may have changed the session's visible state."
  (let ((moved (romacs-agent-ui--state-moved-p session event)))
    ;; A new turn ended before the first row refresh after replay.  Its
    ;; completion may still be waiting on the last worker.
    (when (and romacs-agent-ui--live-change (eq (plist-get event :type) 'done)
               (gethash session romacs-agent-ui--children-changed))
      (romacs-agent-ui--children-changed session 'live))
    (romacs-agent-ui-track-workers session event)
    (when (eq (plist-get event :type) 'watch-changed)
      (romacs-agent-ui--children-changed session))
    (when moved (romacs-agent-ui--parent-changed session event))
    moved))

(defun romacs-agent-ui--summarize-children (session)
  "Make SESSION's worker rows and its summary (`romacs-agent-ui--make-rows').
For one changed worker, update its row alone when known.
Its stored children not read yet and this turn unable to wait for them,
its rows stay as they were until the next batch."
  (condition-case nil
      (romacs-agent-ui--make-rows
       session (and romacs-agent-ui--flushing (cdr (gethash session romacs-agent-ui--flushing))))
    (romacs-agent-store-unread (romacs-agent-ui--children-changed session))))

(cl-defstruct (romacs-agent-ui--ranked (:constructor romacs-agent-ui--ranked-create))
  rows by-worker counts change keep-header retimed)

(defvar romacs-agent-ui--rankings (make-hash-table :test #'eq :weakness 'key)
  "Each session's last ranked snapshot with its row index and counts.")

(defun romacs-agent-ui--earlier (a b)
  "Whether A ranks above B in the header and menu."
  (let ((x (romacs-agent-ui--row-rank a)) (y (romacs-agent-ui--row-rank b)))
    (if (= x y) (> (or (plist-get a :time) 0) (or (plist-get b :time) 0)) (< x y))))

(defun romacs-agent-ui--task-entry (row)
  "The visible harness ROW with its state key."
  (when (and row (not (plist-get row :hidden)))
    (cl-list* :key (romacs-agent-ui--row-key row) row)))

(defun romacs-agent-ui--tally (counts row delta)
  "Add DELTA to the header COUNTS for ROW."
  (dolist (kind (romacs-agent-ui--worker-kind row))
    (puthash kind (+ (gethash kind counts 0) delta) counts)))

(defun romacs-agent-ui--rank-workers (session)
  "Read all of SESSION's workers after replay or a change to the group."
  (let* ((stored (when-let* ((id (romacs-agent-id session))) (romacs-agent-index-unloaded-sessions id)))
         ;; Read loaded children after the stored ones, which may wait.
         (rows (mapcar #'romacs-agent-ui--child-row (append (romacs-agent-children session) stored)))
         (tasks (romacs-agent-subagents session))
         (index (make-hash-table :test #'equal))
         (counts (make-hash-table :test #'eq)))
    (when tasks
      (setq rows (nconc rows (delq nil (mapcar #'romacs-agent-ui--task-entry (hash-table-values tasks))))))
    (dolist (row rows)
      (puthash (or (plist-get row :tool) (cons 'session (romacs-agent-id (plist-get row :session)))) row index)
      (romacs-agent-ui--tally counts row 1))
    (romacs-agent-ui--ranked-create :rows (sort rows #'romacs-agent-ui--earlier) :by-worker index :counts counts)))

(defun romacs-agent-ui-worker-position (rows row before)
  "Insertion position of ROW among ROWS ordered by BEFORE, nil for a tie."
  (if (or (null rows) (funcall before row (car rows))) 0
    ;; Keep comparisons logarithmic.  Repeated nth on the snapshot list
    ;; would walk a long prefix at every comparison.
    (let ((lo 0) (hi (length rows)) (items (vconcat rows)))
      (catch 'tie
        (while (< lo hi)
          (let* ((mid (/ (+ lo hi) 2)) (other (aref items mid)))
            (cond ((funcall before row other) (setq hi mid))
                  ((funcall before other row) (setq lo (1+ mid)))
                  (t (throw 'tie nil)))))
        lo))))

(defun romacs-agent-ui--tied-position (session row rest)
  "Place harness ROW in REST as the stable sort of SESSION would.
Delegated workers precede tasks on a tie.  A task entry shares its
tail with the table value, so only tied insertions need the table's
order, and no sibling needs classifying again."
  (let* ((tasks (hash-table-values (romacs-agent-subagents session)))
         (later (cdr (memq (cddr row) tasks))))
    (romacs-agent-ui-worker-position
     rest row
     (lambda (a b)
       (or (romacs-agent-ui--earlier a b)
           (and (not (romacs-agent-ui--earlier b a))
                (if (eq a row)
                    (and (plist-get b :tool) (memq (cddr b) later))
                  (not (and (plist-get a :tool) (memq (cddr a) later))))))))))

(defun romacs-agent-ui-thread-position (rows row)
  "Place an updated thread ROW among ROWS as in the cold stable sort.
Loaded children come in index order before stored children and tools.
Only consult that index on an actual tie."
  (or (romacs-agent-ui-worker-position rows row #'romacs-agent-ui--earlier)
      (let* ((child (plist-get row :session))
             (parent (plist-get (romacs-agent-options child) :parent))
             (children (gethash parent romacs-agent--children)))
        (romacs-agent-ui-worker-position
         rows row
         (lambda (a b)
           (or (romacs-agent-ui--earlier a b)
               (and (not (romacs-agent-ui--earlier b a))
                    (if (eq a row)
                        (not (memq child (memq (plist-get b :session) children)))
                      (memq child (memq (plist-get a :session) children))))))))))

(defun romacs-agent-ui--new-position (row old rows rest)
  "Find ROW's position in REST after removing OLD from ROWS.
Unchanged ranks retain their exact place among ties."
  (if (and old (eq (plist-get old :key) (plist-get row :key))
           (equal (plist-get old :time) (plist-get row :time)))
      (- (length rows) (length (memq old rows)))
    (if (plist-get row :session) (romacs-agent-ui-thread-position rest row)
      (romacs-agent-ui-worker-position rest row #'romacs-agent-ui--earlier))))

(defun romacs-agent-ui--rerank (session ranked worker)
  "Replace one WORKER in SESSION's RANKED list, keeping old snapshots intact."
  (let* ((task (stringp worker))
         (key (if task worker (cons 'session (romacs-agent-id worker))))
         (index (romacs-agent-ui--ranked-by-worker ranked))
         (old (gethash key index))
         (row (if task (romacs-agent-ui--task-entry (romacs-agent-ui-worker session worker))
                (and (eq worker (plist-get old :session))
                     (eq worker (romacs-agent-loaded (romacs-agent-id worker)))
                     (equal (romacs-agent-id session) (plist-get (romacs-agent-options worker) :parent))
                     (romacs-agent-ui--child-row worker))))
         (rows (romacs-agent-ui--ranked-rows ranked))
         (rest (cond ((eq old (car rows)) (cdr rows)) (old (remq old rows)) (t rows)))
         (counts (romacs-agent-ui--ranked-counts ranked))
         (at (if (and row rest)
                 (or (romacs-agent-ui--new-position row old rows rest)
                     (and task (romacs-agent-ui--tied-position session row rest)))
               0)))
    (when (and (or task row) at)
      (let ((next (if (zerop at) (if row (cons row rest) rest)
                    (romacs-agent-summary--insert-worker rest at row)))
            (same (and old row (eq (plist-get old :key) (plist-get row :key))
                       (eq (plist-get old :subagent) (plist-get row :subagent)))))
        (romacs-agent-summary--splice-workers rows next old at row)
        (unless same
          (when old (romacs-agent-ui--tally counts old -1))
          (when row (romacs-agent-ui--tally counts row 1)))
        (if row (puthash key row index) (remhash key index))
        ;; The leading task often reports repeatedly.  Its progress text
        ;; appears in chat but never in the header hover list.
        (romacs-agent-ui--ranked-create
         :rows next :by-worker index :counts counts :change (list rows (cons old row))
         :keep-header (and task same (zerop at) (eq old (car rows))
                           (equal (plist-get old :title) (plist-get row :title))))))))

(defun romacs-agent-ui--note-time (child)
  "Remember a change to CHILD's sort key without waking its parent.
Even a stream increment can move the time.  As with a fresh sort, it
only affects the order when the parent next publishes worker rows."
  (when-let* ((id (plist-get (romacs-agent-options child) :parent))
              (parent (romacs-agent-loaded id))
              (ranked (gethash parent romacs-agent-ui--rankings))
              ((not (romacs-agent--replaying-p child))))
    (let ((pending (or (romacs-agent-ui--ranked-retimed ranked)
                       (setf (romacs-agent-ui--ranked-retimed ranked) (make-hash-table :test #'eq)))))
      (puthash child t pending))))

(defconst romacs-agent-ui--drain-most 32
  "How many children are folded into a snapshot one by one.  Each copies its
list, and reading every worker once is less work than many copies.")

(defun romacs-agent-ui--drain-times (session ranked worker pending)
  "Fold PENDING children into SESSION's RANKED update for WORKER.
Publish all changes together.  A lost child, an ambiguous order or more
than `romacs-agent-ui--drain-most' children require a fresh read, just like
a change of membership."
  (when (> (hash-table-count pending) romacs-agent-ui--drain-most) (setq ranked nil))
  (let* ((change (and ranked (romacs-agent-ui--ranked-change ranked)))
         (updates (cdr change)))
    (dolist (child (hash-table-keys pending))
      (when (and ranked (not (eq worker child)))
        (setq ranked (romacs-agent-ui--rerank session ranked child))
        (when ranked
          (push (cadr (romacs-agent-ui--ranked-change ranked)) updates))))
    (when ranked
      (setf (romacs-agent-ui--ranked-change ranked) (cons (car change) (nreverse updates)))
      ranked)))

(defun romacs-agent-ui--make-rows (session &optional worker)
  "Publish SESSION's ranked workers and header, updating WORKER when possible."
  (let* ((last (gethash session romacs-agent-ui--rankings))
         (single (and last (or (stringp worker) (romacs-agent-p worker))
                      (eq (romacs-agent-ui--ranked-rows last) (romacs-agent-children-rows session))
                      (romacs-agent-ui--rerank session last worker)))
         (pending (and single (romacs-agent-ui--ranked-retimed last)))
         (ranked (or (if pending (romacs-agent-ui--drain-times session single worker pending) single)
                     (romacs-agent-ui--rank-workers session)))
         (rows (romacs-agent-ui--ranked-rows ranked)))
    (puthash session ranked romacs-agent-ui--rankings)
    (setf (romacs-agent-children-rows session) rows)
    (unless (romacs-agent-ui--ranked-keep-header ranked)
      (setf (romacs-agent-children-summary session)
            (romacs-agent-ui--workers-summary rows (romacs-agent-ui--ranked-counts ranked))))
    (romacs-agent--summary-stale (romacs-agent-id session))))

(defun romacs-agent-ui-worker-change (session previous)
  "Return SESSION's (OLD . NEW) row changes since PREVIOUS, or nil to rebuild."
  (let* ((ranked (gethash session romacs-agent-ui--rankings))
         (change (and ranked (romacs-agent-ui--ranked-change ranked))))
    (and change (eq previous (car change))
         (eq (romacs-agent-children-rows session) (romacs-agent-ui--ranked-rows ranked))
         (cdr change))))

(defconst romacs-agent-ui--worker-kinds
  '((approval approval "Needs approval" romacs-agent-approval)
    (question question "Asks you" romacs-agent-approval)
    (failed failure "Failed" romacs-agent-error)
    (subagents delegate "Working" romacs-agent-running)
    (threads threads "Threads live" romacs-agent-running "Thread live"))
  "What a session's header counts of its workers, as (KIND GLYPH WORD
FACE ONE), ONE the word for a single one if another, GLYPH its mark's
role (`romacs-agent-glyph-alist'): what wants the user, then its
harness's own subagents running, then its delegated threads still live.")

(defun romacs-agent-ui--worker-kind (row)
  "The kinds worker ROW counts as (`romacs-agent-ui--worker-kinds')."
  (let ((key (plist-get row :key)))
    (delq nil (list (and (memq key '(approval question failed)) key)
                    (cond ((plist-get row :session) (and (memq key romacs-agent-ui--live-keys) 'threads))
                          ;; A command the harness runs is no subagent.
                          ((and (eq key 'working) (plist-get row :subagent)) 'subagents))))))

(defun romacs-agent-ui--workers-summary (rows &optional counts)
  "ROWS, a session's workers ranked, as its header's counts by kind
\(`romacs-agent-ui--worker-kinds'), or nil when none counts: hovering lists
up to twenty workers by title and state.  Use COUNTS when already tallied."
  (unless counts
    (setq counts (make-hash-table :test #'eq))
    (dolist (row rows) (romacs-agent-ui--tally counts row 1)))
  (let ((parts (delq nil (mapcar (lambda (kind) (let ((count (gethash (car kind) counts 0)))
                                                   (and (> count 0) (romacs-agent-ui--count kind count (nth 4 kind)))))
                                  romacs-agent-ui--worker-kinds))))
    (when parts
      (let ((text (mapconcat #'identity parts (propertize (if romacs-agent-glyphs " " " · ") 'face 'romacs-agent-dim)))
            (listing (mapconcat (lambda (row)
                                  (let* ((key (plist-get row :key))
                                         (activity (and (eq key 'watching) (plist-get row :activity))))
                                    (format "%s: %s" (or (plist-get row :title) "task")
                                            (or (and activity (or (get-text-property 0 'help-echo activity) activity))
                                                (downcase (nth 2 (romacs-agent-ui--state-of key)))))))
                                (seq-take rows 20) "\n")))
        (add-text-properties 0 (length text) (list 'help-echo listing) text)
        text))))

(defvar romacs-agent-ui--turn-starts (make-hash-table :test #'eq :weakness 'key)
  "Each session's last turn start seen live: (TIME . DONE-SEQ), the turn
end it came after.")

(defun romacs-agent-ui--see-failed-children (session event)
  "SESSION's live turn starts at EVENT, a message after a turn's end (one
steering the turn under way starts none): a failure of a task it
delegated that was there when its turn before started has been in view a
whole turn, and is seen now, as opening the task's chat sees it."
  (when (and (eq (plist-get event :type) 'input) (romacs-agent--live-p session))
    (let ((before (gethash session romacs-agent-ui--turn-starts)))
      (unless (and before (eql (cdr before) (romacs-agent-done-seq session)))
        (when before
          (dolist (child (romacs-agent-children session))
            (when (and (eq (romacs-agent-ui--state-key child) 'failed)
                       (<= (or (romacs-agent-last-time child) 0) (car before)))
              (romacs-agent-mark-seen child))))
        (puthash session (cons (or (plist-get event :time) (float-time)) (romacs-agent-done-seq session))
                 romacs-agent-ui--turn-starts)))))

(defun romacs-agent-ui--on-event (session event)
  "Follow SESSION's EVENT in what runs under it and above it, and the
views a changed state moves (the chat draws it, and its header, itself:
`romacs-agent-log--on-event').  While SESSION replays, only its workers
are kept: its views and its parent's follow once it catches up
\(`romacs-agent-ui--caught-up')."
  (when (and (plist-get event :time) (not (eq (plist-get event :type) 'rate-limit)))
    (romacs-agent-ui--note-time session))
  (unless (memq (plist-get event :type) romacs-agent--increments)
    (romacs-agent-ui--see-failed-children session event)
    (if (romacs-agent--replaying-p session)
        (romacs-agent-ui-track-workers session event)
      (let ((romacs-agent-ui--live-change (and (not romacs-agent--restoring)
                                               (romacs-agent--event-live-p session event))))
        (when (romacs-agent-ui--track-children session event)
          (romacs-agent-ui--batch))))))

(defun romacs-agent-ui--caught-up (session)
  "SESSION's replay is over: its state is announced, its rows and its
parent's made again, and its views drawn, once, in one batch."
  (let ((romacs-agent-ui--live-change nil))
    (romacs-agent-ui--announce session)
    (romacs-agent-ui--children-changed session 'baseline)
    (romacs-agent-ui--parent-changed session)
    (romacs-agent-ui--batch)))

(defun romacs-agent-ui--reparented (session event)
  "SESSION went under another parent (EVENT, `reparented', :from the one
it left, nil for none): both parents' rows are made again now, so what
reads them next sees it moved, and their views follow in this batch."
  (when (eq (plist-get event :type) 'reparented)
    (romacs-agent-ui--flush-rows
     (delq nil (mapcar (lambda (id) (and id (romacs-agent-get id t)))
                       (list (plist-get event :from) (plist-get (romacs-agent-options session) :parent)))))
    (romacs-agent-ui--batch)))

;;; Summaries and open headers

(defun romacs-agent-ui--rollup (keys)
  "Count live and news states in KEYS in rank order (✋1 🛠️2), or return nil."
  (let ((parts (delq nil (mapcar (lambda (state)
                                   (let* ((key (car state)) (count (cl-count key keys)))
                                     (and (> count 0)
                                          (or (memq key romacs-agent-ui--live-keys) (romacs-agent-ui--news-p key))
                                          (romacs-agent-ui--count state count))))
                                 romacs-agent-ui--states))))
    (and parts (mapconcat #'identity parts (propertize (if romacs-agent-glyphs " " " · ") 'face 'romacs-agent-dim)))))

(defun romacs-agent-ui--header-refresh (session)
  "Make the header of SESSION's chat say what SESSION says now: its
workers' states, which its own events do not tell it, among it."
  (when-let* ((buffer (gethash (romacs-agent-id session) romacs-agent-log--chats))
              ((buffer-live-p buffer))
              ;; A copy a journal is replayed into names the same buffer.
              ((eq (buffer-local-value 'romacs-agent-log--session buffer) session)))
    (with-current-buffer buffer (romacs-agent-log--header-show))))

(defun romacs-agent-ui--headers-remake ()
  "Make every chat's header again, a transcript's view's too, whose
session is no recorded one."
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'romacs-agent-log--session buffer)
      (with-current-buffer buffer
        ;; What draws a glyph may have changed: the chip too is made anew.
        (setq romacs-agent-log--header-made nil romacs-agent-ui--chip nil)
        (romacs-agent-log--header-show)))))

(provide 'romacs-agent-workers)
;;; romacs-agent-workers.el ends here
