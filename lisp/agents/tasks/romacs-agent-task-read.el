;;; romacs-agent-task-read.el --- A task's progress and history, as MCP reads them  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What an orchestrator reads of a task it manages, as plain data: what it
;; does now, from its summary (`romacs-agent-summary'), and its latest
;; history as a page of items, as T3 Code's thread_read gives a thread's.
;;
;; The history is read through the readers its chat reads with
;; (`romacs-agent-log-source-fill'), never a copy: its harness's own logs,
;; live or not, as far as the harness has written them; a live ring host's
;; snapshot when it has none (agy); else its journal or old SQLite records.
;; Each read takes a log's end, at most `romacs-agent-history-view-bytes' of
;; it, or an old chat's latest `romacs-agent-task-read--records', so a huge
;; transcript never holds the editor.  Positions count items from the
;; read's start: the history's own unless it was cut (historyCut).  An
;; item's id identifies its source record. Assistant cursors also bind
;; the text through the returned offset so the answer can keep growing
;; without silently substituting a different answer at the same place.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'romacs-mcp)
(require 'romacs-agent-page)
(require 'romacs-agent-state)
(require 'romacs-agent-summary)
(require 'romacs-agent-handoff)
(require 'romacs-agent-history-read)
(require 'romacs-agent-events)

;;; Progress: what a task does now

(defun romacs-agent-task-read--name (value)
  "VALUE, a symbol or a string, as a plain string; :null for nil."
  (cond ((null value) :null)
        ((symbolp value) (symbol-name value))
        ((stringp value) (substring-no-properties value))
        (t (format "%s" value))))

(defun romacs-agent-task-read--worker (row)
  "Worker ROW of a session (`romacs-agent-summary-children-rows') as an
object: a delegated thread by its taskId, a harness's own subagent or
command by its tool id, each with its state key and what it says it
does; fields it has none of are left out."
  (let ((object (romacs-mcp--object))
        (thread (plist-get row :id)))
    (pcase-dolist (`(,key . ,value)
                   `(("kind" . ,(cond (thread "thread") ((plist-get row :subagent) "subagent") (t "command")))
                     ("id" . ,(or thread (plist-get row :tool)))
                     ("taskId" . ,thread)
                     ("link" . ,(and thread (concat "agent:" thread)))
                     ("title" . ,(plist-get row :title))
                     ("state" . ,(plist-get row :state))
                     ("stateKey" . ,(plist-get row :key))
                     ("activity" . ,(plist-get row :activity))
                     ("unit" . ,(plist-get row :unit))))
      (when value (puthash key (romacs-agent-task-read--name value) object)))
    object))

(defun romacs-agent-task-read-progress (summary &optional brief)
  "What the session SUMMARY says (`romacs-agent-summary') does now, as an
object: its state key as its views show it, what it does, the tool its
turn runs, when that turn began and when it was last active, the unit it
watches, its context used of its window, each :null when it has none,
and, unless BRIEF, its workers (`romacs-agent-task-read--worker')."
  (let ((null (lambda (v) (or v :null))))
    (apply
     #'romacs-mcp--object
     "stateKey" (romacs-agent-task-read--name (romacs-agent-summary-state-key summary))
     "activity" (romacs-agent-task-read--name (romacs-agent-summary-activity summary))
     "activeTool" (romacs-agent-task-read--name (romacs-agent-summary-active-tool summary))
     "turnConfirmed" (funcall null (romacs-agent-summary-turn-confirmed summary))
     "turnStartedAt" (funcall null (romacs-agent-summary-turn-start summary))
     "lastActivityAt" (funcall null (romacs-agent-summary-last-time summary))
     "watchUnit" (romacs-agent-task-read--name (romacs-agent-summary-watch-unit summary))
     "contextUsed" (funcall null (romacs-agent-summary-context-used summary))
     "contextWindow" (funcall null (romacs-agent-summary-context-window summary))
     (unless brief
       (list "workers" (vconcat (mapcar #'romacs-agent-task-read--worker (romacs-agent-summary-children-rows summary))))))))

(defun romacs-agent-task-read-messages (summary)
  "What the session SUMMARY says of the messages sent it, as an object:
queued, those waiting for it (`romacs-agent-sent-queued-json'); and,
when its parent sent it any numbered (`romacs-agent-sent-read'),
lastMessageRead, the last its last result's turn had (null: none known),
and unreadMessages, those that result predates."
  (let ((object (romacs-mcp--object "queued" (romacs-agent-sent-queued-json (romacs-agent-summary-queued summary)))))
    (when-let* ((read (romacs-agent-sent-read (romacs-agent-summary-parent-messages summary)
                                              (romacs-agent-summary-done-seq summary))))
      (puthash "lastMessageRead" (if (memql (car read) '(nil 0)) :null (car read)) object)
      (puthash "unreadMessages" (vconcat (cdr read)) object))
    object))

;;; Reading: a session's latest events, bounded

(declare-function romacs--harness-log-fill "crates/romacs-vm/src/prims/agent_log.rs" (handle direction lines bytes scan))

(defconst romacs-agent-task-read--records 4000
  "The most of an old chat's SQLite records a read replays, those just
before its journal's page.")

(defun romacs-agent-task-read--budget ()
  "How much of a log's end a read takes: (LINES BYTES SCAN), as
`romacs--harness-log-fill' takes it, `romacs-agent-history-view-bytes' of it."
  (list most-positive-fixnum romacs-agent-history-view-bytes romacs-agent-history-view-bytes))

(defun romacs-agent-task-read--plan-events (plan &optional session)
  "The events of segment PLAN's newest run when it is a harness log, its
end read within `romacs-agent-task-read--budget', to where its harness
has written it: (EVENTS . CUT), CUT whether history before them was left
unread (the run's start, or runs before it); nil when the newest
segment has no named log or shows nothing yet. Return a failure or
`gone' unchanged so a gap cannot hide a turn in another source."
  (when-let* ((run (car (last plan)))
              ((romacs-agent-history-paged-run-p run))
              (harness (plist-get run :harness))
              (read (or (romacs-agent-history-open-run run :budget (romacs-agent-task-read--budget)
                                                       :session session :current t)
                        'gone)))
    (if (romacs-agent-history-gap-p read)
        read
      (when (cdr read) (romacs-agent-history-close (cdr read)))
      (when (car read)
        (cons (mapcar (lambda (e) (romacs-agent-reply-author harness e)) (car read))
              (or (and (cdr read) t) (not (eq run (car plan)))))))))

(defun romacs-agent-task-read--run-harness (record)
  "The harness RECORD, a run note, names, a symbol; nil for any other."
  (when-let* (((hash-table-p record))
              ((romacs-agent--note-p record "run"))
              (name (gethash "harness" (gethash "note" record)))
              ((stringp name)))
    (intern name)))

(defun romacs-agent-task-read--placed (session records gap)
  "SESSION's RECORDS as a replay takes them: (HARNESS . RECORDS), HARNESS
the one the first of them ran under, found without searching its records
\(`romacs-agent--harness-at' may), nil for a session that never switched
harness.  A run note first names it; one inside SQLite, its last run
note there before it (one row, indexed), else the one it began in.  Past SQLite
with GAP, records unread before them, run notes were unseen: those up to
a run note in RECORDS ran under one unknown and are left out, the note
naming the rest's; with none in them, all are of its last run
\(`romacs-agent--run-harness')."
  (if-let* ((start (romacs-agent--switched-from session)))
      (let* ((first (seq-find #'hash-table-p records))
             (seq (and first (gethash "seq" first)))
             (end (and (integerp seq) (romacs-agent-events-p session) (romacs-agent-events-end session)))
             (unseen (and gap (not (and end (< seq end)))))
             (switch (and unseen (cl-position-if #'romacs-agent-task-read--run-harness records))))
        (cond ((romacs-agent-task-read--run-harness first) (cons (romacs-agent-task-read--run-harness first) records))
              (switch (let ((rest (nthcdr switch records))) (cons (romacs-agent-task-read--run-harness (car rest)) rest)))
              (unseen (cons (romacs-agent--run-harness session) records))
              (t (let ((note (and end (romacs-agent-events-last-note session "run" (min seq end)))))
                   (cons (or (and (hash-table-p note) (stringp (gethash "harness" note)) (intern (gethash "harness" note)))
                             (intern start))
                         records)))))
    (cons nil records)))

(defun romacs-agent-task-read--replayed (session records &optional gap)
  "RECORDS, SESSION's journal records, replayed on a copy of it
\(`romacs-agent-replay-copy') as the events they raise; one that is an
event already (a `large' record's) as it is.  GAP when records before
them were left unread: those of an unknown harness are left out
\(`romacs-agent-task-read--placed')."
  (pcase-let* ((`(,harness . ,records) (romacs-agent-task-read--placed session records gap))
               (copy (romacs-agent-replay-copy session nil harness))
               (events nil)
               (romacs-agent-event-functions (list (lambda (s e) (push (romacs-agent-reply-author (romacs-agent-harness s) e) events)))))
    (setf (romacs-agent-message copy) nil)
    (dolist (record records)
      (if (hash-table-p record) (romacs-agent-replay-record copy record) (push record events)))
    (nreverse events)))

(defun romacs-agent-task-read--ring-events (session)
  "Live ring host SESSION's events from its ring's snapshot
\(`romacs-agent--fetch-ring'), when it has no harness log to read:
\(EVENTS . CUT), CUT when the ring's first record is not the first; nil
for no snapshot."
  (when-let* ((snap (romacs-agent--fetch-ring session)))
    (let* ((records (plist-get snap :records))
           (cut (and (hash-table-p (car records)) (> (gethash "seq" (car records) 1) 1))))
      (cons (romacs-agent-task-read--replayed session records cut) cut))))

(defun romacs-agent-task-read--journal-page (session)
  "The page at the end of SESSION's journal read within
`romacs-agent-task-read--budget' (`romacs--harness-log-fill'): (ITEMS .
MORE), MORE when the journal goes on above them; nil for no journal."
  (when-let* ((handle (romacs-agent-history-open-journal session)))
    (unwind-protect
        (let ((page (apply #'romacs--harness-log-fill handle 'up (romacs-agent-task-read--budget))))
          (cons (plist-get page :items) (and (plist-get page :hole) t)))
      (romacs-agent-history-close handle))))

(defun romacs-agent-task-read--sqlite-records (session start end)
  "SESSION's SQLite records from seq START to seq END, oldest first."
  (let ((records nil))
    (romacs-agent-events-read session (lambda (record) (push record records)) start end)
    (nreverse records)))

(defun romacs-agent-task-read--past (records end)
  "Journal RECORDS after the last whose seq is before END, SQLite's end:
those SQLite does not hold.  Only a seq says so: a record with none (a
`large' one's notice) goes with what follows it."
  (let ((past records))
    (cl-loop for tail on records
             for seq = (and (hash-table-p (car tail)) (gethash "seq" (car tail)))
             when (and (integerp seq) (< seq end)) do (setq past (cdr tail)))
    past))

(defun romacs-agent-task-read--kept-events (session)
  "SESSION's events from its journal's last page and, an old chat's, the
SQLite records before it when that page reaches back to them (read
whole, or holding a record SQLite has): (EVENTS . CUT), CUT whether
earlier records, or the transcript it was imported from, were left
unread; nil when those show nothing.  Bounded: the page is split from
SQLite by seq (`romacs-agent-events-end', one indexed look), not by
looking for their seam in the journal, and no more than
`romacs-agent-task-read--records' SQLite records are read."
  (pcase-let* ((`(,items . ,more) (romacs-agent-task-read--journal-page session))
               (records (romacs-agent-events-journal-records items))
               (end (and (romacs-agent-events-p session) (romacs-agent-events-end session)))
               (past (if end (romacs-agent-task-read--past records end) records))
               (reach (and end (> end 1) (or (not more) (not (eq past records)))))
               (start (and reach (max 1 (- end romacs-agent-task-read--records))))
               (cut (if reach (> start 1) more))
               (events (romacs-agent-task-read--replayed
                        session (append (and reach (romacs-agent-task-read--sqlite-records session start end)) past)
                        cut)))
    (and events (cons events (and (or cut (romacs-agent-imported session)) t)))))

(defun romacs-agent-task-read-events (session)
  "SESSION's latest history as the events its chat draws, read bounded by
the readers its chat reads with: (EVENTS . CUT), CUT whether earlier
history was left unread.  Its newest segment's harness log, as far as it
has written it, live or not: what is read of it stays as it is as it
grows.  Else, live, its ring host's snapshot; else its journal's end,
with an old chat's SQLite records before it; else none.  Read from
those, history in older segments is left out, and said to be."
  (let* ((plan (romacs-agent-history-segment-plan session))
         (log (and plan (romacs-agent-task-read--plan-events plan session))))
    (if (and log (not (romacs-agent-history-gap-p log)))
        log
      (let* ((live (romacs-agent--live-host-p session))
             (backend (romacs-agent-history-backend session :live live))
             (read (pcase backend
                     ('ring (or (romacs-agent-task-read--ring-events session)
                                (romacs-agent-task-read--kept-events session)))
                     ((or 'sqlite 'journal) (romacs-agent-task-read--kept-events session))
                     (_ (or (and live (romacs-agent-task-read--ring-events session))
                            (romacs-agent-task-read--kept-events session))))))
        (cons (append (car (romacs-agent-history-gap log 'gap)) (car read))
              (or (cdr read) (and (or log (cdr plan)) t)))))))

;;; Items: events as T3 Code's timeline items

(defconst romacs-agent-task-read--notices
  '(status steps error unstarted compacted renewed exit gap seam large approval plan answered rolled-back)
  "The events the activity view lists as notices.")

(cl-defstruct (romacs-agent-task-read--fold (:constructor romacs-agent-task-read--fold-make) (:copier nil))
  "Events made into items so far: the items, newest first; the assistant
message streaming, its parts newest first and its first event; the
turn's last message; its tool calls' items by id; whether tools and
notices are items (the activity view)."
  items stream start replied (tools (make-hash-table :test #'equal)) activity)

(defun romacs-agent-task-read--anchor (event)
  "Identify EVENT by its own record and position, independent of the window."
  (let* ((seq (plist-get event :seq)) (at (plist-get event :at))
         (record (or (plist-get event :message) (plist-get event :uuid)))
         (place (cond ((integerp seq) (format "s%d" seq))
                      ((and (consp at) (integerp (car at)) (integerp (cdr at)))
                       (format "a%d.%d" (car at) (cdr at))))))
    (if (stringp record) (concat place ":" record) place)))

(defun romacs-agent-task-read--push (fold type event &rest fields)
  "Push an item of TYPE made at EVENT, with FIELDS (:status :title :text),
onto FOLD's items; return it."
  (let ((item (append (list :type type :anchor (romacs-agent-task-read--anchor event)
                            :time (plist-get event :time))
                      (and (equal type "assistant") (list :harness (plist-get event :harness)))
                      fields)))
    (push item (romacs-agent-task-read--fold-items fold))
    item))

(defun romacs-agent-task-read--flush (fold status &optional end)
  "Push FOLD's streaming message with STATUS when closed by END."
  (let ((start (romacs-agent-task-read--fold-start fold)))
    (when-let* ((reply (romacs-agent-handoff-reply (romacs-agent-task-read--fold-stream fold) (or end start))))
      (setf (romacs-agent-task-read--fold-replied fold)
            (romacs-agent-task-read--push fold "assistant" start :status status :message (plist-get reply :message)
                                          :text (string-trim-right (plist-get reply :text))))))
  (setf (romacs-agent-task-read--fold-stream fold) nil (romacs-agent-task-read--fold-start fold) nil))

(defun romacs-agent-task-read--from (from)
  "Who a message came FROM (a name, or a plist naming one), as a string."
  (cond ((stringp from) from)
        ((consp from) (or (plist-get from :name) (plist-get from :id) "another session"))
        (t "another session")))

(defun romacs-agent-task-read--arrival (fold event)
  "Keep EVENT's full text, including the task and reply ids of old wakes."
  (let ((senders (if-let* ((messages (plist-get event :messages)))
                     (mapcar #'romacs-agent-handoff-sender messages)
                   (mapcar (lambda (item) (romacs-agent-task-read--from (plist-get item :from)))
                           (or (plist-get event :arrivals) (list event))))))
    (romacs-agent-task-read--push fold "message" event :status "completed" :text (or (plist-get event :full) (romacs-agent-transcript-input-text event))
                                  :title (concat "From " (string-join (delete-dups senders) ", ")))))

(defun romacs-agent-task-read--input (fold event)
  "Push EVENT onto FOLD with its published origin."
  (if (or (plist-get event :messages) (plist-get event :arrivals))
      (romacs-agent-task-read--arrival fold event)
    (let ((command (plist-get event :command)))
      (romacs-agent-task-read--push fold (if command "notice" "user") event :status "completed"
                                    :title (and command "Command") :text (romacs-agent-transcript-input-text event)))))

(defun romacs-agent-task-read--tool (fold event)
  "Fold tool EVENT into FOLD: a call started is an item, running; its end
gives that item its status and output."
  (let ((id (plist-get event :id)) (tools (romacs-agent-task-read--fold-tools fold)))
    (pcase (plist-get event :state)
      ('started
       (let ((item (romacs-agent-task-read--push fold "tool" event :status "running"
                                                 :title (romacs-agent-handoff-tool-line event) :text nil)))
         (when (stringp id) (plist-put item :tool-id id) (puthash id item tools))))
      ((and (or 'completed 'failed) state)
       (when-let* ((item (gethash id tools)))
         (plist-put item :status (symbol-name state))
         (let ((output (plist-get event :output)))
           (plist-put item :text (if (stringp output) output (and output (format "%s" output))))))))))

(defun romacs-agent-task-read--steps (event)
  "The step list EVENT gives, as text: its note, then a line a step."
  (mapconcat #'identity
             (append (ensure-list (plist-get event :note))
                     (mapcar (lambda (step) (format "[%s] %s" (plist-get step :status) (plist-get step :text)))
                             (plist-get event :steps)))
             "\n"))

(defun romacs-agent-task-read--notice (fold event)
  "Push EVENT onto FOLD as a notice, when the activity view lists its kind
\(`romacs-agent-task-read--notices'): a state the chat notes, an error, a
compaction, a renewal."
  (let* ((type (plist-get event :type))
         (text (if (eq type 'steps) (romacs-agent-task-read--steps event) (plist-get event :text))))
    (when (and (memq type romacs-agent-task-read--notices)
               (not (and (eq type 'status) (member text '("requesting" "selection armed")))))
      (romacs-agent-task-read--push
       fold "notice" event :status (if (memq type '(error unstarted)) "failed" "completed")
       :title (symbol-name type)
       :text (let ((said (or text (plist-get event :why) (plist-get event :name) (plist-get event :status))))
               (and said (if (stringp said) said (format "%s" said))))))))

(defun romacs-agent-task-read--done (fold event)
  "Fold turn end EVENT into FOLD: its streamed message is an item, and so
is its reply unless it is the turn's last message again; in the activity
view, so is the end, failed or interrupted as it says."
  (romacs-agent-task-read--flush fold "completed")
  (let ((text (plist-get event :text)) (replied (romacs-agent-task-read--fold-replied fold)))
    (when (and (stringp text) (not (string-blank-p text)) (not (plist-get event :error)))
      (if (and replied (romacs-agent-handoff-same-reply-p replied event))
          (plist-put replied :text text)
        (romacs-agent-task-read--push fold "assistant" event :status "completed" :text text))))
  (when (romacs-agent-task-read--fold-activity fold)
    (romacs-agent-task-read--push
     fold "turn" event :status (cond ((plist-get event :interrupted) "interrupted") ((plist-get event :error) "failed")
                                     (t "completed"))
     :title "Turn ended" :text (and (plist-get event :error) (or (plist-get event :reason) (plist-get event :text)))))
  (setf (romacs-agent-task-read--fold-replied fold) nil))

(defun romacs-agent-task-read--step (fold event)
  "Fold EVENT, the next of a history, into FOLD.  Work under a tool call
\(an event with a :parent) is that call's, not an item."
  (let ((top (not (plist-get event :parent))) (activity (romacs-agent-task-read--fold-activity fold)))
    (pcase (plist-get event :type)
      ('input (romacs-agent-task-read--flush fold "completed")
              (unless (plist-get event :unconfirmed) (setf (romacs-agent-task-read--fold-replied fold) nil))
              (when (plist-get event :text) (romacs-agent-task-read--input fold event)))
      ('arrival (when top (romacs-agent-task-read--arrival fold event)))
      ('delta (when (and top (stringp (plist-get event :text)))
                (unless (romacs-agent-task-read--fold-stream fold) (setf (romacs-agent-task-read--fold-start fold) event))
                (push (plist-get event :text) (romacs-agent-task-read--fold-stream fold))))
      ('gap (romacs-agent-task-read--notice fold event))
      ('message-end (when top (romacs-agent-task-read--flush fold "completed" event)))
      ('done (romacs-agent-task-read--done fold event))
      ('tool (when (and activity top) (romacs-agent-task-read--flush fold "completed")
                   (romacs-agent-task-read--tool fold event)))
      (_ (when activity (romacs-agent-task-read--notice fold event))))))

(defun romacs-agent-task-read--finish (items &optional source)
  "Project finished replies and identify ITEMS by tool id or type and anchor.
Use the previous anchor for inferred turn ends, count duplicates and bind
log ids to SOURCE so a replacement log cannot reuse their byte offsets."
  (let ((seen (make-hash-table :test #'equal)) (previous "start") (log-id (and source (secure-hash 'sha256 source))))
    (cl-loop for item in items
             for type = (plist-get item :type)
             for tool = (plist-get item :tool-id)
             for anchor = (plist-get item :anchor)
             for base = (cond (tool (concat "tool:" tool)) (anchor (concat type ":" anchor))
                              (t (concat type ":" previous "+")))
             for count = (puthash base (1+ (gethash base seen -1)) seen)
             for text = (when (and (equal type "assistant") (equal (plist-get item :status) "completed"))
                          (romacs-agent-reply-text (plist-get item :harness) (plist-get item :text)))
             do (when log-id (setq base (concat base ":" log-id)))
                (plist-put item :id (if (> count 0) (format "%s#%d" base count) base))
                (when anchor (setq previous anchor))
                (when text (plist-put item :text text))
             unless (and text (string-blank-p text)) collect item)))

(defun romacs-agent-task-read--confirmed (events)
  "EVENTS without a last turn end no record confirms: a harness log's
reader ends a turn where the log ends, :provisional, though it may go on
\(`romacs-agent-claude-history--events')."
  (let ((last (car (last events))))
    (if (and (eq (plist-get last :type) 'done) (plist-get last :provisional))
        (butlast events)
      events)))

(defun romacs-agent-task-read-items (events view)
  "Read EVENTS in order as items in VIEW.
\"messages\" includes prompts, command notices, messages from other sessions,
wakes, history gaps and assistant messages.  \"activity\" adds tool calls,
turn ends and other notices.  Items have :id :type :status :title :text :time.
A message still streaming at the end is an item, its status streaming;
a turn end only its harness's next event confirms is none yet."
  (let ((fold (romacs-agent-task-read--fold-make :activity (equal view "activity"))))
    (dolist (event (romacs-agent-task-read--confirmed events)) (romacs-agent-task-read--step fold event))
    (romacs-agent-task-read--flush fold "streaming")
    (romacs-agent-task-read--finish (nreverse (romacs-agent-task-read--fold-items fold)) (plist-get (car events) :source))))

;;; A page of items

(defun romacs-agent-task-read--int (arguments key default low high)
  "ARGUMENTS' KEY, an integer, within LOW and HIGH (clamped, as T3 Code
clamps a limit past its maximum); DEFAULT when not given."
  (let ((value (gethash key arguments)))
    (cond ((memq value '(nil :null)) default)
          ((not (integerp value)) (user-error "%s must be an integer" key))
          (t (max low (min high value))))))

(defun romacs-agent-task-read--cursor (item end)
  "Identify ITEM and the answer prefix already read through END."
  (let ((id (plist-get item :id)))
    (if (equal (plist-get item :type) "assistant")
        (format "%d:%s:%s" end (secure-hash 'sha256 (plist-get item :text) 0 end) id)
      id)))

(defun romacs-agent-task-read--find (vec cursor &optional offset)
  "Return (POSITION . RESUME) for CURSOR in VEC, refusing a gap to OFFSET.
RESUME is the served prefix length when the answer has more text."
  (let* ((prefix (string-match (rx string-start (group (+ digit)) ":" (= 64 hex-digit) ":") cursor))
         (end (and prefix (string-to-number (match-string 1 cursor))))
         (id (if prefix (substring cursor (match-end 0)) cursor))
         (pos (cl-position id vec :key (lambda (item) (plist-get item :id)) :test #'equal))
         (item (and pos (aref vec pos))))
    (if (and item (<= (or offset 0) (or end most-positive-fixnum))
             (<= (or end 0) (length (plist-get item :text)))
             (equal cursor (romacs-agent-task-read--cursor item (or end 0))))
        (cons pos (and end (< end (length (plist-get item :text))) end))
      (user-error "History cursor expired or view changed. Items may be missing. Read the latest page again"))))

(defun romacs-agent-task-read--object (item position max offset)
  "ITEM at POSITION as an object, its text from OFFSET, at most MAX
characters of it, and where the rest begins when it is cut."
  (let* ((text (plist-get item :text))
         (text (and text (substring-no-properties text)))
         (start (min (or offset 0) (length (or text ""))))
         (end (and text (min (length text) (+ start max))))
         (cut (and text (< end (length text)))))
    (romacs-mcp--object
     "position" position "itemId" (romacs-agent-task-read--cursor item end) "type" (plist-get item :type)
     "status" (or (plist-get item :status) :null)
     "title" (if-let* ((title (plist-get item :title))) (substring-no-properties title) :null)
     "text" (if text (substring text start end) :null)
     "textTruncated" (if cut t :false) "nextTextOffset" (if cut end :null)
     "time" (or (plist-get item :time) :null))))

(defun romacs-agent-task-read--position (vec arguments key fallback low)
  "Resolve KEY in ARGUMENTS to (POSITION . RESUME) in VEC."
  (let ((id (gethash (concat key "ItemId") arguments)))
    (if (memq id '(nil :null))
        (list (romacs-agent-task-read--int arguments key fallback low (length vec)))
      (romacs-agent-task-read--find vec id))))

(defun romacs-agent-task-read--window (vec arguments)
  "Return (START END OFFSET FORWARD) in VEC for ARGUMENTS.
Only the first item can resume at a text offset."
  (if-let* ((item (gethash "itemId" arguments)))
      (let* ((offset (romacs-agent-task-read--int arguments "textOffset" 0 0 most-positive-fixnum))
             (pos (car (romacs-agent-task-read--find vec item offset))))
        (list pos (1+ pos) offset t))
    (pcase-let* ((count (length vec))
                 (limit (romacs-agent-task-read--int arguments "limit" 20 1 100))
                 (`(,after . ,resume) (romacs-agent-task-read--position vec arguments "after" nil -1))
                 (end (car (romacs-agent-task-read--position vec arguments "before" count 0))))
      (if after
          (let ((start (if resume after (min count (1+ after)))))
            (list start (min count (+ start limit)) resume t))
        (list (max 0 (- end limit)) end nil nil)))))

(defconst romacs-agent-task-read--cut-note
  "Some items are cut off (textTruncated): read the rest with that itemId and textOffset=nextTextOffset, or raise \
maxCharsPerItem."
  "What a page with an item cut says.")

(defun romacs-agent-task-read-page (items cut arguments &optional task)
  "A page of ITEMS (`romacs-agent-task-read-items'), the history's latest
read (earlier left out when CUT), as ARGUMENTS ask (romacs_task_read's):
the items, chronological, how many there are, and where to read on."
  (pcase-let* ((vec (vconcat items))
               (max (romacs-agent-task-read--int arguments "maxCharsPerItem" 4000 100 20000))
               (`(,first ,end ,offset ,forward) (romacs-agent-task-read--window vec arguments))
               (size (- end first)))
    (romacs-agent-page-fit
     (* size max)
     (lambda (budget)
       (let* ((n (if (zerop size) 0 (max 1 (/ budget max))))
              (start (if forward first (- end n)))
              (range (cons start (+ start n)))
              (page (romacs-agent-task-read--slice vec range (min budget max) offset cut)))
         (when task (puthash "task" task page))
         page)))))

(defun romacs-agent-task-read--slice (vec window max offset cut)
  (let* ((count (length vec))
         (page (cl-loop for position from (car window) below (cdr window)
                        collect (romacs-agent-task-read--object (aref vec position) position max
                                                               (and (= position (car window)) offset)))))
    (romacs-mcp--object
     "items" (vconcat page) "totalItems" count "historyCut" (if cut t :false)
     "hasMore" (if (< (cdr window) count) t :false)
     "earlierPosition" (if (and page (> (car window) 0)) (car window) :null)
     "earlierItemId" (if (and page (> (car window) 0)) (gethash "itemId" (car page)) :null)
     "nextItemId" (if page (gethash "itemId" (car (last page))) :null)
     "nextPosition" (if page (1- (cdr window)) :null)
     "note" (if (cl-some (lambda (object) (eq (gethash "textTruncated" object) t)) page)
                romacs-agent-task-read--cut-note
              :null))))

(defun romacs-agent-task-read (session arguments &optional task)
  "A page of SESSION's latest history as ARGUMENTS ask (romacs_task_read's
view, limit, before, after, maxCharsPerItem, itemId and textOffset):
read (`romacs-agent-task-read-events'), made items in its view
\(`romacs-agent-task-read-items'), and paged (`romacs-agent-task-read-page')."
  (let ((view (let ((view (gethash "view" arguments))) (if (memq view '(nil :null)) "messages" view))))
    (unless (member view '("messages" "activity"))
      (user-error "view must be messages or activity, not %S" view))
    (pcase-let ((`(,events . ,cut) (romacs-agent-task-read-events session)))
      (romacs-agent-task-read-page (romacs-agent-task-read-items events view) cut arguments task))))

(provide 'romacs-agent-task-read)
;;; romacs-agent-task-read.el ends here
