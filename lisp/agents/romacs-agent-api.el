;;; romacs-agent-api.el --- Agent sessions as public Lisp reads them -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What Lisp, an agent's romacs_eval among it, reads of agent sessions,
;; held stable while the internals (their `--' names) change:
;;
;;   (romacs-agent-list :state 'running)  every session as a plist
;;   (romacs-agent-find "3f2a")           a session's record
;;   (romacs-agent-info "Fix the build")  one session as a plist
;;   (romacs-agent-info "3f2a" :state)    one field of it
;;   (romacs-agent-parent "3f2a")         the id it was delegated from
;;
;; Each takes a session designator: its record, its summary, its id, a
;; unique prefix of its id, its exact title, or its harness's own
;; conversation id.  The record's own slot accessors (`romacs-agent-id',
;; `romacs-agent-title', ...) take a record only: `romacs-agent-find'
;; gives one for any designator.  A plist is read from the session's
;; summary (`romacs-agent-summary'), so no session is loaded or attached
;; to be read.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent)
(require 'romacs-agent-index)
(require 'romacs-agent-store)
(require 'romacs-agent-summary)

(defconst romacs-agent-info-keys
  '(:id :title :state :doing :harness :provider :model :effort :cwd :parent :dir
    :conversation :loaded :turns :last-time)
  "The fields of a session's plist (`romacs-agent-info').")

(defun romacs-agent-api--prefixed (prefix)
  "The ids of the sessions, loaded or recorded, that begin with PREFIX."
  (let ((recorded (romacs-agent-index-prefixed-ids prefix)))
    ;; The loaded read after the recorded, whose scan may wait.
    (delete-dups (append (cl-remove-if-not (lambda (id) (string-prefix-p prefix id))
                                           (hash-table-keys romacs-agent--sessions))
                         recorded))))

(defun romacs-agent-api--matching (value of-session of-row)
  "The ids of the sessions, loaded or recorded, with VALUE: OF-SESSION
of a loaded record, OF-ROW of a row on disk.  No summary is made."
  (let ((rows (romacs-agent-index-unloaded)))
    ;; The loaded read after the rows, whose scan may wait.
    (nconc (cl-loop for session being the hash-values of romacs-agent--sessions
                    when (equal (funcall of-session session) value) collect (romacs-agent-id session))
           (cl-loop for row in rows
                    when (equal (funcall of-row row) value) collect (car row)))))

(defun romacs-agent-api--one (name ids what)
  "The one of IDS that NAME, a WHAT, matched, nil for none; a `user-error'
listing them when it matched several."
  (when (cdr ids)
    (user-error "Ambiguous session %s %S: %s; name one by its full id"
                what name (string-join (seq-take ids 10) ", ")))
  (car ids))

(defun romacs-agent-api--id (session)
  "The id of the session the designator SESSION names, or nil when none
does (`romacs-agent-find')."
  (cond ((null session) nil)
        ((romacs-agent-p session) (romacs-agent-id session))
        ((romacs-agent-summary-p session) (romacs-agent-summary-id session))
        ((not (stringp session))
         (signal 'wrong-type-argument (list 'romacs-agent-designator session)))
        ((or (romacs-agent-loaded session) (romacs-agent-index-one session)) session)
        ((string-empty-p session) nil)
        (t (let* ((unread nil)
                  (prefixed (condition-case err (romacs-agent-api--prefixed session)
                              (romacs-agent-store-unread (setq unread err) nil))))
             (or (romacs-agent-api--one session prefixed "id prefix")
                 (romacs-agent-api--one session (romacs-agent-api--matching
                                                 session #'romacs-agent-title #'romacs-agent-store-row-title)
                                        "title")
                 (romacs-agent-api--one session (romacs-agent-api--matching
                                                 session #'romacs-agent-harness-session
                                                 #'romacs-agent-store-row-harness-session)
                                        "conversation id")
                 ;; Its prefix not looked up: unknown, never none.
                 (when unread (signal (car unread) (cdr unread))))))))

;;;###autoload
(defun romacs-agent-find (session)
  "The record of the agent session that SESSION designates, or nil.
SESSION is a session's record, its summary, its id, a unique prefix
of its id, its exact title, or its harness's own conversation id (its
native id), tried in that order; a prefix, title or conversation id
that several sessions share is a `user-error' listing their ids.  The
record is the loaded session's, or one read from its row for a session
not loaded, which is not loaded or attached to be read: the struct's
accessors (`romacs-agent-title', `romacs-agent-state', ...) take it.
`romacs-agent-info' gives the session as plain data."
  (when-let* ((id (romacs-agent-api--id session)))
    (if (romacs-agent-p session) session (romacs-agent-get id t))))

(defun romacs-agent-api--info-of (summary)
  "SUMMARY of a session as the plist `romacs-agent-info' gives."
  (let ((id (romacs-agent-summary-id summary)))
    (list :id id :title (romacs-agent-summary-title summary)
          :state (romacs-agent-summary-state summary)
          :doing (romacs-agent-summary-activity summary)
          :harness (romacs-agent-summary-harness summary)
          :provider (romacs-agent-summary-provider summary)
          :model (romacs-agent-summary-model summary)
          :effort (romacs-agent-summary-effort summary)
          :cwd (romacs-agent-summary-cwd summary)
          :parent (romacs-agent-summary-parent summary)
          :dir (romacs-agent-summary-dir summary)
          :conversation (romacs-agent-summary-conversation summary)
          :loaded (and (romacs-agent-loaded id) t)
          :turns (romacs-agent-summary-turns summary)
          :last-time (romacs-agent-summary-last-time summary))))

;;;###autoload
(defun romacs-agent-info (session &optional key)
  "The agent session SESSION designates (`romacs-agent-find') as a plist,
or nil when none does; with KEY, that field's value alone.
The fields, `romacs-agent-info-keys': :id, :title; :state, its record's
state (`starting', `running', `idle', `waiting-approval', `detached',
`ended', `unstarted') and :doing, what its views show it doing;
:harness (a symbol), :provider (the instance it runs under), :model,
:effort, :cwd; :parent, the id of the session it was delegated from;
:dir, its records' directory; :conversation, its harness's own
conversation id (the native id);
:loaded, whether this editor has it loaded (its process and buffers);
:turns and :last-time.  Plain data: no process, buffer or timer."
  (unless (or (null key) (memq key romacs-agent-info-keys))
    (error "No session field %S: one of %S" key romacs-agent-info-keys))
  (when-let* ((id (romacs-agent-api--id session))
              (summary (if (romacs-agent-p session) (romacs-agent-summary-held session)
                         (romacs-agent-summary id)))
              (info (romacs-agent-api--info-of summary)))
    (if key (plist-get info key) info)))

;;;###autoload
(defun romacs-agent-parent (session)
  "The id of the session the agent session SESSION designates was
delegated from (`romacs-agent-find'), or nil for a top-level session or
none.  `romacs-agent-list' with :parent lists a session's children."
  (romacs-agent-info session :parent))

;;;###autoload
(cl-defun romacs-agent-list (&key state parent loaded limit ids-only)
  "List sessions or direct children, including unloaded ones, as plists or IDs.
Return `romacs-agent-info' plists by default, loaded sessions first,
then recorded sessions, newest first.  STATE, a state or a
list of them, keeps those in one (`running', `idle', ...); PARENT, a
session designator (`romacs-agent-find'), keeps the sessions delegated
from it; LOADED non-nil keeps those this editor has loaded; LIMIT keeps
that many.  With IDS-ONLY return just the IDs in the same order, e.g.
(romacs-agent-list :parent id :ids-only t) for direct children including
unloaded sessions, without attaching them.
A PARENT that names no session is a `user-error'."
  (let* ((parent-id (and parent (or (romacs-agent-api--id parent)
                                    (user-error "No session %s" parent))))
         (summaries (cond (parent-id (romacs-agent-summaries-under parent-id))
                          (loaded (delq nil (mapcar (lambda (s) (romacs-agent-summary (romacs-agent-id s)))
                                                    (romacs-agent-sessions))))
                          ((or state (null limit)) (romacs-agent-summary nil))
                          (t (romacs-agent-summaries-newest limit))))
         (states (ensure-list state))
         (items (cl-loop for summary in summaries
                         for id = (romacs-agent-summary-id summary)
                         when (and (or (null states) (memq (romacs-agent-summary-state summary) states))
                                   (or (not loaded) (romacs-agent-loaded id)))
                         collect (if ids-only id (romacs-agent-api--info-of summary)))))
    (if limit (seq-take items limit) items)))

(put 'romacs-agent-list 'romacs-lint-discovery
     "For session metadata use (romacs-agent-info ID). For direct child IDs use \
(romacs-agent-list :parent ID :ids-only t). Includes unloaded sessions without attaching. \
An unknown parent signals user-error.")

(provide 'romacs-agent-api)
;;; romacs-agent-api.el ends here
