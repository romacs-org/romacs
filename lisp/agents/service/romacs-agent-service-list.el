;;; romacs-agent-service-list.el --- Session rows, revisions and watchers  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; An event or store write checks a session's summary and its parent's;
;; when it comes, goes, moves or settles, it also checks its children's
;; summaries.  Once a minute at idle, the service checks the sessions
;; loaded.  A row is made again when its summary changes or a child joins
;; or leaves it.
;;
;; The first reader has the list know every session by its outline alone.
;; Each page then makes the rows it sends, the loaded and the newest first,
;; for no longer than `romacs-agent-service--page-time': a store of any
;; size never holds the editor up.  A row made for a page is no change.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-rpc)
(require 'romacs-agent-summary)
(require 'romacs-agent-index)
(require 'romacs-agent-service-peer)
(require 'romacs-agent-service-subscriptions)

(defconst romacs-agent-service--text-limit 1024
  "The most characters of each string in a row: a row stays small, and a
session's full title comes with the session.")

(defconst romacs-agent-service--page-time 0.025
  "Seconds one page of the list makes rows for, past its first row; the
first page, which lists every session before that, a third of it.")

(defconst romacs-agent-service--refresh-most 100
  "The most sessions one refresh checks, some 40 ms: the rest wait for the
next, soon after.")

(cl-defstruct (romacs-agent-service--list (:constructor romacs-agent-service--list-make) (:copier nil))
  "The session list as served: its REVISION; each id's ROW, and in TEXTS
the (SUMMARY . JSON) it was made from and compared by; the revision
each last changed at (SINCE); the ids REMOVED, each with the revision
it went at; the CHILDREN of each parent id, a table of their ids; the
sessions known whose rows are UNMADE, each id with its parent's, nil
before the first reader; and the ids checked when the LOADED last were."
  (revision 0)
  (rows (make-hash-table :test #'equal))
  (texts (make-hash-table :test #'equal))
  (since (make-hash-table :test #'equal))
  (removed (make-hash-table :test #'equal))
  (children (make-hash-table :test #'equal))
  unmade loaded)

(defvar romacs-agent-service--list nil "The list as served (`romacs-agent-service--list').")

(defvar romacs-agent-service--refresh-timer nil "Makes the rows that may have changed again, soon.")
(defvar romacs-agent-service--dirty nil "The ids of the sessions whose rows may have changed.")
(defvar romacs-agent-service--store-place nil "Where the store's rows were last looked at (`romacs-agent-rows-since').")
(defvar romacs-agent-service--whole-at 0 "When the sessions loaded were last checked.")

;;; Rows

(defvar romacs-agent-service--projects (make-hash-table :test #'equal)
  "Cache each project directory once for the rows that share it.
Abbreviating the path can consult the file system.")

(defun romacs-agent-service--project (cwd)
  (or (gethash cwd romacs-agent-service--projects)
      (puthash cwd (romacs-agent-summary--project-directory cwd) romacs-agent-service--projects)))

(defun romacs-agent-service--number (value)
  (if (numberp value) value :null))

(defun romacs-agent-service--text (value)
  "VALUE, a string cut to `romacs-agent-service--text-limit' characters, or null."
  (if (not (stringp value)) :null (if (> (length value) romacs-agent-service--text-limit) (substring value 0 romacs-agent-service--text-limit) value)))

(defun romacs-agent-service-row (summary)
  "The session SUMMARY says (`romacs-agent-summary') as a row (Protocol v1,
The session list), its key the one every view shows; its children are
counted where the rows are kept."
  (romacs-agent-rpc-object
   "id" (romacs-agent-summary-id summary)
   "title" (romacs-agent-service--text (romacs-agent-summary-title summary))
   "cwd" (romacs-agent-service--text (romacs-agent-summary-cwd summary))
   "project" (romacs-agent-service--text (romacs-agent-service--project (romacs-agent-summary-cwd summary)))
   "parent" (romacs-agent-service--text (romacs-agent-summary-parent summary))
   "harness" (symbol-name (romacs-agent-summary-harness summary))
   "provider" (romacs-agent-service--text (romacs-agent-summary-provider summary))
   "model" (romacs-agent-service--text (romacs-agent-summary-model summary))
   "effort" (romacs-agent-service--text (romacs-agent-summary-effort summary))
   "state" (symbol-name (romacs-agent-summary-state summary))
   "key" (symbol-name (romacs-agent-summary-state-key summary))
   "pending" (or (romacs-agent-summary-waiting-count summary) 0)
   "queued" (or (romacs-agent-summary-queue-length summary) 0)
   "activity" (romacs-agent-service--text (romacs-agent-summary-active-tool summary))
   "objective" (romacs-agent-service--text (romacs-agent-summary-objective summary))
   "reply" (romacs-agent-service--text (romacs-agent-summary-said summary))
   "turn_start" (romacs-agent-service--number (romacs-agent-summary-turn-start summary))
   "input_seq" (or (romacs-agent-summary-input-seq summary) 0)
   "done_seq" (or (romacs-agent-summary-done-seq summary) 0)
   "seen_seq" (or (romacs-agent-summary-seen-seq summary) :null)
   "settled_seq" (or (romacs-agent-summary-settled-seq summary) :null)
   "failed" (if (romacs-agent-summary-failed summary) t :false)
   "last_time" (romacs-agent-service--number (romacs-agent-summary-last-time summary))
   "cost" (romacs-agent-service--number (romacs-agent-summary-cost summary))
   "context_used" (romacs-agent-service--number (romacs-agent-summary-context-used summary))
   "context_window" (romacs-agent-service--number (romacs-agent-summary-context-window summary))
   "workers" (romacs-agent-service--workers summary)
   "children" 0))

(defconst romacs-agent-service--no-workers (romacs-agent-rpc-object "seq" 0 "running" [])
  "Shared `workers' object for loaded sessions at seq 0 with no running workers.")
(defun romacs-agent-service--workers (summary)
  "Running harness work for SUMMARY's session (`seq' and `running'), or `:null'."
  (if-let* ((session (gethash (romacs-agent-summary-id summary) romacs-agent--sessions)))
      (let ((seq (romacs-agent-seq session)) (running (romacs-agent-ui-running-workers session)))
        (if (and (eql seq 0) (null running)) romacs-agent-service--no-workers
          (romacs-agent-rpc-object "seq" seq "running" (if running (vconcat running) []))))
    :null))

(defun romacs-agent-service--parent (row)
  (let ((parent (and row (gethash "parent" row)))) (and (stringp parent) parent)))

(defun romacs-agent-service--unmade-p (list id)
  "Whether LIST knows session ID, its row not made yet."
  (when-let* ((unmade (romacs-agent-service--list-unmade list))) (not (eq (gethash id unmade t) t))))

(defun romacs-agent-service--under (list id)
  "The parent session ID counts under in LIST, or nil."
  (if-let* ((row (gethash id (romacs-agent-service--list-rows list)))) (romacs-agent-service--parent row)
    (when-let* ((unmade (romacs-agent-service--list-unmade list))) (gethash id unmade))))

(defun romacs-agent-service--summary-below (list id)
  "Session ID's summary, made after the rows above it in LIST: a parent's
later change is then seen against the one its key was made from."
  (let* ((summary (romacs-agent-summary id)) (parent (and summary (romacs-agent-summary-parent summary))))
    (if (not (and (stringp parent) (romacs-agent-service--unmade-p list parent)))
        summary
      (romacs-agent-service--row list parent)
      (romacs-agent-summary id))))

(defun romacs-agent-service--rows-of (list ids)
  "Check IDS for updates to LIST, as (ID . SUMMARY), nil for a session gone.
Check each one's parent, whose key follows its workers, and, for one that
came, went, moved, settled or was taken up again, its children, whose
keys follow their parent, and its old parent, whose count changed: but
none whose row is not made, as that is made from them as they are then."
  (let ((rows (romacs-agent-service--list-rows list))
        (children (romacs-agent-service--list-children list))
        (texts (romacs-agent-service--list-texts list))
        (seen (make-hash-table :test #'equal)) (updates nil) (todo ids))
    (cl-flet ((also (id) (unless (romacs-agent-service--unmade-p list id) (push id todo))))
      (while todo
        (let ((id (pop todo)))
          (unless (gethash id seen)
            (puthash id t seen)
            (let* ((summary (romacs-agent-service--summary-below list id))
                   (parent (and summary (romacs-agent-summary-parent summary)))
                   (was (gethash id rows)) (old (romacs-agent-service--under list id)))
              (when (if summary (not (eq summary (car-safe (gethash id texts))))
                      (or was (romacs-agent-service--unmade-p list id)))
                (push (cons id summary) updates))
              (when (stringp parent) (also parent))
              (unless (and summary was (equal parent old)
                           (eq (eq (romacs-agent-summary-state-key summary) 'settled)
                               (equal (gethash "key" was) "settled")))
                (when old (also old))
                (when-let* ((kids (gethash id children)))
                  (maphash (lambda (kid _) (also kid)) kids))))))))
    (nreverse updates)))

(defun romacs-agent-service--index-child (children id old new)
  "Move ID from OLD to NEW in the CHILDREN index; either parent may be nil."
  (when-let* ((kids (and old (gethash old children))))
    (remhash id kids)
    (when (zerop (hash-table-count kids)) (remhash old children)))
  (when new
    (puthash id t (or (gethash new children)
                      (puthash new (make-hash-table :test #'equal) children)))))

(defun romacs-agent-service--index-updates (list updates)
  "Build rows from UPDATES to LIST and index their child moves.
UPDATES are (ID . SUMMARY) pairs, with nil summaries for sessions gone.
Return (ID SUMMARY ROW) triples, including affected parents from kept
summaries."
  (let ((children (romacs-agent-service--list-children list))
        (texts (romacs-agent-service--list-texts list))
        (parents (make-hash-table :test #'equal))
        (moves nil)
        (built (cl-loop for (id . summary) in updates
                        collect (list id summary (and summary (romacs-agent-service-row summary))))))
    (pcase-dolist (`(,id ,_ ,row) built)
      (let ((old (romacs-agent-service--under list id))
            (new (romacs-agent-service--parent row)))
        (unless (equal old new)
          (push (list id old new) moves)
          (when old (puthash old t parents))
          (when new (puthash new t parents)))))
    (dolist (update built)
      (remhash (car update) parents))
    (maphash (lambda (id _)
               (when-let* ((summary (car-safe (gethash id texts))))
                 (push (list id summary (romacs-agent-service-row summary)) built)))
             parents)
    (pcase-dolist (`(,id ,old ,new) (nreverse moves))
      (romacs-agent-service--index-child children id old new))
    built))

(defun romacs-agent-service--render (list id row)
  "Count session ID's children in ROW as LIST has them; return its JSON."
  (let ((kids (gethash id (romacs-agent-service--list-children list))))
    (puthash "children" (if kids (hash-table-count kids) 0) row)
    (json-serialize row)))

(defun romacs-agent-service--apply (list updates)
  "Apply UPDATES, each (ID . SUMMARY), to LIST and count each row's children.
Keep rows whose text changed under a new revision.  Return (REVISION
CHANGED REMOVED), or nil when nothing changed."
  (when updates
    (let ((built (romacs-agent-service--index-updates list updates))
          (rows (romacs-agent-service--list-rows list))
          (texts (romacs-agent-service--list-texts list))
          (unmade (romacs-agent-service--list-unmade list))
          (rendered nil)
          (changed nil) (removed nil))
      (pcase-dolist (`(,id ,summary ,row) built)
        (when unmade (remhash id unmade))
        (if (null row)
            (when (gethash id rows) (push id removed))
          (let ((text (romacs-agent-service--render list id row)))
            (push (cons id (cons summary text)) rendered)
            (unless (equal text (cdr (gethash id texts)))
              (push row changed)))))
      (prog1
          (when (or changed removed)
            (let ((revision (cl-incf (romacs-agent-service--list-revision list))))
              (dolist (row changed)
                (let ((id (gethash "id" row)))
                  (puthash id row rows)
                  (puthash id revision (romacs-agent-service--list-since list))
                  (remhash id (romacs-agent-service--list-removed list))))
              (dolist (id removed)
                (remhash id rows)
                (remhash id texts)
                (remhash id (romacs-agent-service--list-since list))
                (puthash id revision (romacs-agent-service--list-removed list)))
              (list revision changed removed)))
        (dolist (entry rendered)
          (puthash (car entry) (cdr entry) texts))))))

(defun romacs-agent-service--begin (list)
  "Have LIST know every session, its row unmade, unless it does."
  (unless (romacs-agent-service--list-unmade list)
    (let ((outline (romacs-agent-index-outline)))
      ;; Another reader may have begun it while the store was read.
      (unless (romacs-agent-service--list-unmade list)
        (let ((unmade (make-hash-table :test #'equal :size (length outline)))
              (children (romacs-agent-service--list-children list)))
          ;; A row a command's answer made was shown to no reader.
          (dolist (table (list (romacs-agent-service--list-rows list) (romacs-agent-service--list-texts list)
                               (romacs-agent-service--list-since list) (romacs-agent-service--list-removed list) children))
            (clrhash table))
          (cl-flet ((know (id parent)
                      (puthash id parent unmade)
                      (when parent (romacs-agent-service--index-child children id nil parent))))
            (maphash (lambda (id session) (know id (plist-get (romacs-agent-options session) :parent)))
                     romacs-agent--sessions)
            (pcase-dolist (`(,id . ,parent) outline)
              (unless (gethash id romacs-agent--sessions) (know id parent))))
          ;; The revision a reader holds with nothing is 0.
          (cl-incf (romacs-agent-service--list-revision list))
          (setf (romacs-agent-service--list-unmade list) unmade
                (romacs-agent-service--list-loaded list) (hash-table-keys romacs-agent--sessions)))))))

(defun romacs-agent-service--make-row (list id)
  "Make the row of session ID, one LIST knows as unmade.
One gone or moved since it was known is a change: told, not made here."
  (let ((summary (romacs-agent-summary id)))
    (if (not (and summary (equal (romacs-agent-summary-parent summary) (romacs-agent-service--under list id))))
        (progn (push id romacs-agent-service--dirty)
               (romacs-agent-service--refresh-soon))
      (let ((row (romacs-agent-service-row summary)))
        (puthash id (cons summary (romacs-agent-service--render list id row)) (romacs-agent-service--list-texts list))
        (puthash id (romacs-agent-service--list-revision list) (romacs-agent-service--list-since list))
        (remhash id (romacs-agent-service--list-unmade list))
        (puthash id row (romacs-agent-service--list-rows list))))))

(defun romacs-agent-service--row (list id)
  "Session ID's row in LIST, made now when it is not yet; nil when unknown.
Its key follows its parent's, so the rows above it are made first
\(`romacs-agent-service--summary-below')."
  (let ((above nil) (at id))
    (while (and at (romacs-agent-service--unmade-p list at) (not (member at above)))
      (push at above)
      (setq at (romacs-agent-service--under list at)))
    (dolist (id above) (romacs-agent-service--make-row list id))
    (gethash id (romacs-agent-service--list-rows list))))

;;; Refresh and notify

(defun romacs-agent-service--take-dirty ()
  "Take the first `romacs-agent-service--refresh-most' dirty sessions, each
once.  The rest is not looked at: a refresh costs what it takes, however
many wait."
  (let ((seen (make-hash-table :test #'equal)) (taken nil))
    (while (and romacs-agent-service--dirty (< (hash-table-count seen) romacs-agent-service--refresh-most))
      (let ((id (pop romacs-agent-service--dirty)))
        (unless (gethash id seen)
          (puthash id t seen)
          (push id taken))))
    (nreverse taken)))

(defun romacs-agent-service--refresh ()
  "Check the dirty sessions, `romacs-agent-service--refresh-most' at a time.
Tell watchers what changed and each session's subscribers its row."
  (when (timerp romacs-agent-service--refresh-timer) (cancel-timer romacs-agent-service--refresh-timer))
  (setq romacs-agent-service--refresh-timer nil)
  (when-let* ((list romacs-agent-service--list))
    (let ((taken (romacs-agent-service--take-dirty)))
      (when romacs-agent-service--dirty (romacs-agent-service--refresh-soon))
      (pcase-let ((`(,revision ,changed ,removed)
                   (condition-case err
                       (romacs-agent-service--apply list (romacs-agent-service--rows-of list taken))
                     ((error quit)
                      (setq romacs-agent-service--dirty (append taken romacs-agent-service--dirty))
                      (signal (car err) (cdr err))))))
        (when (and revision (romacs-agent-service--listening-p))
          (romacs-agent-service--tell revision changed removed)
          (mapc #'romacs-agent-service--row-changed changed))))))

(defun romacs-agent-service--tell (revision changed removed)
  "Tell the watchers the list's REVISION: the rows CHANGED, the ids REMOVED;
too big for one message, that it is stale, and they ask for what changed."
  (let ((message (romacs-agent-rpc-notification
                  "agents/sessions.changed"
                  (romacs-agent-rpc-object "revision" revision "rows" (vconcat changed)
                                           "removed" (vconcat removed)))))
    (when (> (string-bytes (json-serialize message)) romacs-agent-rpc-message-limit)
      (setq message (romacs-agent-rpc-notification
                     "agents/sessions.changed" (romacs-agent-rpc-object "revision" revision "stale" t))))
    (dolist (rpc romacs-agent-service--peers)
      (when (romacs-agent-service--peer-watching (romacs-agent-rpc-data rpc))
        (romacs-agent-rpc-send rpc message)))))

(defun romacs-agent-service--listening-p ()
  "Whether a peer watches the list or has a session open."
  (cl-loop for rpc in romacs-agent-service--peers
           for peer = (romacs-agent-rpc-data rpc)
           thereis (or (romacs-agent-service--peer-watching peer)
                       (not (hash-table-empty-p (romacs-agent-service--peer-open peer))))))

(defun romacs-agent-service--check-loaded (list)
  "Queue the sessions loaded, and those waiting on one, now and when LIST
last checked them: what they say can change with no write of theirs."
  (let ((loaded (append (hash-table-keys romacs-agent--sessions) (hash-table-keys romacs-agent-ui--unloaded-waiting)))
        (gone (cl-remove-if #'romacs-agent-loaded (romacs-agent-service--list-loaded list))))
    (setq romacs-agent-service--dirty (append loaded gone romacs-agent-service--dirty))
    (setf (romacs-agent-service--list-loaded list) loaded)))

(defun romacs-agent-service--catch-up ()
  "Bring the list up to date for the first reader after a gap: of the
sessions written since the last and of those loaded, or, for the very
first, know every session."
  (unless (romacs-agent-service--listening-p)
    (let* ((generation romacs-agent-service--generation) (list romacs-agent-service--list)
           (previous romacs-agent-service--store-place)
           (begun (and list (romacs-agent-service--list-unmade list)))
           (since (and romacs-agent-rows-since (funcall romacs-agent-rows-since (and begun previous)))))
      ;; The place first: what is written while they are listed is told.
      (when list (if begun (romacs-agent-service--check-loaded list) (romacs-agent-service--begin list)))
      (setq romacs-agent-service--dirty (append (car since) romacs-agent-service--dirty))
      (romacs-agent-service--refresh)
      (when (and (eq generation romacs-agent-service--generation)
                 (eq previous romacs-agent-service--store-place))
        (setq romacs-agent-service--store-place (cdr since))))))

(defun romacs-agent-service--refresh-soon ()
  (unless romacs-agent-service--refresh-timer
    (setq romacs-agent-service--refresh-timer
          (run-at-time 0.1 nil (lambda ()
                                (setq romacs-agent-service--refresh-timer nil)
                                (when (romacs-agent-service--listening-p)
                                  (romacs-agent-service--refresh)))))))

(defun romacs-agent-service--reconcile ()
  "Check the sessions loaded for what changed outside the event stream."
  (when romacs-agent-service--list
    (romacs-agent-service--check-loaded romacs-agent-service--list)
    (setq romacs-agent-service--whole-at (float-time))
    (when romacs-agent-service--dirty (romacs-agent-service--refresh-soon))))

;;; Watching, paging

(defun romacs-agent-service--every-id (list)
  "Every session's id, the loaded ones' first, then the newest first: as
LIST has just come to know them, or as they are now."
  (if (hash-table-empty-p (romacs-agent-service--list-rows list))
      (cl-loop for id being the hash-keys of (romacs-agent-service--list-unmade list) collect id)
    (append (cl-loop for id being the hash-keys of romacs-agent--sessions collect id)
            (cl-loop for (id . _) in (romacs-agent-index-outline)
                     unless (gethash id romacs-agent--sessions) collect id))))

(defun romacs-agent-service--watch (rpc params)
  "`agents/sessions.watch': every row, or, with SINCE a revision of this
generation (GENERATION names the one it is of), those changed after it
and the ids removed after it."
  (romacs-agent-service--catch-up)
  (let* ((list romacs-agent-service--list)
         (since (gethash "since" params))
         (since (and (integerp since) (equal (gethash "generation" params) romacs-agent-service--generation)
                     (<= 1 since (romacs-agent-service--list-revision list))
                     since))
         (ids (unless since (romacs-agent-service--every-id list))) (removed nil))
    (when since
      (maphash (lambda (id revision) (when (> revision since) (push id ids)))
               (romacs-agent-service--list-since list))
      (maphash (lambda (id revision) (when (> revision since) (push id removed)))
               (romacs-agent-service--list-removed list)))
    (setf (romacs-agent-service--peer-watching (romacs-agent-rpc-data rpc)) t)
    (romacs-agent-service--paged rpc (list :revision (romacs-agent-service--list-revision list)
                                           :reset (null since) :ids ids :removed removed))))

(defun romacs-agent-service--rows-page (list ids seconds)
  "Take the rows of IDS from LIST, in order, making those not made yet.
Take what fits `romacs-agent-service--unit-budget' and is made in
SECONDS, at least one.  Return (ROWS-VECTOR REST-OF-IDS BYTES-LEFT)."
  (let ((budget romacs-agent-service--unit-budget) (rows nil) (full nil)
        (end (+ (float-time) seconds)))
    (while (and ids (not full))
      (let* ((id (car ids))
             (row (unless (and rows (> (float-time) end)) (romacs-agent-service--row list id)))
             (bytes (if row (string-bytes (cdr (gethash id (romacs-agent-service--list-texts list)))) 0)))
        (if (and rows (or (> bytes budget) (> (float-time) end)))
            (setq full t)
          (when row
            (cl-decf budget bytes)
            (push row rows))
          (pop ids))))
    (list (vconcat (nreverse rows)) ids budget)))

(defun romacs-agent-service--paged (rpc state)
  "STATE, a list reply's (:revision :reset :ids :removed), as one reply:
whole units (the ids' rows, then removed ids) up to the budget, at least
one, and a token continuing it.  A row changed since REVISION is as it is
now: its notice comes too."
  (pcase-let* ((revision (plist-get state :revision))
               (removed (plist-get state :removed))
               (`(,rows ,rest ,budget)
                (romacs-agent-service--rows-page
                 romacs-agent-service--list (plist-get state :ids)
                 (if (plist-get state :reset) (/ romacs-agent-service--page-time 3) romacs-agent-service--page-time)))
               (`(,ids ,pending . ,_)
                (if rest
                    (list [] removed)
                  (romacs-agent-service--page-units removed budget (> (length rows) 0)))))
    (romacs-agent-rpc-object
     "revision" revision "reset" (if (plist-get state :reset) t :false)
     "rows" rows "removed" ids
     "more" (if (or rest pending)
                (romacs-agent-service--token
                 rpc (list :revision revision :reset nil :ids rest :removed pending))
              :null))))

(provide 'romacs-agent-service-list)
;;; romacs-agent-service-list.el ends here
