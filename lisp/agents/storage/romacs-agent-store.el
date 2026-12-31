;;; romacs-agent-store.el --- Per-session queued prompts and the old SQLite store, read  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Per-session atomic JSON persistence (`DIR/queued.json') for queued user
;; drafts (with one-time lazy migration from the legacy SQLite `queued'
;; table), the agents' `sessions.sqlite' opened to read (an earlier build's
;; store, which nothing writes now: romacs-agent-events.el reads the
;; records it holds), plus pure row-tuple helpers over the 23-element rows
;; returned by `romacs-agent-index'.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-incoming)
(require 'romacs-agent-journal)
(require 'romacs-agent-record)
(require 'romacs-agent-transport)

(declare-function romacs--agent-owner-lock "crates/romacs-vm/src/prims/agent_log.rs" (root action))

(defun romacs-agent-store--ensure-owner ()
  "Acquire exclusive ownership of `STATE-ROOT/owner.lock' if free.
Return non-nil when held by this process."
  (romacs--agent-owner-lock (romacs-agent--state-root) 'acquire))

(defun romacs-agent-store--require-owner ()
  "Ensure this process owns `STATE-ROOT/owner.lock', or signal an error."
  (or (romacs-agent-store--ensure-owner)
      (error "Agents state root is owned by another process (owner.lock held): %s"
             (romacs-agent--state-root))))

(defun romacs-agent-store--release-owner ()
  "Release this process's exclusive lock on `STATE-ROOT/owner.lock'."
  (romacs--agent-owner-lock (romacs-agent--state-root) 'release))

(defvar romacs-agent-store--db nil
  "The store opened to read, as (IDENTITY . DB), or nil: IDENTITY the
file it is (`romacs-agent-store--identity').")

(defun romacs-agent-store--file ()
  "Path to the shared SQLite file under the agents' state root."
  (expand-file-name "sessions.sqlite" (romacs-agent--state-root)))

(defun romacs-agent-store--identity (file)
  "FILE as the file it is now: the path it resolves to, and that file's
device and inode, or nil when it is not there.  A file put in its place
under the same name, or behind the same link, is another."
  (let ((true (file-truename file)))
    (when-let* ((attributes (file-attributes true)))
      (list true (file-attribute-device-number attributes) (file-attribute-inode-number attributes)))))

(defun romacs-agent-store--open ()
  "The store of the current state root, opened to read, or nil when there
is none or this build has no SQLite; `romacs-agent-store-unread' when it
is there but cannot be opened: whose records it holds is not known.
Nothing makes or writes it now.  One opened is kept while it is the same
file (`romacs-agent-store--identity'): a file replaced or gone is let go."
  (let* ((file (romacs-agent-store--file))
         (identity (romacs-agent-store--identity file)))
    (if (and identity (equal (car romacs-agent-store--db) identity)) (cdr romacs-agent-store--db)
      (when (cdr romacs-agent-store--db) (ignore-errors (sqlite-close (cdr romacs-agent-store--db))))
      (setq romacs-agent-store--db nil)
      (when (and (fboundp 'sqlite-available-p) (sqlite-available-p) identity)
        (condition-case err
            (let ((db (or (sqlite-open file t) (error "Cannot open it"))))
              (sqlite-pragma db "busy_timeout = 200")
              (setq romacs-agent-store--db (cons identity db))
              db)
          (error (signal 'romacs-agent-store-unread (list file (error-message-string err)))))))))

(defun romacs-agent-store--version ()
  "What tells the store's files as they are now, or nil when there is
none: the path it resolves to, its device and inode, and its and its
write-ahead log's size and time of change.  Nothing writes it now; a
test's writer changes it."
  (let ((file (file-truename (romacs-agent-store--file))))
    (when-let* ((main (file-attributes file)))
      (list file (file-attribute-device-number main) (file-attribute-inode-number main)
            (file-attribute-size main) (file-attribute-modification-time main)
            (when-let* ((wal (file-attributes (concat file "-wal"))))
              (cons (file-attribute-size wal) (file-attribute-modification-time wal)))))))

(defvar romacs-agent-store--id-sets nil
  "The sessions each old table of the store has, read once for each
version of it (`romacs-agent-store--version'): an alist of TABLE to
\(VERSION . SET), SET a table of ids, or nil when it has no TABLE.")

(defun romacs-agent-store--ids-in (table)
  "The sessions the store's TABLE (a symbol: `imported', `queued') has
rows of, as a table of ids, read in one query for each version of its
files; nil with no store, no SQLite or no TABLE in it.  Signals
`romacs-agent-store-unread' when it is there but cannot be read."
  (when-let* ((version (romacs-agent-store--version))
              ((and (fboundp 'sqlite-available-p) (sqlite-available-p))))
    (let ((kept (alist-get table romacs-agent-store--id-sets)))
      (if (equal (car kept) version) (cdr kept)
        (let ((set (romacs-agent-store--read-ids table)))
          (setf (alist-get table romacs-agent-store--id-sets) (cons version set))
          set)))))

(defun romacs-agent-store--read-ids (table)
  "The sessions the store's TABLE has rows of, as a table, or nil when it
has no TABLE; `romacs-agent-store-unread' when it cannot be read."
  (condition-case err
      (let ((db (or (romacs-agent-store--open) (error "Cannot open it"))))
        (when (sqlite-select db "select 1 from sqlite_master where type = 'table' and name = ?" (list (symbol-name table)))
          (let ((set (make-hash-table :test #'equal)))
            (dolist (row (sqlite-select db (format "select distinct session from %s" table)))
              (puthash (car row) t set))
            set)))
    (romacs-agent-store-unread (signal (car err) (cdr err)))
    (error (signal 'romacs-agent-store-unread (list (romacs-agent-store--file) (error-message-string err))))))

(defun romacs-agent-store--last-seq (journal &optional end)
  "The seq of JOURNAL's last record, or of its last before byte END, read
from the bytes before alone, or nil."
  (let ((size (or end (file-attribute-size (file-attributes journal)))))
    (when (and size (> size 0))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally journal nil (max 0 (- size 65536)) size)
        (goto-char (point-max))
        ;; A record's line ends with its seq and time, or starts with its
        ;; seq: whichever the last line does.
        (and (re-search-backward "\"seq\":\\([0-9]+\\),\"t\":[-+.0-9eE]+}$\\|^{\"seq\":\\([0-9]+\\)," nil t)
             (string-to-number (or (match-string 1) (match-string 2))))))))

;;; Pure session row projection helpers: 23 columns, then its config
;;; directory, its harness's own conversation id, its import's path,
;; whether it owes its parent an end and its turns

(defun romacs-agent-store-row-parent (row)
  "The id of the session that delegated the one ROW is, or nil."
  (nth 7 row))

(defun romacs-agent-store-row-owed-p (row)
  "Whether the session ROW is marked as owing its parent an end."
  (eql (nth 26 row) 1))

(defun romacs-agent-store--row-of (row)
  "The `romacs-agent' record constructed from session ROW alone, its turns
uncounted (`romacs-agent--turns-partial') when ROW says none."
  (pcase-let* ((`(,id ,dir ,harness ,provider ,model ,title ,cwd ,parent ,state ,last ,cost ,input ,done ,seen ,settled
                  ,effort ,plan ,mode ,used ,window ,resume ,failed ,offer ,config-dir ,native ,_ ,_ ,turns ,created ,ended)
                row)
               (harness (intern (if (and (stringp harness) (not (string-empty-p harness))) harness "unknown")))
               (session
                (romacs-agent--make-of-row
                 id dir harness provider model title cwd config-dir
                 (append (and parent (list :parent parent)) (and effort (list :effort effort))
                         (and (eql plan 1) (list :plan t)) (and resume (list :resume-at resume)))
                 (intern (or state "detached")) last cost input (or done 0) seen settled (and (eql failed 1) 'stored) mode used window
                 offer native created ended)))
    (when (eq (romacs-agent-state session) 'cancelled)
      (setf (romacs-agent-state session) 'ended (romacs-agent-cancelled session) t))
    (if turns (setf (romacs-agent-turns session) turns)
      (puthash session 0 romacs-agent--turns-partial))
    session))

;;; Messages waiting in a session's queue (romacs#287)

(defun romacs-agent--encodable-p (item)
  "Whether ITEM is text JSON carries: its text, images and messages as
its line and its record hold them.  One that is not (a raw byte, as a
Lisp caller's string can hold) goes to no harness and no store."
  (ignore-errors
    (json-serialize (vconcat (list (romacs-agent-item-text item)) (romacs-agent-item-images item)
                             (mapcar #'romacs-agent--message-json (romacs-agent-item-messages item))))
    t))

(defun romacs-agent-store--queued-file (id)
  "Path to session ID's kept queued messages file (`DIR/queued.json')."
  (expand-file-name "queued.json" (expand-file-name id (romacs-agent--state-root))))

(defun romacs-agent-item-notice (item)
  "The report marked on all of ITEM, never a user's draft."
  (unless (or (romacs-agent-item-user item) (romacs-agent-item-messages item))
    (let ((text (romacs-agent-item-text item)))
      (if-let* ((own (romacs-agent-item-own item)))
          (list :from "Romacs" :text text
                :state (pcase own
                         ("renew-note" "handoff note")
                         ("switch-report" "reports after interruption")
                         ("limit-continue" "continues after the usage limit")
                         ("fallback-continue" "continues on another model")
                         (_ "continues after renewal")))
        (unless (next-single-property-change 0 'romacs-agent-notice text)
          (get-text-property 0 'romacs-agent-notice text))))))

(defun romacs-agent-store--item-object (item)
  "Encode queued ITEM as a JSON-serializable hash table."
  (romacs-mcp--object "id" (romacs-agent-item-id item)
                      "position" (romacs-agent-item-position item)
                      "text" (romacs-agent-item-text item)
                      "images" (vconcat (romacs-agent-item-images item))
                      "skills" (vconcat (romacs-agent-item-skills item))
                      "messages" (vconcat (mapcar #'romacs-agent-store--message-object (romacs-agent-item-messages item)))
                      "own" (or (romacs-agent-item-own item) :null)
                      "user" (if (romacs-agent-item-user item) t :false)
                      "notice" (or (romacs-agent-item-notice item) :null)
                      "sending" (if (memq (romacs-agent-item-held item) '(sending written)) t :false)
                      ;; An interrupt's: still first, and alone, after a restart.
                      "front" (if (romacs-agent-item-front item) t :false)))

(defun romacs-agent-store--message-object (message)
  "Encode MESSAGE with its queue-only delivery preference."
  (let ((object (romacs-agent--message-json message)))
    (when (plist-get message :explicit-queue) (puthash "explicitQueue" t object))
    object))

(defun romacs-agent-store--queued-message (kept)
  "Restore KEPT with nil text when the queued item supplies it."
  (let ((message (romacs-agent--message-of kept (romacs-agent--driver-sender-fields))))
    (when (eq (gethash "explicitQueue" kept) t)
      (setq message (plist-put message :explicit-queue t)))
    (if (equal (plist-get message :text) "")
        (plist-put message :text nil)
      message)))

(defun romacs-agent-store--queued-skills (object)
  "Read optional [CONTEXT NAME...] from a queued OBJECT."
  (let ((skills (gethash "skills" object [])))
    (unless (and (vectorp skills)
                 (or (zerop (length skills))
                     (and (vectorp (aref skills 0)) (= 4 (length (aref skills 0)))
                          (seq-every-p #'stringp (aref skills 0))
                          (seq-every-p #'stringp (seq-drop skills 1)))))
      (error "queued.json entry has invalid skills field"))
    (append skills nil)))

(defun romacs-agent-store--item-from-object (id position object)
  "Decode a queued item from ID, POSITION, and parsed JSON OBJECT strictly."
  (let ((text (gethash "text" object)) (notice (gethash "notice" object))
        (user (gethash "user" object))
        (own (gethash "own" object))
        (images (gethash "images" object))
        (messages (gethash "messages" object))
        (sending (gethash "sending" object :false))
        (front (gethash "front" object)))
    (unless (and (stringp id) (not (string-empty-p id)))
      (error "queued.json entry missing string id"))
    (unless (numberp position)
      (error "queued.json entry missing numeric position"))
    (unless (stringp text)
      (error "queued.json entry missing string text"))
    (unless (memq user '(t :false))
      (error "queued.json entry missing boolean user owner"))
    (unless (or (null own) (eq own :null) (stringp own))
      (error "queued.json entry has invalid own field"))
    (unless (or (null images) (vectorp images))
      (error "queued.json entry has invalid images field"))
    (unless (or (null messages) (vectorp messages))
      (error "queued.json entry has invalid messages field"))
    (unless (memq sending '(t :false))
      (error "queued.json entry has invalid sending field"))
    (unless (memq front '(nil t :false))
      (error "queued.json entry has invalid front field"))
    (when-let* (((eq user :false))
                (mark (if notice (and (hash-table-p notice) notice)
                        (romacs-agent--without (romacs-agent--notice-of text) '(:full)))))
      (put-text-property 0 (length text) 'romacs-agent-notice mark text))
    (romacs-agent-item text
                       :images (append images nil) :skills (romacs-agent-store--queued-skills object)
                       :messages (mapcar #'romacs-agent-store--queued-message messages)
                       :kind 'next :own (romacs-agent--value own)
                       :user (eq user t) :front (eq front t)
                       :held (and (eq sending t) 'sending)
                       :id id :position position :kept t)))

(defun romacs-agent-store--queued-write-file (file items)
  "Atomically write ITEMS sorted by position to FILE (`DIR/queued.json')."
  (let ((sorted (sort (copy-sequence items)
                      (lambda (a b) (< (or (romacs-agent-item-position a) 0)
                                       (or (romacs-agent-item-position b) 0))))))
    (make-directory (file-name-directory file) t)
    (romacs-agent--write-json file (vconcat (mapcar #'romacs-agent-store--item-object sorted)))))

(defun romacs-agent-store--queued-read-file (id file)
  "Read and decode session ID's queued items from FILE.
Signals `romacs-agent-store-unread' if FILE cannot be read or parsed."
  (condition-case err
      (let ((raw (with-temp-buffer
                   (let ((coding-system-for-read 'utf-8)) (insert-file-contents file))
                   (json-parse-buffer :object-type 'hash-table :null-object :null :false-object :false))))
        (unless (vectorp raw)
          (error "queued.json is not a JSON array"))
        (let ((items (mapcar (lambda (obj)
                               (unless (hash-table-p obj) (error "queued.json entry is not an object"))
                               (romacs-agent-store--item-from-object
                                (gethash "id" obj) (gethash "position" obj) obj))
                             raw)))
          (sort items (lambda (a b) (< (or (romacs-agent-item-position a) 0)
                                       (or (romacs-agent-item-position b) 0))))))
    (error (signal 'romacs-agent-store-unread (list id (error-message-string err))))))

(defun romacs-agent-store--legacy-rows (table sql &optional args)
  "Query legacy SQLite TABLE with SQL and ARGS if `sessions.sqlite' has it.
Signals when it is there but cannot be read: what it holds is not taken
for nothing."
  (when (and (file-attributes (romacs-agent-store--file)) (fboundp 'sqlite-available-p) (sqlite-available-p))
    (let ((db (or (romacs-agent-store--open) (error "Cannot open legacy store %s" (romacs-agent-store--file)))))
      (when (sqlite-select db "select 1 from sqlite_master where type = 'table' and name = ?" (list table))
        (sqlite-select db sql args)))))

(defun romacs-agent-store--legacy-queued (id file)
  "Migrate legacy queued rows for session ID from `sessions.sqlite' into FILE
once, leaving the SQLite table untouched.  Acquires ownership first and
re-checks FILE under ownership so a stale snapshot never revives deleted rows.
A session the table has no rows of (`romacs-agent-store--ids-in') has
none to migrate: nothing more is asked, of SQLite or the lock."
  (condition-case err
      (when (and (file-attributes (romacs-agent-store--file))
                 (when-let* ((ids (romacs-agent-store--ids-in 'queued))) (gethash id ids)))
        (let ((owned (romacs-agent-store--ensure-owner)))
          (if (file-attributes file)
              (romacs-agent-store--queued-read-file id file)
            (let ((items (mapcar (lambda (row)
                                   (romacs-agent-store--item-from-object
                                    (nth 0 row) (nth 1 row) (json-parse-string (nth 2 row))))
                                 (romacs-agent-store--legacy-rows
                                  "queued" "select id, position, item from queued where session = ? order by position"
                                  (list id)))))
              (if (and items owned)
                  (romacs-agent-store--queued-migrate id file items)
                items)))))
    (error (signal 'romacs-agent-store-unread (list id (error-message-string err))))))

(defun romacs-agent-store--queued-migrate (id file items)
  "Write legacy ITEMS of session ID to FILE unless another turn has made it
meanwhile; return what FILE then holds."
  (make-directory (file-name-directory file) t)
  (if (file-exists-p file)
      (romacs-agent-store--queued-read-file id file)
    (romacs-agent-store--queued-write-file file items)
    items))

(defun romacs-agent-store-queued (id)
  "The messages kept waiting for the session ID names, in order; none when
there are none.  Reads `DIR/queued.json'; when absent, migrates any legacy
rows from `sessions.sqlite' once.  Signals `romacs-agent-store-unread' on error."
  (let* ((file (romacs-agent-store--queued-file id))
         (exists (condition-case err (and (file-attributes file) t)
                   (error (signal 'romacs-agent-store-unread (list id (error-message-string err)))))))
    (if exists
        (romacs-agent-store--queued-read-file id file)
      (romacs-agent-store--legacy-queued id file))))

(defun romacs-agent-store--queued-change (id file fn &optional committed)
  "Write what FN makes of session ID's queued items in FILE.
No other turn runs between the read and the write, so each change
starts from the last one: what FN decides is so as it is written.
COMMITTED, when given, is called at once after, before any quit."
  (make-directory (file-name-directory file) t)
  (let ((inhibit-quit t))
    (romacs-agent-store--queued-write-file
     file (funcall fn (and (file-exists-p file) (romacs-agent-store--queued-read-file id file))))
    (when committed (funcall committed))))

(defun romacs-agent-store--queued-mutate (id fn &optional done skip-when-missing committed)
  "Acquire `STATE-ROOT/owner.lock', load session ID's queued items under it,
transform via FN, and write atomically.  When SKIP-WHEN-MISSING is non-nil
and there is no queue yet, return `(ok t)' without creating one.
COMMITTED is as for `romacs-agent-store--queued-change'.
Calls DONE with `(ok t)' or `(error ERR)'."
  (let ((answer
         (if (and skip-when-missing (not (file-directory-p (romacs-agent--state-root))))
             '(ok t)
           (condition-case err
               (progn
                 (romacs-agent-store--require-owner)
                 (let ((file (romacs-agent-store--queued-file id)))
                   ;; With no FILE, the read migrates legacy rows into it.
                   (when (or (file-exists-p file) (romacs-agent-store-queued id) (not skip-when-missing))
                     (romacs-agent-store--queued-change id file fn committed))
                   '(ok t)))
             (error (list 'error err))))))
    (when done (funcall done answer))
    answer))

(defun romacs-agent-store-queued-put (id item &optional done wanted)
  "Keep ITEM, waiting in the queue of the session ID names, in `DIR/queued.json'.
WANTED, when given, is asked as the row is written: nil leaves the rows alone.
ITEM is `kept' as soon as they are written."
  (romacs-agent-store--queued-mutate
   id
   (lambda (items)
     (if (and wanted (not (funcall wanted))) items
       (let ((item-id (romacs-agent-item-id item)))
         (append (cl-remove-if (lambda (row) (equal (romacs-agent-item-id row) item-id)) items)
                 (list item)))))
   done nil
   (lambda () (when (or (null wanted) (funcall wanted)) (setf (romacs-agent-item-kept item) t)))))

(defun romacs-agent-store--replace-queued (rows items)
  "Replace ITEMS in ROWS, signaling if a saved ID is missing.
For equal positions the last edit comes first, as in a single edit."
  (let ((wanted (make-hash-table :test #'equal)) (next nil))
    (dolist (item (reverse items))
      (let ((id (romacs-agent-item-id item)))
        (unless (gethash id wanted)
          (puthash id t wanted)
          (push item next))))
    (dolist (row rows)
      (let ((id (romacs-agent-item-id row)))
        (if (gethash id wanted) (remhash id wanted) (push row next))))
    (maphash (lambda (id _) (error "Missing queued message %s" id)) wanted)
    (nreverse next)))

(defun romacs-agent-store-queued-update (id &rest items)
  "Replace the kept rows among ITEMS for session ID in one write.
Signal a user error if any kept row is missing or cannot be saved."
  (when-let* ((kept (cl-remove-if-not #'romacs-agent-item-kept items)))
    (let ((answer (romacs-agent-store--queued-mutate
                   id (lambda (rows) (romacs-agent-store--replace-queued rows kept)))))
      (when (eq (car answer) 'error)
        (user-error "Message still queued unchanged: %s" (error-message-string (cadr answer)))))))

(defun romacs-agent-store-queued-amend (id items change undo)
  "Make CHANGE to ITEMS waiting in session ID's queue, saved with it if kept.
CHANGE is called as the rows are written, so it finds and leaves the
items as they then are.  It returns those it changed.  UNDO puts them
back if that cannot be saved, and a user error says so."
  (if (cl-notany #'romacs-agent-item-kept items) (funcall change)
    (let ((answer (romacs-agent-store--queued-mutate
                   id (lambda (rows)
                        (romacs-agent-store--replace-queued
                         rows (cl-remove-if-not #'romacs-agent-item-kept (funcall change)))))))
      (when (eq (car answer) 'error)
        (funcall undo)
        (user-error "Message still queued unchanged: %s" (error-message-string (cadr answer)))))))

(defun romacs-agent-store-queued-delivery (id items)
  "Update delivery marks for ITEMS still saved for session ID.
Read their live state as the rows are written: another attachment
may already have written the item or retired its row on an echo."
  (let ((changes (make-hash-table :test #'equal)))
    (dolist (item items)
      (when (romacs-agent-item-kept item) (puthash (romacs-agent-item-id item) item changes)))
    (when (> (hash-table-count changes) 0)
      (romacs-agent-store--queued-mutate
       id
       (lambda (rows)
         (dolist (row rows rows)
           (when-let* ((item (gethash (romacs-agent-item-id row) changes)))
             (setf (romacs-agent-item-held row)
                   (and (memq (romacs-agent-item-held item) '(sending written)) 'sending)))))
       (lambda (answer) (when (eq (car answer) 'error) (signal (caadr answer) (cdadr answer))))))))

(defun romacs-agent-store--queued-places (id places &optional sent)
  "Move PLACES and remove SENT from session ID in one atomic write.
PLACES pairs kept message IDs with positions.  SENT lists delivered
IDs.  Leave unrelated rows alone."
  (let ((changes (make-hash-table :test #'equal)))
    (dolist (place places) (puthash (car place) (cdr place) changes))
    (dolist (key sent) (puthash key 'sent changes))
    (romacs-agent-store--queued-mutate
     id
     (lambda (rows)
       (cl-loop for row in rows
                for change = (gethash (romacs-agent-item-id row) changes)
                when (numberp change) do (setf (romacs-agent-item-position row) change)
                unless (eq change 'sent) collect row))
     nil t)))

(defun romacs-agent-store-queued-reorder (id items &optional sent)
  "Persist the new positions of ITEMS kept for session ID and drop SENT IDs."
  (let ((places (cl-loop for item in items when (romacs-agent-item-kept item)
                         collect (cons (romacs-agent-item-id item) (romacs-agent-item-position item)))))
    (when (or places sent)
      (romacs-agent-store--queued-places id places sent))))

(defvar romacs-agent-store--saving nil
  "Items being kept for the first time (`romacs-agent--keep-item'), each
\(ITEM . SESSION-ID), SESSION-ID nil once the row is no longer wanted: a
save can wait while its item is sent or dropped, its row not there yet.")

(defun romacs-agent-store--queued-remove (id gone &optional done)
  "Remove session ID's rows whose message IDs satisfy GONE.
Their saves under way are cancelled with it, not before: one that ends
first is removed, and one whose removal fails goes on.  DONE is as for
`romacs-agent-store--queued-mutate'."
  (cl-flet ((saves () (cl-remove-if-not (lambda (save) (and (equal (cdr save) id)
                                                            (funcall gone (romacs-agent-item-id (car save)))))
                                        romacs-agent-store--saving)))
    (romacs-agent-store--queued-mutate
     id (lambda (rows) (cl-remove-if (lambda (row) (funcall gone (romacs-agent-item-id row))) rows))
     done (null (saves)) (lambda () (dolist (save (saves)) (setcdr save nil))))))

(defun romacs-agent-store-queued-delete (id item-ids &optional done)
  "Remove ITEM-IDS, one message ID or a list of them, from session ID.
Call DONE with the result of the single write."
  (let ((gone (ensure-list item-ids)))
    (romacs-agent-store--queued-remove id (lambda (key) (member key gone)) done)))

(defun romacs-agent-store-queued-clear (id)
  "Let go of every message kept for session ID in `DIR/queued.json'."
  (romacs-agent-store--queued-remove id #'always))

;; What waits in a queue is kept across a restart (romacs#287): the user's
;; prompts and every other item that is all data.  One with a function
;; (a tool's delivery, a send's check) has its own keeping, or none
;; worth having after a restart.

(defun romacs-agent--keepable-p (item)
  "Whether ITEM is all data, so kept across a restart: not a hold's own
prompt either, written at once or not at all."
  (not (or (romacs-agent-item-delivered item) (romacs-agent-item-valid item) (romacs-agent-item-token item))))

(defun romacs-agent--keep-item (session item &optional done)
  "Keep ITEM, waiting in SESSION's queue, across a restart in `DIR/queued.json'
when the agents' state root exists.  Marks the session (`romacs-agent-mark')
and sets ITEM kept only once the durable write succeeds.  DONE, when given,
receives `(ok VALUE)' or `(error ERR)', or `(ok nil)' when nothing is written;
returns that same answer."
  (if (or (not (romacs-agent--keepable-p item)) (romacs-agent-item-kept item))
      (progn (when done (funcall done '(ok nil))) '(ok nil))
    (setf (romacs-agent-item-id item) (or (romacs-agent-item-id item) (romacs-agent--uuid)))
    (let* ((id (romacs-agent-id session)) (save (cons item id)) (result '(ok nil)))
      (push save romacs-agent-store--saving)
      (unwind-protect
          (if (not (and (file-directory-p (romacs-agent--state-root)) (romacs-agent--encodable-p item)))
              (when done (funcall done result))
            (romacs-agent-store-queued-put
             id item
             (lambda (answer)
               (setq result answer)
               (when (and (cdr save) (eq (car answer) 'ok))
                 (romacs-agent-mark id 'queued t))
               (when done (funcall done answer)))
             (lambda () (cdr save))))
        (setq romacs-agent-store--saving (delq save romacs-agent-store--saving)))
      result)))

(defun romacs-agent--unkeep-items (session items)
  "Remove ITEMS from SESSION's saved queue in one write.
Clear their kept flags only on success, before any quit.  Leave the mark
while any message remains on disk, including those of uncertain delivery."
  (let* ((inhibit-quit t) (id (romacs-agent-id session))
         (ids (cl-loop for item in items for key = (romacs-agent-item-id item)
                       when (and key (or (romacs-agent-item-kept item)
                                         (and (romacs-agent--keepable-p item)
                                              (file-directory-p (romacs-agent--state-root)))))
                       collect key)))
    (if (null ids) '(ok nil)
      (romacs-agent-store-queued-delete
       id ids
       (lambda (answer)
         (when (eq (car answer) 'ok)
           (dolist (item items) (setf (romacs-agent-item-kept item) nil))
           (unless (or (cl-some #'romacs-agent-item-kept (romacs-agent-queue session))
                       (condition-case nil (romacs-agent-store-queued id)
                         (romacs-agent-store-unread t)))
             (romacs-agent-mark id 'queued nil))))))))

(provide 'romacs-agent-store)
;;; romacs-agent-store.el ends here
