;;; romacs-agent-service-history.el --- Agent service history serving  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Serves `agents/session.history' for every session storage backend:
;; legacy SQLite-imported sessions (`romacs-agent-events-p'), plain
;; `journal.jsonl' sessions, and live ring / native harness transcript
;; sessions (`romacs-agent-history-segment-plan').  All service-level
;; callbacks (`:unit-budget', `:live-peer-p', `:epoch', `:adapter',
;; `:bounded', `:token') are passed in via an OPS plist so this module
;; stays a clean lower layer of `romacs-agent-service'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent)
(require 'romacs-agent-rpc)
(require 'romacs-agent-service-peer)
(require 'romacs-agent-events)
(require 'romacs-agent-history-read)
(require 'romacs-agent-kept)
(require 'romacs-agent-store)
(require 'romacs-agent-ring)

(declare-function romacs-agent--request-ring "romacs-agent-journal" (session query then))
(declare-function romacs-agent-service--last-seq "romacs-agent-service-subscriptions" (session))
(declare-function romacs-agent--live-host-p "romacs-agent-relay" (session))
(declare-function romacs-agent--ring-host-p "romacs-agent-journal" (session))

(defconst romacs-agent-service--catch-up 4000
  "The most records a history read after a place spans: further behind,
it is `reset'.")

(defconst romacs-agent-service--records 20000
  "The most records a read from the end spans before UPTO, and how many
when its client asks for no fewer: a turn starting further back is read
from within it.")

(defconst romacs-agent-service--history-bytes (* 8 1024 1024)
  "The most bytes of units one history reply collects: past them, it stops
where it is, its cursor saying so.")

(defconst romacs-agent-service--replay-batch 200
  "The most records a history replay folds between the editor's other
work, and the most of a ring it replays at once.")

(defconst romacs-agent-service--replay-seconds 0.01
  "The longest a history replay folds records before the editor's other
work, but for the record under way.")

(defconst romacs-agent-service--transcript-zero (ash 1 40)
  "Offset mapping non-negative transcript byte positions into negative seqs.")

(defconst romacs-agent-service--transcript-empty-cap 4
  "Maximum consecutive empty transcript pages skipped while reading earlier.")

(defconst romacs-agent-service--transcript-fills 16
  "Maximum consecutive fills made to read past one long transcript record.")

;;; Reply and paging

(defun romacs-agent-service-history--reply (rpc ops session upto epoch units reset from)
  "Format a history reply of UNITS through UPTO under EPOCH via OPS.
FROM is the seq records begin at, or nil when at the session's start."
  (romacs-agent-service-history--units-page
   rpc
   (list :ops ops :from from
         :cursor (romacs-agent-rpc-object
                  "seq" upto "epoch" epoch
                  "adapter" (funcall (plist-get ops :adapter) (romacs-agent-harness session)))
         :reset reset
         :units (unless reset (mapcar #'cdr units)))))

(defun romacs-agent-service-history--units-page (rpc state)
  "Page STATE (:ops :from :cursor :reset :units) into one bounded reply."
  (pcase-let* ((ops (plist-get state :ops))
               (`(,taken ,units ,_)
                (romacs-agent-service--page-units (plist-get state :units)
                                                   (plist-get ops :unit-budget))))
    (romacs-agent-rpc-object
     "cursor" (plist-get state :cursor) "reset" (if (plist-get state :reset) t :false)
     "from" (or (plist-get state :from) :null)
     "units" taken
     "more" (if units
                (funcall (plist-get ops :token) rpc
                         (list :page #'romacs-agent-service-history--units-page
                               :ops ops :from (plist-get state :from)
                               :cursor (plist-get state :cursor) :units units))
              :null))))

;;; Async record replay (SQLite and plain journal.jsonl)

(defun romacs-agent-service-history--turn-start (session end)
  "Seq of the prompt starting the turn in SESSION before seq END, or nil."
  (when-let* ((prompt (romacs-agent--journal-last
                       session '("\"romacsRequest\"")
                       (lambda (record) (and (< (gethash "seq" record 0) end) (romacs-agent--turn-request record))))))
    (gethash "seq" prompt)))

(defun romacs-agent-service-history--fold-record (scratch record from upto)
  "Fold RECORD into SCRATCH when its seq is in [FROM, UPTO]; return its seq."
  (let ((seq (gethash "seq" record 0)))
    (when (<= from seq upto) (romacs-agent-replay-record scratch record))
    seq))

(defun romacs-agent-service-history--paged-records (pager place)
  "The records PAGER, (FETCH . CLOSE), reads from PLACE on, as
`romacs-agent-service-history--replay-with' takes them.  FETCH gives a
place's (LINES . NEXT), as `romacs-agent--journal-lines' does."
  (let ((lines nil))
    (when (eq (car pager) #'ignore) (error "The agents' store could not be read"))
    (list :next (lambda ()
                  (let ((record nil))
                    (while (and (null record) (or lines place))
                      (if lines
                          (setq record (ignore-errors
                                         (json-parse-string (pop lines) :object-type 'hash-table
                                                            :null-object :null :false-object :false)))
                        (pcase (funcall (car pager) place)
                          (`(,read . ,next) (setq lines read place next))
                          (_ (setq place nil)))))
                    record))
          :close (cdr pager))))

(defun romacs-agent-service-history--collector (state)
  "What a replay of STATE runs for each event: a record's events past its
:after are one unit, bounded and kept in its :units, the newest first,
until they are its :limit bytes in all."
  (let ((bounded-fn (plist-get (plist-get state :ops) :bounded))
        (after (plist-get state :after))
        (unit nil))
    (lambda (copy event)
      (when-let* (((not (plist-get state :done))) (seq (plist-get event :seq)))
        (when (> seq after) (push event unit))
        (when (and (plist-get event :last) unit)
          (let ((sent (funcall bounded-fn (nreverse unit) copy)))
            (setq unit nil)
            (unless (equal sent [])
              (let* ((object (romacs-agent-service--unit seq (romacs-agent-harness copy) sent))
                     (bytes (+ (plist-get state :bytes) (string-bytes (json-serialize object)))))
                (plist-put state :bytes bytes)
                (push (cons seq object) (plist-get state :units))
                (when (>= bytes (plist-get state :limit))
                  (plist-put state :done t)
                  (plist-put state :stopped seq))))))))))

(defun romacs-agent-service-history--replay-batch (state)
  "Fold one batch of records into replay STATE plist: as many as
`romacs-agent-service--replay-batch', and no longer than
`romacs-agent-service--replay-seconds'."
  (let ((scratch (plist-get state :scratch))
        (upto (plist-get state :upto))
        (left romacs-agent-service--replay-batch)
        (deadline (+ (float-time) romacs-agent-service--replay-seconds))
        (romacs-agent-event-functions (list (romacs-agent-service-history--collector state))))
    (while (and (> left 0) (not (plist-get state :done)) (< (float-time) deadline))
      (setq left (1- left))
      (if-let* ((record (funcall (plist-get state :next))))
          (let ((seq (romacs-agent-service-history--fold-record scratch record (plist-get state :from) upto)))
            (cond ((plist-get state :done))
                  ((> seq upto) (plist-put state :done t) (plist-put state :stopped upto))
                  (t (plist-put state :folded (max (plist-get state :folded) seq)))))
        (plist-put state :done 'whole)))))

(defun romacs-agent-service-history--replay-with (rpc ops session records from upto after then fail)
  "Replay SESSION's RECORDS with FROM <= seq <= UPTO, a batch at a time.
RECORDS is a plist: :next gives the next record, nil after the last,
:close is called once none is read any more, :reach is the seq they
reach, when it is known before they are read, and :limit the most bytes
of units, `romacs-agent-service--history-bytes' unless given.  Call THEN
with (UNITS STOPPED) for records past AFTER, or FAIL with WHY."
  (let* ((live-peer-p (plist-get ops :live-peer-p))
         (state (list :ops ops :scratch (romacs-agent-replay-copy session from)
                      :next (plist-get records :next) :from from :upto upto :after after
                      :limit (or (plist-get records :limit) romacs-agent-service--history-bytes)
                      :done nil :units nil :bytes 0 :stopped nil :folded (or (plist-get records :reach) after)))
         (step nil))
    (setq step
          (lambda ()
            (let ((scheduled nil))
              (unwind-protect
                  (condition-case err
                      (cond
                       ((not (funcall live-peer-p rpc)) (plist-put state :done 'gone))
                       (t
                        (romacs-agent-service-history--replay-batch state)
                        (unless (plist-get state :done)
                          (run-at-time 0 nil step)
                          (setq scheduled t))))
                    (error (plist-put state :done (error-message-string err))))
                (unless scheduled (funcall (plist-get records :close))))
              (let ((done (plist-get state :done)))
                (cond ((memq done '(whole t))
                       (funcall then (nreverse (plist-get state :units))
                                (or (plist-get state :stopped) (max (plist-get state :folded) after))))
                      ((stringp done) (funcall fail done)))))))
    (funcall step)))

(defun romacs-agent-service-history--replay-reply (rpc ops session records from upto after epoch respond compose)
  "Replay SESSION's RECORDS (`romacs-agent-service-history--replay-with')
and RESPOND with their reply, one that failed an error.  COMPOSE is
called with their units and gives (UNITS . REPORT-FROM), the reply's."
  (cl-flet ((fail (why) (funcall respond (list 'error -32603 "internal" why))))
    (romacs-agent-service-history--replay-with
     rpc ops session records from upto after
     (lambda (units stopped)
       (condition-case err
           (pcase-let ((`(,units . ,report-from) (funcall compose units)))
             (funcall respond
                      (romacs-agent-service-history--reply
                       rpc ops session stopped epoch units
                       (not (equal (funcall (plist-get ops :epoch) session) epoch))
                       report-from)))
         (error (fail (error-message-string err)))))
     #'fail)))

(defun romacs-agent-service-history--replay-respond (rpc ops session pager start-place from upto after epoch compose)
  "Return an async responder replaying PAGER from START-PLACE into a reply.
COMPOSE is as `romacs-agent-service-history--replay-reply' takes it."
  (lambda (respond)
    (condition-case err
        (romacs-agent-service-history--replay-reply
         rpc ops session (romacs-agent-service-history--paged-records pager start-place)
         from upto (or after (1- from)) epoch respond compose)
      (error (funcall respond (list 'error -32603 "internal" (error-message-string err)))))))

;;; SQLite and plain journal backends

(defun romacs-agent-service-history--sqlite (rpc ops session upto after turns records epoch)
  "Serve history for SQLite-imported SESSION."
  (let ((from (cond ((not after)
                     (or (romacs-agent-tail-start session turns records
                                                  (and (< (1+ upto) (romacs-agent--journal-end session)) (1+ upto)))
                         0))
                    ((<= (- upto after) romacs-agent-service--catch-up)
                     (or (romacs-agent-service-history--turn-start session (+ after 2)) 0)))))
    (if (null from)
        (romacs-agent-service-history--reply rpc ops session upto epoch nil t nil)
      (romacs-agent-service-history--replay-respond
       rpc ops session (romacs-agent-events-pager session from)
       (cons (1- from) most-positive-fixnum) from upto after epoch
       (lambda (units) (cons units (and (not after) (> from 0) from)))))))

(defun romacs-agent-service-history--journal-range (session journal size upto after turns records)
  "Compute replay bounds for plain JOURNAL (SIZE bytes).
Returns `reset', `empty', or (FROM-SEQ START-BYTE REPORT-FROM)."
  (cond
   ((and after (or (> (- upto after) romacs-agent-service--catch-up)
                   ;; What came before its first record is in no journal.
                   (< (1+ after) (or (romacs-agent-events--first-seq journal) 1))))
    'reset)
   (after
    (let* ((from (or (romacs-agent-service-history--turn-start session (+ after 2)) 0))
           (start (or (car (romacs-agent-events--past journal from)) 0)))
      (list from start nil)))
   (t
    (let* ((first-seq (or (romacs-agent-events--first-seq journal) 1))
           (stop (or (car (romacs-agent-events--past journal (1+ upto))) size)))
      (if (<= stop 0)
          'empty
        (let* ((cut (car (romacs-agent--journal-file-tail session turns stop 0)))
               (from-seq (or (and cut (cdr (romacs-agent-events--line-at journal size cut))) first-seq))
               (capped (> (- (1+ upto) from-seq) records))
               (eff-seq (if capped (max first-seq (- (1+ upto) records)) from-seq))
               (start (if capped (or (car (romacs-agent-events--past journal eff-seq)) 0) (or cut 0))))
          (list eff-seq start (and (> eff-seq first-seq) eff-seq))))))))

(defun romacs-agent-service-history--journal (rpc ops session journal upto after turns records epoch)
  "Serve history for SESSION from its plain JOURNAL file."
  (let ((size (file-attribute-size (file-attributes journal))))
    (if (or (null size) (<= size 0))
        (romacs-agent-service-history--reply rpc ops session upto epoch nil nil nil)
      (pcase (romacs-agent-service-history--journal-range session journal size upto after turns records)
        ('reset (romacs-agent-service-history--reply rpc ops session upto epoch nil t nil))
        ('empty (romacs-agent-service-history--reply rpc ops session upto epoch nil nil nil))
        (`(,from-seq ,start-byte ,report-from)
         (let ((pager (cons (lambda (offset) (romacs-agent--journal-lines journal offset size)) #'ignore)))
           (romacs-agent-service-history--replay-respond
            rpc ops session pager start-byte from-seq upto after epoch
            (lambda (units)
              (if (or after report-from (romacs-agent-events-journal-whole-p session))
                  (cons units report-from)
                (romacs-agent-service-history--after-logs ops session nil upto units))))))))))

;;; Ring host and native harness transcript backend

(defun romacs-agent-service-history--length (harness entry)
  "Decoded bytes of HARNESS log ENTRY, or `gone' if it vanished."
  (or (and (consp entry) (cdr entry))
      (when-let* ((info (romacs-agent-history-inspect harness (if (consp entry) (car entry) entry))))
        (file-attribute-size (cdr info)))
      'gone))

(defun romacs-agent-service-history--indexed-runs (plan &optional prior end)
  "Index PLAN by decoded bytes, up to END on a prior read.
A gap retains the length measured for that log, or one byte if it was
already unreadable at open. Only a fresh opening replaces a gap."
  (let ((offset 0) runs)
    (dolist (seg plan)
      (dolist (entry (plist-get seg :paths))
        (when (or (null end) (< offset end))
          (let* ((harness (plist-get seg :harness))
                 (path (if (consp entry) (car entry) entry))
                 (key (romacs-agent-history-log-key harness path))
                 (old (and (eq harness (plist-get (car prior) :harness))
                           (equal key (plist-get (car prior) :key)) (pop prior)))
                 (read (or (plist-get old :gap)
                           (romacs-agent-history-read-segment
                            harness #'romacs-agent-service-history--length harness entry)))
                 (gap (unless (integerp read) read))
                 (length (cond ((not gap) read)
                               (old (- (plist-get old :end) (plist-get old :start)))
                               (t 1))))
            (when (> length 0)
              (push (list :harness harness :key key :start offset :end (+ offset length)
                          :files (list (cons path length)) :gap gap) runs)
              (cl-incf offset length))))))
    (nreverse runs)))

(defun romacs-agent-service-history--prefix (runs end)
  "File coordinates of RUNS needed at END, ignoring later growth."
  (cl-loop for run in runs while (< (plist-get run :start) end)
           collect (list (plist-get run :harness) (plist-get run :key)
                         (plist-get run :start) (min end (plist-get run :end)))))

(defun romacs-agent-service-history--slice-run (runs end-byte)
  "Pick the last run in RUNS starting before END-BYTE (nil: full end)."
  (when-let* ((limit (or end-byte (plist-get (car (last runs)) :end)))
              (run (cl-find-if (lambda (r) (< (plist-get r :start) limit)) runs :from-end t))
              (start (plist-get run :start))
              (path (caar (plist-get run :files))))
    (list :harness (plist-get run :harness) :start start :run run
          :files (list (cons path (- (min limit (plist-get run :end)) start))))))

(defun romacs-agent-service-history--pack-events (ops session harness events base-seq max-seq)
  "Encode HARNESS transcript EVENTS of SESSION as bounded units from BASE-SEQ."
  (let ((bounded-fn (plist-get ops :bounded)) (units nil) (idx 0) (bytes 0) (stop nil))
    (dolist (event events)
      (unless stop
        (let ((sent (funcall bounded-fn (list event) session)))
          (unless (equal sent [])
            (let* ((seq (min max-seq (+ base-seq idx)))
                   (object (romacs-agent-service--unit seq harness sent)))
              (setq bytes (+ bytes (string-bytes (json-serialize object))) idx (1+ idx))
              (push (cons seq object) units)
              (when (>= bytes romacs-agent-service--history-bytes) (setq stop t)))))))
    (nreverse units)))

(defun romacs-agent-service-history--fill-up (harness handle)
  "Read up from HANDLE until a row, the start, or the per-request bound."
  (cl-loop repeat romacs-agent-service--transcript-fills
           for page = (romacs-agent-history--fill harness handle 'up romacs-agent-history-page)
           while (and (plist-get page :hole) (null (plist-get page :items)))
           finally return page))

(defun romacs-agent-service-history--read-files (harness files)
  "Read one HARNESS page from FILES and release its handle."
  (when-let* ((handle (romacs-agent-history-log-open harness files)))
    (unwind-protect (romacs-agent-service-history--fill-up harness handle)
      (romacs-agent-history-close handle))))

(defun romacs-agent-service-history--read-run-page (ops session slice below max-seq)
  "Read one tail page from SLICE for SESSION, returning (:units :from :next-end)."
  (let* ((harness (plist-get slice :harness))
         (files (plist-get slice :files))
         (run-start (plist-get slice :start))
         (first-pos run-start)
         (run (plist-get slice :run))
         (gap (plist-get run :gap))
         (read (or gap (romacs-agent-history-read-segment
                        harness #'romacs-agent-service-history--read-files harness files)
                   'gone))
         (page (and (listp read) read))
         (items (plist-get page :items))
         (hole (plist-get page :hole)))
    ;; Opening may fail after measurement. Keep the span already promised.
    (if page (cl-incf first-pos (nth 2 (plist-get page :before)))
      (plist-put run :gap read))
    (let* ((events (cond ((not page) (car (romacs-agent-history-gap read)))
                         ((and hole (null items))
                          (list '(:type status :text "Gap in history: oversized record or hidden entries")))
                         (t (romacs-agent-history-decode-page harness items :above hole :below below :session session))))
           (next-end (cond ((and hole (> first-pos 0)) first-pos)
                           ((> run-start 0) run-start)))
           (from-seq (and next-end (- next-end romacs-agent-service--transcript-zero)))
           (base-seq (or from-seq (- first-pos romacs-agent-service--transcript-zero)))
           (units (romacs-agent-service-history--pack-events ops session harness events base-seq max-seq)))
      (list :units units :from from-seq :next-end next-end))))

(defun romacs-agent-service-history--read-transcript (ops session runs end-byte below max-seq)
  "Read a non-empty transcript page from RUNS ending at END-BYTE."
  (cl-loop repeat romacs-agent-service--transcript-empty-cap
           for cursor = end-byte then next
           for slice = (romacs-agent-service-history--slice-run runs cursor)
           while slice
           for page = (romacs-agent-service-history--read-run-page ops session slice below max-seq)
           for next = (plist-get page :next-end)
           while (and (null (plist-get page :units)) next (or (null cursor) (< next cursor)))
           finally return page))

(defun romacs-agent-service-history--ring-snapshot (session query respond then)
  "Call THEN with SESSION's ring snapshot QUERY bounds, once its host has
sent it (`romacs-agent--request-ring'), or with nil when it sends none.
An error in THEN is what RESPOND is given."
  (let ((then (lambda (snap)
                (condition-case err (funcall then snap)
                  (error (funcall respond (list 'error -32603 "internal" (error-message-string err))))))))
    (unless (romacs-agent--request-ring session query then) (funcall then nil))))

(defun romacs-agent-service-history--transcript-delta (rpc ops session upto after epoch)
  "Serve bounded delta `(AFTER, UPTO]' for ring-host or transcript SESSION."
  (cond
   ((>= after upto)
    (romacs-agent-service-history--reply rpc ops session upto epoch nil nil nil))
   ((or (< after 0) (> (- upto after) romacs-agent-service--catch-up)
        (not (and (romacs-agent--live-host-p session) (romacs-agent--ring-host-p session))))
    (romacs-agent-service-history--reply rpc ops session upto epoch nil t nil))
   (t
    (lambda (respond)
      (romacs-agent-service-history--ring-snapshot
       session (list :after after :upto upto) respond
       (lambda (snap)
         (if (and snap (romacs-agent-ring-holds-p (plist-get snap :meta) (1+ after)))
             (romacs-agent-service-history--replay-reply
              rpc ops session (list :next (plist-get snap :next) :close #'ignore :reach upto)
              0 upto after epoch respond #'list)
           (funcall respond (romacs-agent-service-history--reply rpc ops session upto epoch nil t nil)))))))))

(defun romacs-agent-service-history--log-page (ops session meta upto)
  "SESSION's page of harness logs ending at UPTO, a transcript's place, or
at the logs' end: where its ring's records begin, by its META, if any."
  (let* ((earlier (< upto 0))
         (end (and earlier (+ upto romacs-agent-service--transcript-zero 1)))
         (index (plist-get ops :index))
         (prior (and end (car index)))
         (runs (if (plist-member ops :runs) (plist-get ops :runs)
                 (romacs-agent-service-history--indexed-runs
                  (if meta
                      (romacs-agent-history-bound-plan
                       (romacs-agent-history-segment-plan session t)
                       (romacs-agent--value (gethash "logPath" meta))
                       (romacs-agent--value (gethash "logEnd" meta)))
                    (romacs-agent-history-segment-plan session))
                  prior end))))
    (if (and end index
             (not (and prior (equal (romacs-agent-service-history--prefix prior end)
                                    (romacs-agent-service-history--prefix runs end)))))
        '(:reset t)
      (when index (setcar index runs))
      (and runs (romacs-agent-service-history--read-transcript
                 ops session runs end earlier (if earlier upto -1))))))

(defun romacs-agent-service-history--after-logs (ops session meta upto units)
  "UNITS, from the first record SESSION's ring of META or its journal
holds, after the last page of the harness logs before it: (UNITS . FROM)."
  (let ((page (romacs-agent-service-history--log-page ops session meta upto)))
    (cons (append (plist-get page :units) units) (plist-get page :from))))

(defun romacs-agent-service-history--latest (units)
  "The last of UNITS, as many as `romacs-agent-service--history-bytes' hold."
  (let ((bytes 0) (kept nil) (left (reverse units)))
    (while (and left (< bytes romacs-agent-service--history-bytes))
      (cl-incf bytes (string-bytes (json-serialize (cdar left))))
      (push (pop left) kept))
    kept))

(defun romacs-agent-service-history--logs-reach-p (session meta upto)
  "Whether SESSION's harness logs, and its ring of META, if any, after them,
end with its record at seq UPTO: it is the last there is, as an open
says, or the ring holds those after it.  Another that no ring holds now
is in the logs too, where no seq tells it from those after it."
  (or (>= upto (romacs-agent-service--last-seq session))
      (and meta (romacs-agent-ring-holds-p meta (1+ upto)))))

(defun romacs-agent-service-history--ring-page (rpc ops session upto records epoch respond)
  "RESPOND with SESSION's last RECORDS up to UPTO as its live ring host holds
them, after the end of its harness logs when those are all it holds;
`reset' when the turn UPTO is of has ended, and is in the logs."
  (romacs-agent-ring-page
   (lambda (query then) (romacs-agent-service-history--ring-snapshot session query respond then))
   upto records
   (lambda (snap)
     (let ((after (plist-get snap :after)))
       (cond
        ((null snap) (funcall respond (list 'error -32603 "internal" "The session's host did not answer")))
        ((or after (romacs-agent-service-history--logs-reach-p session (plist-get snap :meta) upto))
         (romacs-agent-service-history--ring-reply rpc ops session snap upto after epoch respond))
        (t (funcall respond (romacs-agent-service-history--reply rpc ops session upto epoch nil t nil))))))))

(defun romacs-agent-service-history--ring-reply (rpc ops session snap upto after epoch respond)
  "RESPOND with the units of ring SNAP's records up to UPTO, all past AFTER
when given, else after the end of SESSION's harness logs."
  (romacs-agent-service-history--replay-reply
   rpc ops session
   (list :next (plist-get snap :next) :close #'ignore :reach upto :limit most-positive-fixnum)
   0 upto (or after -1) epoch respond
   (lambda (units)
     (let ((kept (romacs-agent-service-history--latest units)))
       (cond ((length< kept (length units)) (cons kept (caar kept)))
             (after (cons units (1+ after)))
             (t (romacs-agent-service-history--after-logs ops session (plist-get snap :meta) upto units)))))))

(defun romacs-agent-service-history--log-reply (rpc ops session meta upto epoch)
  "A reply with SESSION's page of harness logs through UPTO, its ring's META
as `romacs-agent-service-history--log-page' takes it: `reset' when the
logs do not end there, as when a turn read back from has ended since."
  (if (and (>= upto 0) (not (romacs-agent-service-history--logs-reach-p session meta upto)))
      (romacs-agent-service-history--reply rpc ops session upto epoch nil t nil)
    (let ((page (romacs-agent-service-history--log-page ops session meta upto)))
      (romacs-agent-service-history--reply
       rpc ops session upto epoch (plist-get page :units)
       (or (plist-get page :reset) (not (equal (funcall (plist-get ops :epoch) session) epoch)))
       (plist-get page :from)))))

(defun romacs-agent-service-history--transcript-page (rpc ops session upto records epoch)
  "Serve an initial or earlier transcript page through UPTO for SESSION, no
more than RECORDS of its ring."
  (let ((live (and (romacs-agent--live-host-p session) (romacs-agent--ring-host-p session))))
    (cond ((not live) (romacs-agent-service-history--log-reply rpc ops session nil upto epoch))
          ((>= upto 0)
           (lambda (respond)
             (romacs-agent-service-history--ring-page rpc ops session upto records epoch respond)))
          (t (lambda (respond)
               (romacs-agent-service-history--ring-snapshot
                session '(:meta-only t) respond
                (lambda (snap)
                  (funcall respond (romacs-agent-service-history--log-reply
                                    rpc ops session (plist-get snap :meta) upto epoch)))))))))

(defun romacs-agent-service-history--transcript (rpc ops session upto after records epoch)
  "Serve history for ring-host or native-transcript SESSION."
  (if after
      (romacs-agent-service-history--transcript-delta rpc ops session upto after epoch)
    (romacs-agent-service-history--transcript-page rpc ops session upto records epoch)))

(defun romacs-agent-service-history--logs-after-start-p (session)
  "Whether SESSION switched before its first conversation, all in logs.
The initial harness can leave a journal starting at record one even
when it exited before opening a conversation."
  (when-let* ((segments (romacs-agent-segments session))
              (start (romacs-agent--switched-from session)))
    (and (not (eq (intern start) (plist-get (car segments) :harness)))
         (or (romacs-agent--ring-host-p session) (romacs-agent--notes-host-p session))
         (cl-every (lambda (seg) (romacs-agent-history-paged-p (plist-get seg :harness))) segments))))

;;; Public entry point

(defun romacs-agent-service-history-read (rpc ops session upto after turns records)
  "Read SESSION history for RPC using the :epoch callback in OPS.
OPS is the service callback plist.  The first call is
(funcall (plist-get ops :epoch) session).
Returns either a JSON-RPC reply hash-table or an async responder function."
  (let* ((epoch (funcall (plist-get ops :epoch) session))
         (dir (romacs-agent-dir session))
         (journal (and dir (expand-file-name "journal.jsonl" dir))))
    (cond
     ((and after (>= after upto))
      (romacs-agent-service-history--reply rpc ops session upto epoch nil nil nil))
     ((romacs-agent-events-p session)
      (romacs-agent-service-history--sqlite rpc ops session upto after turns records epoch))
     ((and (romacs-agent--live-host-p session) (romacs-agent--ring-host-p session))
      (romacs-agent-service-history--transcript rpc ops session upto after records epoch))
     ((and journal (file-readable-p journal) (not (file-directory-p journal))
           ;; Beside a ring host's logs it can be a few late notes, or empty.
           ;; A harness that keeps no log has its turns here alone, after the
           ;; logs of those the session switched from: UPTO may be in those.
           (or (and (romacs-agent-events-journal-whole-p session)
                    (not (romacs-agent-service-history--logs-after-start-p session)))
               (and (not (romacs-agent-history-paged-p (romacs-agent--run-harness session)))
                    (<= (or (romacs-agent-events--first-seq journal) most-positive-fixnum) upto))
               (and (>= upto 0)
                    (let ((runs (romacs-agent-service-history--indexed-runs
                                 (romacs-agent-history-segment-plan session))))
                      (setq ops (cl-list* :runs runs ops))
                      ;; A partial journal can overlap any readable run.
                      (or (null runs)
                          (and (cl-every (lambda (run) (plist-get run :gap)) runs)
                               (<= (or (romacs-agent-events--first-seq journal) most-positive-fixnum) upto)))))))
      (romacs-agent-service-history--journal rpc ops session journal upto after turns records epoch))
     (t
      (romacs-agent-service-history--transcript rpc ops session upto after records epoch)))))

(provide 'romacs-agent-service-history)
;;; romacs-agent-service-history.el ends here
