;;; romacs-agent-ends.el --- Which task results still need delivery  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A parent can receive a child's result by waiting for that turn, or
;; by waking on all turns through a sequence number.  Keep both receipts
;; available when loading a session, before any wake is scheduled.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-core)
(require 'romacs-agent-lease)
(require 'romacs-agent-transport)
(require 'romacs-agent-wake-state)

(declare-function romacs-agent--read-status "romacs-agent-journal" (session))

(defvar romacs-agent--recovering-ends (make-hash-table :test #'eq :weakness 'key)
  "Session to t during recovery, or (NOTICE . STATE) for a damaged journal.
STATE is nil until offered, then sending, queued or told on delivery.")

(defun romacs-agent--recovering-ends-p (session)
  "Whether SESSION's older owed turn ends are still being read back: its
ends wait to go to its parent till they are all there, in order."
  (and (gethash session romacs-agent--recovering-ends) t))

(defvar romacs-agent--ends-partial (make-hash-table :test #'eq :weakness 'key)
  "Sessions whose turn ends were folded from their journal's end alone (a
cold summary, a long journal's last turns): an end they owe their parent
may be older (`romacs-agent--recover-owed-ends').")

(defun romacs-agent--exited-after-p (status seq)
  "Whether STATUS, a host's or nil, says its run exited, past SEQ when given."
  (and status (equal (gethash "state" status) "exited")
       (or (null seq) (> (or (gethash "seq" status) 0) seq))))

(defvar romacs-agent--launched (make-hash-table :test #'equal)
  "The ids of the sessions whose supervisor this server launched and has
not attached to, or seen fail, yet, each to its `romacs-agent--last-seq'
as it launched: the launched run's records come after it.")

(defun romacs-agent--launch-met (session)
  "SESSION's launched supervisor is attached, or seen to have failed."
  (remhash (romacs-agent-id session) romacs-agent--launched))

(defun romacs-agent--launch-ended-p (session)
  "Whether the run launched for SESSION and not attached to yet exited, as
its supervisor's status says: all its records are kept by then."
  (when-let* ((launched (gethash (romacs-agent-id session) romacs-agent--launched))
              (status (romacs-agent--read-status session)))
    (and (romacs-agent--status-own-p session status) (romacs-agent--exited-after-p status launched))))

(defun romacs-agent--result-ahead (session status)
  "Return STATUS's completed result seq if SESSION still lacks that record.
A missing exit alone does not block delivery."
  (when-let* (((romacs-agent--exited-after-p status nil))
              (done (gethash "doneSeq" status)) ((integerp done)) ((> done (romacs-agent-seq session))))
    done))

(defun romacs-agent--finish-attachment (session)
  "Release SESSION's partial ends when its attachment is over.
Live catch-up already runs the recovery observers.  A final disconnect
runs them here, unlike an intermediate refusal that will be retried."
  (when (eq (gethash session romacs-agent--ends-partial) 'attaching)
    (puthash session t romacs-agent--ends-partial)
    (unless (romacs-agent-caught-up session)
      (romacs-agent--run-hook 'romacs-agent-replay-aborted-functions session))))

(add-hook 'romacs-agent-caught-up-functions #'romacs-agent--finish-attachment -11)

(defun romacs-agent--owed-p (session)
  "Whether SESSION's `owed' mark says it has a turn end to give its parent."
  (file-exists-p (expand-file-name (format "%s.owed" (romacs-agent-id session)) (romacs-agent--marks-dir))))

(defvar romacs-agent--going-on (make-hash-table :test #'eq :weakness 'key)
  "Sessions whose stopped turn goes on under another harness, until a turn
of it begins (`romacs-agent-fallback--wait'), each to a plist: :first,
the stopped turn's end; :seq, the last end before the new harness's;
:from, what ran it; :item, its continuation until
queued; :timer, which gives up.")

(defun romacs-agent--going-on-p (session)
  "Whether SESSION's stopped turn goes on elsewhere: it is not failed."
  (and (gethash session romacs-agent--going-on) t))

(defun romacs-agent--partial-ends-p (session)
  "Whether SESSION still lacks the evidence to report its result: it is
read back, or its stopped turn goes on elsewhere."
  (or (gethash session romacs-agent--ends-partial) (romacs-agent--recovering-ends-p session)
      (romacs-agent--going-on-p session)))

(defun romacs-agent--ends-unknown-p (session)
  "Whether SESSION's turn ends are not all known yet: still replayed
\(`romacs-agent--replaying-p'), folded from its journal's end alone till
its replay ends (`romacs-agent--ends-partial'), or older ones still read
back (`romacs-agent--recovering-ends-p'): what it owes is not known."
  (or (romacs-agent--replaying-p session) (romacs-agent--partial-ends-p session)))

(defun romacs-agent--cancelled-on-disk-p (dir)
  "Whether session directory DIR holds a cancellation marker."
  (and dir (file-exists-p (expand-file-name "cancelled" dir))))

(defun romacs-agent--cancelled-parent-p (parent)
  "Whether PARENT was cancelled, even if unloaded during preparation."
  (and parent
       (if-let* ((session (gethash parent romacs-agent--sessions)))
           (romacs-agent-cancelled session)
         (romacs-agent--cancelled-on-disk-p (expand-file-name parent (romacs-agent--state-root))))))

(defun romacs-agent--takes-ends-p (parent)
  "Whether the session PARENT, an id or nil, can still be given its
tasks' ends: recorded, and not cancelled."
  (and parent
       (if-let* ((loaded (gethash parent romacs-agent--sessions)))
           (not (romacs-agent-cancelled loaded))
         (let ((dir (expand-file-name parent (romacs-agent--state-root))))
           (and (file-directory-p dir) (not (romacs-agent--cancelled-on-disk-p dir)))))))

(defun romacs-agent--mark-owed (session)
  "Keep SESSION discoverable after a restart even without a live socket."
  (with-demoted-errors "romacs-agent: could not mark a delegated result owed: %S"
    (romacs-agent-mark (romacs-agent-id session) 'owed t)))

(defun romacs-agent--stopped-work (session)
  "SESSION's explicit stop identifying a run and turn, if any."
  (when-let* ((dir (romacs-agent-dir session))
              (marker (ignore-error file-missing (romacs-agent--read-json (expand-file-name "stopped" dir))))
              ((hash-table-p marker)) ((gethash "run" marker)) ((integerp (gethash "turn" marker))))
    marker))

(defun romacs-agent--open-work-p (session)
  "Whether SESSION has an input or a harness-opened turn still to end.
A tentative local write (turn-open sent) is not proof of a new turn."
  (or (> (or (romacs-agent-input-seq session) 0) (romacs-agent-done-seq session))
      (eq (plist-get (romacs-agent-driver-state session) :turn-open) t)))

(defun romacs-agent--unfinished-run-p (session)
  "Whether SESSION exited with work open or before its first turn ended.
A failed start can leave the brief queued, with no input to record."
  (or (> (or (plist-get (romacs-agent-driver-state session) :run) 0) (romacs-agent-done-seq session))
      (romacs-agent--open-work-p session)))

(defun romacs-agent--cut-short-p (session &optional before-first-result)
  "Whether an exit now cuts SESSION's work short.  An idle harness that goes
ends nothing, and a start that failed has told its own end.
BEFORE-FIRST-RESULT confirms an unfinished run from a lost ring's status."
  (and (not (memq (romacs-agent-state session) '(idle unstarted)))
       (or before-first-result (romacs-agent--unfinished-run-p session))))

(defun romacs-agent--ends-turn-p (session event)
  "Whether EVENT, not applied to SESSION yet, ends a turn of it."
  (pcase (plist-get event :type)
    ((or 'done 'unstarted) t)
    ('exit (romacs-agent--cut-short-p session (plist-get event :before-first-result)))
    ('status (pcase (plist-get event :text)
               ;; Said with its time once, and again as it is retried.  One that
               ;; finished no turn ends too: its brief can still wait.
               ("cancelled" (and (plist-get event :time)
                                 (or (zerop (romacs-agent-done-seq session)) (romacs-agent--open-work-p session)
                                     (romacs-agent--cut-short-p session))))
               ;; Said of a session whose state is ended by then.  One
               ;; cancelled ended at that, not when it is stopped.
               ("stopped" (and (not (romacs-agent-cancelled session)) (romacs-agent--open-work-p session)))))))

(defconst romacs-agent--stop-exit '(:type exit :status "Stopped by the user" :stopped t))

(defun romacs-agent--stop-note (session turn)
  "Honor a stop of SESSION's TURN only once, before a later run."
  (when (and (integerp turn) (> turn (romacs-agent-done-seq session))
             (romacs-agent--open-work-p session)
             (< (or (plist-get (romacs-agent-driver-state session) :run) 0) turn)
             (not (romacs-agent-cancelled session)))
    romacs-agent--stop-exit))

(defun romacs-agent--owe-input (session own)
  "Mark delegated work before SESSION sends OWN, including continuations.
A deferred write is still owed.  Only payment or recovery clears the
mark after checking the queue, the open turn and every older debt."
  (when (and (romacs-agent--work-turn-p own)
             (romacs-agent--takes-ends-p (plist-get (romacs-agent-options session) :parent))
             (not (romacs-agent-cancelled session)))
    (romacs-agent--mark-owed session)))

(defun romacs-agent--damaged-ends-p (session)
  "Whether reading SESSION's result journal failed this load."
  (consp (gethash session romacs-agent--recovering-ends)))

(defun romacs-agent--subagent-expiry (row time background)
  "When running ROW expires, using TIME as fallback.
For BACKGROUND, count only tasks continuing after turn end."
  (and (plist-get row :subagent) (equal (plist-get row :state) "running")
       (or (not background) (plist-get row :task))
       (+ (or (plist-get row :time) time 0) (* 6 3600))))

(defun romacs-agent--workers-until (session background)
  "Last expiry among SESSION's running workers, or zero.
BACKGROUND restricts this to tasks that can continue after turn end."
  (let ((until 0))
    (when-let* ((rows (romacs-agent-subagents session)))
      (maphash (lambda (_ row)
                 (when-let* ((expiry (romacs-agent--subagent-expiry row (romacs-agent-last-time session) background)))
                   (setq until (max until expiry))))
               rows))
    until))

(defun romacs-agent-live-subagent-p (session &optional background at)
  "Whether SESSION has an active subagent at AT or now.
For BACKGROUND, count only tasks that can continue after turn end."
  (> (romacs-agent--workers-until session background) (or at (float-time))))

(defun romacs-agent--ends-merged (ends found)
  "ENDS, newest first, with those of FOUND whose seqs it lacks."
  (let ((present (make-hash-table)))
    (dolist (end ends) (puthash (car end) t present))
    (if-let* ((new (cl-remove-if (lambda (end) (gethash (car end) present)) found)))
        (sort (append ends new) :key #'car :lessp #'>)
      ends)))

(defun romacs-agent--note-end (session &optional told at)
  "Keep SESSION's turn end for its parent, when it has one.
Exclude Romacs's maintenance turns, but report work after a handoff or a
usage limit.
Each end is (SEQ RESULT FAILED ANSWERS [SUBAGENT]).  ANSWERS identifies
the opening message.  An end already TOLD wakes nobody.  It is at seq AT,
or the last: a status can name an end past the records read."
  (when (and (plist-get (romacs-agent-options session) :parent)
             (romacs-agent--work-turn-p (romacs-agent-own-turn session)))
    (let* ((at (or at (romacs-agent-done-seq session)))
           (ends (romacs-agent-ends session))
           (newer (or (cl-position-if (lambda (end) (<= (car end) at)) ends) (length ends))))
      (setf (romacs-agent-ends session)
            (append (take newer ends)
                    (list (cl-list* at (unless told (romacs-agent-reply session))
                                    (and (not told) (romacs-agent-failed session)) (romacs-agent-answering session)
                                    (and (not (romacs-agent-failed session))
                                         (romacs-agent-live-subagent-p session t (romacs-agent-last-time session))
                                         '(subagent))))
                    (nthcdr newer ends))))))

(defun romacs-agent--superseded-p (session end)
  "Whether SESSION finished a turn after its interim worker result END."
  (and (nth 4 end) (< (car end) (romacs-agent-done-seq session))))

(defun romacs-agent--output-waits-p (process)
  "Whether a line of PROCESS's output waits to be handled."
  (and (process-get process 'frames) t))

(defun romacs-agent--worker-pending-p (session &optional wake)
  "Whether SESSION still has a worker or its follow-up waiting to fold.
For a WAKE blocked on buffered records, check again after the last slice."
  (or (memq (romacs-agent-state session) '(starting running waiting-approval))
      (romacs-agent-live-subagent-p session t)
      (when-let* ((process (romacs-agent-connection session)))
        (when (or (process-get process 'draining) (romacs-agent--output-waits-p process))
          (when wake (process-put process 'worker-wait t))
          t))))

(defvar romacs-agent-tools--held (make-hash-table :test #'eq :weakness 'key)
  "A coordinator to its end held while the tasks it delegated worked
\(`romacs-agent-tools--hand-on').  A restart loses none: the end stays
unanswered and its `owed' mark loads it, handed on anew.")

(declare-function romacs-agent--summary-stale "romacs-agent-summary-cache" (id))

(defvar romacs-agent-worker-rows-functions nil
  "Functions called when worker rows change, expire or finish draining.")

(defvar romacs-agent--worker-alarm nil
  "One (DEADLINE . TIMER) for the next task whose last worker expires.")

(defun romacs-agent--watch-workers (session)
  "If SESSION has active background work, arrange a check and return t."
  (let ((until (romacs-agent--workers-until session t)) (now (float-time)))
    (when (> until now)
      (when (or (not romacs-agent--worker-alarm) (< until (car romacs-agent--worker-alarm)))
        (when romacs-agent--worker-alarm (cancel-timer (cdr romacs-agent--worker-alarm)))
        (setq romacs-agent--worker-alarm
              (cons until (run-at-time (- until now) nil #'romacs-agent--expire-workers))))
      t)))

(defun romacs-agent--expire-workers ()
  "Refresh worker holds and all-sibling wakes at the next expiry.
A more recent progress event may have moved the expiry out."
  (setq romacs-agent--worker-alarm nil)
  (dolist (child (hash-table-values romacs-agent--sessions))
    (when (and (romacs-agent-subagents child) (plist-get (romacs-agent-options child) :parent))
      (romacs-agent--summary-stale (romacs-agent-id child))
      (romacs-agent--run-hook 'romacs-agent-worker-rows-functions child))))

(defun romacs-agent-tools--woken-file (session)
  (expand-file-name "woken" (romacs-agent-dir session)))

(defvar romacs-agent-tools--woken-seqs (make-hash-table :test #'eq :weakness 'key)
  "Each session's last turn end delivered to its parent, as its file was
read or written here: an end is checked against it without reading it.")

(defun romacs-agent--receipts (file &optional table)
  "Read FILE's wake sequence, or collect complete wait receipts in TABLE."
  (with-demoted-errors "romacs-agent: could not read receipts: %S"
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (if table
            (progn
              (while (re-search-forward "^[0-9]+\n" nil t)
                (puthash (string-to-number (match-string 0)) t table))
              (goto-char (point-max))
              (unless (bolp) (puthash :torn t table)))
          (when (looking-at "[0-9]+\n?\\'")
            (string-to-number (match-string 0))))))))

(defun romacs-agent-tools--woken (session)
  "The journal seq of SESSION's last turn end delivered to its parent."
  (or (gethash session romacs-agent-tools--woken-seqs)
      (let ((seq (romacs-agent--receipts (romacs-agent-tools--woken-file session))))
        (or (gethash session romacs-agent-tools--woken-seqs)
            (puthash session (or seq 0) romacs-agent-tools--woken-seqs)))))

(defun romacs-agent-tools--publish-ends (ends)
  "Publish all ENDS in memory and return the children with new receipts.
Validation has already read each child's last receipt."
  (let ((changed (make-hash-table :test #'eq)))
    (pcase-dolist (`(,child ,seq . ,_) ends)
      (when (> seq (gethash child romacs-agent-tools--woken-seqs 0))
        (puthash child seq romacs-agent-tools--woken-seqs)
        (puthash child t changed)
        (romacs-agent--summary-stale (romacs-agent-id child))))
    (hash-table-keys changed)))

(defun romacs-agent-tools--write-woken (child &optional seq)
  "Save CHILD's latest receipt, or SEQ."
  (romacs-mcp-write-private
   (romacs-agent-tools--woken-file child)
   (lambda () (insert (number-to-string (or seq (gethash child romacs-agent-tools--woken-seqs)))))))

(defvar romacs-agent-tools--answered (make-hash-table :test #'equal)
  "A child's id to a table of its turn ends' seqs a `wait' answered with,
read once from its `answered' file.")

(defun romacs-agent-tools--answered-table (session)
  (or (gethash (romacs-agent-id session) romacs-agent-tools--answered)
      (let ((table (make-hash-table)) (file (expand-file-name "answered" (romacs-agent-dir session))))
        (romacs-agent--receipts file table)
        (or (gethash (romacs-agent-id session) romacs-agent-tools--answered)
            (puthash (romacs-agent-id session) table romacs-agent-tools--answered)))))

(defun romacs-agent-tools--write-answered (session seq)
  "Keep that SESSION's turn end SEQ is answered, in its `answered' file."
  (let ((table (romacs-agent-tools--answered-table session)))
    ;; Never join a torn number to this one, or complete it by accident.
    (write-region (format "%s%d\n" (if (gethash :torn table) "!\n" "") seq)
                  nil (expand-file-name "answered" (romacs-agent-dir session)) t 'silent)
    (puthash seq t table)
    (remhash :torn table)))

(defun romacs-agent-tools--drop-answered (child handed answered)
  "Let go of CHILD's ends whose seqs ANSWERED (a table) holds, all newer
than HANDED: only its ends newer than that are walked."
  (let ((kept nil) (rest (romacs-agent-ends child)))
    (while (and rest (> (car (car rest)) handed))
      (unless (gethash (car (car rest)) answered) (push (car rest) kept))
      (setq rest (cdr rest)))
    (setf (romacs-agent-ends child) (nconc (nreverse kept) rest))))

(defun romacs-agent--unacknowledged-p (session seq)
  "Whether SESSION's end SEQ has neither a wake nor a wait receipt."
  (and (> seq (romacs-agent-tools--woken session))
       (not (gethash seq (romacs-agent-tools--answered-table session)))
       (not (romacs-agent--recovering-ends-p session))))

(defvar romacs-agent-tools--handed (make-hash-table :test #'eq :weakness 'key)
  "A child to the seq of its last turn end handed to its parent's wake by
this process.  Its ends stay in it until delivered
\(`romacs-agent-tools--wanted-p'): a restart before then, its state kept,
hands them on again.")

(defvar romacs-agent-tools--pruned (make-hash-table :test #'eq :weakness 'key)
  "A child to the delivered seq its ends were last pruned at: they are
pruned again only once more of them are delivered.  An end answered goes
as it is (`romacs-agent-tools--answer').")

(defvar romacs-agent-tools--wake-seqs (make-hash-table :test #'eq :weakness 'key)
  "Wake message to carried end sequence, private to the queue item.")

(defvar romacs-agent-tools--wait-claims (make-hash-table :test #'eq)
  "Children whose wait replies are in flight.  Their wakes stay ordered.")

(defun romacs-agent--wake-barriers (pending later)
  "Index each child's oldest end in PENDING or in LATER queue items.
An earlier wake refused during a wait can be back in either place
when that wait fails.  A receipt for a later end would erase it."
  (let ((oldest (make-hash-table :test #'equal)))
    (cl-flet ((note (id seq) (puthash id (min seq (gethash id oldest seq)) oldest)))
      (pcase-dolist (`(,child ,seq . ,_) pending) (note (romacs-agent-id child) seq))
      (dolist (item later)
        (dolist (message (romacs-agent-item-messages item))
          (when-let* ((seq (gethash message romacs-agent-tools--wake-seqs)))
            (note (plist-get (plist-get message :from) :session) seq)))))
    oldest))

(defun romacs-agent--wake-blocked-p (child end blocked)
  "Whether CHILD's END must wait, recording that in BLOCKED for later ends.
A claim or worker has a release event.  Return `recheck' for a queue
inversion or superseded end: the releasing event can already be past."
  (let* ((id (romacs-agent-id child))
         (claim (gethash child romacs-agent-tools--wait-claims))
         (step (romacs-agent--wake-barrier-step
                end (gethash id blocked) (romacs-agent--superseded-p child end) claim)))
    (if (eq step 'behind) 'recheck
      (when-let* ((reason (pcase step
                            ('superseded 'recheck)
                            ('claimed claim)
                            ('worker (romacs-agent--worker-pending-p child t)))))
        (puthash id (car end) blocked)
        reason))))

(defun romacs-agent-tools--unhanded (child)
  "CHILD's turn ends not yet handed on by this process, oldest first: the
newest of its ends, newest first, down to the last handed on."
  (let ((handed (gethash child romacs-agent-tools--handed 0)))
    (romacs-agent--ends-after (romacs-agent-ends child) handed)))

(defconst romacs-agent-tools--wake-rules '("end" "failure" "all" "none")
  "When a delegated task's end wakes its parent: each end; only a failed
one; once every task of the parent's delegated with \"all\" has ended; never
\(its result is romacs_task_status's).")

(defun romacs-agent-tools--wake-rule (child)
  (or (plist-get (romacs-agent-options child) :wake) "end"))

(defun romacs-agent-tools--wake-arg (wake)
  "WAKE, a wake rule asked for (`romacs-agent-tools--wake-rules') or nil;
else a `user-error'."
  (if (or (null wake) (member wake romacs-agent-tools--wake-rules)) wake
    (user-error "wake must be one of %s" (string-join romacs-agent-tools--wake-rules ", "))))

(defun romacs-agent-tools--quiet-p (result)
  "Whether a child's RESULT asks nothing of its parent: empty (a resumed
harness's own turn), or each paragraph starts with [quiet], so a report
after a quiet note still wakes it.  romacs_task_status still has it."
  (cl-every (lambda (paragraph) (string-prefix-p "[quiet]" paragraph))
            (split-string (or result "") "\r?\n[ \t\r]*\n" t "[ \t\r\n]+")))

(provide 'romacs-agent-ends)
;;; romacs-agent-ends.el ends here
