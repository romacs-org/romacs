;;; romacs-agent-attach.el --- Supervisor attachment, streaming, writes and held notes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Host connection layer for `romacs-agent':
;; - Framing, draining, record delivery, sentinel handling, and backoff
;;   reattachment to `romacs-agent-host'.
;; - Writing messages and control lines (`romacs-agent--line').
;; - Held notes and notes-only host management so notes are never numbered
;;   or dropped across detach/reattach cycles.

;;; Code:
(require 'cl-lib)
(require 'json)
(require 'romacs-mcp)
(require 'romacs-agent-core)
(require 'romacs-agent-drivers)
(require 'romacs-agent-journal)
(require 'romacs-agent-relay)
(require 'romacs-agent-ends)
(require 'romacs-agent-state)
(require 'romacs-agent-delivery)

;;; Upper-layer dispatch seam

(defvar romacs-agent--resume-function nil
  "Resume SESSION after a stop or restart, optionally for MESSAGE.")

;;; Writing lines

(defun romacs-agent--line (session object &optional journal)
  "Write OBJECT as one line to SESSION's harness.
With JOURNAL, require the current attachment and record JOURNAL.  Pass
OBJECT itself to journal a driver step unchanged.  Without JOURNAL a
control line can attach to a detached session whose supervisor still
runs.  Resume an ended session with `romacs-agent-resume'."
  (let ((connection (romacs-agent-connection session))
        ;; The harness's line is text inside the envelope: serialized once.
        (line (concat (json-serialize
                       (if (and journal (not (eq journal object)))
                           (romacs-mcp--object "write" (romacs-agent--json object) "journal" (romacs-agent--json journal))
                         (romacs-mcp--object "write" (romacs-agent--json object))))
                      "\n")))
    (cond ((process-live-p connection)
           (romacs-agent--write-line session connection line (unless (eq object journal) journal)))
          ;; Messages and driver steps stay on the checked attachment.
          (journal (user-error "Session %s is not attached: its message waits" (romacs-agent-title session)))
          ;; A stopped supervisor leaves its socket: only a connection says it listens.
          ((and (file-exists-p (romacs-agent-host-socket session)) (processp (romacs-agent--attach session 0)))
           (process-send-string (romacs-agent-connection session) line))
          (t (romacs-agent--message-ended session)))))

(defun romacs-agent-interrupt (session)
  "Interrupt SESSION's turn; queued messages stay.  A per-turn harness's
run ends (its supervisor journals the exit): the next message continues
its thread."
  (let ((connection (romacs-agent-connection session)))
    (unless (or (romacs-agent--per-turn-p session) (romacs-agent--control-ready-p session connection))
      (unless (or (process-live-p connection) (and (romacs-agent-host-socket session)
                                                   (processp (romacs-agent--attach session 0))))
        (romacs-agent--message-ended session))
      (user-error "Try interrupting again once the session catches up"))
    (let ((how (funcall (romacs-agent--harness-get session :interrupt) session))
          (turn (and (memq (romacs-agent-state session) '(running waiting-approval))
                     (romacs-agent-turns session))))
      (pcase how
        ;; The harness alone: the supervisor goes on to journal its exit.
        ('signal (when-let* (((process-live-p (romacs-agent-connection session)))
                             (pid (romacs-agent-harness-pid session)))
                   (signal-process pid 'TERM)))
        ('nil (user-error "Session %s has no turn to interrupt yet" (romacs-agent-title session)))
        (_ (prog1 (romacs-agent--line session how)
             (when (and turn (romacs-agent--control-ready-p session connection)
                        (memq (romacs-agent-state session) '(running waiting-approval))
                        (eql (romacs-agent-turns session) turn))
               (romacs-agent--apply-driver-state session (list :stopping-turn turn)))))))))

;;; Attachment framing, draining and sentinel

(defun romacs-agent--filter (process frames)
  "Handle the records PROCESS's supervisor sent, FRAMES the lines read last
\(PROCESS is framed in lines, `romacs-agent--frame').  Lines wait in a
queue, oldest first; lines that come while records are handled (a
handler waiting on a process) wait behind them, so records are handled
once each, in the order they were sent; `romacs-agent--drain' handles
them, a turn's slice at a time: with one taken, the next is its timer's."
  (when frames
    (if (process-get process 'frames)
        (setcdr (process-get process 'frames-tail) frames)
      (process-put process 'frames frames))
    (process-put process 'frames-tail (last frames))
    (unless (process-get process 'drain-timer) (romacs-agent--drain process))))

(defun romacs-agent--frame (process)
  "Frame PROCESS, an attachment, in lines (`set-process-framing'), so its
filter is called with whole records: a long one costs its length."
  (set-process-framing process 'lines)
  process)

(defconst romacs-agent--drain-turn 0.025
  "Seconds of a supervisor's records the editor handles at a time: the
rest a turn of the command loop later.  An attachment's replay can hold
thousands of records, and is read as fast as it comes (a supervisor
whose writes block lets the attachment go).")

(defun romacs-agent--drain (process)
  "Handle PROCESS's whole lines waiting, `romacs-agent--drain-turn' seconds
of them, the rest from a timer (`romacs-agent--drain-later').  Never
inside itself.  Its end, once seen, waits for them
\(`romacs-agent--sentinel')."
  (when (romacs-agent--let-go-p process)
    ;; What replaced it is replayed them, from the last record seen.
    (process-put process 'frames nil)
    (process-put process 'frames-tail nil))
  (unless (process-get process 'draining)
    (process-put process 'draining t)
    (let ((until (+ (float-time) romacs-agent--drain-turn)))
      (unwind-protect
          (romacs-agent--filter-lines process until)
        (process-put process 'draining nil)
        ;; What is left goes on, however the slice ended (a quit in a handler).
        (if (or (romacs-agent--output-waits-p process) (process-get process 'ended))
            (romacs-agent--drain-soon process)
          (when (process-get process 'worker-wait)
            (process-put process 'worker-wait nil)
            (romacs-agent--run-hook 'romacs-agent-worker-rows-functions (process-get process 'romacs-agent))))))
    (when (and (process-get process 'ended) (not (romacs-agent--output-waits-p process)))
      (process-put process 'ended nil)
      (romacs-agent--sentinel process nil))))

(defun romacs-agent--let-go-p (process)
  "Whether PROCESS is an attachment this editor let go: ended, and another
in its place (or none).  One its supervisor ended is its session's still
until its end is handled."
  (and (not (process-live-p process)) (not (process-get process 'notes-only))
       (not (eq (romacs-agent-connection (process-get process 'romacs-agent)) process))))

(defun romacs-agent--drain-soon (process)
  "`romacs-agent--drain' PROCESS from a timer, a turn of the command loop
from now, unless one is set."
  (unless (process-get process 'drain-timer)
    (process-put process 'drain-timer (run-at-time 0 nil #'romacs-agent--drain-later process))))

(defun romacs-agent--drain-later (process)
  "`romacs-agent--drain' PROCESS from its timer, which, unlike a filter,
keeps no match data of its own."
  (process-put process 'drain-timer nil)
  (save-match-data (romacs-agent--drain process)))

(defun romacs-agent--record-failed (session err)
  "Report ERR, raised handling one of SESSION's records, at once: in its
chat as an error line and in *Messages*, never left silent (a startup
answer not handled leaves its session starting)."
  (let ((text (format "Handling a record failed: %s" (error-message-string err))))
    (message "romacs-agent: %s: %s" (romacs-agent-id session) text)
    (with-demoted-errors "romacs-agent: reporting a record's failure: %S"
      (romacs-agent--raise session (list :type 'error :text text)))))

(defun romacs-agent--supervisor-attached (session process &optional record)
  "Finish SESSION's replay from PROCESS (with ack RECORD) and let work go."
  (catch 'stale-replay
    (cl-flet ((check ()
                (unless (romacs-agent--current-connection-p session process)
                  (throw 'stale-replay nil))))
      (check)
      (process-put process 'replay-queue nil)
      ;; Applying the ring status advances the cursor past any missing tail.
      (let* ((replayed (romacs-agent-seq session))
             (ring (romacs-agent--apply-ring-attached session process record)))
        (check)
        (romacs-agent--reset-after-replay session record replayed)
        (romacs-agent--settle-replayed-requests session record)
        ;; Only steps still owed after replay can go out on the new connection.
        (setf (romacs-agent-startup-pending session) nil)
        (let ((status (ignore-errors (romacs-agent--read-status session))))
          (check)
          (when status (process-put process 'host-run (gethash "hostRun" status))))
        (when (hash-table-p record) (process-put process 'last-request (gethash "lastRequest" record)))
        (romacs-agent--kept session process)
        (check)
        (romacs-agent--send-held session process)
        (check)
        (remhash session romacs-agent--reattaching)
        (when (and romacs-agent--recover-writes-function (gethash session romacs-agent--unconfirmed))
          (funcall romacs-agent--recover-writes-function session)
          (check))
        (when (eq (romacs-agent-state session) 'detached)
          (romacs-agent--set-run-state
           session (or (car ring)
                       (romacs-agent--attached-state (> (hash-table-count (romacs-agent-approvals session)) 0)
                                                     (romacs-agent-input-seq session)
                                                     (romacs-agent-completed-seq session)
                                                     (plist-get (romacs-agent-driver-state session) :turn-open))))
          (romacs-agent--raise session (list :type 'status :text "attached"))
          (check))
        (when (cdr ring)
          (romacs-agent--raise session (cdr ring))))
      (check)
      (setf (romacs-agent-caught-up session) t)
      (romacs-agent--release-after-replay session process))))

(defun romacs-agent--apply-attachment-record (session process record)
  "Handle RECORD from PROCESS, one of SESSION's attachment connections."
  (let ((notes-only (process-get process 'notes-only)))
    (pcase (romacs-agent--attachment-record-kind record notes-only)
      ('journal
       (unless (or notes-only (romacs-agent-caught-up session)) (romacs-agent--answer-gap session record))
       (unless notes-only (romacs-agent--kept session process))
       (romacs-agent--record session record))
      ('storage-failing
       (romacs-agent--raise session (list :type 'error :text (format "Agent host cannot save to %s, retrying"
                                                                    (romacs-agent-dir session)))))
      ('storage-gap
       (unless (or notes-only (romacs-agent-caught-up session))
         (romacs-agent--apply-driver-state session (list :answer-gap (plist-get (romacs-agent-driver-state session) :answered))))
       (romacs-agent--raise session (list :type 'error :text (format "Unreadable journal records skipped in %s"
                                                                    (romacs-agent-dir session)))))
      ('notes-refused (delete-process process))
      ('notes-attached
       (process-put process 'attached t)
       (romacs-agent--send-held session process)
       (romacs-agent--notes-written session))
      ('refused
       (process-put process 'refused t)
       (unless (process-get process 'note-retry)
         (romacs-agent--raise session (list :type 'error :text "another server is attached"))))
      ('unexpected-notes-host
       ;; End the notes host so it releases the lock for the supervisor.
       (when (eq (romacs-agent-connection session) process)
         (setf (romacs-agent-connection session) nil))
       (delete-process process)
       (run-at-time 0.1 nil #'romacs-agent--attach session romacs-agent--launch-tries nil (process-get process 'note-retry)))
      ('attached (romacs-agent--supervisor-attached session process record)))))

(defun romacs-agent--filter-lines (process until)
  "Handle the lines waiting from PROCESS until time UNTIL, one at least,
each on its own: one whose handling signals is reported and the next
handled, so no error loses the records after it.  A line is taken off
before it is handled: a handler that exits nonlocally (a quit) leaves
the lines after it waiting."
  (let ((session (process-get process 'romacs-agent))
        ;; One line at least, whatever the turn's budget.
        (first t))
    (while (and (process-get process 'frames) (or first (< (float-time) until)))
      (setq first nil)
      (let* ((frames (process-get process 'frames))
             (line (car frames)))
        (process-put process 'frames (cdr frames))
        ;; Nothing waits: no record is kept by the queue's tail.
        (unless (cdr frames) (process-put process 'frames-tail nil))
        (let ((record (and (stringp line)
                           (ignore-errors
                             ;; JSON false and null are kept, so a tool's input
                             ;; written back (an approval) is the one the harness sent.
                             (json-parse-string (decode-coding-string line 'utf-8)
                                                :object-type 'hash-table :null-object :null :false-object :false)))))
          (condition-case err
              (romacs-agent--apply-attachment-record session process record)
            (error (romacs-agent--record-failed session err))))))))

(defun romacs-agent--connection-closed (session &optional refused)
  "Handle SESSION's attachment ending, delaying held notes if REFUSED."
  (with-demoted-errors "romacs-agent: after a run cut short: %S"
    (when (if (romacs-agent--per-turn-p session) (not (eq (romacs-agent-state session) 'idle))
            (and (not refused) (romacs-agent--launch-ended-p session)))
      (romacs-agent--caught-up-p session)))
  (remhash (romacs-agent-id session) romacs-agent--launched)
  (setf (romacs-agent-connection session) nil)
  (unless (romacs-agent-caught-up session)
    (with-demoted-errors "romacs-agent: after a replay cut short: %S"
      (romacs-agent--run-hook 'romacs-agent-replay-aborted-functions session)))
  (romacs-agent-relay-detached (romacs-agent-id session))
  (if (and (romacs-agent--per-turn-p session) (eq (romacs-agent-state session) 'idle))
      (romacs-agent--run-ended session)
    (unless (eq (romacs-agent-state session) 'ended)
      (romacs-agent--set-run-state session (if (romacs-agent-stopped session) (romacs-agent--ended-state session) 'detached)))
    (romacs-agent--raise session (list :type 'status :text (cond ((romacs-agent-reaped-p session) "asleep")
                                                                  ((romacs-agent-stopped session) "stopped")
                                                                  (t "detached"))))
    (romacs-agent--after-stop session #'romacs-agent--resume-promised)
    (romacs-agent--reattach-later session)
    ;; A selection waiting for this harness takes effect.
    (when (and romacs-agent--settle-function (romacs-agent-pending-selection session))
      (romacs-agent--after-stop session romacs-agent--settle-function)))
  (when (and (eq (romacs-agent-state session) 'ended) (null (romacs-agent-connection session))
             romacs-agent--recover-writes-function)
    (funcall romacs-agent--recover-writes-function session))
  (if refused (romacs-agent--notes-again session t) (romacs-agent--held-host session)))

(defun romacs-agent--resume-promised (session &optional tries refused)
  "Resume stopped SESSION for queued messages once its supervisor is gone.
Report a REFUSED unit stop, keeping the messages queued.
Wait TRIES more tenths for a tracked supervisor.  A selection or
relaunch owns its own resume (romacs#313)."
  (when (and romacs-agent--resume-function
             (not (romacs-agent-cancelled session))
             (romacs-agent-stopped session) (romacs-agent-queue session)
             (not (romacs-agent-pending-selection session))
             (not (gethash session romacs-agent--relaunching))
             (not (process-live-p (romacs-agent-connection session)))
             (not (eq (romacs-agent-state session) 'starting)))
    (cond (refused
           (romacs-agent--raise session '(:type error :text "Could not stop the harness. Messages still queued.")))
          ((gethash (romacs-agent-unit session) romacs-agent--unit-stops)
           (romacs-agent--systemctl-stop
            (romacs-agent-unit session)
            (lambda (ok) (romacs-agent--after-stop session #'romacs-agent--resume-promised nil (not ok)))))
          ((romacs-agent--relaunch-gone-p session) (funcall romacs-agent--resume-function session t))
          ((eql tries 0) (message "Supervisor still running for session %s" (romacs-agent-id session)))
          (t (run-at-time 0.1 nil #'romacs-agent--after-stop session #'romacs-agent--resume-promised
                          (1- (or tries romacs-agent--exit-tries)))))))

(defun romacs-agent--sentinel (process _event)
  "PROCESS, an attachment, ended: once its records waiting are handled
\(`romacs-agent--drain'), its session is detached, or its run ends."
  (cond
   ((process-live-p process))
   ;; Its end comes after its records, as they were sent.
   ((or (process-get process 'draining) (romacs-agent--output-waits-p process))
    (process-put process 'ended t)
    (romacs-agent--drain-soon process))
   (t
    (let ((session (process-get process 'romacs-agent)))
      (when (eq (romacs-agent-connection session) process)
        (romacs-agent--connection-closed session (process-get process 'refused)))))))

(defconst romacs-agent--reattach-delays '(1 2 4 8 15 30 60)
  "Seconds before each look for a supervisor that still listens after its
attachment ended: another server leaving it (a restart's predecessor), or
its writes timing out on a server too busy to read (a restart's replay of
every journal at once).")

(defvar romacs-agent--reattaching (make-hash-table :test #'eq :weakness 'key)
  "How many times each session has looked for its supervisor again since
its attachment ended (`romacs-agent--reattach-later').  Kept beside the
session record, not in it: records made by an earlier definition of it
\(a live load) work here the same.")

(defun romacs-agent--reattach-later (session)
  "Attach SESSION again a moment from now, when its supervisor still
listens and it has looked fewer times than `romacs-agent--reattach-delays'
says: one that has ended its journal, or been cancelled, is left as it is.
Once at least in the middle of a turn, its socket there or not: who found
nothing listening took a dead one's away."
  (let* ((tries (gethash session romacs-agent--reattaching 0))
         (delay (nth tries romacs-agent--reattach-delays)))
    (if (and delay (not (romacs-agent--per-turn-p session)) (not (romacs-agent-cancelled session))
             (not (eq (romacs-agent-state session) 'ended)) (not (romacs-agent-stopped session))
             (or (file-exists-p (romacs-agent-host-socket session))
                 (and (zerop tries) (romacs-agent--cut-turn session))))
        (progn (puthash session (1+ tries) romacs-agent--reattaching)
               (run-at-time delay nil #'romacs-agent--reattach session))
      (when (eq (gethash session romacs-agent--ends-partial) 'attaching)
        (unless (romacs-agent--caught-up-p session) (romacs-agent--finish-attachment session))))))

(defun romacs-agent--reattach (session)
  "Attach SESSION again, unless something has meanwhile."
  (when (and (eq (romacs-agent-loaded (romacs-agent-id session)) session)
             (not (romacs-agent-cancelled session))
             (not (process-live-p (romacs-agent-connection session)))
             (eq (romacs-agent-state session) 'detached))
    (romacs-agent--attach session 0)))

(defun romacs-agent--attach (session &optional tries steal note-retry)
  "Attach to SESSION's supervisor and replay what this server has not seen.
Retried for a while: a new supervisor takes a moment to listen.  Never a
second time while it is attached (a retry come late, another caller): a
second attachment is refused by its supervisor, and the first, no longer
known, would go on unseen; STEAL takes it over, the first let go.
One a worker folds still attaches once it is folded, and this is nil:
its supervisor would replay most of its history.  NOTE-RETRY marks a
background attempt to send held notes, silent on refusal."
  (if (and (not steal) (process-live-p (romacs-agent-connection session)))
      (romacs-agent-connection session)
    (romacs-agent--connect session tries steal note-retry)))

(defun romacs-agent--cut-turn (session)
  "Where the turn SESSION's last supervisor left under way began, its
seq, or nil: as it last said (`status.json'), else by its records.  An
end the session has already, its harness's exit too, is that turn's."
  (let* ((status (romacs-agent--read-status session))
         (turn (if status (gethash "turnSeq" status) (romacs-agent-input-seq session)))
         (done (and status (gethash "doneSeq" status))))
    (and (integerp turn)
         (> turn (max (romacs-agent-done-seq session) (if (integerp done) done 0)))
         (not (and status (member (gethash "state" status) '("exited" "unstarted"))))
         turn)))

(defun romacs-agent--end-dead-run (session)
  "End SESSION's run when its supervisor died in the middle of a turn
\(`romacs-agent--host-dead-p'), as the harness's exit it could not record
would (`romacs-agent--apply-exit-event'); non-nil when it did.  One that
died with no turn under way ends nothing, nor does one stopped here or
giving way to the next."
  (when-let* (((not (or (process-live-p (romacs-agent-connection session)) (romacs-agent-cancelled session)
                        (romacs-agent-stopped session) (eq (romacs-agent-state session) 'starting)
                        (eq (plist-get (romacs-agent-pending-selection session) :state) 'restarting)
                        (gethash session romacs-agent--relaunching)
                        (gethash (romacs-agent-id session) romacs-agent--launched))))
              (turn (romacs-agent--cut-turn session))
              ((romacs-agent--host-dead-p session))
              ;; Owed before its socket goes, which a restart looks for.
              ((progn (when (plist-get (romacs-agent-options session) :parent)
                        (romacs-agent-mark (romacs-agent-id session) 'owed t))
                      (not (romacs-agent--supervisor-listens-p session)))))
    (romacs-agent--apply-status session (romacs-agent--read-status session))
    (setf (romacs-agent-input-seq session) (max turn (or (romacs-agent-input-seq session) 0)))
    (romacs-agent--raise session (list :type 'exit :seq (1+ (romacs-agent-seq session)) :time (float-time)
                                       :status "its supervisor died"))
    (romacs-agent--changed session)
    t))

(defun romacs-agent--connect-failed (session tries steal &optional note-retry)
  "Handle a failed socket connection to SESSION's supervisor."
  (cond ;; Stopped here, its socket left behind: ended, not lost, whatever
        ;; an earlier run's journaled exit replays as.
        ((romacs-agent-stopped session)
         (romacs-agent--caught-up-p session)
         (romacs-agent--set-run-state session (romacs-agent--ended-state session))
         (romacs-agent--changed session)
         (romacs-agent--no-supervisor session)
         nil)
        ((romacs-agent--caught-up-p session)
         ;; It ended before this server attached: its journal says it all.
         ;; The run's end may launch the next, which takes its notes; else
         ;; they find another host.
         (remhash (romacs-agent-id session) romacs-agent--launched)
         (prog1 (romacs-agent--run-ended session)
           (romacs-agent--held-host session)))
        ((> (or tries 0) 0)
         (run-at-time 0.1 nil #'romacs-agent--attach session (1- tries) steal note-retry))
        ;; Not a record from any supervisor: none ever ran.
        ((not (romacs-agent--recorded-p session))
         (romacs-agent--raise session (list :type 'unstarted :seq (1+ (romacs-agent-seq session))
                                            :text "its supervisor never started"))
         (romacs-agent--no-supervisor session)
         nil)
        ((romacs-agent--end-dead-run session) (romacs-agent--no-supervisor session) nil)
        (t (romacs-agent--set-run-state session 'detached)
           (romacs-agent--raise session (list :type 'status :text "supervisor not reachable"))
           ;; No socket at all: no supervisor of it runs, and its notes
           ;; go through a notes-only host; one there may yet answer,
           ;; and they wait for it.
           (unless (file-exists-p (romacs-agent-host-socket session))
             (romacs-agent--no-supervisor session))
           ;; Tried again a while, as a lost attachment is, while its
           ;; socket is there: no view's opening comes to retry it.
           (romacs-agent--reattach-later session)
           nil)))

(defun romacs-agent--dial (session name sentinel request &rest properties)
  "Connect to SESSION's host as NAME, with SENTINEL, and send it REQUEST.
PROPERTIES are the connection's.  A host that dies before it is asked is
one never reached: a `file-error', as from the connection itself."
  (let ((process (make-network-process
                  :name (format "%s-%s" name (romacs-agent--key (romacs-agent-id session)))
                  :family 'local :service (romacs-agent-host-socket session)
                  :coding 'no-conversion :noquery t :filter #'romacs-agent--filter :sentinel sentinel)))
    (cl-loop for (key value) on `(romacs-agent ,session ,@properties) by #'cddr do (process-put process key value))
    (romacs-agent--frame process)
    (condition-case err (process-send-string process (concat (json-serialize request) "\n"))
      (error
       (delete-process process)
       ;; A write to a peer that is gone signals a plain `error', no other does.
       (signal (if (eq (car err) 'error) 'file-error (car err)) (cdr err))))
    process))

(defun romacs-agent--connect (session tries steal &optional note-retry)
  "Connect to SESSION's supervisor and ask to attach, TRIES more times
while it does not yet listen; the connection it replaces is let go."
  (condition-case nil
      (let ((old (romacs-agent-connection session))
            (process (romacs-agent--dial
                      session "romacs-agent" #'romacs-agent--sentinel
                      (romacs-mcp--object "attach" (romacs-mcp--object "from" (romacs-agent--attach-from session)
                                                                       "storageWarnings" t "steal" (if steal t :false)))
                      'note-retry note-retry)))
        ;; SESSION's only once asked: one that fails is no attachment ended.
        (setf (romacs-agent-connection session) process (romacs-agent-caught-up session) nil)
        (when (and (processp old) (process-live-p old)) (delete-process old))
        process)
    (file-error (romacs-agent--connect-failed session tries steal note-retry))))

(defun romacs-agent--no-supervisor (session)
  "Stop awaiting SESSION's supervisor and send held notes through another host."
  (remhash (romacs-agent-id session) romacs-agent--launched)
  (romacs-agent--finish-attachment session)
  (romacs-agent--held-host session))

(defun romacs-agent--held-host (session)
  "A host for SESSION's held notes, when it has any (`romacs-agent--ensure-host')."
  (when (gethash (romacs-agent-id session) romacs-agent--held-notes)
    (romacs-agent--ensure-host session)))

(defun romacs-agent--caught-up-p (session)
  "Replay SESSION's unseen records and return non-nil if its harness exited.
While awaiting a launch, require a new run and exit in the journal
or final status past the sequence seen at launch.
What the replay folded is kept, so the next start reads on from there."
  ;; Begun by this editor, it has read none: on from what it was sent.
  (unless (romacs-agent-journal-start session) (romacs-agent--read-on-from-seen session))
  (let* ((launching (gethash (romacs-agent-id session) romacs-agent--launched))
         ;; Its run's records follow, however many tries have read some since.
         (seen (if (integerp launching) launching (romacs-agent-seq session)))
         ;; With none seen, its whole journal, but only once its run ended.
         (start (or (romacs-agent-journal-start session)
                    (and (zerop (romacs-agent-seq session)) (romacs-agent--launch-ended-p session) 0)))
         (ran nil) (ended nil))
    (when start
      (romacs-agent--read-journal
       session (lambda (record)
                 (cond ((and launching (romacs-agent--note-p record "run") (> (or (gethash "seq" record) 0) seen))
                        (setq ran t ended nil))
                       ((and (not (eq (gethash "exit" record :absent) :absent)) (or ran (not launching)))
                        (setq ended t)))
                 (romacs-agent--record-from-disk session record)) start)
      (let ((partial (eq (gethash session romacs-agent--ends-partial) 'attaching)))
        (when-let* ((status (and (or partial (not ended)) (romacs-agent--read-status session)))
                    ((romacs-agent--exited-after-p status (and launching seen))))
          (when (and partial (romacs-agent--result-ahead session status)) (romacs-agent--fold-unseen session))
          (unless (and launching (romacs-agent--fold-launch-exit session status seen))
            (romacs-agent--apply-status session status partial)
            (romacs-agent--set-run-state session (romacs-agent--ended-state session)))
          (setq ended t)))
      (when ended (romacs-agent--finish-attachment session) t))))

(defun romacs-agent--run-ended (session)
  "Finish SESSION's confirmed run, including a replacement that never attached.
For a per-turn harness a new selection applies before the next turn."
  (romacs-agent--finish-attachment session)
  (when (romacs-agent--finish-selection-resume session)
    (romacs-agent--changed session))
  (when (and romacs-agent--settle-function (romacs-agent--per-turn-p session) (eq (romacs-agent-state session) 'idle))
    (funcall romacs-agent--settle-function session)))

;;; Held notes and notes-only host

(defvar romacs-agent--note-hosts (make-hash-table :test #'equal)
  "Each session id to the connection to the notes-only host started for
it, or t while that host starts.  Its own, never the session's
connection: the session has no supervisor attached, whatever it says.")

(defvar romacs-agent--held-notes (make-hash-table :test #'equal)
  "Each session id to its notes waiting for its supervisor, oldest first,
each with its `romacsNote' id: one runs, or starts, and is not attached
here.  Sent through it each time it acknowledges this server's
attachment, and let go once its record of the note comes back
\(`romacs-agent--held-echoed'); never numbered here.")

(defconst romacs-agent--notes-tries 5
  "How many notes-only hosts in a row a session's held notes are tried
through, a second apart, before they wait for its next note or a drain.")

(defvar romacs-agent--notes-retrying (make-hash-table :test #'equal)
  "The ids of the sessions whose held notes wait a moment for another
notes-only host (`romacs-agent--notes-again').")

(defvar romacs-agent--notes-tried (make-hash-table :test #'equal)
  "Each session id to how many notes-only hosts in a row ended with its
notes still held.")

(defun romacs-agent--check-note (session)
  "Refuse (`user-error') a note for SESSION its journal cannot take here:
detached, its supervisor perhaps running, the journal is that
supervisor's, numbered by it; this server writes it nothing until
attached (another may be)."
  (when (and (eq (romacs-agent-state session) 'detached)
             (not (process-live-p (romacs-agent-connection session)))
             (not (romacs-agent--per-turn-p session))
             ;; What answers at its socket may be the notes-only host
             ;; started here for it, which takes the note.
             (not (gethash (romacs-agent-id session) romacs-agent--note-hosts))
             (romacs-agent-host-socket session) (romacs-agent--supervisor-listens-p session))
    (user-error "Session %s is detached: attach to it (show its chat) first" (romacs-agent-title session))))

(defun romacs-agent--flush-batch-notes ()
  "In `--batch', wait for held notes to echo through their host before exiting.
Interactive sessions and warm restarts never install or run this hook."
  (when (and noninteractive (> (romacs-agent-held-notes-count) 0))
    (romacs-agent--held-hosts)
    (let ((deadline (+ (float-time) 10.0)))
      (while (and (> (romacs-agent-held-notes-count) 0)
                  (romacs-agent-held-notes-live-p)
                  (< (float-time) deadline))
        (accept-process-output nil 0.05)))
    (when (> (romacs-agent-held-notes-count) 0)
      (romacs-agent--held-given-up))))

(defun romacs-agent--note (session note)
  "Record NOTE in SESSION's records, through the host that writes them: its
supervisor, or a notes-only host started for it
\(`romacs-agent--ensure-host').  The note is held until its record comes
back (`romacs-agent--held-echoed'), so one a stolen or ended attachment
never wrote goes again through the next.  This server never numbers or
writes a session's records itself.  Refused while detached from a
supervisor that may run (`romacs-agent--check-note')."
  (romacs-agent--check-note session)
  (let ((connection (romacs-agent-connection session)) (held (copy-hash-table note)))
    ;; Known by its id, NOTE's own if any, when its record comes back.
    ;; Unique across editors: a note an earlier one held, journaled, is
    ;; never taken for this one's echo.
    (unless (gethash "romacsNote" held) (puthash "romacsNote" (romacs-agent--uuid) held))
    (puthash (romacs-agent-id session)
             (append (gethash (romacs-agent-id session) romacs-agent--held-notes) (list held))
             romacs-agent--held-notes)
    (when noninteractive
      (add-hook 'kill-emacs-hook #'romacs-agent--flush-batch-notes 89))
    (if-let* ((host (if (process-live-p connection) connection (romacs-agent--notes-attached session))))
        (process-send-string host (concat (json-serialize (romacs-mcp--object "note" held)) "\n"))
      (romacs-agent--ensure-host session))))

(defun romacs-agent--notes-attached (session)
  "The connection to SESSION's notes-only host once that host has
acknowledged it, else nil."
  (let ((host (gethash (romacs-agent-id session) romacs-agent--note-hosts)))
    (and (processp host) (process-live-p host) (process-get host 'attached) host)))

(defun romacs-agent--ensure-host (session &optional note-retry)
  "A host to write SESSION's held notes: its supervisor, attached when one
may run, else a notes-only host started off the main VM.  Nothing while
a host is on its way: it takes them as it attaches."
  (let ((id (romacs-agent-id session)))
    (cond ((process-live-p (romacs-agent-connection session)))
          ((gethash id romacs-agent--launched))
          ((gethash id romacs-agent--note-hosts))
          ((romacs-agent--supervisor-may-run-p session)
           (romacs-agent--attach session romacs-agent--launch-tries nil note-retry))
          ;; Its directory removed: the session is gone, and its notes
          ;; with it; no host makes it again.
          ((not (file-directory-p (romacs-agent-dir session)))
           (remhash id romacs-agent--held-notes))
          ((null (gethash id romacs-agent--held-notes)))
          (t (funcall romacs-agent--notes-host session)))))

(defvar romacs-agent--notes-host #'romacs-agent--launch-notes
  "Start a notes-only host for a session: the real one, a process.  A
test puts in its place one that writes the held notes and echoes them.")

(defun romacs-agent--launch-notes (session)
  "Start and attach to a host that journals SESSION's held notes from its
last seq and ends when this server lets go."
  (let* ((id (romacs-agent-id session))
         (command (append (list (romacs-agent--program "romacs-agent-host") "--dir" (romacs-agent-dir session)
                                "--socket" (romacs-agent-host-socket session))
                          (romacs-agent--seq-floor session)
                          (list "--notes-only"))))
    (make-directory (file-name-directory (romacs-agent-host-socket session)) t)
    (puthash id t romacs-agent--note-hosts)
    (with-existing-directory
      (if (eq system-type 'darwin)
          (apply #'call-process (car command) nil 0 nil (cdr command))
        (make-process :name (format "romacs-agent-notes-%s" (romacs-agent--key id)) :noquery t
                      :connection-type 'pipe :buffer nil :command (cons "setsid" (cons "--fork" command))
                      :sentinel #'ignore)))
    (romacs-agent--notes-connect session romacs-agent--launch-tries)))

(defun romacs-agent--notes-connect (session tries)
  "Connect to SESSION's notes-only host, TRIES more times 0.1 s apart
while it does not yet listen; given up, its notes stay held."
  (let ((id (romacs-agent-id session)))
    (when (eq (gethash id romacs-agent--note-hosts) t)
      (condition-case nil
          (puthash id (romacs-agent--dial
                       session "romacs-agent-notes" #'romacs-agent--notes-sentinel
                       (romacs-mcp--object "attach" (romacs-mcp--object "from" (max 1 (romacs-agent-seq session))
                                                                        "storageWarnings" t "steal" :false))
                       'notes-only t)
                   romacs-agent--note-hosts)
        (file-error
         (if (> tries 0) (run-at-time 0.1 nil #'romacs-agent--notes-connect session (1- tries))
           (remhash id romacs-agent--note-hosts)
           (romacs-agent--notes-again session)))))))

(defun romacs-agent--notes-sentinel (process _event)
  "A connection to a notes-only host ended: that host ends with it; notes
it did not write go through another (`romacs-agent--notes-again')."
  (unless (process-live-p process)
    (let ((session (process-get process 'romacs-agent)))
      (when (eq (gethash (romacs-agent-id session) romacs-agent--note-hosts) process)
        (remhash (romacs-agent-id session) romacs-agent--note-hosts)
        (romacs-agent--notes-again session)))))

(defun romacs-agent--notes-again (session &optional refused)
  "Retry SESSION's held notes.  Keep trying slowly while REFUSED."
  (let* ((id (romacs-agent-id session)) (tried (gethash id romacs-agent--notes-tried 0))
         (soon (< tried romacs-agent--notes-tries)))
    (if (null (gethash id romacs-agent--held-notes)) (remhash id romacs-agent--notes-tried)
      (when (and (or soon refused) (not (gethash id romacs-agent--notes-retrying)))
        (when soon (puthash id (1+ tried) romacs-agent--notes-tried))
        (puthash id t romacs-agent--notes-retrying)
        (run-at-time (if soon 1 5) nil (lambda ()
                                        (remhash id romacs-agent--notes-retrying)
                                        (romacs-agent--ensure-host session t)))))))

(defun romacs-agent--held-hosts ()
  "Start a host for each session's held notes that none is on its way
to: a batch process's exit then waits for them
\(`romacs-agent--flush-batch-notes')."
  (maphash (lambda (id _notes)
             (when-let* ((session (romacs-agent-loaded id)))
               (remhash id romacs-agent--notes-tried)
               (romacs-agent--ensure-host session)))
           (copy-hash-table romacs-agent--held-notes)))

(defun romacs-agent--held-given-up ()
  "A batch process ends with notes still held: name each session's, by
their types, in the log and the usage log."
  (maphash (lambda (id notes)
             (let ((types (mapcar (lambda (note) (format "%s" (gethash "type" note))) notes)))
               (message "romacs-agent: %d notes of session %s not saved: %s" (length notes) id (string-join types ", "))
               (when (fboundp 'romacs-usage-log-note)
                 (romacs-usage-log-note "agent-notes-not-saved" :session id :notes (vconcat types)))))
           romacs-agent--held-notes))

(defun romacs-agent--end-notes-host (session)
  "Let SESSION's notes-only host go, starting or attached: it ends, and
frees the session's lock, once let go (or, never attached, a moment
later).  An attachment that meets it where a supervisor is looked for
lets it go and looks again; notes it did not echo stay held."
  (let ((host (gethash (romacs-agent-id session) romacs-agent--note-hosts)))
    (remhash (romacs-agent-id session) romacs-agent--note-hosts)
    (when (and (processp host) (process-live-p host)) (delete-process host))))

(defun romacs-agent--notes-written (session)
  "Let SESSION's notes-only host go after all held notes are written."
  (let ((id (romacs-agent-id session)))
    (unless (gethash id romacs-agent--held-notes)
      (remhash id romacs-agent--notes-tried)
      (when-let* ((host (gethash id romacs-agent--note-hosts)) ((processp host)))
        (run-at-time 0 nil (lambda ()
                             (when (and (process-live-p host) (null (gethash id romacs-agent--held-notes)))
                               (delete-process host))))))))

(defun romacs-agent--held-echoed (session record)
  "RECORD, SESSION's, is a held note come back from its supervisor: let
it go.  Never for a replay's copy (`romacs-agent--copies'): it shares
the session's id, and an old note there may share a held one's."
  (when-let* ((input (gethash "in" record))
              ((hash-table-p input)) (confirm romacs-agent--input-echo-function))
    (funcall confirm session input))
  (when-let* (((not (romacs-agent--replay-copy-p session)))
              (note (gethash "note" record))
              ((hash-table-p note))
              (id (gethash "romacsNote" note))
              (held (gethash (romacs-agent-id session) romacs-agent--held-notes)))
    (let ((rest (cl-remove-if (lambda (h) (equal (gethash "romacsNote" h) id)) held)))
      (if rest (puthash (romacs-agent-id session) rest romacs-agent--held-notes)
        (remhash (romacs-agent-id session) romacs-agent--held-notes)
        (romacs-agent--notes-written session)))))

(defun romacs-agent--supervisor-may-run-p (session)
  "Whether a supervisor of SESSION may be running, not attached here: one
launched here and not yet attached or failed, or one answering at its
socket."
  (or (gethash (romacs-agent-id session) romacs-agent--launched)
      (and (romacs-agent-host-socket session) (file-exists-p (romacs-agent-host-socket session))
           (romacs-agent--supervisor-listens-p session))))

(defun romacs-agent--send-held (session process)
  "Send SESSION's held notes through its supervisor's PROCESS, in order,
as it acknowledges this server's attachment: kept until each comes back
\(`romacs-agent--held-echoed'), so one a refused or stolen attachment
never wrote goes again with the next.  The replay before the
acknowledgement has let go of the ones written already.  A PROCESS
gone meanwhile (its attachment stolen, its host ended) takes none: they
stay held for the next host, and nothing is signalled in the filter
this runs from, whose records after the acknowledgement would be lost."
  (remhash (romacs-agent-id session) romacs-agent--launched)
  (let ((lines (mapcar (lambda (note) (concat (json-serialize (romacs-mcp--object "note" note)) "\n"))
                       (gethash (romacs-agent-id session) romacs-agent--held-notes))))
    (condition-case nil
        (dolist (line lines) (process-send-string process line))
      ;; Its pipe closed as it was written to.
      (error nil))))

(defun romacs-agent-held-notes-count ()
  "How many notes wait for a supervisor that is not attached here."
  (let ((count 0))
    (maphash (lambda (_id notes) (cl-incf count (length notes))) romacs-agent--held-notes)
    count))

(defun romacs-agent-held-notes-live-p ()
  "Whether a host is on its way for some held notes: launched here,
attached, or to start once its session is moved."
  (catch 'live
    (maphash (lambda (id _notes)
               (when (or (gethash id romacs-agent--launched)
                         (gethash id romacs-agent--note-hosts)
                         (gethash id romacs-agent--notes-retrying)
                         (when-let* ((session (romacs-agent-loaded id))) (process-live-p (romacs-agent-connection session))))
                 (throw 'live t)))
             romacs-agent--held-notes)
    nil))

(setq romacs-agent--record-before-function #'romacs-agent--held-echoed)

(provide 'romacs-agent-attach)
;;; romacs-agent-attach.el ends here
