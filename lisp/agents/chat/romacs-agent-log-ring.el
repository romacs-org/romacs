;;; romacs-agent-log-ring.el --- The part of a live ring a chat draws  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A chat opens on the last records its host's ring holds
;; (`romacs-agent-log-ring-snapshot') and reads earlier ones as asked, a
;; page at a time (romacs-agent-ring.el).
;;
;; A delta query answers the records asked for and, before them, the ones
;; they need to be decoded.  A window (`romacs-agent-log-ring-window')
;; says which events of such an answer to draw, so that pages meet with
;; nothing drawn twice or left out: it begins where an entry does, and a
;; call running where two pages meet is drawn by the later one.  A window
;; in which no entry begins has drawn nothing: a longer one is read
;; (`romacs-agent-log-ring-longer').

;;; Code:

(require 'cl-lib)
(require 'seq)

(require 'romacs-agent-ring)

(declare-function romacs-agent-seq "romacs-agent-core" (session))
(declare-function romacs-agent--fetch-ring "romacs-agent-journal" (session &optional query wait))
(declare-function romacs-agent--request-ring "romacs-agent-journal" (session query then))
(declare-function romacs-agent--ring-snapshot "romacs-agent-journal" (reply))

(defcustom romacs-agent-log-ring-records 200
  "How many of the records a live session's host holds its chat draws at a
time: as it opens, and for each page of earlier ones."
  :type 'natnum :group 'romacs-agent)

;; What a page draws

(cl-defstruct (romacs-agent-log-ring-window (:constructor romacs-agent-log-ring-window--make) (:copier nil))
  "What to draw of the ring records after seq AFTER.
STARTED says an entry has begun, at seq FIRST; CUT is the last seq left
to an earlier page.  HELD are the events since AFTER, newest first, while
none has.  Of calls, by their start events: OPEN run at AFTER, CALLS are
those of them drawn here, DRAWN those later pages drew, and AGAIN those
of DRAWN repeated here, over what a subagent did.  TEXT, a message begins
right after AFTER: its text is an entry."
  after cut held started first open calls drawn again text)

(defun romacs-agent-log-ring-window (after &optional later text)
  "A window on the ring records after seq AFTER, the page before window LATER.
AFTER nil, it is on all there is, and has begun.  TEXT, a message begins there."
  (romacs-agent-log-ring-window--make
   :after (or after 0) :cut (or after 0) :first (1+ (or after 0)) :started (null after) :text text
   :drawn (and later (append (romacs-agent-log-ring-window-calls later) (romacs-agent-log-ring-window-drawn later)))))

(defun romacs-agent-log-ring-rest (after)
  "A window on what goes on from seq AFTER, drawn up to there already."
  (romacs-agent-log-ring-window--make :after after :cut after :first (1+ after) :started t))

(defconst romacs-agent-log-ring--entries
  '(input arrival tool approval plan steps done error compacted rolled-back)
  "The types of the events that begin an entry of a chat.")

(defun romacs-agent-log-ring--split-held (held seq)
  "Split HELD, events newest first, into (OF-SEQ . BEFORE) at SEQ's own."
  (let ((mine (seq-take-while (lambda (event) (eql (plist-get event :seq) seq)) held)))
    (cons mine (nthcdr (length mine) held))))

(defun romacs-agent-log-ring--call-of (event starts)
  "The one of STARTS, calls' start events, that EVENT is of, or nil."
  (when-let* ((id (plist-get event :id)))
    (seq-find (lambda (start) (equal id (plist-get start :id))) starts)))

(defun romacs-agent-log-ring--note-open (window event)
  "Keep in WINDOW the calls still running at its AFTER, EVENT coming before."
  (when (eq (plist-get event :type) 'tool)
    (if (eq (plist-get event :state) 'started)
        (push event (romacs-agent-log-ring-window-open window))
      (setf (romacs-agent-log-ring-window-open window)
            (delq (romacs-agent-log-ring--call-of event (romacs-agent-log-ring-window-open window))
                  (romacs-agent-log-ring-window-open window))))))

(defun romacs-agent-log-ring--drawn-p (window start)
  "Whether a page after WINDOW drew the call START begins."
  (romacs-agent-log-ring--call-of start (romacs-agent-log-ring-window-drawn window)))

(defun romacs-agent-log-ring--begin (window events)
  "Say WINDOW's first entry begins with EVENTS; return what it draws:
the calls that run on into it, then EVENTS."
  (let ((ours (seq-remove (lambda (start) (romacs-agent-log-ring--drawn-p window start))
                          (reverse (romacs-agent-log-ring-window-open window)))))
    (setf (romacs-agent-log-ring-window-started window) t
          (romacs-agent-log-ring-window-held window) nil
          (romacs-agent-log-ring-window-first window) (plist-get (car events) :seq)
          (romacs-agent-log-ring-window-calls window) ours)
    (append ours events)))

(defun romacs-agent-log-ring--begins-p (window event)
  "Whether EVENT begins an entry in WINDOW, or goes on with a call it draws."
  (or (memq (plist-get event :type) romacs-agent-log-ring--entries)
      (and (romacs-agent-log-ring-window-text window) (memq (plist-get event :type) '(delta thinking))
           (not (plist-get event :parent)) (not (string-blank-p (or (plist-get event :text) ""))))
      (when-let* (((eq (plist-get event :type) 'tool-output))
                  (start (romacs-agent-log-ring--call-of event (romacs-agent-log-ring-window-open window))))
        (not (romacs-agent-log-ring--drawn-p window start)))))

(defun romacs-agent-log-ring--take-held (window event)
  "The events WINDOW draws at EVENT, when no entry has begun before it.
A record is drawn whole by one page: what it held with an entry's start
goes with it, and a message's end leaves all of its record behind."
  (pcase-let* ((seq (plist-get event :seq))
               (`(,mine . ,before) (romacs-agent-log-ring--split-held (romacs-agent-log-ring-window-held window) seq))
               (last (plist-get (car before) :seq))
               (ended (and last (seq-some (lambda (held) (eq (plist-get held :type) 'message-end))
                                          (car (romacs-agent-log-ring--split-held before last))))))
    (cond ((or ended (romacs-agent-log-ring--begins-p window event))
           (when last (setf (romacs-agent-log-ring-window-cut window) last))
           (romacs-agent-log-ring--begin window (reverse (cons event mine))))
          (t (push event (romacs-agent-log-ring-window-held window)) nil))))

(defun romacs-agent-log-ring--with-parent (window event)
  "EVENT, after its parent call's start when only a later page drew that:
what a subagent did in this page is under its call here too."
  (let ((parent (romacs-agent-log-ring--call-of (list :id (plist-get event :parent)) (romacs-agent-log-ring-window-drawn window))))
    (if (or (null parent) (memq parent (romacs-agent-log-ring-window-again window))) (list event)
      (push parent (romacs-agent-log-ring-window-again window))
      (list parent event))))

(defun romacs-agent-log-ring-take (window event)
  "The events, oldest first, WINDOW draws now that EVENT has come."
  (let ((seq (plist-get event :seq))
        (started (romacs-agent-log-ring-window-started window)))
    (cond ((null seq) (and started (list event)))
          ((<= seq (romacs-agent-log-ring-window-after window))
           (romacs-agent-log-ring--note-open window event)
           nil)
          ((and (eq (plist-get event :type) 'tool) (eq (plist-get event :state) 'started)
                (romacs-agent-log-ring--drawn-p window event))
           nil)
          (t (mapcan (lambda (event) (romacs-agent-log-ring--with-parent window event))
                     (if started (list event) (romacs-agent-log-ring--take-held window event)))))))

;; What a page reads

(defconst romacs-agent-log-ring-wait 0.5
  "How long, in seconds, a chat waits for its host as it is drawn: a host
that replays its records to an attachment answers only after them.")

(defun romacs-agent-log-ring--ask (session &optional wait)
  "What asks SESSION's host for a page (`romacs-agent-ring-page'), waiting
for it, WAIT seconds at most (`romacs-agent--fetch-ring')."
  (lambda (query then) (funcall then (romacs-agent--fetch-ring session query wait))))

(defun romacs-agent-log-ring--last (session ask then)
  "Call THEN with the last page of SESSION's ring, read by ASK, its :asked
the session's seq then: the page has all it was sent up to there."
  (let ((asked (romacs-agent-seq session)))
    (romacs-agent-ring-page ask nil romacs-agent-log-ring-records
                            (lambda (snap) (funcall then (and snap (append (list :asked asked) snap)))))))

(defun romacs-agent-log-ring-longer (window end)
  "How many records before seq END to read for WINDOW, which drew none."
  (let ((records (max 1 romacs-agent-log-ring-records)))
    (max (* 2 records) (+ records (- end (romacs-agent-log-ring-window-after window))))))

(defun romacs-agent-log-ring-snapshot (session)
  "The last `romacs-agent-log-ring-records' SESSION's host holds
\(`romacs-agent-ring-page'), or nil when it does not answer at once."
  (romacs-agent-log-ring--last session (romacs-agent-log-ring--ask session romacs-agent-log-ring-wait) #'identity))

(defun romacs-agent-log-ring-earlier (session window)
  "The page of SESSION's ring before WINDOW, or nil for no answer."
  (romacs-agent-ring-page (romacs-agent-log-ring--ask session)
                          (romacs-agent-log-ring-window-cut window) romacs-agent-log-ring-records #'identity))

(defun romacs-agent-log-ring-request (session query then)
  "Call THEN with SESSION's ring snapshot of QUERY, or with nil, not waiting
for it.  Return nil when it has no such host: THEN was called with nil."
  (or (romacs-agent--request-ring session query (lambda (reply) (funcall then (romacs-agent--ring-snapshot reply))))
      (progn (funcall then nil) nil)))

(defun romacs-agent-log-ring-await (session then)
  "Call THEN with what `romacs-agent-log-ring-snapshot' returns of SESSION,
as `romacs-agent-log-ring-request' does."
  (romacs-agent-log-ring--last session (apply-partially #'romacs-agent-log-ring-request session) then))

(defun romacs-agent-log-ring-selections (session)
  "The ring metadata of SESSION that lists the selections of its logged turns."
  (let ((meta (plist-get (romacs-agent--fetch-ring session '(:meta-only t)) :meta)))
    (if (and meta (eq (gethash "selections" meta 'unsaid) 'unsaid))
        ;; A host started before metadata listed them.
        (plist-get (romacs-agent--fetch-ring session) :meta)
      meta)))

(provide 'romacs-agent-log-ring)
;;; romacs-agent-log-ring.el ends here
