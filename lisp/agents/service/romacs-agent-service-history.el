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

(declare-function romacs-agent--request-ring "romacs-agent-journal" (session query then))
(declare-function romacs-agent--ring-first "romacs-agent-journal" (meta))
(declare-function romacs-agent--ring-ask-p "romacs-agent-journal" (record))
(declare-function romacs-agent--ring-covers-p "romacs-agent-journal" (meta after record))
(declare-function romacs-agent-service--last-seq "romacs-agent-service-subscriptions" (session))
(declare-function romacs-agent--live-host-p "romacs-agent-relay" (session))
(declare-function romacs-agent--ring-host-p "romacs-agent-journal" (session))
(declare-function romacs--harness-log-open "crates/romacs-vm/src/prims/agent_log.rs" (logs &optional harness))
(declare-function romacs--harness-log-fill "crates/romacs-vm/src/prims/agent_log.rs" (handle direction lines bytes scan))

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
         :units (and (not reset)
                     (delq nil (mapcar (lambda (unit)
                                         (unless (equal (cdr unit) [])
                                           (let ((object (romacs-agent-rpc-object "seq" (car unit))))
                                             (if (eq (cdr unit) 'oversize)
                                                 (progn (puthash "events" [] object) (puthash "oversize" t object))
                                               (puthash "events" (cdr unit) object))
                                             object)))
                                       units))))))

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
                       (lambda (record) (and (< (gethash "seq" record 0) end) (romacs-agent--record-request record))))))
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
              (let ((bytes (+ (plist-get state :bytes)
                              (if (vectorp sent) (string-bytes (json-serialize sent)) 0))))
                (plist-put state :bytes bytes)
                (plist-put state :units (cons (cons seq sent) (plist-get state :units)))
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

(defun romacs-agent-service-history--replay-respond (rpc ops session pager start-place from upto after epoch report-from)
  "Return an async responder replaying PAGER from START-PLACE into a reply."
  (lambda (respond)
    (condition-case err
        (romacs-agent-service-history--replay-reply
         rpc ops session (romacs-agent-service-history--paged-records pager start-place)
         from upto (or after (1- from)) epoch respond (lambda (units) (cons units report-from)))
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
       (and (not after) (> from 0) from)))))

(defun romacs-agent-service-history--journal-range (session journal size upto after turns records)
  "Compute replay bounds for plain JOURNAL (SIZE bytes).
Returns `reset', `empty', or (FROM-SEQ START-BYTE REPORT-FROM)."
  (cond
   ((and after (> (- upto after) romacs-agent-service--catch-up)) 'reset)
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
            rpc ops session pager start-byte from-seq upto after epoch report-from)))))))

;;; Ring host and native harness transcript backend

(defun romacs-agent-service-history--bound-paths (paths log-path log-end)
  "Bound only the entry matching LOG-PATH in PATHS to byte offset LOG-END."
  (cl-loop for p in paths
           if (romacs-agent--same-path-p p log-path)
           when (> log-end 0) collect (cons p log-end)
           else collect p))

(defun romacs-agent-service-history--bound-plan (plan log-path log-end)
  "Bound only LOG-PATH in segment PLAN to byte offset LOG-END."
  (when plan
    (cl-loop for seg in plan
             if (and (eq (plist-get seg :kind) 'paged) (integerp log-end) (stringp log-path))
             for paths = (romacs-agent-service-history--bound-paths (plist-get seg :paths) log-path log-end)
             when paths collect (plist-put (copy-sequence seg) :paths paths)
             else collect seg)))

(defun romacs-agent-service-history--indexed-runs (plan)
  "Annotate `paged' segments of PLAN with cumulative virtual byte ranges."
  (let ((offset 0) (runs nil))
    (dolist (seg plan)
      (when (eq (plist-get seg :kind) 'paged)
        (let ((files nil) (start offset))
          (dolist (entry (plist-get seg :paths))
            (let* ((path (if (consp entry) (car entry) entry))
                   (bound (and (consp entry) (cdr entry)))
                   (len (and (stringp path) (file-readable-p path)
                             (or bound (file-attribute-size (file-attributes path))))))
              (when (and (integerp len) (> len 0))
                (push (cons path len) files)
                (setq offset (+ offset len)))))
          (when files
            (push (list :harness (plist-get seg :harness) :start start :end offset :files (nreverse files))
                  runs)))))
    (nreverse runs)))

(defun romacs-agent-service-history--slice-run (runs end-byte)
  "Pick the last run in RUNS starting before END-BYTE (nil: full end).
Returns (:harness H :start S :files ((PATH . LEN) ...)) or nil."
  (let* ((limit (or end-byte (and runs (plist-get (car (last runs)) :end))))
         (target (and limit (> limit 0)
                      (cl-find-if (lambda (r) (< (plist-get r :start) limit)) (reverse runs)))))
    (when target
      (let ((rem (- limit (plist-get target :start))) (sliced nil))
        (dolist (file (plist-get target :files))
          (when (> rem 0)
            (let ((take (min rem (cdr file))))
              (push (cons (car file) take) sliced)
              (setq rem (- rem take)))))
        (when sliced
          (list :harness (plist-get target :harness)
                :start (plist-get target :start)
                :files (nreverse sliced)))))))

(defun romacs-agent-service-history--item-offset (files item)
  "Virtual byte offset within a run for Rust log ITEM `(KIND SEG OFF ...)'."
  (let ((seg (nth 1 item)) (off (nth 2 item)) (sum 0) (idx 0))
    (dolist (file files)
      (when (< idx seg) (setq sum (+ sum (cdr file))))
      (setq idx (1+ idx)))
    (+ sum off)))

(defun romacs-agent-service-history--pack-events (ops session events base-seq max-seq)
  "Encode transcript EVENTS as bounded `(SEQ . SENT)' units from BASE-SEQ."
  (let ((bounded-fn (plist-get ops :bounded)) (units nil) (idx 0) (bytes 0) (stop nil))
    (dolist (event events)
      (unless stop
        (let ((sent (funcall bounded-fn (list event) session)))
          (unless (equal sent [])
            (let* ((seq (min max-seq (+ base-seq idx)))
                   (add (if (vectorp sent) (string-bytes (json-serialize sent)) 0)))
              (setq bytes (+ bytes add) idx (1+ idx))
              (push (cons seq sent) units)
              (when (>= bytes romacs-agent-service--history-bytes) (setq stop t)))))))
    (nreverse units)))

(defun romacs-agent-service-history--read-run-page (ops session slice below max-seq)
  "Read one tail page from SLICE for SESSION, returning (:units :from :next-end)."
  (let* ((harness (plist-get slice :harness))
         (files (plist-get slice :files))
         (run-start (plist-get slice :start))
         (handle (condition-case nil (romacs--harness-log-open files harness) (error nil))))
    (if (not handle)
        (list :units nil :from nil :next-end nil)
      (unwind-protect
          (let* ((page (apply #'romacs--harness-log-fill handle 'up romacs-agent-history-page))
                 (items (plist-get page :items))
                 (hole (plist-get page :hole))
                 (first-pos (if items (+ run-start (romacs-agent-service-history--item-offset files (car items))) run-start))
                 (raw (funcall (romacs-agent-history--get harness :page-events) items hole below))
                 (events (romacs-agent-history-enrich-session-page session raw))
                 (next-end (cond ((and hole (> first-pos 0)) first-pos)
                                 ((> run-start 0) run-start)))
                 (from-seq (and next-end (- next-end romacs-agent-service--transcript-zero)))
                 (base-seq (or from-seq (- first-pos romacs-agent-service--transcript-zero)))
                 (units (romacs-agent-service-history--pack-events ops session events base-seq max-seq)))
            (list :units units :from from-seq :next-end next-end))
        (romacs-agent-history-close handle)))))

(defun romacs-agent-service-history--read-transcript (ops session runs end-byte below max-seq)
  "Read a non-empty transcript page from RUNS ending at END-BYTE."
  (let ((cursor end-byte) (tries 0) (result (list :units nil :from nil :next-end nil)))
    (while (< tries romacs-agent-service--transcript-empty-cap)
      (setq tries (1+ tries))
      (let ((slice (romacs-agent-service-history--slice-run runs cursor)))
        (if (not slice)
            (setq tries romacs-agent-service--transcript-empty-cap)
          (setq result (romacs-agent-service-history--read-run-page ops session slice below max-seq))
          (if (or (plist-get result :units) (null (plist-get result :next-end))
                  (and cursor (>= (plist-get result :next-end) cursor)))
              (setq tries romacs-agent-service--transcript-empty-cap)
            (setq cursor (plist-get result :next-end))))))
    result))

(defun romacs-agent-service-history--ring-snapshot (session query respond then)
  "Call THEN with SESSION's ring snapshot QUERY bounds, once its host has
sent it (`romacs-agent--request-ring'), or with nil when it sends none.
An error in THEN is what RESPOND is given."
  (let ((then (lambda (snap)
                (condition-case err (funcall then (romacs-agent-service-history--peek snap))
                  (error (funcall respond (list 'error -32603 "internal" (error-message-string err))))))))
    (unless (romacs-agent--request-ring session query then) (funcall then nil))))

(defun romacs-agent-service-history--ring-covers-p (snap after)
  "Whether ring SNAP holds every record past AFTER."
  (and snap (romacs-agent--ring-covers-p (plist-get snap :meta) after (plist-get snap :first))))

(defun romacs-agent-service-history--peek (snap)
  "Ring SNAP, its `:first' the first record it sent, its `:asks' whether
it sent requests to the user and nothing else."
  (when snap
    (let* ((next (plist-get snap :next)) (record (funcall next)) (read nil))
      (while (and record (romacs-agent--ring-ask-p record))
        (push record read)
        (setq record (funcall next)))
      (let ((asks (and read (not record))) (left (nreverse (if record (cons record read) read))))
        (list :meta (plist-get snap :meta) :first (car left) :asks asks
              :next (lambda () (if left (pop left) (funcall next))))))))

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
         (if (romacs-agent-service-history--ring-covers-p snap after)
             (romacs-agent-service-history--replay-reply
              rpc ops session (list :next (plist-get snap :next) :close #'ignore :reach upto)
              0 upto after epoch respond #'list)
           (funcall respond (romacs-agent-service-history--reply rpc ops session upto epoch nil t nil)))))))))

(defun romacs-agent-service-history--log-page (ops session meta upto)
  "SESSION's page of harness logs ending at UPTO, a transcript's place, or
at the logs' end: where its ring's records begin, by its META, if any."
  (let* ((earlier (< upto 0))
         (plan (if meta
                   (romacs-agent-service-history--bound-plan
                    (romacs-agent-history-segment-plan session t)
                    (romacs-agent--value (gethash "logPath" meta))
                    (romacs-agent--value (gethash "logEnd" meta)))
                 (romacs-agent-history-segment-plan session)))
         (runs (romacs-agent-service-history--indexed-runs plan)))
    (and runs
         (romacs-agent-service-history--read-transcript
          ops session runs (and earlier (+ upto romacs-agent-service--transcript-zero 1))
          earlier (if earlier upto -1)))))

(defun romacs-agent-service-history--latest (units)
  "The last of UNITS, as many as `romacs-agent-service--history-bytes' hold."
  (let ((bytes 0) (kept nil) (left (reverse units)))
    (while (and left (< bytes romacs-agent-service--history-bytes))
      (let ((sent (cdar left)))
        (when (vectorp sent) (cl-incf bytes (string-bytes (json-serialize sent)))))
      (push (pop left) kept))
    kept))

(defun romacs-agent-service-history--logs-reach-p (session meta upto)
  "Whether SESSION's harness logs, up to where its ring of META, if any,
begins, end with its record at seq UPTO: it is the last there is, as an
open says, or the one before the ring's first or its turn's.  Another
that no ring holds now is in the logs too, where no seq tells it from
those after it."
  (or (>= upto (romacs-agent-service--last-seq session))
      (and meta (memql (1+ upto) (list (gethash "firstSeq" meta) (gethash "turnSeq" meta))) t)))

(defun romacs-agent-service-history--ring-page (rpc ops session upto records epoch respond)
  "RESPOND with SESSION's last RECORDS up to UPTO as its live ring host holds
them, after the end of its harness logs when those are all it holds."
  (romacs-agent-service-history--ring-snapshot
   session '(:meta-only t) respond
   (lambda (snap)
     (let* ((meta (plist-get snap :meta)) (first (and meta (romacs-agent--ring-first meta))))
       (cond
        ((null meta) (funcall respond (list 'error -32603 "internal" "The session's host did not answer")))
        ((not (and first (<= first upto)))
         (funcall respond (romacs-agent-service-history--log-reply rpc ops session meta upto epoch)))
        ((> (- upto records) first)
         (romacs-agent-service-history--ring-end rpc ops session upto (- upto records) first epoch respond))
        (t (romacs-agent-service-history--ring-whole rpc ops session upto first epoch respond)))))))

(defun romacs-agent-service-history--ring-end (rpc ops session upto after first epoch respond)
  "RESPOND with SESSION's records past AFTER up to UPTO, its ring's first at
FIRST, or with all when it may lack some of those: FIRST can be a request
older than its turns."
  (romacs-agent-service-history--ring-snapshot
   session (list :after after :upto upto) respond
   (lambda (snap)
     (if (romacs-agent-service-history--ring-covers-p snap after)
         (romacs-agent-service-history--ring-reply rpc ops session snap upto after epoch respond)
       (romacs-agent-service-history--ring-whole rpc ops session upto first epoch respond)))))

(defun romacs-agent-service-history--ring-whole (rpc ops session upto first epoch respond)
  "RESPOND with the end of SESSION's harness logs and all its ring holds up
to UPTO, its first record at FIRST; `reset' when the turn UPTO is of has
ended, and is in the logs."
  (romacs-agent-service-history--ring-snapshot
   session (list :upto upto) respond
   (lambda (snap)
     (let* ((meta (plist-get snap :meta)) (now (and meta (romacs-agent--ring-first meta))))
       (if (and now (<= now first)
                (or (not (plist-get snap :asks)) (romacs-agent-service-history--logs-reach-p session meta upto)))
           (romacs-agent-service-history--ring-reply rpc ops session snap upto nil epoch respond)
         (funcall respond (romacs-agent-service-history--reply rpc ops session upto epoch nil t nil)))))))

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
             (t (let ((page (romacs-agent-service-history--log-page ops session (plist-get snap :meta) upto)))
                  (cons (append (plist-get page :units) units) (plist-get page :from)))))))))

(defun romacs-agent-service-history--log-reply (rpc ops session meta upto epoch)
  "A reply with SESSION's page of harness logs through UPTO, its ring's META
as `romacs-agent-service-history--log-page' takes it: `reset' when the
logs do not end there, as when a turn read back from has ended since."
  (if (and (>= upto 0) (not (romacs-agent-service-history--logs-reach-p session meta upto)))
      (romacs-agent-service-history--reply rpc ops session upto epoch nil t nil)
    (let ((page (romacs-agent-service-history--log-page ops session meta upto)))
      (romacs-agent-service-history--reply
       rpc ops session upto epoch (plist-get page :units)
       (not (equal (funcall (plist-get ops :epoch) session) epoch)) (plist-get page :from)))))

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
     ((and journal (file-readable-p journal) (not (file-directory-p journal)))
      (romacs-agent-service-history--journal rpc ops session journal upto after turns records epoch))
     (t
      (romacs-agent-service-history--transcript rpc ops session upto after records epoch)))))

(provide 'romacs-agent-service-history)
;;; romacs-agent-service-history.el ends here
