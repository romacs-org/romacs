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
(require 'romacs-agent-log-ahead)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-source)
(require 'romacs-agent-ring)
(require 'romacs-agent-log-ring)
(require 'romacs-agent-events)
(require 'romacs-agent-history-read)
(require 'romacs-agent-log-render)
(require 'romacs-agent-log-activity)

(declare-function romacs-agent--fetch-ring "romacs-agent-journal" (session &optional query wait))
(declare-function romacs-agent--replaying-p "romacs-agent-core" (session))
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

(defun romacs-agent-log--active-missing-p (entry log-path active-id)
  "Whether missing segment ENTRY names the live ring's active segment."
  (and (eq (plist-get entry :kind) 'missing)
       (let ((id (plist-get entry :id)))
         (or (and active-id (equal id active-id))
             (and (stringp log-path) id (string-suffix-p id (file-name-base log-path)))))))

(defun romacs-agent-log--ring-plan (session meta)
  "SESSION's segment plan up to where the ring META describes begins."
  (let ((plan (romacs-agent-history-segment-plan session t))
        (path (romacs-agent--value (gethash "logPath" meta))))
    ;; Only the original tail can stand for the live segment.
    (when (romacs-agent-log--active-missing-p (car (last plan)) path (romacs-agent-harness-session session))
      (setq plan (butlast plan)))
    (romacs-agent-history-bound-plan plan path (romacs-agent--value (gethash "logEnd" meta)))))

(defun romacs-agent-log--draw-ring-tail (session snap running)
  "Draw SNAP, the last of SESSION's ring, whose turn is RUNNING; what is
before it is read as asked."
  (setq romacs-agent-log--ring (romacs-agent-log-ring-window (plist-get snap :after) nil (plist-get snap :entry)))
  (romacs-agent-log--begin-at 'ring)
  (romacs-agent-log--replay-ring session (plist-get snap :records) running romacs-agent-log--ring))

(defun romacs-agent-log--fill-ring (session snap)
  "Fill the current chat for live ring SESSION from one atomic SNAP: its
records alone when they are the ring's last, more being before them.
Else reads `logPath' strictly up to SNAP's exact `logEnd' (earlier
segments whole), then replays SNAP's ring records with no overlap.
Then goes on with what the session was sent meanwhile."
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
    (setq romacs-agent-log--seq (max romacs-agent-log--seq (gethash "seq" meta 0) (or (plist-get snap :asked) 0)))
    (let* ((blank (and romacs-agent-log--ring (not (romacs-agent-log-ring-window-started romacs-agent-log--ring))))
           (romacs-agent-log-ring-records
            (if blank (romacs-agent-log-ring-longer romacs-agent-log--ring (gethash "seq" meta 0)) romacs-agent-log-ring-records))
           (longer (and blank (romacs-agent-log-ring-snapshot session))))
      ;; Unanswered, what is drawn stands: the line above it asks again.
      (if (null longer) (romacs-agent-log--go-on session 0)
        (romacs-agent-log--clear)
        (romacs-agent-log--fill-ring session longer)))))

(defun romacs-agent-log--ring-running-p (meta)
  "Whether the turn of a ring of META goes on."
  (member (gethash "state" meta) '("running" "ask")))

(defun romacs-agent-log--redraw (fill)
  "Draw the current chat afresh, by calling FILL.
Preserves the composer draft, the prompts whose records have not come,
and each window's scroll position and point."
  (let ((saved (romacs-agent-log--save-windows)))
    (romacs-agent-log-ahead-over
      (romacs-agent-log--clear)
      (funcall fill))
    (funcall romacs-agent-log-prompts-drawn-function)
    (romacs-agent-log--separator t)
    (romacs-agent-log--activity-refresh)
    (romacs-agent-log--restore-windows saved)
    (romacs-agent-log--header-show)))

(defun romacs-agent-log--fill-live (session)
  "Fill the current chat with the last records live SESSION's ring holds, or
once its host answers.  Return nil, nothing drawn, when none has it."
  (if-let* ((snap (romacs-agent-log-ring-snapshot session)))
      (progn (romacs-agent-log--fill-ring session snap) t)
    (when (romacs-agent-log--await-ring session)
      (romacs-agent-log--begin-at 'ring)
      (romacs-agent-log--sync-asks session)
      t)))

;; Behind its host

;; A host that replays its records to an attachment answers nothing until
;; it has, and a session goes on as its chat is drawn.  Records that come
;; past some the chat lacks are not drawn: it reads all of them in order.

(cl-defstruct (romacs-agent-log-fill-wait (:constructor romacs-agent-log-fill-wait--make) (:copier nil))
  "A chat behind its host: AGAIN asks for what it lacks once more, the last
ask UNANSWERED or not; EVENTS came meanwhile that are of no record, newest
first; ASKS, the requests shown that come after what it lacks, (ID START
. END), START and END markers around each, answered since or not."
  again unanswered events asks)

(defconst romacs-agent-log-fill--again 2
  "Seconds after which a host that did not answer is asked again.")

(defun romacs-agent-log--wait ()
  "Mark the current chat as one behind its host; return its wait."
  (or romacs-agent-log--awaited (setq romacs-agent-log--awaited (romacs-agent-log-fill-wait--make))))

(defun romacs-agent-log--while-waiting (fn)
  "A function that calls FN with its arguments in the current chat, which
waits for its host, unless it does no more or was drawn afresh since."
  (let ((chat (current-buffer)) (wait (romacs-agent-log--wait)))
    (lambda (&rest args)
      (when (and (buffer-live-p chat) (eq wait (buffer-local-value 'romacs-agent-log--awaited chat)))
        (with-current-buffer chat (apply fn args))))))

(defun romacs-agent-log--ask-host (session ask then)
  "Ask SESSION's host for what the current chat lacks, and wait for it:
ASK does, given a function to call with a ring snapshot or nil, and
returns nil when it could not.  THEN is called with the snapshot.
Return nil, nothing waited for, when that host is gone."
  (let* ((wait (romacs-agent-log--wait)) (asking t)
         (came (romacs-agent-log--while-waiting
                (lambda (snap)
                  (cond (asking)
                        (snap (setf (romacs-agent-log-fill-wait-unanswered wait) nil)
                              (funcall then snap))
                        (t (romacs-agent-log--unanswered session))))))
         (asked (funcall ask came)))
    (setq asking nil)
    (setf (romacs-agent-log-fill-wait-again wait) (lambda () (romacs-agent-log--ask-host session ask then)))
    (cond (asked)
          ;; Not reached, but not known to be gone: it may be yet.
          ((romacs-agent--live-host-p session) (romacs-agent-log--unanswered session) t)
          (t (setq romacs-agent-log--awaited nil)))))

(defun romacs-agent-log--unanswered (session)
  "SESSION's host did not answer the current chat: it is asked again, or,
gone, its logs are read.  Meanwhile the chat shows what is waited on."
  (if (not (romacs-agent--live-host-p session)) (romacs-agent-log--draw-ended session)
    (setf (romacs-agent-log-fill-wait-unanswered romacs-agent-log--awaited) t)
    (run-at-time romacs-agent-log-fill--again nil
                 (romacs-agent-log--while-waiting (lambda () (romacs-agent-log--ask-again session))))
    (romacs-agent-log--show-asks session)))

(defun romacs-agent-log--show-asks (session)
  "Show what SESSION waits on in the current chat, which waits for the
records before it."
  (let ((shown (copy-sequence romacs-agent-log--asks)))
    (romacs-agent-log--sync-asks session)
    (dolist (ask (cl-set-difference romacs-agent-log--asks shown))
      (push (cons (romacs-agent-log-ask-id ask)
                  (cons (copy-marker (romacs-agent-log-ask-start ask)) (copy-marker (romacs-agent-log-ask-end ask))))
            (romacs-agent-log-fill-wait-asks romacs-agent-log--awaited)))))

(defun romacs-agent-log--drop-early-asks ()
  "Take off the current chat the requests it shows before the records that
come before them, answered or not.  Return non-nil when there were any."
  (when-let* ((wait romacs-agent-log--awaited) (early (romacs-agent-log-fill-wait-asks wait)))
    (setf (romacs-agent-log-fill-wait-asks wait) nil)
    (pcase-dolist (`(,id ,start . ,end) early)
      (romacs-agent-log--writing (delete-region start end))
      (set-marker start nil)
      (set-marker end nil)
      (setq romacs-agent-log--asks (delq (romacs-agent-log--ask-of id) romacs-agent-log--asks)))
    t))

(defun romacs-agent-log--draw-missed (session records running after)
  "Draw RECORDS, which SESSION's chat lacks past seq AFTER, above what it
shows already that comes after them.  RUNNING, they end in a turn."
  (let ((asks (romacs-agent-log--drop-early-asks)))
    (romacs-agent-log-ahead-over
      (romacs-agent-log--replay-ring session records running (romacs-agent-log-ring-rest after))
      (when asks (romacs-agent-log--show-asks session)))))

(defun romacs-agent-log--ask-again (session)
  "Ask SESSION's host again for what the current chat, which waits, lacks."
  (let ((wait romacs-agent-log--awaited))
    (unless (funcall (romacs-agent-log-fill-wait-again wait))
      (setq romacs-agent-log--awaited wait)
      (romacs-agent-log--draw-ended session))))

(defun romacs-agent-log--redraw-waited (session fill)
  "Draw SESSION afresh in the current chat by calling FILL, then what came
as it waited for its host."
  (let ((events (romacs-agent-log-fill-wait-events romacs-agent-log--awaited)))
    (romacs-agent-log--redraw
     (lambda ()
       (funcall fill)
       (dolist (event (reverse events)) (romacs-agent-log-draw session event))
       (when romacs-agent-log--awaited (setf (romacs-agent-log-fill-wait-events romacs-agent-log--awaited) events))))))

(defun romacs-agent-log--draw-ended (session)
  "Draw SESSION, its host gone, afresh in the current chat, which waits."
  (romacs-agent-log--redraw-waited
   session (lambda () (romacs-agent-log-source-fill romacs-agent-log--source session))))

(defun romacs-agent-log-fill-meanwhile (session event)
  "SESSION's EVENT came as the current chat waits for its host.  One of a
record is drawn with those before it, but a request once the host does
not answer: the user can."
  (romacs-agent-log-ahead-heard event)
  (cond ((null (plist-get event :seq))
         (push event (romacs-agent-log-fill-wait-events romacs-agent-log--awaited))
         (romacs-agent-log-draw session event))
        ((romacs-agent-log-fill-wait-unanswered romacs-agent-log--awaited) (romacs-agent-log--show-asks session))))

(defun romacs-agent-log--await-ring (session)
  "Draw live SESSION's last records in the current chat once its host sends
them.  Return nil when it has no such host."
  (romacs-agent-log--ask-host
   session (apply-partially #'romacs-agent-log-ring-await session)
   (lambda (snap) (romacs-agent-log--redraw-waited session (lambda () (romacs-agent-log--fill-ring session snap))))))

(defun romacs-agent-log--go-on (session upto &optional later)
  "Draw what SESSION was sent past what the current chat shows, seq UPTO at
least, from its host's ring: a page now, unless LATER or its host is
slow, and each other as it comes."
  (let* ((after romacs-agent-log--seq) (end (max upto (romacs-agent-seq session)))
         (query (list :after after :upto (min end (+ after (max 1 romacs-agent-log-ring-records)))))
         (then (lambda (snap) (romacs-agent-log--went-on session upto query snap))))
    (if (<= end after)
        (progn (setq romacs-agent-log--awaited nil)
               ;; A replay has yet to say what the session waits on, at
               ;; its end (`romacs-agent-log-fill-gap').
               (unless (romacs-agent--replaying-p session) (romacs-agent-log--sync-asks session)))
      (if-let* ((snap (and (not later) (romacs-agent--fetch-ring session query romacs-agent-log-ring-wait))))
          (funcall then snap)
        (romacs-agent-log--or-ended
         session (romacs-agent-log--ask-host session (apply-partially #'romacs-agent-log-ring-request session query) then))))))

(defun romacs-agent-log--went-on (session upto query snap)
  "Draw SNAP, the page of SESSION's records QUERY asked for, after what the
current chat shows, and go on to seq UPTO.  The chat is drawn afresh when
the ring no longer holds all of them: the logs do."
  (let ((meta (plist-get snap :meta)) (after (plist-get query :after)) (last (plist-get query :upto)))
    (if (not (romacs-agent-ring-holds-p meta (1+ after)))
        (romacs-agent-log--or-ended session (romacs-agent-log--await-ring session))
      (romacs-agent-log--draw-missed session (plist-get snap :records)
                                     (or (< last (gethash "seq" meta 0)) (romacs-agent-log--ring-running-p meta))
                                     after)
      (setq romacs-agent-log--seq (max last romacs-agent-log--seq))
      (if (<= (max upto (romacs-agent-seq session)) romacs-agent-log--seq) (romacs-agent-log--go-on session upto)
        (run-at-time 0 nil (romacs-agent-log--while-waiting (lambda () (romacs-agent-log--go-on session upto t))))))))

(defun romacs-agent-log--or-ended (session asked)
  "Draw SESSION afresh in the current chat, once it is drawn, unless ASKED
says that its host was asked for what the chat lacks: it is gone."
  (unless asked
    (run-at-time 0 nil (romacs-agent-log--while-waiting (lambda () (romacs-agent-log--draw-ended session))))))

(defun romacs-agent-log-fill-replay-p (session)
  "Whether what SESSION says now is a ring host's replay: that has not the
turns its harness logged since, so a chat asks for what it lacks itself."
  (when (romacs-agent--replaying-p session)
    (let ((process (romacs-agent-connection session)))
      ;; Its host's file is read once a connection, not for each event.
      (unless (process-get process 'romacs-agent-log-replay)
        (process-put process 'romacs-agent-log-replay (if (romacs-agent--ring-host-p session) 'ring 'journal)))
      (eq (process-get process 'romacs-agent-log-replay) 'ring))))

(defun romacs-agent-log-fill-replayed (session event)
  "SESSION's EVENT comes in a replay: the current chat waits for its record
and those before it."
  (romacs-agent-log--go-on session (plist-get event :seq) t)
  (when romacs-agent-log--awaited (romacs-agent-log-fill-meanwhile session event)))

(defun romacs-agent-log-fill-gap (session last)
  "SESSION's host was found again, its records at seq LAST, all it had sent
replayed: draw in the current chat those it missed."
  (unless romacs-agent-log--awaited
    (romacs-agent-log--go-on session last)
    (unless romacs-agent-log--awaited (romacs-agent-log--sync-asks session))))

;;; What is before it

(defun romacs-agent-log--ring-to-log (session meta)
  "Go on above the ring META describes, drawn whole, to SESSION's logs."
  (setq romacs-agent-log--ring nil
        romacs-agent-log--selections (when-let* ((said (romacs-agent-log-ring-selections session)))
                                       (romacs-agent-log--selection-index said))
        romacs-agent-log--earlier-segments (romacs-agent-log--ring-plan session meta))
  (and romacs-agent-log--earlier-segments 'transcript))

(cl-defmethod romacs-agent-log-source-earlier ((_source romacs-agent-log-local-source) session)
  "Draw SESSION's turns before those the chat shows from its records, or
from the harness transcript above them."
  (let ((end romacs-agent-log--from))
    (cond ((null end) (user-error "This chat shows the session from its start"))
          ((eq end 'ring) (romacs-agent-log--ring-earlier session))
          ((eq end 'transcript) (romacs-agent-log--transcript-earlier session))
          (t (romacs-agent-log--records-earlier session end)))))

(defun romacs-agent-log--ring-earlier (session)
  "Draw the page of SESSION's ring before what the chat shows.  When the
host no longer holds what the chat drew, its logs do: draw it afresh."
  (when romacs-agent-log--awaited
    (user-error "This session's host is still to answer"))
  (let* ((later romacs-agent-log--ring)
         (live (romacs-agent--live-host-p session))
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
entry begins in it, a longer one."
  (let* ((after (plist-get snap :after))
         (window (romacs-agent-log-ring-window after later (plist-get snap :entry))))
    (romacs-agent-log--draw-above
     session (if after 'ring (romacs-agent-log--ring-to-log session (plist-get snap :meta)))
     (lambda () (romacs-agent-log--replay-ring session (plist-get snap :records) nil window)))
    (cond ((not (romacs-agent-log-ring-window-started window))
           (let ((romacs-agent-log-ring-records (romacs-agent-log-ring-longer window (romacs-agent-log-ring-window-cut later))))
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
          (let* ((page (romacs-agent-events-journal-read-page session handle romacs-agent-log--journal-budget))
                 (sqlite-end (plist-get page :sqlite-end))
                 (more (plist-get page :more))
                 (items (plist-get page :items)))
            ;; An imported session's journal with no turn past SQLite's:
            ;; SQLite's last turns are read, then its journal past them.
            (unless (and sqlite-end (not (romacs-agent-events-journal-turn-p items)))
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
