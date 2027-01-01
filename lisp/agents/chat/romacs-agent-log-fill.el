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
(require 'romacs-agent-log-foot)
(require 'romacs-agent-log-source)
(require 'romacs-agent-ring)
(require 'romacs-agent-log-ring)
(require 'romacs-agent-events)
(require 'romacs-agent-history-read)
(require 'romacs-agent-log-render)
(require 'romacs-agent-log-activity)
(require 'romacs-agent-composer)

(declare-function romacs-agent--fetch-ring "romacs-agent-journal" (session &optional query wait))
(declare-function romacs-agent--replaying-p "romacs-agent-core" (session))
(declare-function romacs-agent--live-host-p "romacs-agent-relay" (session))
(declare-function romacs-agent--ring-host-p "romacs-agent-journal" (session))
(declare-function romacs--harness-log-open "crates/romacs-vm/src/prims/agent_log.rs" (logs &optional harness))
(declare-function romacs--harness-log-fill "crates/romacs-vm/src/prims/agent_log.rs" (handle direction lines bytes scan))

(defvar-local romacs-agent-log--title nil "The title the chat's name was made from.")
(defvar-local romacs-agent-log--preparing nil
  "During a redraw, (EVENTS) received while the old chat is still visible.")

;;; Windows

(defun romacs-agent-log--activity-anchor (pos)
  "Keep a stable row identity at POS.  Local markers cannot survive a refill."
  (let ((anchor (romacs-agent-log-activity--anchor pos)))
    (if (markerp (car anchor)) (progn (set-marker (car anchor) nil) nil) anchor)))

(defun romacs-agent-log--pos-anchor (pos)
  "Encode buffer position POS as an anchor surviving a transcript refill."
  (cond ((>= pos romacs-agent-log--input)
         (cons 'composer (- pos romacs-agent-log--input)))
        ((get-text-property pos 'romacs-agent-log-at)
         (cons 'at (get-text-property pos 'romacs-agent-log-at)))
        (t (list 'line (line-number-at-pos pos) (romacs-agent-log--activity-anchor pos)))))

(defun romacs-agent-log--resolve-anchor (anchor)
  "Resolve ANCHOR from `romacs-agent-log--pos-anchor' in the refilled chat."
  (pcase anchor
    (`(composer . ,off) (min (point-max) (+ romacs-agent-log--input (max 0 off))))
    (`(at . ,coord) (romacs-agent-log-work-at (or (romacs-agent-log--find-at coord) (point-min))))
    (`(line ,n ,row)
     (or (romacs-agent-log-activity--resolve row)
         (romacs-agent-log-work-at (save-excursion (goto-char (point-min)) (forward-line (max 0 (1- n))) (point)))))
    (_ (point-max))))

(defun romacs-agent-log--save-windows ()
  "Capture point and each live window's scroll/point anchor before a refill."
  (cons (romacs-agent-log--pos-anchor (point))
        (mapcar (lambda (win)
                  (list win (if (romacs-agent-log-foot-at-end-p win) 'bottom (romacs-agent-log--pos-anchor (window-start win)))
                        (romacs-agent-log--pos-anchor (window-point win))))
                (get-buffer-window-list (current-buffer) nil t))))

(defun romacs-agent-log--restore-windows (saved)
  "Restore point and window scroll/point positions from SAVED after a refill."
  (goto-char (romacs-agent-log--resolve-anchor (car saved)))
  (pcase-dolist (`(,win ,ws-anchor ,pt-anchor) (cdr saved))
    (when (and (window-live-p win) (eq (window-buffer win) (current-buffer)))
      (let ((pt (romacs-agent-log--resolve-anchor pt-anchor)))
        (if (eq ws-anchor 'bottom)
            (romacs-agent-log-foot-show-end win)
          (romacs-agent-log-foot-start win (romacs-agent-log--resolve-anchor ws-anchor) t))
        (set-window-point win pt)))))

;;; A live host's ring

(defun romacs-agent-log--active-missing-p (entry log-path active-id)
  "Whether missing segment ENTRY names the live ring's active segment."
  (and (eq (plist-get entry :kind) 'missing)
       (let ((id (plist-get entry :id)))
         (or (and active-id (equal id active-id))
             (and (stringp log-path) id (string-suffix-p id (file-name-base log-path)))))))

(defun romacs-agent-log--plan-before-active (session plan &optional log-path)
  "SESSION's segment PLAN without its active segment, of LOG-PATH, when
that has no log."
  ;; Only the original tail can stand for the active segment.
  (if (romacs-agent-log--active-missing-p (car (last plan)) log-path (romacs-agent-harness-session session))
      (butlast plan)
    plan))

(defun romacs-agent-log--ring-plan (session meta)
  "SESSION's segment plan up to where the ring META describes begins."
  (let ((path (romacs-agent--value (gethash "logPath" meta))))
    (romacs-agent-history-bound-plan
     (romacs-agent-log--plan-before-active session (romacs-agent-history-segment-plan session t) path)
     path (romacs-agent--value (gethash "logEnd" meta)))))

(defun romacs-agent-log--prepare-plan (session plan &optional local)
  "Read back to SESSION's newest page in PLAN, keeping missing rows.
For a LOCAL chat with no page, prefer its journal when available."
  (let ((left (reverse plan)) run page empty missing skip-import)
    (while (and left (not page))
      (setq run (pop left))
      (let ((read (romacs-agent-history-open-run
                   run :session session :selections romacs-agent-log--selections)))
        (cond
         ((or (null read) (romacs-agent-history-failure-p read))
          (push (or read run) missing)
          (when empty (setq left nil))
          (when (and read local)
            (setq skip-import (or skip-import
                                  (romacs-agent-history-import-for
                                   session (plist-get run :harness) (car (plist-get run :paths)))))))
         ((or (car read) (cdr read)) (setq page read))
         ;; Only contiguous readable logs of one harness form a run.
         ;; A gap or a harness change ends an empty run.
         ((eq (plist-get run :harness) (plist-get (car left) :harness)) (setq empty t))
         (t (setq left nil)))))
    (let* ((before (nreverse left))
           (harness (plist-get run :harness))
           (backup (and local (not page)
                        (or (romacs-agent-log--fill-journal session skip-import)
                            (and (or (romacs-agent-events-p session) (romacs-agent-imported session))
                                 (romacs-agent-log--prepare-records session skip-import))))))
      (when (or plan backup)
        (cons (lambda ()
                (when backup (funcall (car backup)))
                (romacs-agent-log--draw-segment-plan session before harness page missing skip-import))
              (or (cdr page) (cdr backup)))))))

(defun romacs-agent-log--prepare-ring (session snap)
  "Find a nonblank tail before changing the chat, returning (DRAW . HANDLE)."
  (let* ((meta (plist-get snap :meta))
         (running (romacs-agent-log--ring-running-p meta))
         (records (plist-get snap :records))
         (after (plist-get snap :after))
         (window (and after (romacs-agent-log-ring-window after nil (plist-get snap :entry))))
         (tail (and window (romacs-agent-log--prepare-tail session records running window)))
         (blank (and window (not (romacs-agent-log-ring-window-started window))))
         (romacs-agent-log-ring-records
          (if blank (romacs-agent-log-ring-longer window (gethash "seq" meta 0)) romacs-agent-log-ring-records))
         (longer (and blank (romacs-agent-log-ring-snapshot session))))
    (if longer (romacs-agent-log--prepare-ring session longer)
      (let* ((selections (romacs-agent-log--selection-index meta))
             (logs (unless window
                     (let ((romacs-agent-log--selections selections))
                       (romacs-agent-log--prepare-plan session (romacs-agent-log--ring-plan session meta))))))
        (cons (lambda ()
                (romacs-agent-log--resume-tail selections window)
                (when logs (funcall (car logs)))
                (if tail
                    (funcall tail)
                  (when records (romacs-agent-log--replay-ring session records running)))
                (romacs-agent-log--advance (max (gethash "seq" meta 0) (or (plist-get snap :asked) 0))))
              (cdr logs))))))

(defun romacs-agent-log--fill-ring (session snap)
  "Fill the current chat from SESSION's SNAP, then catch up with the host."
  (funcall (car (romacs-agent-log--prepare-ring session snap)))
  (romacs-agent-log--go-on session 0))

(defun romacs-agent-log--ring-running-p (meta)
  "Whether the turn of a ring of META goes on."
  (member (gethash "state" meta) '("running" "ask")))

(defun romacs-agent-log--redraw (fill)
  "Draw the current chat afresh, by calling FILL.
Preserves the composer draft, the prompts whose records have not come,
each window's scroll position and point, and the active mark on a surviving row."
  (let ((saved (romacs-agent-log--save-windows))
        (selection (and (region-active-p) (romacs-agent-log--activity-anchor (mark)))))
    (romacs-agent-log-ahead-over
      (romacs-agent-log--clear)
      (funcall fill))
    (funcall romacs-agent-log-prompts-drawn-function)
    (romacs-agent-log--separator t)
    (romacs-agent-log--activity-refresh)
    (romacs-agent-log--restore-windows saved)
    (when selection
      (if-let* ((pos (romacs-agent-log-activity--resolve selection)))
          (set-marker (mark-marker) pos)
        (deactivate-mark)))
    (romacs-agent-log-activity--show-cursor)
    (romacs-list-highlight)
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
      (romacs-agent-log--resume-wait wait)
      (romacs-agent-log--draw-ended session))))

(defun romacs-agent-log--redraw-session (session &optional snap)
  "Prepare SESSION's log page before replacing the current chat from SNAP.
Keep the old view on quit, failure or a newer redraw."
  (let* ((chat (current-buffer))
         (wait romacs-agent-log--awaited)
         (pending (list (and wait (romacs-agent-log-fill-wait-events wait))))
         page)
    (setq romacs-agent-log--preparing pending)
    (unwind-protect
        (progn
          (setq page (if snap (romacs-agent-log--prepare-ring session snap)
                       (romacs-agent-log--prepare-local session nil)))
          (when (and (eq chat (current-buffer)) (eq session romacs-agent-log--session)
                     (eq pending romacs-agent-log--preparing))
            (setq romacs-agent-log--preparing nil)
            (romacs-agent-log--redraw
             (lambda ()
               (funcall (car page))
               (dolist (event (reverse (car pending))) (romacs-agent-log--draw-live session event snap))))
            (when snap
              (romacs-agent-log--go-on session 0)
              ;; Only unsequenced events have no record to bring them back
              ;; if catching up itself needs another redraw.
              (when-let* ((next romacs-agent-log--awaited))
                (setf (romacs-agent-log-fill-wait-events next)
                      (append (romacs-agent-log-fill-wait-events next)
                              (cl-remove-if (lambda (e) (plist-get e :seq)) (car pending))))))))
      (when (and (buffer-live-p chat) (eq pending (buffer-local-value 'romacs-agent-log--preparing chat)))
        (with-current-buffer chat (setq romacs-agent-log--preparing nil)))
      (romacs-agent-log-release-unclaimed chat (cdr page)))))

(defun romacs-agent-log--draw-ended (session)
  "Draw SESSION afresh in the current chat once its host is gone."
  (romacs-agent-log--redraw-session session))

(defun romacs-agent-log--only-text-p (session event)
  "Whether SESSION's EVENT, applied, brought the chat no more than text: a
stream's increment (`romacs-agent--increments') that leaves what the
separator says SESSION does.  What else the header and the queue's rows
show comes with an event of its own, or by the clock."
  (and (memq (plist-get event :type) romacs-agent--increments)
       (equal (romacs-agent-log--doing session) romacs-agent-log--state)))

(defun romacs-agent-log--draw-live (session event &optional snap)
  "Draw SESSION's live EVENT once and update the chat header.
During redraw from ring snapshot SNAP, leave jumps to
`romacs-agent-log--go-on'. A record may have arrived after the host
took the snapshot but before the redraw began."
  (let* ((seq (plist-get event :seq))
         (new (cond ((null seq) t)
                    (snap (= seq (1+ romacs-agent-log--seq)))
                    (t (> seq romacs-agent-log--seq)))))
    (when new
      (unless (and (eq session romacs-agent-log--session)
                   (equal (romacs-agent-title session) romacs-agent-log--title))
        (setq romacs-agent-log--title (romacs-agent-title session))
        (romacs-agent-log--set-session session))
      (romacs-agent-log-fill-live session event seq snap)
      (romacs-agent-composer-observe-event (current-buffer) session event))
    (unless (romacs-agent-log--only-text-p session event)
      (when new (romacs-agent-log--separator))
      (romacs-agent-log--header-show))
    (when (and new (eq (car romacs-agent-log--state) 'working)) (romacs-agent-log--tick-start))))

(defun romacs-agent-log-fill-live (session event seq &optional snap)
  "Draw or queue SESSION's new EVENT with record number SEQ, if any.
With SNAP, the ring still has to supply any missing records, even
when a detach notice has arrived in the meantime."
  ;; Keep the old view live if the read is quit. On success these
  ;; events follow the snapshot, subject to the same sequence check.
  (when romacs-agent-log--preparing (push event (car romacs-agent-log--preparing)))
  (pcase (plist-get event :type)
    ('ring-reattach (romacs-agent-log-fill-gap session (or (plist-get event :host-seq) 0)))
    ((guard romacs-agent-log--awaited) (romacs-agent-log-fill-meanwhile session event))
    ((guard (and seq (romacs-agent-log-fill-replay-p session))) (romacs-agent-log-fill-replayed session event))
    (_ (romacs-agent-log-draw session event)
       (cond ((and seq (plist-get event :last)) (romacs-agent-log--advance seq))
             ;; Its connection ended: all it heard is drawn, records
             ;; that say nothing at its end too.
             ((and (not snap) (null seq) (eq (romacs-agent-state session) 'detached)
                   (eq romacs-agent-log--source romacs-agent-log-local))
              (romacs-agent-log--advance (romacs-agent-seq session)))))))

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
   (apply-partially #'romacs-agent-log--redraw-session session)))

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
      (romacs-agent-log--advance last)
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
          ((eq end 'import) (romacs-agent-log--earlier-import session))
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
      (if (not live) (romacs-agent-log--redraw-session session)
        (if-let* ((latest (romacs-agent-log-ring-snapshot session)))
            (romacs-agent-log--redraw-session session latest)
          (romacs-agent-log--await-ring session))))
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

(defun romacs-agent-log--journal-before (session)
  "The segments whose logs come before SESSION's journal: those of the
harnesses it switched from, when its own keeps no log."
  (unless (or (romacs-agent-history-paged-p (romacs-agent-harness session))
              (romacs-agent-events-journal-whole-p session))
    (romacs-agent-log--plan-before-active session (romacs-agent-history-segment-plan session))))

(defun romacs-agent-log--prepare-import (session)
  "Prepare SESSION's import if its records start in this page."
  (when-let* ((import (romacs-agent-imported session)))
    (romacs-agent-log-prepare-imported session import)))

(defun romacs-agent-log--fill-journal (session &optional skip-import)
  "Prepare SESSION's journal as (DRAW . HANDLE).
With SKIP-IMPORT, omit the import already reported as a gap."
  (when-let* ((dir (romacs-agent-dir session))
              (journal (expand-file-name "journal.jsonl" dir))
              ((and (file-exists-p journal) (not (file-directory-p journal))))
              (handle (condition-case nil (romacs--harness-log-open (list journal) 'journal) (error nil))))
    (let (keep)
      (unwind-protect
          (let* ((page (romacs-agent-events-journal-read-page session handle romacs-agent-log--journal-budget))
                 (sqlite-end (plist-get page :sqlite-end))
                 (more (plist-get page :more))
                 (items (plist-get page :items))
                 (before (romacs-agent-log--journal-before session)))
            ;; The journal may have no turns past SQLite or the preceding logs.
            (unless (and (or sqlite-end (and before (not more) (not (romacs-agent--live-host-p session))))
                         (not (romacs-agent-events-journal-turn-p items)))
              (let ((import (unless (or more sqlite-end before skip-import) (romacs-agent-log--prepare-import session)))
                    (records (romacs-agent-events-journal-records items)))
                (setq keep more)
                (cons (lambda ()
                        (romacs-agent-log--keep-earlier-segments before)
                        (cond (more (romacs-agent-log--keep-transcript handle 'journal)
                                    (romacs-agent-log--begin-at 'transcript))
                              (sqlite-end (romacs-agent-log--begin-at sqlite-end))
                              (before (romacs-agent-log--begin-at 'transcript))
                              (import (romacs-agent-log-draw-prepared import)))
                        (when records
                          (romacs-agent-log--replay-ring
                           session records (memq (romacs-agent-state session) '(running waiting-approval)))))
                      (if more handle (cadr import))))))
        (unless keep (romacs-agent-history-close handle))))))

(defun romacs-agent-log--unavailable-note (session)
  "Prepare SESSION's fallback note before drawing can replace the chat."
  (unless (or (romacs-agent-events-p session)
              (and (romacs-agent-dir session)
                   (file-exists-p (expand-file-name "journal.jsonl" (romacs-agent-dir session)))))
    (romacs-agent-history-unavailable-note session)))

(defun romacs-agent-log--prepare-records (session &optional skip-import)
  "Read SESSION's legacy records with their imported prefix unless SKIP-IMPORT."
  (let* ((from (romacs-agent-tail-start session romacs-agent-log-turns romacs-agent-log-records))
         (draw (romacs-agent-log--replay session from nil t))
         (import (unless (or from skip-import) (romacs-agent-log--prepare-import session))))
    (cons (lambda ()
            (romacs-agent-log--begin-at from)
            (when import (romacs-agent-log-draw-prepared import))
            (funcall draw))
          (cadr import))))

(defun romacs-agent-log--prepare-local (session live)
  "Prepare SESSION's local tail, with LIVE indicating a running host."
  (let* ((plan (unless live (romacs-agent-history-segment-plan session)))
         (paged (romacs-agent-history-paged-p (romacs-agent--run-harness session)))
         (note (unless live (romacs-agent-log--unavailable-note session)))
         (page (or (and (not paged) (romacs-agent-log--fill-journal session))
                   (romacs-agent-log--prepare-plan session plan t)
                   (romacs-agent-log--prepare-records session))))
    (cons (lambda ()
            (funcall (car page))
            (save-restriction
              (widen)
              ;; Even an Earlier link on its own advances the transcript end.
              (when (and note (= (point-min) romacs-agent-log--end)
                         (not (romacs-agent--live-host-p session)))
                (romacs-agent-log--note '(:journal t) note))
              (when (and (eq (romacs-agent-state session) 'unstarted) (romacs-agent-reply session))
                (romacs-agent-log-draw session (list :type 'unstarted :text (romacs-agent-reply session)))))
            (romacs-agent-log--sync-asks session))
          (cdr page))))

(cl-defmethod romacs-agent-log-source-fill ((_source romacs-agent-log-local-source) session)
  "Draw SESSION's last turns from its ring, harness logs, journal or older records."
  (let ((live (romacs-agent--live-host-p session)))
    (unless (and live (romacs-agent--ring-host-p session) (romacs-agent-log--fill-live session))
      (funcall (car (romacs-agent-log--prepare-local session live))))))

(provide 'romacs-agent-log-fill)
;;; romacs-agent-log-fill.el ends here
