;;; romacs-agent-events.el --- Read session records from the journal and SQLite  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Older builds imported journal.jsonl into sessions.sqlite.  Each events
;; row holds the session, seq, time, kind and JSON record.  The imported
;; table names these sessions.  SQLite is read-only now.  Hosts continue
;; numbering records in a journal or ring, sometimes retaining an overlap.
;; Places are bytes in the journal and seqs in SQLite, FROM inclusive and
;; END exclusive.  Reads spanning statements use one transaction.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'romacs-agent-journal)
(require 'romacs-agent-journal-file)
(require 'romacs-agent-sqlite)
(require 'romacs-agent-store)

(declare-function romacs--harness-log-fill "crates/romacs-vm/src/prims/agent_log.rs" (handle direction lines bytes scan))
(declare-function romacs--journal-first-seq "crates/romacs-vm/src/prims/agent_log.rs" (path))
(declare-function romacs--journal-line-at "crates/romacs-vm/src/prims/agent_log.rs" (path from &optional end))
(declare-function romacs--journal-past-seq "crates/romacs-vm/src/prims/agent_log.rs" (path seq))
(declare-function romacs--journal-agy-cut-p "crates/romacs-vm/src/prims/agent_log.rs" (path at))

(defalias 'romacs-agent-events--db #'romacs-agent-sqlite-events-db)
(defvaralias 'romacs-agent-events--page 'romacs-agent-sqlite-page-size)

(defun romacs-agent-events-p (session)
  "Return non-nil when SESSION's records were imported into legacy SQLite."
  (romacs-agent-sqlite-imported-p (romacs-agent-id session)))

(defun romacs-agent-events-pager (session &optional from)
  "Page imported SESSION's SQLite records before its seam, then its journal.
Return (FETCH . CLOSE), where FETCH takes a place (0 first) and returns
\(LINES . NEXT).  With FROM past the seam, skip earlier journal records."
  (pcase-let* ((`(,end . ,at) (romacs-agent-events-seam session))
               (journal (expand-file-name "journal.jsonl" (romacs-agent-dir session)))
               (size (file-attribute-size (file-attributes journal)))
               (at (or (and at from (> from end) (romacs-agent--journal-file-after session (1- from))) at))
               (sqlite-pager (romacs-agent-sqlite-open-pager (romacs-agent-id session) end)))
    (if (not sqlite-pager) (cons #'ignore #'ignore)
      (cl-labels ((fetch (place)
                    (if (eq (car-safe place) 'journal)
                        (pcase (and size (romacs-agent--journal-lines journal (cdr place) size))
                          (`(,lines . ,next) (cons lines (and next (cons 'journal next)))))
                      (let ((jnext (and at (cons 'journal at))))
                        (pcase (funcall (car sqlite-pager) place)
                          ('nil (and jnext (fetch jnext)))
                          (`(,lines . ,next) (cons lines (or next jnext))))))))
        (cons #'fetch (cdr sqlite-pager))))))

;;; Reading

(defun romacs-agent-events-read (session function &optional from end skip)
  "Call FUNCTION with each of SESSION's SQLite records in [FROM, END).
Passes SKIP through to `romacs-agent-sqlite-read-events'."
  (romacs-agent-sqlite-read-events (romacs-agent-id session) function from end skip))

(defun romacs-agent-events-after (session seq &optional limit)
  "Return the place after SESSION's record SEQ, or nil when absent.
Before the seam (`romacs-agent-events-seam') checks SQLite; past it
delegates to `romacs-agent--journal-file-after' with LIMIT."
  (pcase-let ((`(,end . ,at) (romacs-agent-events-seam session)))
    (cond ((< seq end)
           (when (romacs-agent-sqlite-has-seq-p (romacs-agent-id session) seq)
             (1+ seq)))
          (at (let ((after (romacs-agent--journal-file-after session seq limit)))
                (if (integerp after) (1+ seq) after))))))

(defun romacs-agent-events-end (session)
  "Return the place after SESSION's last SQLite record, or 1 if none."
  (romacs-agent-sqlite-events-end (romacs-agent-id session)))

(defun romacs-agent-events-last-prompt (session)
  "Return the seq of SESSION's last prompt in SQLite, or nil."
  (romacs-agent-sqlite-last-prompt (romacs-agent-id session)))

(defun romacs-agent-events-turns (session &optional end journal-upto)
  "Count SESSION's SQLite turn ends before seq END.
With JOURNAL-UPTO, return the contribution to a journal counted from END
through JOURNAL-UPTO."
  (romacs-agent-sqlite-turns (romacs-agent-id session) end journal-upto))

(defvar romacs-agent-events--seams (make-hash-table :test #'equal)
  "Each seam found (`romacs-agent-events-seam') whose journal goes past
SQLite's records, by its journal's file and SQLite's end: an appended
journal moves it no more.")

(defun romacs-agent-events-seam (session)
  "Where SESSION's records in SQLite and in its journal meet, the one
place each reader of both asks: (END . AT), SQLite's records before seq
END, then its journal's from byte AT on (nil when none is there yet); or
nil when SESSION was never imported.  A journal begun anew is read from
its start; one its import kept that runs on from SQLite's last record
is read whole, SQLite's copy of it not at all; else the journal is read
from its first record past SQLite's.  Signals when the journal is there
but cannot be read."
  (when (romacs-agent-events-p session)
    (let* ((journal (expand-file-name "journal.jsonl" (romacs-agent-dir session)))
           (end (romacs-agent-events-end session))
           (key (cons journal end)))
      (or (gethash key romacs-agent-events--seams)
          (let* ((first (and (file-exists-p journal) (romacs-agent-events--first-seq journal)))
                 (last (and first (romacs-agent-store--last-seq journal)))
                 (seam (cond ((not (file-exists-p journal)) (cons end nil))
                             ((>= (or first 0) end) (cons end 0))
                             ;; Its last record read alone says, but for one past SQLite's.
                             ((eql last (1- end)) (cons first 0))
                             ((and last (< last end)) (cons end nil))
                             (t (pcase-let ((`(,at . ,before) (romacs-agent-events--past journal end)))
                                  (if (and first (eql before (1- end))) (cons first 0) (cons end at)))))))
            (when (cdr seam) (puthash key seam romacs-agent-events--seams))
            seam)))))

(defun romacs-agent-events--line-at (journal size from)
  "Return (START . SEQ) for JOURNAL's first whole line from byte FROM.
SIZE bounds the read.  SEQ is nil when the line carries no record seq;
return nil when no whole line starts at or after FROM."
  (romacs--journal-line-at journal from size))

(defun romacs-agent-events--past (journal end)
  "Return (AT . BEFORE) for JOURNAL's first record at or past seq END.
AT is its byte offset (or nil) and BEFORE is the preceding record's seq."
  (romacs--journal-past-seq journal end))

(defun romacs-agent-events-journal-page (session items more)
  "SESSION's journal page ITEMS, MORE when the journal goes on above them,
cut at its seam (`romacs-agent-events-seam'): (FROM . PAST), PAST those
of ITEMS past it, FROM the seq SQLite's records are drawn up to above
them once the page reaches it (nil when SQLite has none there, or while
the journal goes on above it); nil when SESSION was never imported."
  (when-let* ((seam (romacs-agent-events-seam session)))
    (let* ((at (cdr seam))
           (past (and at (seq-filter (lambda (item) (>= (nth 2 item) at)) items))))
      (if (and more at items (> (nth 2 (car items)) at))
          (cons nil past)
        ;; SQLite's records are numbered from 1.
        (cons (and (> (car seam) 1) (car seam)) past)))))

(defun romacs-agent-events--first-seq (journal)
  "Return the seq of JOURNAL's first short record line, or nil."
  (romacs--journal-first-seq journal))

(defun romacs-agent-events-journal-whole-p (session)
  "Whether SESSION's `journal.jsonl' holds its records from the first.
One a notes host left beside a ring host's logs is empty, or starts past
it."
  (when-let* ((dir (romacs-agent-dir session)))
    (eql 1 (ignore-error file-missing
             (romacs-agent-events--first-seq (expand-file-name "journal.jsonl" dir))))))

(defun romacs-agent-events-journal-records (items)
  "`journal.jsonl' Rust page ITEMS (`romacs--harness-log-fill') as records
to replay: a line's JSON hash table, a record too long to read its
`large' event."
  (delq nil (mapcar (lambda (item)
                      (pcase item
                        (`(line ,_ ,_ ,text)
                         (let ((rec (ignore-errors
                                      (json-parse-string text :object-type 'hash-table
                                                         :null-object :null :false-object :false))))
                           (and (hash-table-p rec) rec)))
                        (`(large ,seg ,off ,bytes) (list :type 'large :bytes bytes :at (cons seg off)))))
                    items)))

(defconst romacs-agent-events--journal-fill-pages 16
  "Maximum consecutive `journal.jsonl' pages read to reach a prompt record.")

(defun romacs-agent-events--journal-prompt (items)
  "Return the first prompt input in journal page ITEMS, or nil."
  (cl-some (lambda (item)
             (and (eq (car-safe item) 'line)
                  (let ((text (nth 3 item)))
                    (and (or (string-search "\"romacsRequest\"" text)
                             (string-search "\"session/prompt\"" text)
                             (string-search "\"turn/start\"" text)
                             (string-search "\"user\"" text))
                         (let* ((record (ignore-errors (json-parse-string text)))
                                (inp (and (hash-table-p record) (gethash "in" record))))
                           (and (hash-table-p inp)
                                (or (romacs-agent--turn-request record)
                                    (member (gethash "method" inp) '("session/prompt" "turn/start"))
                                    (and (equal (gethash "type" inp) "user")
                                         (gethash "message" inp)))
                                inp))))))
           items))

(defun romacs-agent-events--agy-cut-p (session at)
  "Return non-nil when SESSION's journal can replay cleanly from byte AT.
An ACP steer looks like a fresh prompt; only a reply to the latest prompt
closes it.  Scans at most 64 KiB before AT."
  (romacs--journal-agy-cut-p
   (expand-file-name "journal.jsonl" (romacs-agent-dir session)) at))

(defun romacs-agent-events-journal-read-page (session handle budget)
  "Read from SESSION's `journal.jsonl' HANDLE with BUDGET up to a prompt.
Return `(:items ITEMS :more MORE :sqlite-end END)'."
  (let ((items nil) (sqlite-end nil) (more t) (pages 0) (found nil))
    (while (and more (not found) (< pages romacs-agent-events--journal-fill-pages))
      (let* ((page (apply #'romacs--harness-log-fill handle 'up budget))
             (journal (romacs-agent-events-journal-page session (plist-get page :items) (plist-get page :hole)))
             (page-items (if journal (cdr journal) (plist-get page :items))))
        (setq sqlite-end (car journal)
              more (and (plist-get page :hole) (not sqlite-end))
              found (and more (romacs-agent-events--journal-prompt page-items))
              items (append page-items items)
              pages (1+ pages))
        (when (and found (equal (gethash "method" found) "session/prompt")
                   ;; A moved journal still has its open snapshot and original cut.
                   (ignore-error file-missing (not (romacs-agent-events--agy-cut-p session (nth 2 (car items))))))
          ;; Read to the preceding prompt without taking another page of turns.
          (setq found nil budget (cons 1 (cdr budget))))))
    (list :items items :more more :sqlite-end sqlite-end)))

(defun romacs-agent-events-journal-turn-p (items)
  "Whether journal page ITEMS hold a prompt: an imported session's first
page read alone shows a turn (`romacs-agent-events-journal-page'), else
SQLite's last turns are read first, then its journal past them."
  (cl-some (lambda (item)
             (and (eq (car-safe item) 'line) (string-search "\"romacsRequest\"" (nth 3 item))
                  (let ((record (ignore-errors (json-parse-string (nth 3 item)))))
                    (and (hash-table-p record) (romacs-agent--turn-request record)))))
           items))

(defun romacs-agent-events-notes (session type &optional end)
  "Return SESSION's SQLite notes of TYPE before place END, oldest first."
  (romacs-agent-sqlite-notes (romacs-agent-id session) type end))

(defun romacs-agent-events-last-note (session type end)
  "Return SESSION's last SQLite note of TYPE before seq END, or nil."
  (romacs-agent-sqlite-last-note (romacs-agent-id session) type end))

(defun romacs-agent-events-note-seq (session type end)
  "Return the seq of SESSION's last SQLite note of TYPE before seq END."
  (romacs-agent-sqlite-note-seq (romacs-agent-id session) type end))

(defun romacs-agent-events-tail (session turns &optional end)
  "As `romacs-agent--journal-tail', in places that are seqs: its last
TURNS prompts before END looked for in its journal past its seam
\(`romacs-agent-events-seam') first, then in SQLite before it for those
still wanted.  Its journal is read back as far as those turns go, no
window standing in for them; none is cut at its journal's first prompt
there: what came before that prompt is SQLite's."
  (pcase-let* ((`(,seam . ,at) (romacs-agent-events-seam session))
               (journal (expand-file-name "journal.jsonl" (romacs-agent-dir session)))
               (size (file-attribute-size (file-attributes journal)))
               (stop (and at size (or (null end) (> end seam))
                          (or (and end (car (romacs-agent-events--past journal end))) size)))
               (`(,cut . ,seen) (if stop (romacs-agent--journal-file-tail session turns stop at 'none) (cons nil 0))))
    (if cut (cons (cdr (romacs-agent-events--line-at journal size cut)) seen)
      (pcase-let ((`(,from . ,prompts)
                   (romacs-agent-events--sqlite-tail session (max 1 (- turns seen)) (if end (min end seam) seam))))
        (cons from (+ prompts seen))))))

(defun romacs-agent-events--sqlite-tail (session turns end)
  "As `romacs-agent-events-tail', of SQLite's records before seq END alone."
  (let ((probe (romacs-agent--scratch session)))
    (romacs-agent-sqlite-tail
     (romacs-agent-id session) turns end romacs-agent--turn-free-reach
     (lambda (before all) (romacs-agent--turn-free-records-p session probe before all)))))

;; What a journal's readers find from its ends, from SQLite.

(defun romacs-agent-events-last (session needles predicate &optional end)
  "Return SESSION's last SQLite record before seq END matching PREDICATE.
Only records holding one of NEEDLES (strings) are parsed."
  (romacs-agent-sqlite-last-event (romacs-agent-id session) needles predicate end))

(defun romacs-agent-events-ends (ids)
  "Return ((ID . PLACE) ...) for SQLite sessions in IDS.
PLACE is the seq after each session's last event."
  (romacs-agent-sqlite-events-ends ids))

;;; Records across both sources

(defun romacs-agent--journal-records (session)
  "SESSION's journal records, oldest first."
  (let ((records nil))
    (romacs-agent--read-journal session (lambda (record) (push record records)))
    (nreverse records)))

(defun romacs-agent--journal-last (session needles predicate)
  "The last record of SESSION's records that PREDICATE holds for, or nil.
Only a record holding one of NEEDLES, strings, is parsed: from SQLite
\(`romacs-agent-events-last') or a journal (`romacs-agent--journal-file-last')."
  (if-let* ((seam (romacs-agent-events-seam session)))
      (or (and (cdr seam) (romacs-agent--journal-file-last session needles predicate (cdr seam)))
          (romacs-agent-events-last session needles predicate (car seam)))
    (romacs-agent--journal-file-last session needles predicate)))

(defun romacs-agent--read-journal (session function &optional from end skip)
  "Call FUNCTION with each of SESSION's records, in order, from place FROM
\(a record's) when given, to place END (after a record) when given:
places as its records' readers give them (bytes of a journal, seqs of
SQLite, `romacs-agent-events-p'), passed on without looking inside.
SKIP, called in a buffer of the records read, one a line, returns a
function of a line's start and end, or nil: the lines it says yes to are
passed over, unparsed."
  (if-let* ((seam (romacs-agent-events-seam session)))
      ;; SQLite's records before its seam, then its journal's, places seqs still.
      (let ((floor (max (or from 0) (car seam))))
        (romacs-agent-events-read session function from (if end (min end (car seam)) (car seam)) skip)
        (when (and (cdr seam) (or (null end) (< floor end)))
          (romacs-agent--read-journal-file
           session (lambda (record)
                     (let ((seq (gethash "seq" record)))
                       (when (and (integerp seq) (>= seq floor) (or (null end) (< seq end))) (funcall function record))))
           (cdr seam) nil skip)))
    (romacs-agent--read-journal-file session function from end skip)))

(defun romacs-agent--ring-only-p (session seq)
  "Whether SESSION's record SEQ is in its ring host's memory alone: past
all that its journal and SQLite hold."
  (and (romacs-agent--ring-host-p session)
       (> seq (or (romacs-agent-store--last-seq (expand-file-name "journal.jsonl" (romacs-agent-dir session))) 0))
       (or (not (romacs-agent-events-p session)) (>= seq (romacs-agent-events-end session)))))

(defun romacs-agent--run-harness (session)
  "The harness SESSION's last run is of, as its manifest says: one just
restored from it still has the harness its records began in."
  (if-let* ((manifest (romacs-agent--manifest-of session)) (name (gethash "harness" manifest)) ((stringp name)))
      (intern name)
    (romacs-agent-harness session)))

(defun romacs-agent--harness-at (session seq)
  "The harness SESSION's record SEQ ran under: the one its last run note
up to SEQ names, else the one its records began in; for a session that
never switched harness (`romacs-agent-switch-harness'), its own.  A
ring's (`romacs-agent--ring-only-p'), whose run note no store holds, is
of its last run."
  (let ((start (romacs-agent--switched-from session)))
    (cond ((null start) (romacs-agent-harness session))
          ((romacs-agent--ring-only-p session seq) (romacs-agent--run-harness session))
          ((when-let* ((record (romacs-agent--journal-last
                                session '("\"type\":\"run\"")
                                (lambda (record)
                                  (and (<= (gethash "seq" record 0) seq) (romacs-agent--note-p record "run")
                                       (stringp (gethash "harness" (gethash "note" record))))))))
             (intern (gethash "harness" (gethash "note" record)))))
          (t (intern start)))))

(defun romacs-agent--recorded-p (session)
  "Whether SESSION has any record: a supervisor ran it."
  (or (file-exists-p (expand-file-name "status.json" (romacs-agent-dir session)))
      (if (romacs-agent-events-p session) (> (romacs-agent-events-end session) 1)
        (file-exists-p (expand-file-name "journal.jsonl" (romacs-agent-dir session))))))

(defun romacs-agent--journal-end (session)
  "The place after SESSION's last record (`romacs-agent--read-journal'):
an imported session's, SQLite's or its journal's past them."
  (let ((journal (expand-file-name "journal.jsonl" (romacs-agent-dir session))))
    (if (romacs-agent-events-p session)
        (max (romacs-agent-events-end session) (1+ (or (romacs-agent-store--last-seq journal) 0)))
      (or (file-attribute-size (file-attributes journal)) 0))))

(defun romacs-agent--journal-after (session seq &optional limit)
  "The place after SESSION's record SEQ, or nil when it has none; with
LIMIT, as `romacs-agent--journal-file-after' says, of whichever holds it."
  (if (romacs-agent-events-p session) (romacs-agent-events-after session seq limit)
    (romacs-agent--journal-file-after session seq limit)))

(defconst romacs-agent--resume-reach (* 4 1024 1024)
  "How far back from its journal's end a resume looks for the last record
it has seen (`romacs-agent--journal-after'): further, it reads on from
where its last run began.")

(defun romacs-agent--read-on-from-seen (session)
  "What SESSION's last supervisor journaled is read on, as it attaches,
from the last record it has seen, not from where that run began: a long
run is not read again.  Its records' place now, moved or not."
  (when-let* ((from (and (> (romacs-agent-seq session) 0)
                         (romacs-agent--journal-after session (romacs-agent-seq session) romacs-agent--resume-reach)))
              ((integerp from)))
    (setf (romacs-agent-journal-start session) from)))

(defconst romacs-agent--turn-free-reach 400
  "How many records before a prompt are looked at to tell whether a turn
was under way when it came.")

(defun romacs-agent--turn-free-p (session probe from-start &optional memo base)
  "Whether the records before point (a line's start in a buffer of
SESSION's journal, decoded or bytes) leave no turn under way
\(`romacs-agent--turn-free-records-p'), FROM-START saying the buffer
starts at the journal's start.  MEMO, a table one scan of the journal
keeps, holds each record parsed, by the byte of the journal its line
starts at: point's position byte less one, plus BASE, the byte the
buffer starts at.  A record is parsed once per scan, however many
prompts after it are looked at.  Each walk tells it again, in the
walk's order, since what the harness makes of it depends on what PROBE
was told before (`romacs-agent--record-tell').  The walk back ends at
the first record that tells."
  (let ((memo (or memo (make-hash-table :test #'eql))) (base (or base 0))
        (verdict nil) (driver nil) (looked 0))
    (cl-flet ((driver-at (seq) (or driver (setq driver (romacs-agent--probe-driver session probe seq)))))
      (save-excursion
        (while (and (not verdict) (not (bobp)) (< looked romacs-agent--turn-free-reach))
          (forward-line -1)
          (setq looked (1+ looked))
          (let* ((at (+ base (1- (position-bytes (point)))))
                 (record (gethash at memo :unread)))
            (when (eq record :unread)
              (setq record (puthash at (ignore-errors
                                         (json-parse-string
                                          (let ((line (buffer-substring (point) (line-end-position))))
                                            (if enable-multibyte-characters line (decode-coding-string line 'utf-8)))
                                          :object-type 'hash-table :null-object :null :false-object :false))
                                    memo)))
            (setq verdict (romacs-agent--record-tell probe record #'driver-at))))
        (eq (or verdict (if (and (bobp) from-start) 'free 'busy)) 'free)))))

(defun romacs-agent--record-tell (probe record driver-at)
  "What RECORD, one before a prompt, tells of a turn under way: `free'
when it ends a turn or its harness, `busy' when it is another prompt or
part of a turn, nil when it tells neither.  PROBE, a scratch copy of the
session (`romacs-agent--scratch'), is what the harness parses it in, by
the driver DRIVER-AT gives for a seq: the run's, the same for every
record after the last renewal, since a walk back stops at that renewal.
A driver's :decode reads RECORD and never changes it, so RECORD may be
shared."
  (when (hash-table-p record)
    (let ((out (gethash "out" record)) (in (gethash "in" record)))
      (cond ((gethash "exit" record) 'free)
            ;; A renewal, a switch to another harness too, begins anew.
            ((romacs-agent--note-p record "renew") 'free)
            ;; Another prompt and no end between: this one came into its turn.
            ((and (hash-table-p in) (gethash "romacsRequest" in)) 'busy)
            ((hash-table-p out)
             (let ((types (mapcar (lambda (event) (plist-get event :type))
                                  (ignore-errors
                                    (romacs-agent--decode-driver-record
                                     probe 'out out (funcall driver-at (gethash "seq" record)))))))
               (cond ((memq 'done types) 'free)
                     ((seq-intersection types '(delta thinking tool message-end approval)) 'busy))))))))

(defun romacs-agent--turn-free-records-p (session probe records all)
  "Whether RECORDS, those before a prompt in SESSION's records, the latest
first, leave no turn under way: the last one telling either ends a turn
or its harness, or none tells and ALL says they are all there are
\(`romacs-agent--record-tell').  PROBE, a scratch copy of SESSION
\(`romacs-agent--scratch'), is what the harness parses them in."
  (let ((verdict nil) (driver nil))
    (cl-flet ((driver-at (seq) (or driver (setq driver (romacs-agent--probe-driver session probe seq)))))
      (while (and (not verdict) records)
        (setq verdict (romacs-agent--record-tell probe (pop records) #'driver-at)))
      (eq (or verdict (if all 'free 'busy)) 'free))))

(defun romacs-agent--probe-driver (session probe seq)
  "The driver of the run SESSION's record SEQ is of, PROBE (a copy) made
to read it: under another harness than the live one, with no conversation
of the live one's."
  (let ((harness (romacs-agent--harness-at session seq)))
    (unless (eq harness (romacs-agent-harness session))
      (setf (romacs-agent-harness-session probe) nil))
    (romacs-agent--driver-of harness)))

(defconst romacs-agent-journal-tail-bytes (* 3 1024 1024)
  "How far back from a journal's end its tail is looked for: a chat whose
last turns go further back starts at the earliest turn within it, so no
first show reads or replays more; a last turn longer than that is all
read.")

(defun romacs-agent--journal-tail (session turns &optional end)
  "Where to replay SESSION's records from to draw its last TURNS prompts
before place END: (FROM . PROMPTS), as `romacs-agent--journal-file-tail'
says, of whichever holds them: a journal's tail is read from its end."
  (if (romacs-agent-events-p session)
      (romacs-agent-events-tail session turns end)
    (romacs-agent--journal-file-tail session turns end)))

(defun romacs-agent-tail-start (session turns records &optional end)
  "Where a reader of SESSION's last TURNS turns before place END, its end
by default, begins: the place of the TURNSth latest turn's start
\(`romacs-agent--journal-tail'), nil for its start; but no more than
RECORDS of an imported session's records before END (`romacs-agent-events-p'),
within a turn longer than that.  A chat begins there, and so does the
history the agents service reads for one."
  (let ((from (car (romacs-agent--journal-tail session turns end))))
    (if-let* (((romacs-agent-events-p session))
              (end (or end (romacs-agent--journal-end session)))
              ((> (- end (or from 0)) records)))
        (- end records)
      from)))

(defun romacs-agent--journal-file-tail (session turns &optional end begin budget)
  "Where to replay SESSION's journal from to draw its last TURNS prompts
between bytes BEGIN and END (its start and end by default): (FROM .
PROMPTS), FROM the byte of a prompt that started its turn with none
under way, at least TURNS back, or nil to replay all of it, PROMPTS
then the prompts in the bytes read (all of them when those reach its
start).  Within BUDGET bytes of END (by default
`romacs-agent-journal-tail-bytes'; `none', no bound, for turns asked
for by hand): further back, the earliest such prompt within them, fewer
turns; none within them (one turn longer than that), all of it.
A prompt's record is told from its line's end
\(`romacs-agent--prompt-line-end'), looked for from END in growing
spans, so a long journal is read only as far back as its last turns
go."
  (let* ((journal (expand-file-name "journal.jsonl" (romacs-agent-dir session)))
         (end (or end (file-attribute-size (file-attributes journal))))
         (probe (romacs-agent--scratch session))
         (begin (or begin 0))
         (budget (cond ((eq budget 'none) most-positive-fixnum) (budget) (t romacs-agent-journal-tail-bytes)))
         (span 262144) (found nil)
         ;; Each record parsed, by its byte: one parse a record, across the spans.
         (memo (make-hash-table :test #'eql)))
    (if (not (and end (file-readable-p journal))) (cons nil 0)
      (with-temp-buffer
        (while (not found)
          (let* ((reach (min span budget))
                 (start (romacs-agent--journal-span journal (max begin (- end reach)) end))
                 (last (or (= start begin) (>= reach budget)))
                 (seen 0) (cut nil) (at nil) (earliest nil))
            ;; Begun inside a record: its part is no line's start.
            (when (> start begin)
              (goto-char (point-min))
              (narrow-to-region (min (point-max) (1+ (line-end-position))) (point-max)))
            ;; Back to the TURNSth prompt, then on to one that came with
            ;; no turn under way: a replay from it parses nothing begun
            ;; before it.  With no prompt before it, it is no cut.
            (let ((prompts (romacs-agent--prompt-lines)))
              (while (and prompts (not (and cut (> seen cut))))
                (goto-char (pop prompts))
                (setq seen (1+ seen))
                (when (and (not cut) (>= seen turns) (romacs-agent--turn-free-p session probe (= start begin) memo start))
                  (setq cut seen at (+ start (1- (position-bytes (point))))))
                ;; At the budget, the earliest such prompt within it will do.
                (when (and last (not cut) (> start begin) (romacs-agent--turn-free-p session probe nil memo start))
                  (setq earliest (cons (+ start (1- (position-bytes (point)))) seen)))))
            (setq found (cond ((and cut (> seen cut)) (cons at cut))
                              ((= start begin) (cons nil seen))
                              ;; At the budget, the journal goes on before it.
                              ((and last cut) (cons at cut))
                              (last (or earliest (cons nil seen)))))
            (setq span (* 4 span))))
        found))))

(defun romacs-agent--journal-notes (session type &optional end)
  "SESSION's notes of TYPE (a string) before place END, oldest first."
  (if-let* ((seam (romacs-agent-events-seam session)))
      (append (romacs-agent-events-notes session type (if end (min end (car seam)) (car seam)))
              (when-let* (((null end)) (from (cdr seam)))
                (romacs-agent--journal-file-notes session type nil from)))
    (romacs-agent--journal-file-notes session type end)))

;;; Delivery records

(defun romacs-agent-events--queued-inputs (session ids)
  "Return (COMPLETE . FOUND) for IDS in SESSION's old SQLite inputs.
The old store predates joined inputs.  Ignore unrelated fields, and
keep the matches even if another row is broken."
  (condition-case nil
      (if (not (romacs-agent-events-p session)) '(t)
        (romacs-agent-sqlite-queued-inputs (romacs-agent-id session) ids))
    (error nil)))

(defun romacs-agent--sent-queued (session ids)
  "Return (SENT . UNSURE) for saved messages IDS in SESSION.
An input record in either source proves delivery.  Absence counts
only when both sources could be read completely."
  (let* ((stored (romacs-agent-events--queued-inputs session ids))
         (journal (romacs-agent--journal-file-inputs session ids))
         (sent (make-hash-table :test #'equal))
         (complete (and (car stored) (car journal)))
         (found nil) (unsure nil))
    (dolist (id (append (cdr stored) (cdr journal))) (puthash id t sent))
    (dolist (id ids)
      (cond ((gethash id sent) (push id found))
            ((not complete) (push id unsure))))
    (cons found unsure)))

(provide 'romacs-agent-events)
;;; romacs-agent-events.el ends here
