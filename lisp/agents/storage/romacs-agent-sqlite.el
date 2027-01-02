;;; romacs-agent-sqlite.el --- Read-only legacy sessions.sqlite adapter  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Isolates all read-only access to the legacy `sessions.sqlite' database
;; under `lisp/agents/': connection caching, file-identity invalidation,
;; table ID sets (`imported', `queued'), one-time migration reads for
;; `queued' and `commands', and imported `events' table queries.
;; Nothing in Romacs writes to `sessions.sqlite'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'romacs-agent-core)
(require 'romacs-agent-journal-file)

;;; Connection lifecycle and cached table ID sets

(defvar romacs-agent-sqlite--db nil
  "Legacy store opened to read as (IDENTITY . DB), or nil.
IDENTITY is returned by `romacs-agent-sqlite--identity'.")

(defvar romacs-agent-sqlite--id-sets nil
  "Cached session ID sets per legacy table as ((TABLE VERSION . SET) ...).
VERSION is from `romacs-agent-sqlite-version'; SET is a hash table or nil.")

(defun romacs-agent-sqlite-file ()
  "Return the path to legacy `sessions.sqlite' under the agents' state root."
  (expand-file-name "sessions.sqlite" (romacs-agent--state-root)))

(defun romacs-agent-sqlite-exists-p ()
  "Return non-nil when legacy `sessions.sqlite' exists on disk."
  (and (file-attributes (romacs-agent-sqlite-file)) t))

(defun romacs-agent-sqlite--identity (file)
  "Return FILE's (TRUENAME DEVICE INODE), or nil when FILE is absent.
A file replaced under the same name or behind a symlink differs."
  (let ((true (file-truename file)))
    (when-let* ((attrs (file-attributes true)))
      (list true
            (file-attribute-device-number attrs)
            (file-attribute-inode-number attrs)))))

(defun romacs-agent-sqlite-open ()
  "Return the current state root's `sessions.sqlite' opened read-only.
Return nil when absent or when this build lacks SQLite.  Signal
`romacs-agent-store-unread' when present but unreadable.  Reuse the
cached handle while file identity matches; close and drop it otherwise."
  (let* ((file (romacs-agent-sqlite-file))
         (identity (romacs-agent-sqlite--identity file)))
    (if (and identity (equal (car romacs-agent-sqlite--db) identity))
        (cdr romacs-agent-sqlite--db)
      (when (cdr romacs-agent-sqlite--db)
        (ignore-errors (sqlite-close (cdr romacs-agent-sqlite--db))))
      (setq romacs-agent-sqlite--db nil)
      (when (and (sqlite-available-p) identity)
        (condition-case err
            (let ((db (or (sqlite-open file t) (error "Cannot open it"))))
              (sqlite-pragma db "busy_timeout = 200")
              (setq romacs-agent-sqlite--db (cons identity db))
              db)
          (error
           (signal 'romacs-agent-store-unread
                   (list file (error-message-string err)))))))))

(defun romacs-agent-sqlite-version ()
  "Return a version token for `sessions.sqlite' and its WAL, or nil.
Captures resolved path, device, inode, size, and modification time."
  (let ((file (file-truename (romacs-agent-sqlite-file))))
    (when-let* ((main (file-attributes file)))
      (list file
            (file-attribute-device-number main)
            (file-attribute-inode-number main)
            (file-attribute-size main)
            (file-attribute-modification-time main)
            (when-let* ((wal (file-attributes (concat file "-wal"))))
              (cons (file-attribute-size wal)
                    (file-attribute-modification-time wal)))))))

(defun romacs-agent-sqlite--read-ids (table)
  "Read distinct session IDs from legacy TABLE as a hash table, or nil.
Signal `romacs-agent-store-unread' when the store cannot be read."
  (condition-case err
      (let ((db (or (romacs-agent-sqlite-open) (error "Cannot open it"))))
        (when (sqlite-select
               db "select 1 from sqlite_master where type = 'table' and name = ?"
               (list (symbol-name table)))
          (let ((set (make-hash-table :test #'equal)))
            (dolist (row (sqlite-select db (format "select distinct session from %s" table)))
              (puthash (car row) t set))
            set)))
    (romacs-agent-store-unread (signal (car err) (cdr err)))
    (error
     (signal 'romacs-agent-store-unread
             (list (romacs-agent-sqlite-file) (error-message-string err))))))

(defun romacs-agent-sqlite-ids-in (table)
  "Return hash table of session IDs present in legacy TABLE, or nil.
TABLE is a symbol (`imported' or `queued').  Cached per
`romacs-agent-sqlite-version'.  Signals `romacs-agent-store-unread' on
unreadable store."
  (when-let* ((version (romacs-agent-sqlite-version))
              ((sqlite-available-p)))
    (let ((kept (alist-get table romacs-agent-sqlite--id-sets)))
      (if (equal (car kept) version)
          (cdr kept)
        (let ((set (romacs-agent-sqlite--read-ids table)))
          (setf (alist-get table romacs-agent-sqlite--id-sets) (cons version set))
          set)))))

(defun romacs-agent-sqlite-legacy-rows (table sql &optional args)
  "Query legacy SQLite TABLE with SQL and ARGS if `sessions.sqlite' has it.
Signals when the store is present but cannot be read."
  (when (and (romacs-agent-sqlite-exists-p) (sqlite-available-p))
    (let ((db (or (romacs-agent-sqlite-open)
                  (error "Cannot open legacy store %s" (romacs-agent-sqlite-file)))))
      (when (sqlite-select
             db "select 1 from sqlite_master where type = 'table' and name = ?"
             (list table))
        (sqlite-select db sql args)))))

;;; Legacy migration queries (`queued' and `commands')

(defun romacs-agent-sqlite-queued-rows (session-id)
  "Return legacy `queued' rows (ID POSITION ITEM-JSON) for SESSION-ID."
  (romacs-agent-sqlite-legacy-rows
   "queued"
   "select id, position, item from queued where session = ? order by position"
   (list session-id)))

(defun romacs-agent-sqlite-commands-rows (before)
  "Return unexpired legacy `commands' rows (KEY DIGEST OUTCOME AT) >= BEFORE."
  (romacs-agent-sqlite-legacy-rows
   "commands"
   "select key, digest, outcome, at from commands where at >= ?"
   (list before)))

;;; Legacy `events' table queries

(defvar romacs-agent-sqlite-page-size 500
  "Number of records read per page by `romacs-agent-sqlite-open-pager'.")

(defconst romacs-agent-sqlite--agy-reply
  "(instr(record, '\"id\":\"session/prompt:') and json_extract(record, '$.out.id') glob 'session/prompt:*'
    and json_extract(record, '$.out.method') is null)"
  "SQL predicate matching an ACP `session/prompt:*' reply record.")

(defmacro romacs-agent-sqlite--reading (db &rest body)
  "Run BODY inside a read savepoint on DB so nested reads share a snapshot."
  (declare (indent 1))
  `(progn
     (sqlite-execute ,db "savepoint reading")
     (unwind-protect (progn ,@body)
       (ignore-errors (sqlite-execute ,db "release reading")))))

(defun romacs-agent-sqlite-events-db ()
  "Return the read-only DB handle when `imported' exists, else nil."
  (and (romacs-agent-sqlite-ids-in 'imported) (romacs-agent-sqlite-open)))

(defun romacs-agent-sqlite-imported-p (session-id)
  "Return non-nil when SESSION-ID is recorded in the legacy `imported' table."
  (when-let* ((ids (romacs-agent-sqlite-ids-in 'imported)))
    (and (gethash session-id ids) t)))

(defun romacs-agent-sqlite--pager-fetch (db session-id end place)
  "Fetch one page of `events' for SESSION-ID before END from DB after PLACE.
Return (LINES . NEXT), where NEXT is (SEQ . ROWID) if more SQLite rows
may follow or nil when the page was short, or nil if no rows remain."
  (let* ((seq (if (consp place) (car place) -1))
         (rowid (if (consp place) (cdr place) -1))
         ;; seq >= ? bounds the index seek: the OR alone scans from seq 1.
         (rows (sqlite-select
                db (concat "select seq, record, rowid from events"
                           " where session = ? and seq < ? and seq >= ?"
                           " and (seq > ? or (seq = ? and rowid > ?))"
                           " order by seq, rowid limit ?")
                (list session-id end seq seq seq rowid romacs-agent-sqlite-page-size))))
    (cond ((null rows) nil)
          ((= (length rows) romacs-agent-sqlite-page-size)
           (let ((last (car (last rows))))
             (cons (mapcar #'cadr rows) (cons (nth 0 last) (nth 2 last)))))
          (t (cons (mapcar #'cadr rows) nil)))))

(defun romacs-agent-sqlite-open-pager (session-id end)
  "Open a dedicated read-only snapshot pager for SESSION-ID before seq END.
Return (FETCH . CLOSE), or nil when `sessions.sqlite' cannot be opened."
  (let* ((file (romacs-agent-sqlite-file))
         (db (and (file-exists-p file) (ignore-errors (sqlite-open file t)))))
    (when db
      (sqlite-pragma db "busy_timeout = 200")
      (sqlite-execute db "begin")
      (cons (lambda (place) (romacs-agent-sqlite--pager-fetch db session-id end place))
            (lambda ()
              (ignore-errors (sqlite-execute db "commit"))
              (ignore-errors (sqlite-close db)))))))

(defun romacs-agent-sqlite-read-events (session-id function &optional from end skip)
  "Call FUNCTION with each SQLite record of SESSION-ID in [FROM, END).
When SKIP is non-nil, buffer lines and pass them through
`romacs-agent--read-lines'."
  (when-let* ((db (romacs-agent-sqlite-events-db)))
    (romacs-agent-sqlite--reading db
      (let ((rows (sqlite-select
                   db "select record from events where session = ? and seq >= ? and seq < ? order by seq, rowid"
                   (list session-id (or from 0) (or end most-positive-fixnum))
                   'set)))
        (unwind-protect
            (let (row)
              (if skip
                  (with-temp-buffer
                    (while (setq row (sqlite-next rows)) (insert (car row) "\n"))
                    (romacs-agent--read-lines function skip))
                (while (setq row (sqlite-next rows))
                  (when-let* ((record (romacs-agent--parse-line (car row))))
                    (when (hash-table-p record) (funcall function record))))))
          (sqlite-finalize rows))))))

(defun romacs-agent-sqlite-collect-events (session-id start end)
  "Return SESSION-ID's SQLite records from seq START to END, oldest first."
  (let ((records nil))
    (romacs-agent-sqlite-read-events
     session-id (lambda (record) (push record records)) start end)
    (nreverse records)))

(defun romacs-agent-sqlite-has-seq-p (session-id seq)
  "Return non-nil when SESSION-ID has an `events' row with seq SEQ."
  (when-let* ((db (romacs-agent-sqlite-events-db)))
    (and (sqlite-select db "select 1 from events where session = ? and seq = ?"
                        (list session-id seq))
         t)))

(defun romacs-agent-sqlite-events-end (session-id)
  "Return the seq after SESSION-ID's last SQLite event, or 1 if none."
  (if-let* ((db (romacs-agent-sqlite-events-db))
            (last (caar (sqlite-select
                         db "select max(seq) from events where session = ?"
                         (list session-id)))))
      (1+ last)
    1))

(defun romacs-agent-sqlite-last-prompt (session-id)
  "Return the seq of SESSION-ID's last prompt in SQLite, or nil."
  (when-let* ((db (romacs-agent-sqlite-events-db)))
    (caar (sqlite-select
           db (concat "select seq from events where session = ? and kind = 'in'"
                      " and json_extract(record, '$.in.romacsRequest') is not null"
                      " order by seq desc limit 1")
           (list session-id)))))

(defun romacs-agent-sqlite--superseded (db session-id from upto)
  "Count superseded ACP replies for SESSION-ID in DB from FROM through UPTO.
Start with no active prompt and retain up to 16 replaced IDs per run."
  (let ((rows (sqlite-select
               db (concat "select kind, case kind when 'in' then json_extract(record, '$.in.id')
                                                  when 'out' then json_extract(record, '$.out.id') end as rpc
                   from events where session = ? and seq between ? and ? and
                   (kind = 'exit' or (kind = 'note' and json_extract(record, '$.note.type') in ('run','renew'))
                    or (kind = 'in' and instr(record, '\"method\":\"session/prompt\"')
                        and json_extract(record, '$.in.method') = 'session/prompt' and rpc glob 'session/prompt:*')
                    or (kind = 'out' and " romacs-agent-sqlite--agy-reply ")) order by seq, rowid")
               (list session-id from upto) 'set))
        (excluded 0) active replaced row)
    (unwind-protect
        (while (setq row (sqlite-next rows))
          (let ((id (cadr row)))
            (pcase (car row)
              ("in" (when (and active (not (equal id active)))
                      (setq replaced (seq-take (cons active (remove active replaced)) 16)))
               (setq active id))
              ("out" (cond ((member id replaced)
                            (setq replaced (remove id replaced))
                            (cl-incf excluded))
                           ((equal id active) (setq active nil))))
              (_ (setq active nil replaced nil)))))
      (sqlite-finalize rows))
    excluded))

(defun romacs-agent-sqlite-turns (session-id &optional end journal-upto)
  "Count SESSION-ID's SQLite turn ends before seq END.
With JOURNAL-UPTO, return the contribution to a journal counted from END
through JOURNAL-UPTO, subtracting only exclusions the journal cannot see."
  (when-let* ((db (romacs-agent-sqlite-events-db))
              (last (min (1- (or end most-positive-fixnum))
                         (or journal-upto most-positive-fixnum))))
    (romacs-agent-sqlite--reading db
      (- (caar (sqlite-select
                db (concat "select count(*) from events where session = ? and seq <= ? and kind = 'out' and ("
                           romacs-agent-sqlite--agy-reply "
                    or (instr(record, '\"method\":\"turn/completed\"') and
                     coalesce(json_extract(record, '$.out.params.turn.rootTurnId')
                              = json_extract(record, '$.out.params.turn.id'), 1))
                    or instr(record, '\"type\":\"result\"') or instr(record, '\"type\":\"turn.completed\"')
                    or instr(record, '\"type\":\"turn.failed\"')
                    or (instr(record, '\"id\":\"turn/start:') and json_extract(record, '$.out.id') glob 'turn/start:*'
                        and json_type(record, '$.out.error') = 'object'))")
                (list session-id last)))
         (- (romacs-agent-sqlite--superseded db session-id 0 (or journal-upto last))
            (if (and end journal-upto (<= end journal-upto))
                (romacs-agent-sqlite--superseded db session-id end journal-upto)
              0))))))

(defun romacs-agent-sqlite-notes (session-id type &optional end)
  "Return SESSION-ID's SQLite notes of TYPE before seq END, oldest first."
  (when-let* ((db (romacs-agent-sqlite-events-db)))
    (delq nil
          (mapcar (lambda (row)
                    (let ((record (romacs-agent--parse-line (car row))))
                      (and (hash-table-p record) (gethash "note" record))))
                  (sqlite-select
                   db (concat "select record from events indexed by events_kind"
                              " where session = ? and kind = 'note' and seq < ?"
                              " and json_extract(record, '$.note.type') = ? order by seq, rowid")
                   (list session-id (or end most-positive-fixnum) type))))))

(defun romacs-agent-sqlite-last-note (session-id type end)
  "Return SESSION-ID's last SQLite note of TYPE before seq END, or nil."
  (when-let* ((db (romacs-agent-sqlite-events-db))
              (row (car (sqlite-select
                         db (concat "select record from events indexed by events_kind"
                                    " where session = ? and kind = 'note' and seq < ?"
                                    " and json_extract(record, '$.note.type') = ?"
                                    " order by seq desc, rowid desc limit 1")
                         (list session-id end type))))
              (record (romacs-agent--parse-line (car row)))
              ((hash-table-p record)))
    (gethash "note" record)))

(defun romacs-agent-sqlite-note-seq (session-id type end)
  "Return the seq of SESSION-ID's last SQLite note of TYPE before seq END."
  (when-let* ((db (romacs-agent-sqlite-events-db)))
    (caar (sqlite-select
           db (concat "select max(seq) from events where session = ? and kind = 'note' and seq < ?"
                      " and json_extract(record, '$.note.type') = ?")
           (list session-id end type)))))

(defun romacs-agent-sqlite-tail (session-id turns end reach free-p)
  "Find SQLite tail cut for SESSION-ID: TURNS prompts before seq END.
Calls FREE-P with (BEFORE ALL) for up to REACH parsed records preceding
a candidate prompt.  Returns (FROM . PROMPTS)."
  (if-let* ((db (romacs-agent-sqlite-events-db)))
      (romacs-agent-sqlite--reading db
        (let ((prompts (mapcar #'car
                               (sqlite-select
                                db (concat "select seq from events where session = ? and kind = 'in' and seq < ?"
                                           " and json_extract(record, '$.in.romacsRequest') is not null"
                                           " order by seq desc limit ?")
                                (list session-id end (+ turns 16)))))
              (seen 0) (found nil))
          (while (and prompts (not found))
            (let ((seq (pop prompts)))
              (setq seen (1+ seen))
              (when (and (>= seen turns)
                         (let ((before (mapcar (lambda (row) (romacs-agent--parse-line (car row)))
                                               (sqlite-select
                                                db "select record from events where session = ? and seq < ? order by seq desc limit ?"
                                                (list session-id seq reach)))))
                           (funcall free-p before (< (length before) reach))))
                ;; With no prompt before it, it is no cut.
                (setq found (and prompts (cons seq seen))))))
          (or found (cons nil (+ seen (length prompts))))))
    (cons nil 0)))

(defun romacs-agent-sqlite-last-event (session-id needles predicate &optional end)
  "Return SESSION-ID's last SQLite record before seq END matching PREDICATE.
Only records containing one of NEEDLES (strings) are parsed."
  (when-let* ((db (romacs-agent-sqlite-events-db)))
    (romacs-agent-sqlite--reading db
      (let ((rows (sqlite-select
                   db (concat "select record from events where session = ? and seq < ? and ("
                              (mapconcat (lambda (_) "instr(record, ?) > 0") needles " or ")
                              ") order by seq desc, rowid desc")
                   (cl-list* session-id (or end most-positive-fixnum) needles) 'set))
            (found nil))
        (unwind-protect
            (let (row)
              (while (and (not found) (setq row (sqlite-next rows)))
                (let ((record (romacs-agent--parse-line (car row))))
                  (when (and (hash-table-p record) (funcall predicate record))
                    (setq found record)))))
          (sqlite-finalize rows))
        found))))

(defun romacs-agent-sqlite-events-ends (ids)
  "Return ((ID . PLACE) ...) for SQLite sessions in IDS in batched reads.
PLACE is one past each session's max seq."
  (when-let* ((db (romacs-agent-sqlite-events-db)))
    ;; Query per-session max(seq) via index lookups in chunks of 200.
    (romacs-agent-sqlite--reading db
      (mapcan (lambda (chunk)
                (delq nil
                      (mapcar (lambda (row) (and (cadr row) (cons (car row) (1+ (cadr row)))))
                              (sqlite-select
                               db (mapconcat (lambda (_) "select ?, (select max(seq) from events where session = ?)")
                                             chunk " union all ")
                               (mapcan (lambda (id) (list id id)) chunk)))))
              (seq-partition ids 200)))))

(defun romacs-agent-sqlite-queued-inputs (session-id ids)
  "Return (COMPLETE . FOUND) for queued IDS in SESSION-ID's SQLite inputs.
Ignore unrelated fields and keep matches even if another row is broken."
  (condition-case nil
      (if (not (romacs-agent-sqlite-imported-p session-id)) '(t)
        (let* ((rows (sqlite-select
                      (romacs-agent-sqlite-events-db)
                      (concat "select distinct case when json_valid(record)"
                              " then json_extract(record, '$.in.romacsQueued') else 0 end as queued"
                              " from events where session = ? and kind = 'in'"
                              " and (queued = 0 or queued in (select value from json_each(?)))")
                      (list session-id (json-serialize (vconcat ids)))))
               (found (mapcar #'car rows)))
          (cons (not (memq 0 found)) (delq 0 found))))
    (error nil)))

(provide 'romacs-agent-sqlite)
;;; romacs-agent-sqlite.el ends here
