;;; romacs-agent-log-source.el --- Local chat source, replay, and history paging  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Bind a chat to its session. Replay a journal, ring or imported
;; transcript, load earlier turns on demand and reconcile pending asks.
;; The source interface is in romacs-agent-source.el.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'romacs-agent-glyphs)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-faces)
(require 'romacs-agent-log-ahead)
(require 'romacs-agent-log-blocks)
(require 'romacs-agent-log-steps)
(require 'romacs-agent-log-work)
(require 'romacs-agent-log-turns)
(require 'romacs-agent-events)
(require 'romacs-agent-submit)
(require 'romacs-agent-history-read)
(require 'romacs-agent-log-render)
(require 'romacs-agent-log-activity)
(require 'romacs-agent-log-ring)

(defvar romacs-agent-event-functions)
(declare-function romacs-agent-get "romacs-agent-state" (id &optional row-only))
(declare-function romacs-agent-interrupt "romacs-agent-line" (session))
(declare-function romacs-agent-respond "romacs-agent-actions" (session request-id allow &optional message by))
(declare-function romacs-agent-mark-seen "romacs-agent-state" (session))
(declare-function romacs-agent-replay-copy "romacs-agent-state" (session from &optional harness))
(declare-function romacs-agent--clear-message "romacs-agent-journal" (session))
(declare-function romacs-agent-replay-record "romacs-agent-state" (copy record))
(declare-function romacs-agent--record-note-event "romacs-agent-record" (note &optional sender-fields))
(declare-function romacs-agent--value "romacs-agent-record" (value))
(declare-function romacs-agent-ask-open "romacs-agent-ask" (session id questions &optional place respond))
(declare-function romacs--harness-log-open "crates/romacs-vm/src/prims/agent_log.rs" (logs &optional harness))
(declare-function romacs--harness-log-fill "crates/romacs-vm/src/prims/agent_log.rs" (handle direction lines bytes scan))

(defcustom romacs-agent-log-records 4000
  "The most of a session's latest records its chat draws as it opens,
whatever turns they are: a turn longer than that opens at its end."
  :type 'natnum :group 'romacs-agent)

(defcustom romacs-agent-log-turns 10
  "How many of a session's latest turns its chat shows as it opens; the
line above them brings earlier ones."
  :type 'natnum :group 'romacs-agent)

(defvar-local romacs-agent-log--selections nil
  "Undrawn selection events by prompt UUID for this ring snapshot.")
(defvar-local romacs-agent-log--failed-import nil
  "Path of the import already drawn as a gap before Earlier reaches it.")
(defvar-local romacs-agent-log--from nil
  "Where to read earlier turns, or nil at the start of the session.
A number is a record position from `romacs-agent--journal-tail'.
`import' opens the original import outside the atomic journal read.
`transcript' continues an open transcript or an earlier segment.
`ring' reads an earlier window of the live host's ring.")
(defvar-local romacs-agent-log--ring nil
  "The earliest `romacs-agent-log-ring-window' drawn, of a ring with more
before it; nil when none has, or its host is still to answer.")
(defvar-local romacs-agent-log--awaited nil
  "The `romacs-agent-log-fill-wait' of a chat that lacks records its live
host has sent, until it has them: those that come meanwhile are not drawn.")

(defun romacs-agent-log--resume-tail (selections window)
  "Install SELECTIONS and WINDOW for the incoming ring snapshot."
  (setq romacs-agent-log--selections selections romacs-agent-log--ring window)
  (when window (romacs-agent-log--begin-at 'ring)))

(defun romacs-agent-log--resume-wait (wait)
  "Keep WAIT as this chat's outstanding request."
  (setq romacs-agent-log--awaited wait))

(defvar-local romacs-agent-log--earlier-segments nil
  "Earlier segment-plan runs above the active transcript handle.")

(defvar-local romacs-agent-log--transcript nil
  "The unread rest of the harness transcript drawn above the records:
\=(HANDLE . HARNESS), HANDLE a `romacs--harness-log-open' handle; nil when
none is.")
(defvar-local romacs-agent-log--filled nil
  "Nil before first display, `filling' while drawing the records, then t.")

(defun romacs-agent-log--buffer-name (session)
  "SESSION's chat buffer name: *subagent: TITLE* when another session
delegated it, else *agent: TITLE*."
  (format (if (plist-get (romacs-agent-options session) :parent) "*subagent: %s*" "*agent: %s*")
          (or (romacs-agent-title session) (romacs-agent-id session))))

(defun romacs-agent-log--set-session (session)
  "Make SESSION the current chat's, named by its title; the session this
editor's session commands act on (`romacs-agent-ui--session'), when they
act on its source's."
  (setq romacs-agent-log--session session romacs-agent-log--session-id (romacs-agent-id session))
  (setq-local romacs-agent-ui--session (and (romacs-agent-log--commands-p) session))
  (let ((name (romacs-agent-log--buffer-name session)))
    (unless (equal (buffer-name) name) (rename-buffer name t)))
  (when-let* ((directory (romacs-agent-log-source-directory romacs-agent-log--source session)))
    (setq default-directory (file-name-as-directory directory)))
  (romacs-agent-log--header-show))

(defun romacs-agent-log--clear ()
  "Empty the current chat's transcript, to draw its session afresh: what it
drew forgotten, its markers let go, its composer kept."
  ;; What streams is dropped, not faced: its text goes too.
  (romacs-agent-log--close-stream 'discard)
  (romacs-agent-log--close-transcript)
  (romacs-agent-log--writing (romacs-agent-log-activity-clear))
  (when romacs-agent-log--blocks
    (mapc #'romacs-agent-log--close-block (hash-table-values romacs-agent-log--blocks)))
  (dolist (ask romacs-agent-log--asks)
    (set-marker (romacs-agent-log-ask-start ask) nil)
    (set-marker (romacs-agent-log-ask-end ask) nil))
  (dolist (owed romacs-agent-log--ended-asks) (set-marker (romacs-agent-log-owed-at owed) nil))
  (romacs-agent-log-ahead-forget)
  (funcall romacs-agent-log-places-changed-function t)
  (romacs-agent-log-turns-forget)
  (romacs-agent-log-steps-forget)
  (romacs-agent-log-work-forget)
  (romacs-agent-log--writing
    (delete-region (point-min) romacs-agent-log--end))
  (setq romacs-agent-log--current nil romacs-agent-log--early nil romacs-agent-log--asks nil
        romacs-agent-log--attributed nil romacs-agent-log--ended-asks nil
        romacs-agent-log--prompts nil romacs-agent-log--seq 0
        romacs-agent-log--selections nil
        romacs-agent-log--failed-import nil
        romacs-agent-log--from nil romacs-agent-log--ring nil romacs-agent-log--awaited nil
        romacs-agent-log--root-kind nil romacs-agent-log--offered nil
        romacs-agent-log--thinking-overrides nil romacs-agent-log--earlier-segments nil))

(cl-defmethod romacs-agent-log-source-directory ((_source romacs-agent-log-local-source) session)
  (let ((cwd (romacs-agent-cwd session)))
    (and cwd (file-directory-p cwd) (expand-file-name cwd))))

(defun romacs-agent-log--loaded (session)
  "SESSION, the chat's, loaded: a restored chat's is its row until used."
  (let ((id (romacs-agent-id session)))
    (unless (eq (romacs-agent-loaded id) session)
      (romacs-agent-log--set-session (or (romacs-agent-get id) session)))
    romacs-agent-log--session))

(cl-defmethod romacs-agent-log-source-approvals ((_source romacs-agent-log-local-source) session)
  (romacs-agent-approvals session))

(defun romacs-agent-menu--session ()
  "The chat's session, loaded, for a command of this menu: a chat whose
source takes this editor's commands only (`romacs-agent-log--commands-p')."
  (unless (romacs-agent-log--commands-p) (user-error "This chat's session takes no commands from here"))
  (romacs-agent-log--loaded romacs-agent-log--session))

(defun romacs-agent-log--read-feedback (session args)
  "Confirm feedback about SESSION, using ARGS as the report when supplied."
  (let ((connection (romacs-agent-connection session))
        (thread (romacs-agent-harness-session session))
        (categories '(("Bug" . "bug") ("Bad result" . "bad_result") ("Good result" . "good_result")
                      ("Safety check" . "safety_check") ("Other" . "other"))))
    (unless (and thread (romacs-agent--control-ready-p session connection) (romacs-agent--ready-p session))
      (user-error "Resume this Codex chat before sending feedback"))
    (let* ((choice (completing-read "Feedback category: " categories nil t nil nil "Bug"))
           (text (if (string-empty-p args) (string-trim (read-string "Feedback for OpenAI: ")) args)))
      (when (string-empty-p text) (user-error "Write a description after /feedback"))
      (let ((logs (y-or-n-p "Include Codex logs and conversation history (including subagents)? ")))
        (unless (yes-or-no-p (format "Send %s feedback and thread ID to OpenAI %s? "
                                    choice (if logs "with logs and history" "without logs")))
          (user-error "Feedback cancelled"))
        (list connection thread (cdr (assoc choice categories)) text logs)))))

(cl-defmethod romacs-agent-log-source-submit ((_source romacs-agent-log-local-source) session intent callback)
  (let* ((loaded (romacs-agent-log--loaded session))
         (command (romacs-agent-slash-command (string-trim (plist-get intent :text)))))
    (when (and (equal (car command) "feedback") (not (plist-get intent :attachments))
               (romacs-agent--harness-get loaded :feedback))
      (setq intent (cl-list* :feedback (romacs-agent-log--read-feedback loaded (cddr command)) intent)))
    (romacs-agent-submit (romacs-agent-id loaded) intent callback)))

(cl-defmethod romacs-agent-log-source-interrupt ((_source romacs-agent-log-local-source) session)
  (romacs-agent-interrupt (romacs-agent-log--loaded session)))

(cl-defmethod romacs-agent-log-source-respond ((_source romacs-agent-log-local-source) session id allow reason)
  (romacs-agent-respond (romacs-agent-log--loaded session) id allow reason 'user))

(cl-defmethod romacs-agent-log-source-ask ((_source romacs-agent-log-local-source) session id questions)
  (romacs-agent-ask-open (romacs-agent-log--loaded session) id questions))

(cl-defmethod romacs-agent-log-source-seen ((_source romacs-agent-log-local-source) session)
  (romacs-agent-mark-seen session))

(cl-defmethod romacs-agent-log-source-request-event ((_source romacs-agent-log-local-source) session id request)
  (romacs-agent-request-event session id request))

(cl-defmethod romacs-agent-log-source-chats ((_source romacs-agent-log-local-source))
  romacs-agent-log--chats)

(defvar romacs-agent--chat-open-function)
(setq romacs-agent--chat-open-function
      (lambda (session)
        (let ((chat (gethash (romacs-agent-id session) romacs-agent-log--chats)))
          (and (buffer-live-p chat) (buffer-local-value 'romacs-agent-log--session chat)))))

(cl-defmethod romacs-agent-log-source-answers-p ((_source romacs-agent-log-local-source) session event)
  (romacs-agent--auto-answer-p session event))

(cl-defmethod romacs-agent-log-source-commands-p ((_source romacs-agent-log-local-source))
  t)

(cl-defmethod romacs-agent-log-source-restorable-p ((_source romacs-agent-log-local-source))
  t)

;;; Replay

(defun romacs-agent-log--replay-copy (session from)
  "A replay of SESSION from FROM must not inherit the live message.
Otherwise a delta before the first message here marks the live one as
streamed, suppressing the whole reply when its deltas are skipped."
  (let ((scratch (romacs-agent-replay-copy session from)))
    (romacs-agent--clear-message scratch)
    scratch))

(defun romacs-agent-log--replay (session from end &optional defer)
  "Replay SESSION's records from FROM to END into a scratch copy.
With DEFER, read now and return a function to draw after a redraw commits."
  (let ((scratch (romacs-agent-log--replay-copy session from)) records)
    (romacs-agent--read-journal session (lambda (record) (push record records)) from end
                                (romacs-agent--harness-get session :streamed-skip))
    (setq records (nreverse records))
    (let ((draw (lambda () (romacs-agent-log--replay-ring session records nil nil scratch))))
      (if defer draw (funcall draw)))))

(defun romacs-agent-log--earlier-line (from)
  "Format the earlier-turns marker for position FROM."
  (let* ((key (romacs-agent-log--open-key))
         (text (concat (romacs-agent-glyph 'earlier) " earlier turns"
                       (when key (concat " · " key " shows them")))))
    (romacs-agent-log--sealed
     (propertize (concat (propertize text 'face 'romacs-agent-log-note) "\n")
                 'romacs-agent-log-earlier from 'romacs-agent-log-entry 'earlier))))

(defun romacs-agent-log--begin-at (from)
  "The current chat's transcript begins at FROM, nil at the session's start:
its first line says so.  Return the position after that line."
  (setq romacs-agent-log--from from)
  (save-restriction
    (widen)
    (romacs-agent-log--writing
      (save-excursion
        (goto-char (point-min))
        (when (get-text-property (point) 'romacs-agent-log-earlier)
          (delete-region (point) (line-beginning-position 2)))
        (when from (insert (romacs-agent-log--earlier-line from)))
        (point)))))

(defun romacs-agent-log--draw-page (session harness events)
  "Draw EVENTS from HARNESS in SESSION, including the end of a partial reply."
  (let ((romacs-agent-log--page-harness harness))
    (romacs-agent-log-work-at-once
      (dolist (event events) (romacs-agent-log-draw session event)))
    (romacs-agent-log--close-stream)))

(defun romacs-agent-log-prepare-imported (session imported &optional required)
  "Read for SESSION the end of the harness transcript IMPORTED names (:path,
:size): a page of it where its harness reads it a page at a time
\=(`romacs-agent-history-open-page'), its unread rest kept to draw above as
asked; from a prompt on otherwise (`romacs-agent-history-events').
With REQUIRED, return nil when gone and signal any read failure.
Return (DRAW . REST) without changing the chat. DRAW returns the events
it draws. REST is nil or (HANDLE . HARNESS). Close HANDLE if discarding it."
  (let* ((path (plist-get imported :path))
         (harness (or (plist-get imported :harness) (romacs-agent-harness session)))
         (paged (romacs-agent-history-paged-p harness))
         (result (romacs-agent-history-read-segment
                  harness (if paged #'romacs-agent-history-open-page #'romacs-agent-history-events)
                  harness imported))
         (read (if required (romacs-agent-history-require result) (romacs-agent-history-gap result)))
         (handle (and paged (cdr read))))
    (when (or read (not required))
      (cons (lambda ()
              (if (null read)
                  (romacs-agent-log--line nil 'error (format "%s %s is gone" (romacs-agent-glyph 'denied) (abbreviate-file-name path)) 'romacs-agent-log-denied)
                (when (and (cdr read) (not paged))
                  (romacs-agent-log--note nil (format "earlier turns are in %s" (abbreviate-file-name path))))
                (romacs-agent-log--draw-page session harness (car read)))
              (car read))
            (and handle (cons handle harness))))))

(defun romacs-agent-log--take-page (page)
  "Keep PAGE's handle in the chat, even if its rows draw in a scratch buffer."
  (when-let* ((rest (cdr page)))
    (romacs-agent-log--keep-transcript (car rest) (cdr rest)))
  page)

(defun romacs-agent-log-draw-imported (session imported)
  "Draw the harness transcript IMPORTED names (:path, :size) for SESSION
at the chat's end, as `romacs-agent-log-prepare-imported' reads it, the rest
drawn above as asked.  Return the events drawn."
  (romacs-agent-log-draw-prepared (romacs-agent-log-prepare-imported session imported)))

(defun romacs-agent-log-draw-prepared (read)
  "Draw READ, the prepared page from `romacs-agent-log-prepare-imported'."
  (pcase-let ((`(,draw . ,kept) (romacs-agent-log--take-page read)))
    (when kept
      (setq romacs-agent-log--from 'transcript)
      (romacs-agent-log--writing
        (save-excursion
          (goto-char (point-min))
          (insert (romacs-agent-log--earlier-line 'transcript)))))
    (funcall draw)))

(defun romacs-agent-log--close-handle ()
  "Close only the active harness transcript handle, keeping chat-wide state."
  (when-let* ((transcript romacs-agent-log--transcript))
    (setq romacs-agent-log--transcript nil)
    (romacs-agent-history-close (car transcript))))

(defun romacs-agent-log--keep-transcript (handle harness)
  "Keep HANDLE, the unread rest of HARNESS's transcript the chat draws the
end of, to draw above as asked (`romacs-agent-log-earlier')."
  (romacs-agent-log--close-handle)
  (setq romacs-agent-log--transcript (cons handle harness))
  (add-hook 'kill-buffer-hook #'romacs-agent-log--close-transcript nil t)
  (add-hook 'change-major-mode-hook #'romacs-agent-log--close-transcript nil t))

(defun romacs-agent-log--close-transcript ()
  "Let go of the harness transcript handle and chat-wide paging lists."
  (setq romacs-agent-log--earlier-segments nil)
  (romacs-agent-log--close-handle))

(defun romacs-agent-log--at<= (a b)
  "Whether transcript coordinate A `(SEGMENT . OFFSET)' is at or before B."
  (or (< (car a) (car b))
      (and (= (car a) (car b)) (<= (cdr a) (cdr b)))))

(defun romacs-agent-log--first-at ()
  "The first transcript coordinate drawn in this buffer, or nil."
  (when-let* ((pos (text-property-not-all (point-min) (point-max) 'romacs-agent-log-at nil)))
    (get-text-property pos 'romacs-agent-log-at)))

(defun romacs-agent-log--find-at (target)
  "The first position in this buffer at or past coordinate TARGET, or nil."
  (let ((pos (point-min)) (limit (point-max)) (found nil))
    (while (and (not found) (setq pos (text-property-not-all pos limit 'romacs-agent-log-at nil)))
      (if (romacs-agent-log--at<= target (get-text-property pos 'romacs-agent-log-at))
          (setq found pos)
        (setq pos (next-single-property-change pos 'romacs-agent-log-at nil limit))))
    found))

(defun romacs-agent-log--insert-seam (event pos)
  "Insert seam EVENT as a sealed note line at POS in the current chat."
  (romacs-agent-log--writing
    (save-excursion
      (goto-char pos)
      (let ((text (romacs-agent-log--entry
                   (propertize "· goes on from an earlier point" 'face 'romacs-agent-log-note)
                   'note event)))
        (insert (romacs-agent-log--sealed (if (bolp) text (concat "\n" text))))))))

(defun romacs-agent-log--draw-missing-segment (seg)
  "Draw one placeholder for a missing or failed segment SEG."
  (if (romacs-agent-history-failure-p seg)
      (romacs-agent-log--note '(:journal t) (plist-get (caar (romacs-agent-history-gap seg)) :text))
    (let ((label (capitalize (symbol-name (plist-get seg :harness)))))
      (romacs-agent-log--note '(:journal t)
                              (format "earlier %s log missing: open the journal view" label)))))

(defun romacs-agent-log--renderable-run-p (run)
  "Whether segment plan RUN is directly renderable (`paged')."
  (eq (plist-get run :kind) 'paged))

(defun romacs-agent-log--keep-earlier-segments (segments)
  "Keep SEGMENTS, a plan's, to draw above the current chat as asked."
  (setq romacs-agent-log--earlier-segments segments))

(defun romacs-agent-log-release-unclaimed (buffer handle)
  "Close an opened HANDLE unless BUFFER took ownership of it."
  (when handle
    (let ((kept (and (buffer-live-p buffer)
                     (buffer-local-value 'romacs-agent-log--transcript buffer))))
      (unless (eql handle (car kept))
        (romacs-agent-history-close handle)))))

(defun romacs-agent-log--open-run (session run)
  "Open RUN with SESSION's recorded senders and model selections."
  (romacs-agent-history-gap
   (romacs-agent-history-open-run run :session session :selections romacs-agent-log--selections)))

(defun romacs-agent-log--pop-earlier-segment (session)
  "Draw the newest remaining earlier segment of SESSION above the chat."
  (let* ((buffer (current-buffer))
         (plan romacs-agent-log--earlier-segments)
         (rev (reverse plan))
         (run (car rev))
         (harness (plist-get run :harness))
         opened)
    (unwind-protect
        (progn
          (setq opened (romacs-agent-log--open-run session run))
          ;; Both opening and loading approval notes may wait. Another
          ;; reader may have consumed this segment or installed a new plan.
          (when (and (eq buffer (current-buffer)) (eq session romacs-agent-log--session)
                     (eq plan romacs-agent-log--earlier-segments) (null romacs-agent-log--transcript))
            (let ((inhibit-quit t))
              (when (cdr opened) (romacs-agent-log--keep-transcript (cdr opened) harness))
              (setq romacs-agent-log--earlier-segments (nreverse (cdr rev)))
              (romacs-agent-log--draw-above
               session (and (or (cdr opened) romacs-agent-log--earlier-segments) 'transcript)
               (lambda ()
                 (if opened (romacs-agent-log--draw-page session harness (car opened))
                   (romacs-agent-log--draw-missing-segment run)))))))
      (romacs-agent-log-release-unclaimed buffer (cdr opened)))))

(defconst romacs-agent-log--journal-budget '(6 524288 4194304)
  "Rust pager budget `(LINES BYTES SCAN)' for tail-first `journal.jsonl' pages.")

(defun romacs-agent-log--imported-prefix (session)
  "Return (DRAW . FROM) for SESSION's import before its first records.
A driver preparing a readable copy may wait.  Defer its read to an
Earlier step outside the atomic journal page.  The segment plan is
separate and may repeat the turns in the records."
  (when-let* ((imported (romacs-agent-imported session))
              (harness (or (plist-get imported :harness) (romacs-agent-harness session)))
              ((not (and romacs-agent-log--failed-import
                         (romacs-agent-history-import-for session harness romacs-agent-log--failed-import)))))
    (if (romacs-agent-history--get harness :read-path)
        (cons #'ignore 'import)
      (let ((page (romacs-agent-log--take-page (romacs-agent-log-prepare-imported session imported))))
        (cons (car page) (and (cdr page) 'transcript))))))

(defun romacs-agent-log--earlier-import (session)
  "Read SESSION's deferred import and install it if still needed."
  (let ((buffer (current-buffer))
        (imported (romacs-agent-imported session))
        page)
    (unwind-protect
        (progn
          (setq page (romacs-agent-log-prepare-imported session imported))
          (when (and (eq buffer (current-buffer)) (eq session romacs-agent-log--session)
                     (eq imported (romacs-agent-imported session)) (eq romacs-agent-log--from 'import))
            (let ((inhibit-quit t))
              (romacs-agent-log--take-page page)
              (romacs-agent-log--draw-above
               session (and (cdr page) 'transcript)
               (lambda () (funcall (car page)) (romacs-agent-log--apart))))))
      (romacs-agent-log-release-unclaimed buffer (cadr page)))))

(defun romacs-agent-log--journal-earlier (session handle)
  "Draw one earlier Rust-paged `journal.jsonl' page above the current chat."
  (let* ((page (romacs-agent-events-journal-read-page session handle romacs-agent-log--journal-budget))
         (sqlite-end (plist-get page :sqlite-end))
         (more (plist-get page :more))
         (items (plist-get page :items)))
    (unless more (romacs-agent-log--close-handle))
    (let* ((next (cond (more 'transcript)
                       (sqlite-end sqlite-end)
                       (romacs-agent-log--earlier-segments 'transcript)))
           (read (unless next (romacs-agent-log--imported-prefix session))))
      (romacs-agent-log--draw-above
       session (or next (cdr read))
       (lambda ()
         (when read (funcall (car read)))
         (when items (romacs-agent-log--replay-ring session (romacs-agent-events-journal-records items) nil)))))))

(defun romacs-agent-log--transcript-earlier (session)
  "Draw the page of SESSION's harness transcript above what the chat shows."
  (if (null romacs-agent-log--transcript)
      (when romacs-agent-log--earlier-segments
        (romacs-agent-log--pop-earlier-segment session))
    ;; One page is atomic: bounded by its budget, so C-g still lands within
    ;; one page without advancing the hole past rows never drawn.
    (let ((inhibit-quit t))
      (if (eq (cdr romacs-agent-log--transcript) 'journal)
          (romacs-agent-log--journal-earlier session (car romacs-agent-log--transcript))
        (romacs-agent-log--previous-page session)))))

(defun romacs-agent-log--previous-page (session)
  "Read and insert one earlier page of SESSION's open native transcript."
  (pcase-let* ((`(,handle . ,harness) romacs-agent-log--transcript)
               (`(,events . ,more) (romacs-agent-history-page harness handle :below t :session session
                                                               :selections romacs-agent-log--selections))
               (first-at (romacs-agent-log--first-at))
               (late nil) (above nil)
               (inline-missing (and (not more) romacs-agent-log--earlier-segments
                                    (cl-every (lambda (r) (not (romacs-agent-log--renderable-run-p r)))
                                              romacs-agent-log--earlier-segments)
                                    romacs-agent-log--earlier-segments)))
    (dolist (event events)
      (let ((at (and (eq (plist-get event :type) 'seam) (plist-get event :at))))
        (if (and at first-at (romacs-agent-log--at<= first-at at) (romacs-agent-log--find-at at))
            (push event late)
          (push event above))))
    (dolist (event (nreverse late))
      (when-let* ((pos (romacs-agent-log--find-at (plist-get event :at))))
        (romacs-agent-log--insert-seam event pos)))
    (when inline-missing (setq romacs-agent-log--earlier-segments nil))
    (let ((more-after (or more romacs-agent-log--earlier-segments)))
      (romacs-agent-log--draw-above
       session (and more-after 'transcript)
       (lambda ()
         (dolist (seg inline-missing) (romacs-agent-log--draw-missing-segment seg))
         (romacs-agent-log--draw-page session harness (nreverse above)))))
    (unless more
      (romacs-agent-log--close-handle))))

(defun romacs-agent-log--draw-opened-logs (session harness opened &optional more-before)
  "Draw tail page OPENED `(EVENTS . HANDLE)' of HARNESS logs for SESSION,
with turns already enriched.  MORE-BEFORE keeps an earlier button
above even when HANDLE is nil.  Releases HANDLE on non-local exit."
  (pcase-let ((`(,events . ,handle) opened)
              (ready nil))
    (unwind-protect
        (progn
          (when handle
            (let ((inhibit-quit t)) (romacs-agent-log--keep-transcript handle harness)))
          (let ((has-more (or handle more-before)))
            (setq romacs-agent-log--from (and has-more 'transcript))
            (when has-more
              (romacs-agent-log--writing
                (save-excursion
                  (goto-char (point-min))
                  (insert (romacs-agent-log--earlier-line 'transcript)))))
            (romacs-agent-log--draw-page session harness events)
            (setq ready t)
            events))
      (unless ready (romacs-agent-log--close-transcript)))))

(defun romacs-agent-log--draw-segment-plan (session before harness opened missing failed-import)
  "Draw OPENED for SESSION, with earlier runs BEFORE and MISSING logs after.
Remember FAILED-IMPORT so Earlier does not report it twice."
  (setq romacs-agent-log--failed-import (plist-get failed-import :path))
  (when opened
    (unless (or (cdr opened) (seq-some #'romacs-agent-log--renderable-run-p before))
      (dolist (seg before) (romacs-agent-log--draw-missing-segment seg))
      (setq before nil))
    (romacs-agent-log--draw-opened-logs session harness opened before)
    (setq romacs-agent-log--earlier-segments before))
  (dolist (seg missing) (romacs-agent-log--draw-missing-segment seg)))

(defun romacs-agent-log--prepare-tail (session records running window)
  "Read just far enough into RECORDS to know whether WINDOW has an entry.
Continue from that record's state when drawing SESSION's RUNNING tail.
In particular, approvals must be drawn before their answers are replayed."
  (let ((scratch (romacs-agent-log--replay-copy session nil)) pending)
    (let ((romacs-agent-event-functions
           (list (lambda (_ event)
                   (dolist (draw (romacs-agent-log-ring-take window event)) (push draw pending))))))
      (while (and records (not (romacs-agent-log-ring-window-started window)))
        (let ((record (pop records)))
          (if (hash-table-p record) (romacs-agent-replay-record scratch record)
            (push 'close pending)
            (push record pending)))))
    (setq pending (nreverse pending))
    (lambda ()
      (let ((romacs-agent-log--replaying scratch))
        (romacs-agent-log-work-at-once
          (dolist (event pending)
            (if (eq event 'close) (romacs-agent-log--close-stream)
              (romacs-agent-log-draw session event)))))
      (romacs-agent-log--replay-ring session records running window scratch))))

(defun romacs-agent-log--replay-ring (session records &optional keep-stream window scratch)
  "Replay ring RECORDS into the current chat for SESSION; one that is an
event (a `large' record's) is drawn as it is.
When KEEP-STREAM is non-nil, leave any open streaming block unclosed.
WINDOW says which events to draw. SCRATCH may continue a prepared replay."
  (let* ((scratch (or scratch (romacs-agent-log--replay-copy session nil)))
         (buffer (current-buffer))
         (draw (lambda (event)
                 (let ((romacs-agent-log--replaying scratch))
                   (romacs-agent-log-draw session event)))))
    (let ((romacs-agent-event-functions
           (list (lambda (_ event)
                   (with-current-buffer buffer
                     (mapc draw (if window (romacs-agent-log-ring-take window event) (list event)))
                     (when-let* ((seq (plist-get event :seq)))
                       (romacs-agent-log--advance seq)))))))
      (romacs-agent-log-work-at-once
        (dolist (record records)
          (if (hash-table-p record)
              (romacs-agent-replay-record scratch record)
            (romacs-agent-log--close-stream)
            (romacs-agent-log-draw session record)))))
    (unless keep-stream (romacs-agent-log--close-stream))))

(defun romacs-agent-log--sync-asks (session)
  "What SESSION waits on now is what its chat shows waiting, whatever its
records drew: a block no longer waited on settled, one waited on drawn."
  (let ((approvals (romacs-agent-log-source-approvals romacs-agent-log--source session)))
    (dolist (id (mapcar #'romacs-agent-log-ask-id romacs-agent-log--asks))
      (unless (gethash id approvals)
        (romacs-agent-log--settle-ask id)
        ;; Said where it ended: what streams since goes on unbroken.
        (when-let* ((ended (romacs-agent-log--drop-ended id)))
          (romacs-agent-log--writing
            (save-excursion (goto-char (cdr ended)) (insert (romacs-agent-log--sealed (car ended)))))
          (romacs-agent-log-work-tell (cdr ended) (+ (cdr ended) (length (car ended)))))))
    (maphash (lambda (id request)
               (unless (romacs-agent-log--ask-of id)
                 (romacs-agent-log--ask-block (romacs-agent-log-source-request-event romacs-agent-log--source session id request))))
             approvals)))

(defun romacs-agent-log-earlier ()
  "Show the turns before those this chat shows, above them."
  (interactive nil romacs-agent-log-mode)
  (romacs-agent-log-source-earlier romacs-agent-log--source romacs-agent-log--session))

(defun romacs-agent-log--records-earlier (session end)
  "Draw SESSION's turns from its records before END above what the chat
shows; reaching their start, an imported session's harness transcript
above them, as a fill from the start draws it."
  (let* ((from (romacs-agent-tail-start session romacs-agent-log-turns romacs-agent-log-records end))
         (read (and (null from) (romacs-agent-log--imported-prefix session))))
    (romacs-agent-log--draw-above
     session (or from (cdr read))
     (lambda ()
       (when read (funcall (car read)))
       (romacs-agent-log--replay session from end)))))

(defvar romacs-agent-log-page-init-function nil
  "Function initializing the scratch buffer for `romacs-agent-log--draw-above'.
Set to `romacs-agent-log-mode' when `romacs-agent-log' is loaded.")

(defun romacs-agent-log--selection-index (meta)
  "Index the native prompt selections in ring META in wire order."
  (when-let* ((entries (gethash "selections" meta)))
    (let ((index (make-hash-table :test #'equal)))
      (dolist (entry (nreverse (append entries nil)))
        (push (romacs-agent--record-note-event (gethash "note" entry))
              (gethash (gethash "uuid" entry) index)))
      index)))

(defvar romacs-agent-log-prompts-drawn-function #'ignore
  "Function called in a chat whose `romacs-agent-log--prompts' were drawn
afresh or have those of earlier turns after them.
Set when `romacs-agent-log' is loaded.")

(defun romacs-agent-log--recall-moved (recalled)
  "RECALLED, the cells of the prompts M-p went through, as those of the
chat's prompts now, up to the same one; as it is while that is not drawn."
  (let* ((shown (car recalled)) (cells nil)
         (left (cl-count (car shown) recalled :key #'car :test #'equal)))
    (if (cl-tailp shown romacs-agent-log--prompts) recalled
      (cl-loop for cell on romacs-agent-log--prompts do (push cell cells)
               when (equal (car cell) (car shown)) do (cl-decf left)
               when (zerop left) return cells
               finally return recalled))))

(defun romacs-agent-log--draw-above (session from draw)
  "Put above what the current chat shows the turns DRAW draws of SESSION,
called in a chat of its own: the live end is untouched.  They begin at
FROM, nil at the session's start."
  (let* ((width (romacs-agent-log-fit-width))
         (text-map romacs-agent-log--text-map)
         (descriptive romacs-markdown-link-descriptive)
         (thinking nil) (prompts nil) (page nil)
         (text (with-temp-buffer
                 (if romacs-agent-log-page-init-function
                     (funcall romacs-agent-log-page-init-function)
                   (setq-local romacs-agent-log--thinking-display romacs-agent-log-thinking-display
                               romacs-agent-log--thinking-applied nil))
                 (romacs-agent-log-fit-to width)
                 (setq-local romacs-agent-log--text-map text-map
                             romacs-markdown-link-descriptive descriptive
                             romacs-agent-log--session session
                             romacs-agent-log--from from
                             romacs-agent-log--end (point-max-marker)
                             romacs-agent-log--input (point-max-marker))
                 (set-marker-insertion-type romacs-agent-log--end t)
                 (romacs-agent-log-work-at-once (funcall draw))
                 (romacs-agent-log--close-stream)
                 ;; Its last turn may go on below, with a step list of its own.
                 (romacs-agent-log-steps-end)
                 ;; No approval here offers its keys: one settled later
                 ;; is settled, and one still waited on has its block at
                 ;; the chat's end (`romacs-agent-log--sync-asks').
                 (dolist (id (mapcar #'romacs-agent-log-ask-id romacs-agent-log--asks)) (romacs-agent-log--settle-ask id))
                 (setq page (romacs-agent-log-work-carry)
                       thinking romacs-agent-log--thinking-applied prompts romacs-agent-log--prompts)
                 (buffer-substring (point-min) romacs-agent-log--end))))
    (when thinking (romacs-agent-log--ensure-thinking-display))
    ;; M-p may hold cells of the chat's own: they stay.
    (setq romacs-agent-log--prompts (nconc romacs-agent-log--prompts prompts))
    (funcall romacs-agent-log-prompts-drawn-function)
    (save-restriction
      (widen)
      (romacs-agent-log--writing
        (save-excursion
          (goto-char (romacs-agent-log--begin-at from))
          (let ((at (point)))
            (insert text)
            (funcall romacs-agent-log-places-changed-function t)
            (save-excursion (romacs-agent-log-work-adopt page at (copy-marker (point)))))
          ;; A rollback either side of the new page's start reaches over it.
          (romacs-agent-log-turns--dim-above (point)))))))

(provide 'romacs-agent-log-source)
;;; romacs-agent-log-source.el ends here
