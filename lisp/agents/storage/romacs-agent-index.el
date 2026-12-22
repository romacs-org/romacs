;;; romacs-agent-index.el --- Disk-backed session summary rows -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The recorded sessions' rows, from the VM's index of the store
;; (crates/romacs-vm/src/agent_log/rows/index.rs).  It is read whole once,
;; on a worker, and kept current with what any process writes: a question
;; costs what it answers, not what was ever recorded.  Before that a
;; question waits for it, and signals `romacs-agent-store-unread' where
;; its turn cannot wait; one session's row is always answered.
;; A listing leaves out the sessions loaded as it answers, and its caller
;; reads those after it: another turn may load one while it waits.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-ends)
(require 'romacs-agent-journal)
(require 'romacs-agent-status)
(require 'romacs-agent-store)

(declare-function romacs--agent-rows-window "crates/romacs-vm/src/prims/agent_log.rs"
                  (root beside limit &optional group now words))
(declare-function romacs--agent-rows-compare "crates/romacs-vm/src/prims/agent_log.rs" (root &optional wait))
(declare-function romacs--agent-rows-all "crates/romacs-vm/src/prims/agent_log.rs"
                  (root parent loaded &optional limit now))
(declare-function romacs--agent-rows-outline "crates/romacs-vm/src/prims/agent_log.rs" (root &optional now))
(declare-function romacs--agent-rows-directories "crates/romacs-vm/src/prims/agent_log.rs" (root &optional now))
(declare-function romacs--agent-rows-named "crates/romacs-vm/src/prims/agent_log.rs"
                  (root kind name &optional now))
(declare-function romacs--agent-rows-one "crates/romacs-vm/src/prims/agent_log.rs" (root id))
(declare-function romacs--agent-rows-ids "crates/romacs-vm/src/prims/agent_log.rs"
                  (root prefix &optional unrecorded))
(declare-function romacs--agent-rows-place "crates/romacs-vm/src/prims/agent_log.rs" (root))
(declare-function romacs--agent-rows-since "crates/romacs-vm/src/prims/agent_log.rs" (root place))
(declare-function romacs--agent-rows-requested "crates/romacs-vm/src/prims/agent_log.rs"
                  (root parent request loaded))

(defun romacs-agent-index--read (answer)
  "ANSWER of the index, or `romacs-agent-store-unread' signaled for t: the
store is not read yet and this turn cannot wait for it."
  (if (not (eq answer t)) answer
    (signal 'romacs-agent-store-unread
            (list (romacs-agent--state-root)
                  "the sessions are still being read and a prompt or nested call cannot wait; use a full id or try again"))))

(defun romacs-agent-index-one (id)
  "Session ID's row (`romacs-agent-store--row-of'), or nil.  It never waits."
  (romacs--agent-rows-one (romacs-agent--state-root) id))

(defun romacs-agent-index-session (id)
  "The `romacs-agent' record for unloaded session ID, or nil."
  (when-let* ((row (romacs-agent-index-one id)))
    (romacs-agent-store--row-of row)))

(defvar romacs-agent-index-held nil
  "Bound non-nil, a window, a listing and a name are answered as the store
was last read, never waiting; before the first read, they are unread.")

(defun romacs-agent-index--now ()
  "NOW of the index's questions, by `romacs-agent-index-held'."
  (and romacs-agent-index-held 'held))

(defun romacs-agent-index-window (limit &optional group words)
  "The first LIMIT unloaded sessions of GROUP, every one for nil, as (:rows
ROWS :more MORE :total N :stale STALE), ROWS newest first.  GROUP is nil
for the roots not settled, the most urgent first, or for the newest of
others `settled', `roots', settled or not, `delegated', `active', those at
work or asking, or `all'.  Of roots, ROWS has those waiting on the user or
on a worker (`romacs-agent-ui--unloaded-waiting') and the sessions above
them besides.  WORDS are a filter's, each to be matched
\(`romacs-agent-board-filter'), or a list of the one directory whose
sessions are asked for; the settled, and those WORDS choose, come
with what is open under them.  MORE is how many were left out and N how
many GROUP has, whatever the WORDS.  STALE, when held
\(`romacs-agent-index-held'), is `reading' while the store is read again
and `comparing' while its files are (`romacs-agent-index-compare')."
  (romacs-agent-index--read
   (romacs--agent-rows-window (romacs-agent--state-root) (cons romacs-agent--sessions romacs-agent-ui--unloaded-waiting)
                              limit group (romacs-agent-index--now) words)))

(defun romacs-agent-index-compare (&optional wait)
  "Have the store's files compared with what was read of them, on a worker,
where the system cannot say what changed.  With WAIT, wait instead until
no such look, nor the first read, is under way."
  (romacs-agent-index--read (romacs--agent-rows-compare (romacs-agent--state-root) wait)))

(defun romacs-agent-index-unloaded (&optional parent limit)
  "Every unloaded session's row, or PARENT's children's, newest first; with
LIMIT, no more than that many."
  (romacs-agent-index--read
   (romacs--agent-rows-all (romacs-agent--state-root) parent romacs-agent--sessions limit (romacs-agent-index--now))))

(defun romacs-agent-index-outline ()
  "Every recorded session, loaded or not, as (ID . PARENT), newest first:
what a view of them all starts from, before their rows."
  (romacs-agent-index--read (romacs--agent-rows-outline (romacs-agent--state-root) (romacs-agent-index--now))))

(defun romacs-agent-index-directories ()
  "Each directory recorded sessions worked in, as (CWD . LAST-TIME)."
  (romacs-agent-index--read (romacs--agent-rows-directories (romacs-agent--state-root) (romacs-agent-index--now))))

(defun romacs-agent-index-unloaded-sessions (&optional parent)
  "The `romacs-agent' records of `romacs-agent-index-unloaded' for PARENT."
  (mapcar #'romacs-agent-store--row-of (romacs-agent-index-unloaded parent)))

(defun romacs-agent-index-under (id)
  "The recorded children of session ID and of every session under it, as a
table from each parent's id to its unloaded children's, newest first, all
as of one moment: what waits for the store waits before any is read."
  (let ((children nil))
    (while (progn (romacs-agent-index-window 0)
                  (not (setq children (romacs-agent-index--under-now id)))))
    children))

(defun romacs-agent-index--under-now (id)
  "`romacs-agent-index-under' for ID, or nil when that would wait."
  (let ((children (make-hash-table :test #'equal)) (todo (list id)) (root (romacs-agent--state-root)))
    (while todo
      (let ((id (pop todo)))
        (when (eq (gethash id children t) t)
          (let ((rows (romacs--agent-rows-all root id romacs-agent--sessions nil t)))
            (if (eq rows t) (setq todo nil children nil)
              (let ((stored (puthash id (mapcar #'car rows) children)))
                (setq todo (append (mapcar #'romacs-agent-id (gethash id romacs-agent--children)) stored todo))))))))
    children))

(defun romacs-agent-index-named (kind name)
  "The ids of the recorded sessions of that very NAME, loaded or not: by
KIND their `title', their harness's id of the `conversation', or the
transcript they were an `import' of."
  (romacs-agent-index--read (romacs--agent-rows-named (romacs-agent--state-root) kind name (romacs-agent-index--now))))

(defun romacs-agent-index-ids ()
  "Hash table of all recorded session ids."
  (let* ((ids (romacs-agent-index-prefixed-ids nil))
         (table (make-hash-table :test #'equal :size (length ids))))
    (dolist (id ids) (puthash id t table))
    table))

(defun romacs-agent-index-listed-p (dir)
  "Whether session directory DIR has a readable `manifest.json'."
  (file-readable-p (expand-file-name "manifest.json" dir)))

(defun romacs-agent-index-prefixed-ids (prefix &optional unrecorded)
  "Recorded session ids beginning with PREFIX, a string or a list of them.
With UNRECORDED, those whose manifest is not written yet too.  A turn that
cannot wait for the store to be read gets a prefix's sessions still; only
for every session, or with UNRECORDED, is it unread there."
  (romacs-agent-index--read (romacs--agent-rows-ids (romacs-agent--state-root) prefix unrecorded)))

(defun romacs-agent-index-now ()
  "The place after every change so far (`romacs-agent-index-since').  It
never waits, and has the store read."
  (romacs--agent-rows-place (romacs-agent--state-root)))

(defun romacs-agent-index-since (place)
  "(IDS . NEXT-PLACE): the sessions written, made or removed after PLACE."
  (romacs-agent-index--read (romacs--agent-rows-since (romacs-agent--state-root) place)))

(defun romacs-agent-index-requested (parent request)
  "Id of the newest unloaded session matching PARENT and REQUEST, or nil."
  (romacs-agent-index--read
   (romacs--agent-rows-requested (romacs-agent--state-root) parent request romacs-agent--sessions)))

(defun romacs-agent--quiet-session (dir)
  "A session record for DIR, to ask its records about: no state read."
  (romacs-agent--make :id (file-name-nondirectory dir) :dir dir))

(defun romacs-agent-index--pending-end-p (dir manifest status)
  "Whether DIR's host STATUS shows a turn its parent in MANIFEST may still need.
A child can finish while disconnected, before the editor marks its end owed."
  (let* ((done (gethash "doneSeq" status))
         (options (and manifest (gethash "options" manifest)))
         (parent (and (hash-table-p options) (gethash "parent" options))))
    (and (stringp parent) (integerp done) (> done 0)
         (romacs-agent-tools--reply-wakes-p (gethash "wake" options))
         (not (romacs-agent--cancelled-on-disk-p dir))
         (romacs-agent--takes-ends-p parent)
         (romacs-agent--unacknowledged-p (romacs-agent--quiet-session dir) done))))

(defun romacs-agent-index-quiet-p (dir)
  "Whether DIR's session is idle with no outstanding task result."
  (let ((status (romacs-agent--dir-status dir))
        (manifest (romacs-agent--read-json (expand-file-name "manifest.json" dir))))
    (cond
     ((and status (or (romacs-agent--status-active-p status)
                      (romacs-agent--value (gethash "failed" status))))
      nil)
     ((and status (equal (gethash "state" status) "idle"))
      (cond ((eql (and manifest (gethash "settledSeq" manifest)) romacs-agent--inactive-settlement)
             'settled)
            ((romacs-agent-index--pending-end-p dir manifest status) nil)
            (t (or (gethash "seq" status) 0))))
     (status nil)
     ((eql (and manifest (gethash "settledSeq" manifest)) romacs-agent--inactive-settlement)
      'settled))))

(defvar romacs-agent-listed-p #'romacs-agent-index-listed-p
  "When non-nil, a function of a session's directory saying whether a
listing has it (romacs-agent-store): such a session with no kept state
and no supervisor running is left unloaded, its journal unread, until it
is asked for (`romacs-agent-get').")

(defvar romacs-agent-listed-ids #'romacs-agent-index-ids
  "When non-nil, a function of no arguments: the ids of the sessions a
listing has (`romacs-agent-listed-p'), as a table, in one asking.")

(defvar romacs-agent-prefixed-ids #'romacs-agent-index-prefixed-ids
  "When non-nil, a function of ids' short forms (`romacs-agent--short'), a
list, and whether to include sessions with no row yet: the ids that begin
with one of them.  Its answer may wait.")

(defvar romacs-agent-rows-since #'romacs-agent-index-since
  "When non-nil, a function of a place in the listing (nil for its end now):
\(IDS . PLACE), the ids of the sessions whose rows were written after the
place, and the place after them; nil when there is no listing to ask.")

(defvar romacs-agent-rows-place #'romacs-agent-index-now
  "Zero-arg function returning the listing's current place without scanning.")

(defvar romacs-agent-quiet-p #'romacs-agent-index-quiet-p
  "Called with a session's directory: when its row says it wants nothing
now (idle, nothing asked of the user, no error, nothing owed to its
parent) and nothing came since its state was kept, the place its records
were found to end at, or `settled' when explicitly settled; else nil.
Nil: none is.")

(add-hook 'romacs-agent-requested-functions #'romacs-agent-index-requested)

(provide 'romacs-agent-index)
;;; romacs-agent-index.el ends here
