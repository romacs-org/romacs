;;; romacs-agent-history-read.el --- Read harness transcripts for tasks and chat  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A page reads the end first and keeps a handle for older turns.
;; Whole-file readers take at most `romacs-agent-history-view-bytes'
;; from the end. Discovery lives in romacs-agent-history-scan.el.

;;; Code:

(require 'romacs-agent-history-scan)
(require 'romacs-agent-events)
(require 'romacs-quantity)

(defcustom romacs-agent-history-view-bytes (* 2 1024 1024)
  "How much of a transcript's end its view renders, in bytes, where its
harness reads it whole: the most of it a handoff reads."
  :type 'integer :group 'romacs-agent)

(defcustom romacs-agent-history-page '(40 262144 4194304)
  "How much of a transcript a view draws at a time, where its harness reads
it a page at a time: about LINES of its lines and BYTES of their text, no
more than SCAN bytes of it read (`romacs--harness-log-fill')."
  :type '(list (natnum :tag "Lines") (natnum :tag "Bytes") (natnum :tag "Bytes read"))
  :group 'romacs-agent)

(defconst romacs-agent-history--child-opening-bytes (* 4 1024 1024)
  "Search one default scan budget for human input in a delegated task.
Most tasks have none, however long the log grows.")

(declare-function romacs--harness-log-open "crates/romacs-vm/src/prims/agent_log.rs" (logs &optional harness))
(declare-function romacs--harness-log-fill "crates/romacs-vm/src/prims/agent_log.rs" (handle direction lines bytes scan))
(declare-function romacs--harness-log-close "crates/romacs-vm/src/prims/agent_log.rs" (handle))
(declare-function romacs--agent-romacs-lookup "crates/romacs-vm/src/prims/agent_log.rs" (path uuids limit))

;;; Reading transcripts

(defun romacs-agent-history--count-page (harness page)
  "Count the pager's structural findings for HARNESS and return PAGE."
  (pcase-dolist (`(,name . ,count) (plist-get page :unread))
    (romacs-agent--unread harness name count))
  (dolist (key '(:unpaired :torn))
    (let ((count (plist-get page key)))
      (when (> count 0)
        (romacs-agent--unread harness (substring (symbol-name key) 1) count))))
  (when (and (plist-get page :writing) (not (plist-get page :hole)))
    (romacs-agent--unread harness "writing"))
  page)

(defun romacs-agent-history--fill (harness handle direction budget)
  (romacs-agent-history--count-page harness (apply #'romacs--harness-log-fill handle direction budget)))

(defun romacs-agent-history--audit-harness (object field)
  "Read FIELD in OBJECT. Count an unrecognized driver without saving its name."
  (or (romacs-agent--unread-harness object field)
      (when (romacs-agent--string-field object field)
        (romacs-agent--unread 'unknown "harness")
        'unknown)))

(defun romacs-agent-history--audit-journal-page (harness items)
  "Audit journal ITEMS starting in HARNESS. Return the last run's harness."
  (romacs-agent--each-record harness (row (romacs-agent--page-records items))
    (if (romacs-agent--note-p row "run")
        (when-let* ((next (romacs-agent-history--audit-harness (gethash "note" row) "harness")))
          (setq harness next))
      (when-let* ((out (gethash "out" row))
                  ((hash-table-p out))
                  ((or (gethash "method" out) (gethash "type" out)))
                  (driver (gethash harness romacs-agent--driver-table))
                  (decode (plist-get (cdr driver) :decode)))
        (dolist (event (funcall decode 'out out nil))
          (romacs-agent--unknown harness event)))))
  harness)

(defun romacs-agent-history--audit-file (harness path &optional journal)
  "Audit PATH page by page. HARNESS is the initial one for a JOURNAL."
  (condition-case nil
      (when-let* ((handle (if journal (romacs--harness-log-open (list path) 'journal)
                           (romacs-agent-history-log-open harness (list path)))))
        (unwind-protect
            (cl-loop for above = nil then t
                     for page = (apply #'romacs--harness-log-fill handle 'down romacs-agent-history-page)
                     for items = (plist-get page :items)
                     for more = (plist-get page :hole)
                     do (if journal
                            (setq harness (romacs-agent-history--audit-journal-page harness items))
                          (romacs-agent--each-record harness
                              (event (romacs-agent-history-decode-page harness items :above above :below more))
                            (when (eq (plist-get event :type) 'delta)
                              (romacs-agent-reply-text harness (plist-get event :text)))))
                        ;; The unfinished tail belongs to the last run on the page.
                        (romacs-agent-history--count-page harness page)
                     while more)
          (romacs--harness-log-close handle)))
    (error (romacs-agent--unread harness "unreadable"))))

;; Misses unknown records and queued prompts >4 MiB, system subtypes, Claude progress, unknown stream events and blocks
;; beside user text or in tool results, Codex content parts and roles, Agy chunk types and non-object updates.
(defun romacs-agent-history-audit ()
  "Return (HARNESS REASON COUNT) rows for native histories,
Agy journals and journals of sessions that switched harnesses.
Read configured instances in batch, including compressed rollouts."
  ;; Batch callers may have loaded only the last run's driver.
  (require 'romacs-agent-session)
  (let ((romacs-agent--audit-counts (make-hash-table :test #'equal))
        (places (cl-remove-if-not (lambda (p) (romacs-agent-history--native-scan-p (cadr p))) (romacs-agent-history--places)))
        romacs-agent-unread-function rows)
    ;; Only registered drivers have space reserved by `romacs-agent--unread-key'.
    ;; An unknown run can still have structural findings from the journal pager.
    (puthash '(unknown "overflow") 0 romacs-agent--audit-counts)
    (dolist (place places)
      (romacs-agent-history--walk
       place nil
       (lambda (entries)
         (dolist (entry entries)
           (let ((harness (plist-get entry :harness)) (reason (plist-get entry :reason)))
             (when reason (romacs-agent--unread harness (symbol-name reason)))
             (unless (memq reason '(child unreadable))
               (romacs-agent-history--audit-file harness (plist-get entry :path)))))
         t) nil t))
    (dolist (file (file-expand-wildcards (expand-file-name "*/journal.jsonl" (romacs-agent--state-root))))
      (when-let* ((manifest (romacs-agent--read-json (expand-file-name "manifest.json" (file-name-directory file))))
                  ((hash-table-p manifest)))
        (let ((start (romacs-agent-history--audit-harness manifest "startHarness"))
              (current (romacs-agent-history--audit-harness manifest "harness")))
          ;; A single-harness journal needs an audit only without a native transcript.
          (when (or start (eq current 'unknown)
                    (and current (not (romacs-agent-history--native-scan-p current))))
            (romacs-agent-history--audit-file (or start current) file t)))))
    (maphash (lambda (key count) (when (> count 0) (push (append key (list count)) rows)))
             romacs-agent--audit-counts)
    rows))

(defun romacs-agent-history-import-for (session harness path)
  "SESSION's import if it names HARNESS's PATH in either form.
If the current log could not be found, only the original conversation
can still claim the import. Never restore it after renewal or a switch."
  (when-let* ((import (romacs-agent-imported session))
              (source (plist-get import :path))
              ((eq harness (or (plist-get import :harness) (romacs-agent-harness session)))))
    (when (if path
              (romacs-agent--same-path-p (romacs-agent-history-log-key harness source)
                                         (romacs-agent-history-log-key harness path))
            (and (romacs-agent-harness-session session)
                 (not (or (cdr (romacs-agent-segments session)) (romacs-agent--switched-from session)))))
      import)))

(defun romacs-agent-history--open (harness logs limit current &optional minimum)
  "Open LOGS as (HANDLE . SOURCE), clipping the read at LIMIT bytes.
With CURRENT identify the source generation for task cursors.
MINIMUM is an imported prefix the log must still contain, not a read limit."
  (romacs-agent-history-access
   harness logs
   (lambda (files source attrs)
     (when (and minimum (< (file-attribute-size attrs) minimum))
       (signal 'romacs-agent-history-unreadable '("History is shorter than its imported prefix. Start a new session or use /clear to discard the history")))
     (let* ((generation (and current (if (equal source (caar (last files))) attrs (file-attributes source))))
            (id (and generation (format "%s:%s:%s" source (file-attribute-device-number generation)
                                        (file-attribute-inode-number generation)))))
       (when limit
         (dolist (file files) (setcdr file (min limit (or (cdr file) limit)))))
       (cons (romacs--harness-log-open files harness) id)))))

(defun romacs-agent-history-log-open (harness logs &optional limit)
  "Open HARNESS's LOGS for paging, optionally searching only LIMIT bytes."
  (car (romacs-agent-history--open harness logs limit nil)))

(defun romacs-agent-history--logs (imported)
  "Name IMPORTED's transcript and recorded end without opening it."
  (when-let* ((path (plist-get imported :path)))
    (list (cons path (plist-get imported :size)))))

(defun romacs-agent-history-opening (harness imported)
  "Read HARNESS's handoff, parent order and first user request in IMPORTED.
A default continuation can carry the handoff pages before the first
request.  An edited continuation supplies both in one event.
For a child, look for a human request only in the opening prefix."
  (if (romacs-agent-history-paged-p harness)
      (let* ((session (plist-get imported :session))
             (limit (and session (plist-get (romacs-agent-options session) :parent)
                         romacs-agent-history--child-opening-bytes)))
        (when-let* ((handle (romacs-agent-history-log-open harness (romacs-agent-history--logs imported) limit)))
          (unwind-protect
              (cl-loop with context and first
                       for above = nil then t
                       for page = (romacs-agent-history--fill harness handle 'down romacs-agent-history-page)
                       for more = (plist-get page :hole)
                       for events = (romacs-agent-history-decode-page
                                     harness (plist-get page :items) :above above :below more
                                     :session session)
                       unless first do (setq first (cl-find 'input events :key (lambda (ev) (plist-get ev :type))))
                       do (setq context (romacs-agent-transcript-opening-page events context first))
                       while (and more (not (cl-find-if #'romacs-agent-transcript-human-p context)))
                       finally return context)
            (romacs-agent-history-close handle))))
    (when-let* ((path (plist-get imported :path)) ((file-readable-p path))
                (end (min (or (plist-get imported :size) (file-attribute-size (file-attributes path)) 0) (* 512 1024)))
                (raw (romacs-agent-transcript-read path 0 end (romacs-agent-history--get harness :keep)))
                (first (romacs-agent-history--request (funcall (romacs-agent-history--get harness :events) raw))))
      (list first))))

(defun romacs-agent-history--called (events)
  "EVENTS but a result whose call is not among them: it shows nothing."
  (let ((started (make-hash-table :test #'equal)))
    (seq-filter (lambda (event)
                  (or (not (eq (plist-get event :type) 'tool))
                      (if (eq (plist-get event :state) 'started) (puthash (plist-get event :id) t started)
                        (gethash (plist-get event :id) started))))
                events)))

(defun romacs-agent-history-paged-p (harness)
  "Whether HARNESS's history reads its transcripts a page at a time."
  (and (romacs-agent-history--get harness :page-records) t))

(defun romacs-agent-history-paged-run-p (run)
  "Whether segment plan RUN is directly renderable (`paged')."
  (eq (plist-get run :kind) 'paged))

(declare-function romacs-agent--record-answer "romacs-agent-record" (note))

(defun romacs-agent-history--resolve-segment (session seg)
  "Resolve SESSION's manifest segment SEG into a `paged' or `missing' entry."
  (let* ((harness (plist-get seg :harness))
         (id (plist-get seg :id))
         (config-dir (plist-get seg :config-dir)))
    (or (when (romacs-agent-history-paged-p harness)
          (when-let* ((dir (romacs-agent--home harness config-dir))
                      (path (and id (romacs-agent-history--find-from harness dir id (romacs-agent-cwd session)))))
            (list :kind 'paged :harness harness :paths (list (romacs-agent-history-log-key harness path)))))
        (list :kind 'missing :harness harness :id id))))

(defun romacs-agent-history-segment-plan (session &optional include-empty)
  "Ordered segment rendering plan for SESSION, oldest first, or nil.
Each log opens independently, including adjacent logs of one harness.
Each entry is `(:kind paged :harness H :paths PATHS)' or
`(:kind missing :harness H :id ID)'.
Return a plan when at least one log is named, or any segment exists
with INCLUDE-EMPTY. Persist derived segments only if all were found."
  (let ((explicit (romacs-agent-segments session)))
    (when-let* ((segments (or explicit (romacs-agent--derive-legacy-segments session))))
      (let* ((items (mapcar (lambda (seg) (romacs-agent-history--resolve-segment session seg)) segments))
             (missing (seq-find (lambda (item) (eq (plist-get item :kind) 'missing)) items)))
        (when (or include-empty (seq-find (lambda (item) (eq (plist-get item :kind) 'paged)) items))
          (unless (or explicit missing)
            (romacs-agent--set-segments session segments)
            (when (and (romacs-agent-dir session)
                       (file-exists-p (expand-file-name "manifest.json" (romacs-agent-dir session))))
              (ignore-errors
                (romacs-agent--manifest-put session "segments" (romacs-agent--segments-object segments)))))
          items)))))

(defun romacs-agent-history--bound-paths (harness paths log-path log-end)
  "Bound only the entry matching LOG-PATH in PATHS to byte offset LOG-END."
  (let ((key (romacs-agent-history-log-key harness log-path)) out)
    (dolist (p paths)
      (if (romacs-agent--same-path-p (romacs-agent-history-log-key harness p) key)
          (when (> log-end 0) (push (cons p log-end) out))
        (push p out)))
    (nreverse out)))

(defun romacs-agent-history-bound-plan (plan log-path log-end)
  "Limit LOG-PATH in segment PLAN to LOG-END bytes without changing PLAN.
Keep all other paths and missing segments.  At zero omit the matching
path and any run left empty.  Without both bounds return PLAN as is."
  (if (not (and (stringp log-path) (integerp log-end)))
      plan
    (let ((out nil))
      (dolist (seg plan)
        (if (romacs-agent-history-paged-run-p seg)
            (when-let* ((paths (romacs-agent-history--bound-paths
                                (plist-get seg :harness) (plist-get seg :paths) log-path log-end)))
              (push (plist-put (copy-sequence seg) :paths paths) out))
          (push seg out)))
      (nreverse out))))

(defun romacs-agent-history--active-missing-p (entry log-path active-id)
  "Whether missing segment ENTRY names the active segment."
  (and (eq (plist-get entry :kind) 'missing)
       (let ((id (plist-get entry :id)))
         (or (and active-id (equal id active-id))
             (and (stringp log-path) id (string-suffix-p id (file-name-base log-path)))))))

(defun romacs-agent-history-plan-before-active (session plan &optional log-path)
  "Return SESSION's segment PLAN without a trailing missing active segment.
LOG-PATH, when non-nil, also identifies the active segment by file name."
  ;; Only the original tail can stand for the active segment.
  (if (romacs-agent-history--active-missing-p (car (last plan)) log-path (romacs-agent-harness-session session))
      (butlast plan)
    plan))

(defun romacs-agent-history-ring-plan (session meta)
  "Return SESSION's segment plan up to where ring META begins.
When META is nil, return SESSION's full segment plan."
  (if (not meta)
      (romacs-agent-history-segment-plan session)
    (let ((path (romacs-agent--value (gethash "logPath" meta))))
      (romacs-agent-history-bound-plan
       (romacs-agent-history-plan-before-active session (romacs-agent-history-segment-plan session t) path)
       path (romacs-agent--value (gethash "logEnd" meta))))))

(defun romacs-agent-history-journal-file (session)
  "Return SESSION's readable `journal.jsonl' path, or nil."
  (when-let* ((dir (romacs-agent-dir session))
              (journal (expand-file-name "journal.jsonl" dir))
              ((and (file-readable-p journal) (not (file-directory-p journal)))))
    journal))

(defun romacs-agent-history-open-journal (session)
  "Open SESSION's `journal.jsonl' for Rust paging, or return nil."
  (when-let* ((journal (romacs-agent-history-journal-file session)))
    (condition-case nil (romacs--harness-log-open (list journal) 'journal) (error nil))))

(defun romacs-agent-history--logs-after-start-p (session)
  "Whether SESSION switched before its first conversation, all in logs.
The initial harness can leave a journal starting at record one even
when it exited before opening a conversation."
  (when-let* ((segments (romacs-agent-segments session))
              (start (romacs-agent--switched-from session)))
    (and (not (eq (intern start) (plist-get (car segments) :harness)))
         (or (romacs-agent--ring-host-p session) (romacs-agent--notes-host-p session))
         (cl-every (lambda (seg) (romacs-agent-history-paged-p (plist-get seg :harness))) segments))))

(defun romacs-agent-history--journal-reaches-p (journal upto)
  "Whether JOURNAL's first seq is at or before UPTO (always t if UPTO nil)."
  (or (null upto)
      (<= (or (romacs-agent-events--first-seq journal) most-positive-fixnum) upto)))

(defun romacs-agent-history--journal-selected-p (session journal upto no-logs-fn whole-journal)
  "Whether JOURNAL should serve SESSION at cursor UPTO (nil for latest).
When WHOLE-JOURNAL is non-nil, a complete journal starting at seq 1 wins
unless SESSION switched to logs before its first conversation.
NO-LOGS-FN, when called for a non-negative UPTO, returns `empty' when no
log runs exist, `gaps' when all runs are gaps, or nil otherwise."
  (and journal
       (or (and whole-journal
                (romacs-agent-events-journal-whole-p session)
                (not (romacs-agent-history--logs-after-start-p session)))
           (and (not (romacs-agent-history-paged-p (romacs-agent--run-harness session)))
                (romacs-agent-history--journal-reaches-p journal upto))
           (and (or (null upto) (>= upto 0))
                no-logs-fn
                (let ((status (funcall no-logs-fn)))
                  (or (eq status 'empty)
                      (and (eq status 'gaps)
                           (romacs-agent-history--journal-reaches-p journal upto))))))))

(cl-defun romacs-agent-history-backend
    (session &key (live :auto) (journal :auto) upto no-logs-fn (whole-journal t) prefer-sqlite)
  "Select SESSION's history backend: `sqlite', `ring', `journal', or `transcript'.
LIVE overrides `(romacs-agent--live-host-p session)' when not `:auto'.
JOURNAL overrides `(romacs-agent-history-journal-file session)' when not `:auto'.
UPTO is an optional cursor seq (negative for earlier transcript pages).
NO-LOGS-FN, called lazily when checking transcript fallback, returns
`empty', `gaps', or nil.  When WHOLE-JOURNAL is nil, a paged harness
prefers `transcript' over a whole `journal.jsonl'.  With PREFER-SQLITE,
`sqlite' takes precedence over a live `ring' host."
  (let ((live-p (if (eq live :auto) (romacs-agent--live-host-p session) live))
        (journal (if (eq journal :auto) (romacs-agent-history-journal-file session) journal)))
    (cond
     ((and prefer-sqlite (romacs-agent-events-p session)) 'sqlite)
     ((and live-p (romacs-agent--ring-host-p session)) 'ring)
     ((romacs-agent-events-p session) 'sqlite)
     ((romacs-agent-history--journal-selected-p session journal upto no-logs-fn whole-journal) 'journal)
     (t 'transcript))))

(defun romacs-agent-history-unavailable-note (session)
  "Note to show when SESSION's harness history is unavailable, or nil.
Dispatches through the harness's `:history' `:unavailable-note' entry
when SESSION has recorded segments but no readable transcript."
  (when-let* ((note (romacs-agent-history--get (romacs-agent-harness session) :unavailable-note))
              ((romacs-agent--derive-legacy-segments session)))
    (if (functionp note) (funcall note session) note)))

(defun romacs-agent-history-conversation-log-p (session)
  "Whether SESSION's active harness segment has a non-empty log file on disk."
  (let* ((harness (romacs-agent-harness session))
         (segments (romacs-agent-segments session))
         (last-seg (car (last segments)))
         (seg (cond ((and last-seg (eq (plist-get last-seg :harness) harness)) last-seg)
                    ((romacs-agent-harness-session session)
                     (list :harness harness :config-dir (romacs-agent-config-dir session)
                           :id (romacs-agent-harness-session session))))))
    (when-let* ((seg seg)
                (dir (romacs-agent--home harness (plist-get seg :config-dir)))
                (path (romacs-agent-history--find-from harness dir (plist-get seg :id) (romacs-agent-cwd session)))
                ((file-readable-p path))
                (size (file-attribute-size (file-attributes path))))
      (> size 0))))

(defconst romacs-agent-history-page-answers-limit 20
  "Maximum approval answer notes from `romacs.jsonl' shown on one page.")

(defun romacs-agent-history--ids (event)
  "All the send ids of EVENT in wire order."
  (when (memq (plist-get event :type) '(input arrival))
    (append (plist-get event :merged) (list (plist-get event :uuid)))))

(defun romacs-agent-history--message-p (message)
  "Whether MESSAGE has the sender and text fields the readers use."
  (let ((wake (plist-get message :wake)))
    (and (stringp (plist-get message :text))
         (stringp (plist-get message :kind))
         (stringp (plist-get (plist-get message :from) :name))
         (or (not wake) (stringp (plist-get wake :state))))))

(defun romacs-agent-history--decode-request (value)
  "Decode one lookup VALUE.  A malformed record supplies no attribution."
  (if (or (integerp value) (stringp value)) value
    (when-let* (((consp value))
                (data (romacs-agent-transcript-parse (cdr value)))
                ((integerp (gethash "romacsRequest" data)))
                ((natnump (gethash "length" data)))
                ((stringp (gethash "text" data "")))
                ((vectorp (gethash "romacsMessages" data [])))
                ((stringp (gethash "romacsOwn" data "")))
                ((or (eq (gethash "romacsNotice" data :null) :null)
                     (hash-table-p (gethash "romacsNotice" data))))
                (context (ignore-errors
                           (romacs-agent--record-input-context data nil (romacs-agent--driver-sender-fields)))))
      (let ((notice (car (plist-get context :arrivals))))
        (when (and (or (not notice)
                       (and (stringp (plist-get notice :from))
                            (stringp (plist-get notice :state))
                            (stringp (plist-get notice :text))))
                   (cl-every #'romacs-agent-history--message-p (plist-get context :messages)))
          (let ((images (gethash "images" data)))
            (append (list :length (gethash "length" data)
                          :slash (eq (gethash "slash" data) t)
                          :original (gethash "text" data)
                          :image-count (if (vectorp images) (length images) 0))
                    context)))))))

(defun romacs-agent-history--sender (send)
  "The single non-user author of SEND, if known."
  (when (romacs-agent-transcript-attributed-p send)
    (or (romacs-agent-transcript-delegator send)
        (and (plist-get send :arrivals) 'romacs)
        (let ((senders (delete-dups (mapcar (lambda (m) (plist-get m :from)) (plist-get send :messages)))))
          (unless (cdr senders) (car senders))))))

(defun romacs-agent-history--whole (sends text)
  "Keep TEXT whole when SENDS disagree on its length or lack a record."
  (let ((authors (delete-dups (mapcar #'romacs-agent-history--sender sends))))
    (when (and (car authors) (not (cdr authors)))
      (list :arrivals (list (list :from (if (eq (car authors) 'romacs) "Romacs" (plist-get (car authors) :name))
                                  :text text))))))

(defun romacs-agent-history--send-text (send body start end merged)
  "Label images on SEND's own text or its slice of a MERGED BODY.
A single native input already includes its image label."
  (let ((original (plist-get send :original)))
    (if (or original merged)
        (romacs-agent-transcript-with-images (or original (substring body start end)) (plist-get send :image-count))
      body)))

(defun romacs-agent-history--inputs (event requests)
  "Recover the inputs in EVENT by id from REQUESTS, never by wording."
  (let* ((ids (romacs-agent-history--ids event))
         (sends (mapcar (lambda (id) (and requests (stringp id) (gethash id requests))) ids))
         (send (car sends))
         (body (if (plist-member event :body) (plist-get event :body) (plist-get event :text)))
         (where (list :time (plist-get event :time) :at (plist-get event :at)
                      :command (plist-get event :command) :steer (plist-get event :steer))))
    (cond
     ((and (not (cdr ids)) (not (romacs-agent-transcript-attributed-p send)))
      (list (if send (append event (list :request send)) event)))
     ((not body) nil)
     (t
      (or (cl-loop for id in ids for (s . rest) on sends
                   for start = 0 then (1+ end)
                   for end = (and (romacs-agent-transcript-attributed-p s)
                                  (if (cdr ids) (+ start (plist-get s :length)) (length body)))
                   unless (and end (if rest (and (< end (length body)) (eq (aref body end) ?\n))
                                     (= end (length body))))
                   return nil
                   collect (romacs-agent--record-notice
                            (append (list :type 'input :uuid id
                                          :text (romacs-agent-history--send-text s body start end (cdr ids)))
                                    where s)))
          (list (append event (romacs-agent-history--whole sends (plist-get event :text)))))))))

(defun romacs-agent-history-romacs-index (session &optional uuids)
  "Read SESSION's `romacs.jsonl' into `(REQUESTS . ANSWERS)', or nil.
When UUIDS is non-nil, look up only those turn UUIDs via the incremental
native index (`romacs--agent-romacs-lookup').
REQUESTS maps each send id to its context or legacy request id.
ANSWERS maps each turn uuid to `(TOTAL . LIST)' of decoded `attributed'
events, up to `romacs-agent-history-page-answers-limit'."
  (when-let* ((dir (romacs-agent-dir session))
              (file (expand-file-name "romacs.jsonl" dir))
              (found (romacs--agent-romacs-lookup file uuids romacs-agent-history-page-answers-limit)))
    (let ((requests (make-hash-table :test #'equal))
          (answers (make-hash-table :test #'equal)))
      (pcase-dolist (`(,uuid . ,val) (plist-get found :requests))
        (when-let* ((decoded (romacs-agent-history--decode-request val)))
          (puthash uuid decoded requests)))
      (pcase-dolist (`(,uuid ,total . ,lines) (plist-get found :answers))
        (puthash uuid (cons total (cl-loop for line in lines
                                          for note = (romacs-agent-transcript-parse line)
                                          when note collect (romacs-agent--record-answer note))) answers))
      (cons requests answers))))

(defun romacs-agent-history--lookup (session ids)
  "Read attribution and approval notes for SESSION's page of IDS."
  (when-let* (session (uuids (delete-dups (seq-filter #'stringp ids))))
    (condition-case err (romacs-agent-history-romacs-index session uuids)
      (error (message "Shown without its approval notes: %s" (error-message-string err))
             nil))))

(cl-defun romacs-agent-history-decode-page (harness items &key above below session selections)
  "Read HARNESS's ITEMS with one lookup of SESSION's sends and approvals.
ABOVE and BELOW mark partial turns.  Consume SELECTIONS by send id."
  (pcase-let* ((`(,ids . ,records) (funcall (romacs-agent-history--get harness :page-records) items))
               (index (romacs-agent-history--lookup session ids))
               (decode (romacs-agent-history--get harness :events))
               (events (funcall decode records above below (car index))))
    (romacs-agent-history-enrich-page events index selections)))

(defun romacs-agent-history--flush-answers (pending omitted result)
  "Push PENDING answer events and an optional OMITTED notice onto RESULT."
  (dolist (ans pending) (push ans result))
  (when (> omitted 0)
    (push (list :type 'status :journal t
                :text (concat (romacs-counted omitted "approval note") " omitted (more in the journal view)"))
          result))
  result)

(defun romacs-agent-history-enrich-page (events index &optional selections)
  "Enrich harness-log page EVENTS using exact `romacs.jsonl' INDEX.
Attaches `:request' only on exact turn `:uuid' matches and injects at most
`romacs-agent-history-page-answers-limit' approval answer notes per page,
noting overflow for the journal view.  Consume SELECTIONS by UUID before
the first matching input or arrival, even when one prompt has many arrivals."
  (if (not (or index selections))
      events
    (let ((requests (car index)) (answers (cdr index))
          (remaining romacs-agent-history-page-answers-limit)
          (result nil) (pending nil) (omitted 0))
      (dolist (event (mapcan (lambda (e) (romacs-agent-history--inputs e requests)) events))
        (cond
         ((memq (plist-get event :type) '(input arrival))
          (setq result (romacs-agent-history--flush-answers pending omitted result)
                pending nil omitted 0)
          (let* ((uuid (plist-get event :uuid))
                 (cell (and answers (stringp uuid) (gethash uuid answers))))
            (when-let* ((notes (and selections (gethash uuid selections))))
              (dolist (note notes) (push note result))
              (remhash uuid selections))
            (push event result)
            (when cell
              (let ((take (min remaining (length (cdr cell)))))
                (setq pending (seq-take (cdr cell) take)
                      omitted (- (car cell) take)
                      remaining (- remaining take))))))
         ((eq (plist-get event :type) 'done)
          (setq result (romacs-agent-history--flush-answers pending omitted result)
                pending nil omitted 0)
          (push event result))
         (t (push event result))))
      (nreverse (romacs-agent-history--flush-answers pending omitted result)))))

(defun romacs-agent-history-close (handle)
  "Close a paged history HANDLE."
  (when (integerp handle) (romacs--harness-log-close handle)))

(cl-defun romacs-agent-history-page (harness handle &key budget below session selections)
  "The page above what is drawn of HANDLE's transcript, read by HARNESS's
history within BUDGET (`romacs-agent-history-page' by default), BELOW
when the transcript's lines below it are drawn: (EVENTS . MORE), MORE
the byte offset of the page start in its segment if anything remains."
  (let* ((page (romacs-agent-history--fill harness handle 'up (or budget romacs-agent-history-page)))
         (more (plist-get page :hole)))
    (cons (romacs-agent-history-decode-page harness (plist-get page :items) :above more :below below
                                             :session session :selections selections)
          (and more (nth 2 (plist-get page :before))))))

(cl-defun romacs-agent-history-open-logs (harness logs &key budget session selections current)
  "The last page of HARNESS's LOGS (each PATH or (PATH . END), oldest
first), read within BUDGET: (EVENTS . HANDLE), HANDLE naming the unread
rest for `romacs-agent-history-page' and `romacs-agent-history-close', nil
when read whole. Return nil for a missing log. CURRENT tags the first
event with its generation."
  (when-let* ((opened (romacs-agent-history--open harness logs nil current)))
    (if-let* ((handle (car opened)))
        (let (keep)
          (unwind-protect
              (let ((page (romacs-agent-history-page harness handle :budget budget :session session :selections selections)))
                (when (and current (car page))
                  (setf (caar page) (cl-list* :source (cdr opened) (caar page))))
                (setq keep (and (cdr page) handle))
                (cons (car page) keep))
            (unless keep (romacs-agent-history-close handle))))
      ;; The native reader returns no handle for a valid empty log.
      (list nil))))

(cl-defun romacs-agent-history-open-run (run &key budget session selections current)
  "Open a paged RUN. Return (EVENTS . HANDLE), (nil) for an empty
log, nil for a missing one, or a counted segment failure."
  (when (romacs-agent-history-paged-run-p run)
    (let ((harness (plist-get run :harness)))
      (romacs-agent-history-read-segment
       harness #'romacs-agent-history-open-logs harness (plist-get run :paths)
       :budget budget :session session :selections selections :current current))))

(defun romacs-agent-history-read-tail-page (harness files &optional budget max-fills)
  "Read one tail page up from HARNESS's FILES and close its handle.
Skip up to MAX-FILLS (default 1) empty pages while a hole remains.
Return the raw pager plist, or nil if FILES could not be opened."
  (when-let* ((handle (romacs-agent-history-log-open harness files)))
    (unwind-protect
        (let ((budget (or budget romacs-agent-history-page)))
          (cl-loop repeat (or max-fills 1)
                   for page = (romacs-agent-history--fill harness handle 'up budget)
                   while (and (plist-get page :hole) (null (plist-get page :items)))
                   finally return page))
      (romacs-agent-history-close handle))))

(cl-defun romacs-agent-history-decode-read-page (harness read &key below session selections)
  "Decode raw segment READ (pager plist, `gone', or failure) into events.
BELOW, SESSION and SELECTIONS pass to `romacs-agent-history-decode-page'."
  (cond ((or (null read) (romacs-agent-history-gap-p read))
         (car (romacs-agent-history-gap read)))
        ((and (plist-get read :hole) (null (plist-get read :items)))
         (list '(:type status :text "Gap in history: oversized record or hidden entries")))
        (t (romacs-agent-history-decode-page harness (plist-get read :items)
                                             :above (plist-get read :hole) :below below
                                             :session session :selections selections))))

(cl-defun romacs-agent-history-open-plan-tail (session plan &key budget selections local)
  "Walk segment PLAN from newest to oldest until a non-empty page is opened.
Return `(:before RUNS :run RUN :page PAGE :missing LIST :skip-import IMPORT)'.
PAGE is `(EVENTS . HANDLE)' or nil; MISSING holds skipped missing or failed
runs in chronological order; SKIP-IMPORT names a failed import when LOCAL
is non-nil."
  (let ((left (reverse plan)) run page empty missing skip-import)
    (while (and left (not page))
      (setq run (pop left))
      (let ((read (romacs-agent-history-open-run
                   run :budget budget :session session :selections selections)))
        (cond
         ((or (null read) (romacs-agent-history-failure-p read))
          (push (or read run) missing)
          (when empty (setq left nil))
          (when (and read local)
            (setq skip-import (or skip-import
                                  (romacs-agent-history-import-for
                                   session (plist-get run :harness) (car (plist-get run :paths)))))))
         ((or (car read) (cdr read)) (setq page read))
         ;; Only contiguous readable logs of one harness form a run.
         ;; A gap or a harness change ends an empty run.
         ((eq (plist-get run :harness) (plist-get (car left) :harness)) (setq empty t))
         (t (setq left nil)))))
    (list :before (nreverse left) :run run :page page :missing missing :skip-import skip-import)))

(defun romacs-agent-history-open-page (harness imported &optional budget)
  "The last page of the transcript IMPORTED names (:path, and :size, how
much of it was the harness's before Romacs went on with it), read by
HARNESS's history within BUDGET: (EVENTS . HANDLE), HANDLE naming the
rest of it, for `romacs-agent-history-page' and then
`romacs--harness-log-close', nil when it was read whole; nil when the file
is gone."
  (when-let* ((logs (romacs-agent-history--logs imported)))
    (romacs-agent-history-open-logs harness logs :budget budget :session (plist-get imported :session))))

(defun romacs-agent-history--window (harness imported)
  "The transcript IMPORTED names read whole by HARNESS's history: its last
`romacs-agent-history-view-bytes', from a prompt on.  Return (EVENTS .
CUT), CUT whether earlier turns were left out; nil when the file is gone."
  (let* ((path (plist-get imported :path))
         (end (or (plist-get imported :size) (file-attribute-size (file-attributes path)) 0))
         (beg (max 0 (- end romacs-agent-history-view-bytes))))
    (when (file-readable-p path)
      (let ((events (funcall (romacs-agent-history--get harness :events)
                             (romacs-agent-transcript-read path beg end (romacs-agent-history--get harness :keep)))))
        ;; Cut: from the first prompt on.
        (when (> beg 0)
          (while (and events (not (memq (plist-get (car events) :type) '(input arrival)))) (pop events)))
        (cons (romacs-agent-history--called events) (> beg 0))))))

(defun romacs-agent-history-events (harness imported)
  "The events of the transcript IMPORTED names (:path, and :size, how much
of it was the harness's before Romacs went on with it), read by HARNESS's
history. A :minimum requires that many bytes without clipping later
turns. Read its last `romacs-agent-history-view-bytes', from a prompt on
where HARNESS reads it whole, its page of that many bytes otherwise.
Return (EVENTS . CUT), CUT the start offset of a partial page, t for a
cut window, nil for a whole file.  Return nil when the file is gone."
  (if (romacs-agent-history-paged-p harness)
      (when-let* ((opened (romacs-agent-history--open harness (romacs-agent-history--logs imported)
                                                      nil nil (plist-get imported :minimum))))
        (if-let* ((handle (car opened)))
            (unwind-protect
                (romacs-agent-history-page harness handle
                                           :budget (list most-positive-fixnum romacs-agent-history-view-bytes
                                                         romacs-agent-history-view-bytes)
                                           :session (plist-get imported :session))
              (romacs--harness-log-close handle))
          (list nil)))
    (romacs-agent-history--window harness imported)))

(provide 'romacs-agent-history-read)
;;; romacs-agent-history-read.el ends here
