;;; romacs-agent-log-fill.el --- Draw a session's chat as it opens  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Fill a chat from where its session's records are, its end first, so it
;; costs the same however long the session is: a page of its harness's
;; logs or its journal, and the last records of a live host's ring.  A
;; ring that holds more is drawn behind the chat (romacs-agent-log-rest.el).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-source)
(require 'romacs-agent-log-rest)
(require 'romacs-agent-events)
(require 'romacs-agent-history-read)
(require 'romacs-agent-log-render)
(require 'romacs-agent-log-activity)

(declare-function romacs-agent--fetch-ring "romacs-agent-journal" (session &optional query wait))
(declare-function romacs-agent--ring-first "romacs-agent-journal" (meta))
(declare-function romacs-agent--ring-ask-p "romacs-agent-journal" (record))
(declare-function romacs-agent--ring-covers-p "romacs-agent-journal" (meta after asks))
(declare-function romacs-agent--live-host-p "romacs-agent-relay" (session))
(declare-function romacs-agent--ring-host-p "romacs-agent-journal" (session))
(declare-function romacs--harness-log-open "crates/romacs-vm/src/prims/agent_log.rs" (logs &optional harness))
(declare-function romacs--harness-log-fill "crates/romacs-vm/src/prims/agent_log.rs" (handle direction lines bytes scan))

(defconst romacs-agent-log-fill-records 200
  "The most records of a live ring drawn at once, whatever they draw: a few
hundredths of a second's.")

(defconst romacs-agent-log-fill-wait 0.5
  "The longest, in seconds, a chat waits for its live host to answer before
it draws the session behind itself: a host answers at once but while it
replays its records to an attachment.")

(defconst romacs-agent-log-fill-first 100
  "How many of a long turn's last records are drawn first, and more, up to
`romacs-agent-log-fill-records', when these do not fill the screen: a
record can be a word of a message or a call's whole output.")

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
    (`(back . ,n) (max (point-min) (- romacs-agent-log--end n)))
    (`(line . ,n)
     (save-excursion (goto-char (point-min)) (forward-line (max 0 (1- n))) (point)))
    (_ (point-max))))

(defun romacs-agent-log--back-anchor (pos)
  "Encode position POS as an anchor surviving more text above it."
  (if (>= pos romacs-agent-log--input) (cons 'composer (- pos romacs-agent-log--input))
    (cons 'back (- romacs-agent-log--end pos))))

(defun romacs-agent-log--save-windows (anchor)
  "Capture point and each live window's scroll/point anchor before a refill,
positions encoded by ANCHOR."
  (cons (funcall anchor (point))
        (mapcar (lambda (win)
                  (let* ((ws (window-start win))
                         (we (window-end win t))
                         (at-bottom (or (>= ws romacs-agent-log--end) (>= we romacs-agent-log--end))))
                    (list win (if at-bottom 'bottom (funcall anchor ws))
                          (funcall anchor (window-point win)))))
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

(defun romacs-agent-log--refilled (session saved)
  "SESSION's chat was drawn again: what it waits on, its separator and
activity shown, its windows put back as SAVED."
  (romacs-agent-log--sync-asks session)
  (romacs-agent-log--separator t)
  (romacs-agent-log--activity-refresh)
  (romacs-agent-log--restore-windows saved)
  (romacs-agent-log--header-show))

;;; A live host's ring

(defun romacs-agent-log--ring (session &optional query)
  "SESSION's ring snapshot QUERY bounds, or nil when its host sends none
within `romacs-agent-log-fill-wait'."
  (romacs-agent--fetch-ring session query romacs-agent-log-fill-wait))

(defun romacs-agent-log--fill-ring (session snap)
  "Fill the current chat for live ring SESSION from one atomic SNAP: its
harness's logs up to where the ring begins, then the ring's records,
with no overlap.  What came of SESSION meanwhile is drawn after them, or
behind the chat with all of it (`romacs-agent-log-fill-gap')."
  (let ((meta (plist-get snap :meta)))
    (romacs-agent-log--draw-logs session meta)
    (romacs-agent-log--replay-ring session (plist-get snap :records) t)
    (romacs-agent-log--ring-drawn meta)
    (romacs-agent-log--sync-asks session)
    ;; Its host sends more as these are read, unseen by a chat not filled.
    (while (and (not (eq romacs-agent-log--from 'filling)) (not romacs-agent-log--filling)
                (< romacs-agent-log--seq (romacs-agent-seq session)))
      (romacs-agent-log-fill-gap session (romacs-agent-seq session)))))

(defun romacs-agent-log--catch-up (session upto)
  "Draw SESSION's records after those the chat shows, through seq UPTO, from
its host's ring.  Return nil, nothing drawn, when they are many or the
ring no longer holds them all."
  (let ((after romacs-agent-log--seq))
    (or (<= upto after)
        (when-let* (((<= (- upto after) romacs-agent-log-fill-records))
                    (snap (romacs-agent-log--ring session (list :after after :upto upto)))
                    ((romacs-agent--ring-covers-p
                      (plist-get snap :meta) after
                      (and (plist-get snap :records) (cl-every #'romacs-agent--ring-ask-p (plist-get snap :records))))))
          (romacs-agent-log--replay-ring session (plist-get snap :records) t after)
          (setq romacs-agent-log--seq (max upto romacs-agent-log--seq))
          t))))

(defun romacs-agent-log--draw-tail (session snap last)
  "Draw the end of ring SNAP, SESSION's records up to seq LAST: enough of
them to fill a screen, by what the first of them came to."
  (let* ((records (plist-get snap :records)) (count romacs-agent-log-fill-first)
         (draw (lambda () (romacs-agent-log--replay-ring session records t (- last count))
                 (count-lines (point-min) romacs-agent-log--end)))
         (lines (funcall draw)) (most romacs-agent-log-fill-records))
    (while (and (< lines (frame-height)) (< count most))
      (setq count (if (< lines 4) most (min most (ceiling (* count 1.25 (frame-height)) lines))))
      (romacs-agent-log--clear)
      (setq lines (funcall draw))))
  (romacs-agent-log--ring-drawn (plist-get snap :meta) last))

(defun romacs-agent-log--fill-tail (session last)
  "Show live SESSION's last records, up to seq LAST, in the current chat, the
rest drawn behind it.  Return nil when its host sent none."
  (when-let* ((snap (romacs-agent-log--ring session (list :after (- last romacs-agent-log-fill-records) :upto last))))
    (romacs-agent-log--draw-tail session snap last)
    (romacs-agent-log--fill-behind session)
    t))

(defun romacs-agent-log--fill-behind (session)
  "Draw all of live SESSION behind the current chat, which shows its end or
nothing yet.  Return nil when no ring host has it."
  (romacs-agent-log--begin-at 'filling)
  (romacs-agent-log--sync-asks session)
  (romacs-agent-log-rest-start session #'romacs-agent-log--back-anchor))

(defun romacs-agent-log-fill-rest (session)
  "Draw the rest of the live turn whose end SESSION's chat shows."
  (when romacs-agent-log--filling (user-error "The rest of this turn is being drawn"))
  (unless (romacs-agent-log-rest-start session #'romacs-agent-log--back-anchor)
    ;; Its host is gone: its records are all in its harness's logs.
    (let ((saved (romacs-agent-log--save-windows #'romacs-agent-log--back-anchor)))
      (romacs-agent-log--clear)
      (romacs-agent-log-source-fill romacs-agent-log--source session)
      (romacs-agent-log--refilled session saved))))

(defun romacs-agent-log--fill-live (session)
  "Fill the current chat from live SESSION's ring: all of a short one, the end
of a long one first, or what a host busy now sends later.  Return nil,
nothing drawn, when no ring host has it."
  (let* ((meta (plist-get (romacs-agent-log--ring session '(:meta-only t)) :meta))
         (first (and meta (romacs-agent--ring-first meta))) (last (and first (gethash "seq" meta))))
    (or (cond ((and last (> (- last first) romacs-agent-log-fill-records))
               (romacs-agent-log--fill-tail session last))
              (meta (when-let* ((snap (romacs-agent-log--ring session)))
                      (romacs-agent-log--fill-ring session snap)
                      t)))
        (romacs-agent-log--fill-behind session)
        (progn (romacs-agent-log--clear) nil))))

(defun romacs-agent-log-fill-gap (session last)
  "SESSION's records are at seq LAST: draw in the current chat those it
missed, or, when they are many or the ring no longer holds them, all of
them behind it, the draft and each window's place kept."
  (cond (romacs-agent-log--filling
         (when (> last romacs-agent-log--seq) (romacs-agent-log-rest-reach romacs-agent-log--filling last)))
        ((romacs-agent-log--catch-up session last))
        ((romacs-agent-log-rest-start session (if (eq romacs-agent-log--from 'filling) #'romacs-agent-log--back-anchor
                                                #'romacs-agent-log--pos-anchor)))
        (t (romacs-agent-log--begin-at 'filling))))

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
