;;; romacs-agent-store.el --- Per-session queued prompts and the old SQLite store, read  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Per-session atomic JSON persistence (`DIR/queued.json') for queued user
;; drafts (with one-time lazy migration from the legacy SQLite `queued'
;; table via `romacs-agent-sqlite'), plus pure row projection helpers over
;; the keyword plists returned by `romacs-agent-index'.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-incoming)
(require 'romacs-agent-index-window)
(require 'romacs-agent-journal)
(require 'romacs-agent-record)
(require 'romacs-agent-transport)
(require 'romacs-agent-sqlite)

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

(defvaralias 'romacs-agent-store--db 'romacs-agent-sqlite--db)
(defvaralias 'romacs-agent-store--id-sets 'romacs-agent-sqlite--id-sets)
(defalias 'romacs-agent-store--file #'romacs-agent-sqlite-file)
(defalias 'romacs-agent-store--open #'romacs-agent-sqlite-open)
(defalias 'romacs-agent-store--version #'romacs-agent-sqlite-version)
(defalias 'romacs-agent-store--ids-in #'romacs-agent-sqlite-ids-in)
(defalias 'romacs-agent-store--legacy-rows #'romacs-agent-sqlite-legacy-rows)

(declare-function romacs--journal-last-seq "crates/romacs-vm/src/prims/agent_log.rs" (path &optional end))

(defun romacs-agent-store--last-seq (journal &optional end)
  "Return the seq of JOURNAL's last record before byte END, or nil.
Reads at most 64 KiB before END (default EOF)."
  (romacs--journal-last-seq journal end))

;;; Pure session row projection helpers over `SessionRow' plists

(defun romacs-agent-store-row-parent (row)
  "The id of the session that delegated the one ROW is, or nil."
  (romacs-agent-row-parent row))

(defun romacs-agent-store-row-owed-p (row)
  "Whether the session ROW is marked as owing its parent an end."
  (romacs-agent-row-owed-p row))

(defun romacs-agent-store--row-of (row)
  "The `romacs-agent' record constructed from session ROW alone, its turns
uncounted (`romacs-agent--turns-partial') when ROW says none."
  (let* ((raw (romacs-agent-row-harness row))
         (harness (intern (if (and (stringp raw) (not (string-empty-p raw))) raw "unknown")))
         (parent (romacs-agent-row-parent row))
         (effort (romacs-agent-row-effort row))
         (resume (romacs-agent-row-resume-time row))
         (turns (romacs-agent-row-turns row))
         (session
          (romacs-agent--make-of-row
           (romacs-agent-row-id row) (romacs-agent-row-dir row) harness
           (romacs-agent-row-provider row) (romacs-agent-row-model row)
           (romacs-agent-row-title row) (romacs-agent-row-cwd row)
           (romacs-agent-row-config-dir row)
           (append (and parent (list :parent parent)) (and effort (list :effort effort))
                   (and (romacs-agent-row-plan-p row) (list :plan t))
                   (and resume (list :resume-at resume)))
           (intern (or (romacs-agent-row-state row) "detached"))
           (romacs-agent-row-last-time row) (romacs-agent-row-cost row)
           (romacs-agent-row-input-seq row) (or (romacs-agent-row-done-seq row) 0)
           (romacs-agent-row-seen-seq row) (romacs-agent-row-settled-seq row)
           (and (romacs-agent-row-failed-p row) 'stored)
           (romacs-agent-row-permission-mode row)
           (romacs-agent-row-context-used row) (romacs-agent-row-context-window row)
           (romacs-agent-row-plan-offer row) (romacs-agent-row-harness-session row)
           (romacs-agent-row-created row) (romacs-agent-row-ended-at row))))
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

(defun romacs-agent-store--legacy-queued (id file)
  "Migrate legacy queued rows for session ID from `sessions.sqlite' into FILE.
Leaves the SQLite table untouched.  Acquires ownership first and
re-checks FILE under ownership so a stale snapshot never revives deleted
rows.  A session absent from `queued' (`romacs-agent-sqlite-ids-in')
skips both SQLite and the lock."
  (condition-case err
      (when (and (romacs-agent-sqlite-exists-p)
                 (when-let* ((ids (romacs-agent-sqlite-ids-in 'queued))) (gethash id ids)))
        (let ((owned (romacs-agent-store--ensure-owner)))
          (if (file-attributes file)
              (romacs-agent-store--queued-read-file id file)
            (let ((items (mapcar (lambda (row)
                                   (romacs-agent-store--item-from-object
                                    (nth 0 row) (nth 1 row) (json-parse-string (nth 2 row))))
                                 (romacs-agent-sqlite-queued-rows id))))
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
