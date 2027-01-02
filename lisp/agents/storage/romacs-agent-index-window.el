;;; romacs-agent-index-window.el --- Read session rows without starting the drivers  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The link prompt needs the same held window as the board, but neither a
;; reconstructed session nor journal recovery.  Only the full index needs those.

;;; Code:

(require 'romacs-agent-core)
(autoload 'romacs-link-title-table "romacs-link")
(autoload 'romacs-link-title-matches "romacs-link")

(declare-function romacs--agent-rows-window "crates/romacs-vm/src/prims/agent_log.rs"
                  (root beside limit &optional group now words))
(declare-function romacs--agent-rows-compare "crates/romacs-vm/src/prims/agent_log.rs" (root &optional wait))
(declare-function romacs--agent-rows-one "crates/romacs-vm/src/prims/agent_log.rs" (root id))

(defun romacs-agent-index--read (answer)
  "ANSWER of the index, or `romacs-agent-store-unread' signaled for t: the
store is not read yet and this turn cannot wait for it."
  (if (not (eq answer t)) answer
    (signal 'romacs-agent-store-unread
            (list (romacs-agent--state-root)
                  "the sessions are still being read and a prompt or nested call cannot wait; use a full id or try again"))))

(defun romacs-agent-row-id (row) "Session id of store ROW." (plist-get row :id))
(defun romacs-agent-row-dir (row) "Session directory of store ROW." (plist-get row :dir))
(defun romacs-agent-row-harness (row) "Harness name string of store ROW." (plist-get row :harness))
(defun romacs-agent-row-provider (row) "Provider name of store ROW." (plist-get row :provider))
(defun romacs-agent-row-model (row) "Model name of store ROW, or nil." (plist-get row :model))
(defun romacs-agent-row-title (row) "Title of store ROW, or nil." (plist-get row :title))
(defun romacs-agent-row-cwd (row) "Working directory of store ROW, or nil." (plist-get row :cwd))
(defun romacs-agent-row-parent (row) "Delegating parent id of store ROW, or nil." (plist-get row :parent))
(defun romacs-agent-row-state (row) "State name string of store ROW." (plist-get row :state))
(defun romacs-agent-row-last-time (row) "Last activity timestamp of store ROW, or nil." (plist-get row :last-time))
(defun romacs-agent-row-cost (row) "Recorded cost of store ROW, or nil." (plist-get row :cost))
(defun romacs-agent-row-input-seq (row) "Last turn input seq of store ROW, or nil." (plist-get row :input-seq))
(defun romacs-agent-row-done-seq (row) "Last completed turn seq of store ROW." (plist-get row :done-seq))
(defun romacs-agent-row-seen-seq (row) "Last chat-seen seq of store ROW, or nil." (plist-get row :seen-seq))
(defun romacs-agent-row-settled-seq (row) "Settled seq of store ROW, or nil." (plist-get row :settled-seq))
(defun romacs-agent-row-effort (row) "Effort setting of store ROW, or nil." (plist-get row :effort))
(defun romacs-agent-row-plan-p (row) "Non-nil when store ROW is in plan mode." (and (plist-get row :plan) t))
(defun romacs-agent-row-permission-mode (row) "Permission mode of store ROW, or nil." (plist-get row :permission-mode))
(defun romacs-agent-row-context-used (row) "Context tokens used in store ROW, or nil." (plist-get row :context-used))
(defun romacs-agent-row-context-window (row) "Context window size of store ROW, or nil." (plist-get row :context-window))
(defun romacs-agent-row-resume-time (row) "Scheduled resume timestamp of store ROW, or nil." (plist-get row :resume-time))
(defun romacs-agent-row-failed-p (row) "Non-nil when store ROW reports failure." (and (plist-get row :failed) t))
(defun romacs-agent-row-plan-offer (row) "Offered plan seq of store ROW, or nil." (plist-get row :plan-offer))
(defun romacs-agent-row-config-dir (row) "Harness config directory of store ROW, or nil." (plist-get row :config-dir))
(defun romacs-agent-row-harness-session (row) "Native harness session id of store ROW, or nil." (plist-get row :harness-session))
(defun romacs-agent-row-imported-path (row) "Imported transcript path of store ROW, or nil." (plist-get row :imported-path))
(defun romacs-agent-row-owed-p (row) "Non-nil when store ROW owes its parent an end." (and (plist-get row :owed) t))
(defun romacs-agent-row-turns (row) "Host-counted turns of store ROW, or nil." (plist-get row :turns))
(defun romacs-agent-row-created (row) "Creation timestamp of store ROW, or nil." (plist-get row :created))
(defun romacs-agent-row-ended-at (row) "Last turn end timestamp of store ROW, or nil." (plist-get row :ended-at))
(defun romacs-agent-row-status-seq (row) "Validated host status seq of store ROW, or nil." (plist-get row :status-seq))
(defun romacs-agent-row-attention-p (row) "Non-nil when validated host status awaits attention." (and (plist-get row :attention) t))

(defun romacs-agent-row-active-p (row)
  "Whether store ROW reports active work or pending attention."
  (and row
       (or (member (romacs-agent-row-state row) '("starting" "running" "waiting-approval"))
           (romacs-agent-row-attention-p row))))

(defun romacs-agent-index-one (id)
  "Session ID's row (`romacs-agent-store--row-of'), or nil.  It never waits."
  (romacs--agent-rows-one (romacs-agent--state-root) id))

(defun romacs-agent-index-dir-row (dir)
  "Return the indexed row for session directory DIR under the state root."
  (when dir
    (let* ((clean (directory-file-name (expand-file-name dir)))
           (row (romacs-agent-index-one (file-name-nondirectory clean)))
           (row-dir (romacs-agent-row-dir row)))
      (when (and row-dir (equal (directory-file-name (expand-file-name row-dir)) clean))
        row))))

(defun romacs-agent-link-check (id)
  "Report a known session ID without restoring it.  A miss is inconclusive."
  (when (or (romacs-agent-loaded id) (romacs-agent-index-one id)) 'found))

(defun romacs-agent-link-title (id)
  "Return the recorded title of ID without opening its chat."
  (if-let* ((session (romacs-agent-loaded id)))
      (romacs-agent-title session)
    (romacs-agent-row-title (romacs-agent-index-one id))))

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
\(`romacs-agent-board-filter'), or a list of the directories whose
sessions are asked for; the settled, and those WORDS choose, come
with what is open under them.  MORE is how many were left out and N how
many GROUP has, whatever the WORDS.  STALE, when held
\(`romacs-agent-index-held'), is `reading' while the store is read again
and `comparing' while its files are (`romacs-agent-index-compare')."
  (romacs-agent-index--read
   (romacs--agent-rows-window (romacs-agent--state-root) (cons romacs-agent--sessions
                                                           (bound-and-true-p romacs-agent-ui--unloaded-waiting))
                              limit group (romacs-agent-index--now) words)))

(defun romacs-agent-index--link-row (row)
  "A session title and date from ROW without opening the transcript."
  (list (concat "agent:" (car row)) (cadr row)
        (when (nth 2 row) (format-time-string "%d %b %Y" (nth 2 row))) 'chat))

(defun romacs-agent-index--link-snapshot ()
  "Take one newest-first snapshot, or nil while the store's worker reads it."
  (let* ((romacs-agent-index-held t)
         (page (condition-case nil (romacs-agent-index-window nil 'all)
                 (romacs-agent-store-unread
                  (ignore-error romacs-agent-store-unread (romacs-agent-index-compare))
                  nil))))
    (when (and page (not (plist-get page :stale)))
      (let ((rows (mapcar (lambda (r)
                            (list (romacs-agent-row-id r) (romacs-agent-row-title r)
                                  (romacs-agent-row-last-time r)))
                          (plist-get page :rows))))
        (when (> (hash-table-count romacs-agent--sessions) 0)
          (maphash (lambda (id s) (push (list id (romacs-agent-title s) (romacs-agent-last-time s)) rows))
                   romacs-agent--sessions)
          (setq rows (sort rows :key (lambda (r) (or (nth 2 r) 0)) :lessp #'>)))
        (romacs-link-title-table rows #'cadr)))))

(defun romacs-agent-index-find-links (words limit cache)
  "Find LIMIT sessions by literal WORDS using one title snapshot in CACHE."
  (let ((table (or (gethash 'sessions cache)
                   (puthash 'sessions (romacs-agent-index--link-snapshot) cache))))
    (when words
      (if (not table)
          (list :next (lambda () (romacs-agent-index-find-links words limit cache)))
        (list :rows (mapcar #'romacs-agent-index--link-row (romacs-link-title-matches table words limit))
              :accept (lambda (link)
                        (when-let* ((title (romacs-agent-link-title (substring link 6))))
                          (cons link title))))))))

(defun romacs-agent-index-compare (&optional wait)
  "Have the store's files compared with what was read of them, on a worker,
where the system cannot say what changed.  With WAIT, wait instead until
no such look, nor the first read, is under way."
  (romacs-agent-index--read (romacs--agent-rows-compare (romacs-agent--state-root) wait)))

(provide 'romacs-agent-index-window)
;;; romacs-agent-index-window.el ends here
