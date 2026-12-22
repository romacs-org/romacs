;;; romacs-agent-log-fill.el --- Draw a session's chat as it opens  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Fill a chat from where its session's records are, its end first, so it
;; costs the same however long the session is: a page of its harness's
;; logs or its journal, or the last records of a live host's ring
;; (romacs-agent-log-ring.el).  Those before them are drawn as asked.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-source)
(require 'romacs-agent-ring)
(require 'romacs-agent-log-ring)
(require 'romacs-agent-events)
(require 'romacs-agent-history-read)
(require 'romacs-agent-log-render)
(require 'romacs-agent-log-activity)

(declare-function romacs-agent--fetch-ring "romacs-agent-journal" (session &optional query wait))
(declare-function romacs-agent--live-host-p "romacs-agent-relay" (session))
(declare-function romacs-agent--ring-host-p "romacs-agent-journal" (session))
(declare-function romacs--harness-log-open "crates/romacs-vm/src/prims/agent_log.rs" (logs &optional harness))
(declare-function romacs--harness-log-fill "crates/romacs-vm/src/prims/agent_log.rs" (handle direction lines bytes scan))

;;; Windows

(defun romacs-agent-log--pos-anchor (pos)
  "Encode buffer position POS as an anchor surviving a transcript refill."
  (cond ((>= pos romacs-agent-log--input)
         (cons 'composer (- pos romacs-agent-log--input)))
        ((get-text-property pos 'romacs-agent-log-at)
         (cons 'at (get-text-property pos 'romacs-agent-log-at)))
        (t (cons 'line (line-number-at-pos pos)))))

(defun romacs-agent-log--resolve-anchor (anchor)
  "Resolve ANCHOR from `romacs-agent-log--pos-anchor' in the refilled chat."
  (pcase anchor
    (`(composer . ,off) (min (point-max) (+ romacs-agent-log--input (max 0 off))))
    (`(at . ,coord) (or (romacs-agent-log--find-at coord) (point-min)))
    (`(line . ,n)
     (save-excursion (goto-char (point-min)) (forward-line (max 0 (1- n))) (point)))
    (_ (point-max))))

(defun romacs-agent-log--save-windows ()
  "Capture point and each live window's scroll/point anchor before a refill."
  (cons (romacs-agent-log--pos-anchor (point))
        (mapcar (lambda (win)
                  (let* ((ws (window-start win))
                         (we (window-end win t))
                         (at-bottom (or (>= ws romacs-agent-log--end) (>= we romacs-agent-log--end))))
                    (list win (if at-bottom 'bottom (romacs-agent-log--pos-anchor ws))
                          (romacs-agent-log--pos-anchor (window-point win)))))
                (get-buffer-window-list (current-buffer) nil t))))

(defun romacs-agent-log--restore-windows (saved)
  "Restore point and window scroll/point positions from SAVED after a refill."
  (goto-char (romacs-agent-log--resolve-anchor (car saved)))
  (pcase-dolist (`(,win ,ws-anchor ,pt-anchor) (cdr saved))
    (when (and (window-live-p win) (eq (window-buffer win) (current-buffer)))
      (let ((pt (romacs-agent-log--resolve-anchor pt-anchor)))
        (if (eq ws-anchor 'bottom)
            (with-selected-window win
              (goto-char (point-max))
              (recenter -1)
              (goto-char pt))
          (set-window-start win (romacs-agent-log--resolve-anchor ws-anchor) t)
          (set-window-point win pt))))))

;;; A live host's ring

(defun romacs-agent-log--ring-plan (session meta)
  "SESSION's segment plan up to where the ring META describes begins."
  (romacs-agent-log--bound-plan
   (romacs-agent-history-segment-plan session t)
   (romacs-agent--value (gethash "logPath" meta)) (romacs-agent--value (gethash "logEnd" meta))
   (romacs-agent-harness-session session)))

(defun romacs-agent-log--draw-ring-tail (session snap running)
  "Draw SNAP, the last of SESSION's ring, whose turn is RUNNING; what is
before it is read as asked."
  (setq romacs-agent-log--ring (romacs-agent-log-ring-window (plist-get snap :after)))
  (romacs-agent-log--begin-at 'ring)
  (romacs-agent-log--replay-ring session (plist-get snap :records) running romacs-agent-log--ring))

(defun romacs-agent-log--fill-ring (session snap &optional awaited)
  "Fill the current chat for live ring SESSION from one atomic SNAP: its
records alone when they are the ring's last, more being before them.
Else reads `logPath' strictly up to SNAP's exact `logEnd' (earlier
segments whole), then replays SNAP's ring records with no overlap.
Then draws what the session was sent meanwhile; AWAITED, SNAP is not
waited for again when that cannot be read."
  (let* ((meta (plist-get snap :meta))
         (records (plist-get snap :records))
         (running (romacs-agent-log--ring-running-p meta)))
    (setq romacs-agent-log--selections (romacs-agent-log--selection-index meta))
    (if (plist-get snap :after)
        (romacs-agent-log--draw-ring-tail session snap running)
      (when-let* ((plan (romacs-agent-log--ring-plan session meta)))
        (romacs-agent-log--draw-segment-plan session plan))
      (when records
        (romacs-agent-log--replay-ring session records running)))
    (setq romacs-agent-log--seq (max romacs-agent-log--seq (gethash "seq" meta 0)))
    (let* ((blank (and romacs-agent-log--ring (not (romacs-agent-log-ring-window-started romacs-agent-log--ring))))
           (romacs-agent-log-ring-records (* (max 1 romacs-agent-log-ring-records) (if blank 2 1)))
           (longer (and blank (romacs-agent-log-ring-snapshot session))))
      ;; Unanswered, what is drawn stands: the line above it asks again.
      (if (null longer) (romacs-agent-log--fill-since session awaited)
        (romacs-agent-log--clear)
        (romacs-agent-log--fill-ring session longer awaited)))))

(defun romacs-agent-log--fill-since (session awaited)
  "Draw what live SESSION was sent while the current chat was drawn: its
last records afresh, unless AWAITED already, when those cannot be read."
  (let ((tries 3) (behind (lambda () (> (romacs-agent-seq session) romacs-agent-log--seq))))
    (while (and (funcall behind) (> tries 0))
      (setq tries (if (romacs-agent-log--catch-up session (romacs-agent-seq session)) (1- tries) 0)))
    (when (and (funcall behind) (not awaited)) (romacs-agent-log--await-ring session))
    (romacs-agent-log--sync-asks session)))

(defun romacs-agent-log--ring-running-p (meta)
  "Whether the turn of a ring of META goes on."
  (member (gethash "state" meta) '("running" "ask")))

(defun romacs-agent-log--redraw (fill)
  "Draw the current chat afresh, by calling FILL.
Preserves the composer draft and each window's scroll position and point."
  (let ((saved (romacs-agent-log--save-windows)))
    (romacs-agent-log--clear)
    (funcall fill)
    (romacs-agent-log--separator t)
    (romacs-agent-log--activity-refresh)
    (romacs-agent-log--restore-windows saved)
    (romacs-agent-log--header-show)))

(defun romacs-agent-log--await-ring (session)
  "Draw live SESSION's last records in the current chat once its host, busy
now, sends them.  Return nil when it has no such host."
  (let ((chat (current-buffer)) (token (list session)))
    (when (romacs-agent-log-ring-await
           session
           (lambda (snap)
             ;; Not before it is waited for, nor once the chat is drawn afresh.
             (when (and (buffer-live-p chat) (eq token (buffer-local-value 'romacs-agent-log--awaited chat)))
               (with-current-buffer chat
                 (setq romacs-agent-log--awaited nil)
                 (romacs-agent-log--awaited-came session snap)))))
      (setq romacs-agent-log--awaited token))))

(defun romacs-agent-log--awaited-came (session snap)
  "SESSION's host answered the current chat with SNAP, nil for no answer:
its line for earlier turns asks again then, unless the host is gone."
  (cond (snap (romacs-agent-log--redraw (lambda () (romacs-agent-log--fill-ring session snap t))))
        ((romacs-agent--live-host-p session)
         (setq romacs-agent-log--ring nil)
         (romacs-agent-log--begin-at 'ring))
        ((eq romacs-agent-log--filled t)
         (romacs-agent-log--redraw (lambda () (romacs-agent-log-source-fill romacs-agent-log--source session))))))

(defun romacs-agent-log--fill-live (session)
  "Fill the current chat with the last records live SESSION's ring holds, or
once its host answers.  Return nil, nothing drawn, when none has it."
  (if-let* ((snap (romacs-agent-log-ring-snapshot session)))
      (progn (romacs-agent-log--fill-ring session snap) t)
    (when (romacs-agent-log--await-ring session)
      (romacs-agent-log--begin-at 'ring)
      (romacs-agent-log--sync-asks session)
      t)))

(defun romacs-agent-log--catch-up (session upto)
  "Draw SESSION's records after those the chat shows, through seq UPTO, from
its host's ring.  Return nil, nothing drawn, when they are more than a
page or the ring no longer holds them all."
  (when-let* ((after romacs-agent-log--seq)
              ((<= (- upto after) romacs-agent-log-ring-records))
              (snap (romacs-agent--fetch-ring session (list :after after :upto upto) romacs-agent-log-ring-wait))
              (meta (plist-get snap :meta))
              ((romacs-agent-ring-holds-p meta (1+ after))))
    (romacs-agent-log--replay-ring session (plist-get snap :records) (romacs-agent-log--ring-running-p meta)
                                   (romacs-agent-log-ring-rest after))
    (setq romacs-agent-log--seq (max upto romacs-agent-log--seq))))

(defun romacs-agent-log-fill-gap (session last)
  "SESSION's host was found again, its records at seq LAST: draw in the
current chat those it missed, or, when it cannot go on from what it
shows, the last ones afresh."
  (unless (or romacs-agent-log--awaited (<= last romacs-agent-log--seq)
              (romacs-agent-log--catch-up session last))
    (if-let* ((snap (romacs-agent-log-ring-snapshot session)))
        (romacs-agent-log--redraw (lambda () (romacs-agent-log--fill-ring session snap)))
      (romacs-agent-log--await-ring session))))

;;; What is before it

(defun romacs-agent-log--ring-to-log (session meta)
  "Go on above the ring META describes, drawn whole, to SESSION's logs."
  (setq romacs-agent-log--ring nil
        romacs-agent-log--selections (when-let* ((said (romacs-agent-log-ring-selections session)))
                                       (romacs-agent-log--selection-index said))
        romacs-agent-log--earlier-segments (romacs-agent-log--ring-plan session meta))
  (and romacs-agent-log--earlier-segments 'transcript))

(defun romacs-agent-log--ring-earlier (session)
  "Draw the page of SESSION's ring before what the chat shows.  When the
host no longer holds what the chat drew, its logs do: draw it afresh."
  (when romacs-agent-log--awaited (user-error "This session's host is still to answer"))
  (let* ((later romacs-agent-log--ring)
         (live (and later (romacs-agent--live-host-p session)))
         (snap (and live (romacs-agent-log-ring-earlier session later))))
    (cond
     ((and live (null snap)) (user-error "This session's host did not answer: try again"))
     ((not (and snap (romacs-agent-log-ring-window-started later)
                (romacs-agent-ring-holds-p (plist-get snap :meta) (romacs-agent-log-ring-window-first later))))
      (romacs-agent-log--redraw (lambda () (romacs-agent-log-source-fill romacs-agent-log--source session))))
     ((null (plist-get snap :records))
      (setq romacs-agent-log--from (romacs-agent-log--ring-to-log session (plist-get snap :meta)))
      (if romacs-agent-log--from (romacs-agent-log--transcript-earlier session)
        (romacs-agent-log--draw-above session nil #'ignore)))
     (t (romacs-agent-log--draw-ring-page session snap later)))))

(defun romacs-agent-log--draw-ring-page (session snap later)
  "Draw SNAP, the page of SESSION's ring before window LATER; when no
entry begins in it, one twice as long."
  (let* ((after (plist-get snap :after))
         (window (romacs-agent-log-ring-window after later)))
    (romacs-agent-log--draw-above
     session (if after 'ring (romacs-agent-log--ring-to-log session (plist-get snap :meta)))
     (lambda () (romacs-agent-log--replay-ring session (plist-get snap :records) nil window)))
    (cond ((not (romacs-agent-log-ring-window-started window))
           (let ((romacs-agent-log-ring-records (* 2 (max 1 romacs-agent-log-ring-records))))
             (romacs-agent-log--ring-earlier session)))
          (after (setq romacs-agent-log--ring window)))))

;;; Logs, journals and old records

(defun romacs-agent-log--fill-journal (session)
  "Fill the current chat tail-first from SESSION's `journal.jsonl' via Rust.
Returns non-nil when `journal.jsonl' existed and was paged: not when an
imported session's holds no turn past SQLite's records
\(`romacs-agent-events-journal-page')."
  (when-let* ((dir (romacs-agent-dir session))
              (journal (expand-file-name "journal.jsonl" dir))
              ((and (file-exists-p journal) (not (file-directory-p journal))))
              (handle (condition-case nil (romacs--harness-log-open (list journal) 'journal) (error nil))))
    (let ((keep nil))
      (unwind-protect
          (let* ((page (apply #'romacs--harness-log-fill handle 'up romacs-agent-log--journal-budget))
                 (journal (romacs-agent-events-journal-page session (plist-get page :items) (plist-get page :hole)))
                 (sqlite-end (car journal))
                 (more (and (plist-get page :hole) (not sqlite-end)))
                 (items (if journal (cdr journal) (plist-get page :items))))
            ;; An imported session's journal with no turn past SQLite's:
            ;; SQLite's last turns are read, then its journal past them.
            (unless (and (car journal) (not (romacs-agent-events-journal-turn-p items)))
              (cond
               (more
                (setq keep t)
                (let ((inhibit-quit t)) (romacs-agent-log--keep-transcript handle 'journal))
                (romacs-agent-log--begin-at 'transcript))
               (sqlite-end (romacs-agent-log--begin-at sqlite-end)))
              (when (and (not more) (not sqlite-end) (romacs-agent-imported session))
                (romacs-agent-log-draw-imported session (romacs-agent-imported session)))
              (when items
                (romacs-agent-log--replay-ring
                 session (romacs-agent-events-journal-records items)
                 (memq (romacs-agent-state session) '(running waiting-approval))))
              (romacs-agent-log--sync-asks session)
              t))
        (unless keep (romacs-agent-history-close handle))))))

(defun romacs-agent-log--fill-unavailable (session)
  "Draw SESSION's missing-history note when its driver declares one."
  (when-let* (((not (romacs-agent-events-p session)))
              ((not (and (romacs-agent-dir session)
                         (file-exists-p (expand-file-name "journal.jsonl" (romacs-agent-dir session))))))
              (note (romacs-agent-history-unavailable-note session)))
    (romacs-agent-log--note '(:journal t) note)
    (romacs-agent-log--sync-asks session)
    t))

(cl-defmethod romacs-agent-log-source-fill ((_source romacs-agent-log-local-source) session)
  "Draw SESSION's last turns: from harness logs plus host ring for a live
ring host, from harness logs for a stored paged session, from `journal.jsonl'
via the Rust tail pager, else from legacy records."
  (let* ((live (romacs-agent--live-host-p session))
         (plan (unless live (romacs-agent-history-segment-plan session))))
    (cond
     ((and live (romacs-agent--ring-host-p session) (romacs-agent-log--fill-live session)))
     ((and plan (romacs-agent-log--draw-segment-plan session plan))
      (romacs-agent-log--sync-asks session))
     ((romacs-agent-log--fill-journal session))
     ((and (not live) (romacs-agent-log--fill-unavailable session)))
     (t
      (let* ((from (romacs-agent-tail-start session romacs-agent-log-turns romacs-agent-log-records)))
        (romacs-agent-log--begin-at from)
        ;; From its start: an imported session's harness transcript first.
        (when-let* (((null from)) (imported (romacs-agent-imported session)))
          (romacs-agent-log-draw-imported session imported))
        (romacs-agent-log--replay session from nil)
        (romacs-agent-log--sync-asks session))))))

(provide 'romacs-agent-log-fill)
;;; romacs-agent-log-fill.el ends here
