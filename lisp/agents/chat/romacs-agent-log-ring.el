;;; romacs-agent-log-ring.el --- The part of a live ring a chat draws  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A ring host keeps every record of a turn until its harness has logged
;; it: a long turn's are many megabytes.  A chat opens on the last of them
;; (`romacs-agent-log-ring-snapshot') and reads earlier ones as asked.
;;
;; A delta query answers the records asked for and, before them, the ones
;; they need to be decoded.  A window (`romacs-agent-log-ring-window')
;; says which events of such an answer to draw, so that pages meet with
;; nothing drawn twice or left out: it begins where an entry does, and a
;; call running where two pages meet is drawn by the later one.  A window
;; in which no entry begins has drawn nothing: read twice as many records.

;;; Code:

(require 'cl-lib)
(require 'seq)

(declare-function romacs-agent--fetch-ring "romacs-agent-journal" (session &optional query))

(defcustom romacs-agent-log-ring-records 800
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
of DRAWN repeated here, over what a subagent did."
  after cut held started first open calls drawn again)

(defun romacs-agent-log-ring-window (after &optional later)
  "A window on the ring records after seq AFTER, the page before window LATER.
AFTER nil, it is on all there is, and has begun."
  (romacs-agent-log-ring-window--make
   :after (or after 0) :cut (or after 0) :first (1+ (or after 0)) :started (null after)
   :drawn (and later (append (romacs-agent-log-ring-window-calls later) (romacs-agent-log-ring-window-drawn later)))))

(defconst romacs-agent-log-ring--entries
  '(input arrival tool approval plan done error compacted rolled-back)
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

(defun romacs-agent-log-ring--after (first end)
  "The seq a page ending at END reads after, of a ring holding FIRST on;
nil when it reads all that is before END."
  (let ((after (- end (max 1 romacs-agent-log-ring-records))))
    (and (integerp first) (<= first after) after)))

(defun romacs-agent-log-ring-holds-p (snap seq)
  "Whether the ring SNAP is of still holds what it had from SEQ on."
  (let ((first (gethash "firstSeq" (plist-get snap :meta))))
    (and (integerp first) (<= first seq))))

(defun romacs-agent-log-ring-snapshot (session)
  "SESSION's ring snapshot (`romacs-agent--fetch-ring'), of its last
records alone when it holds more than `romacs-agent-log-ring-records':
its :after is then the seq they follow.  Nil for none."
  (when-let* ((meta (plist-get (romacs-agent--fetch-ring session '(:meta-only t)) :meta)))
    (let* ((after (romacs-agent-log-ring--after (gethash "firstSeq" meta) (gethash "seq" meta 0)))
           (tail (and after (romacs-agent--fetch-ring session (list :after after :upto most-positive-fixnum)))))
      (cond ((and after (null tail)) nil)
            ((and after (romacs-agent-log-ring-holds-p tail (1+ after))) (append (list :after after) tail))
            ;; Logged and let go since: what is left is no more than was asked.
            (t (romacs-agent--fetch-ring session))))))

(defun romacs-agent-log-ring--page (session snap cut)
  "The page of SESSION's ring up to seq CUT, SNAP saying what it holds.
As `romacs-agent-log-ring-earlier'."
  (let ((first (gethash "firstSeq" (plist-get snap :meta))))
    (if (not (romacs-agent-log-ring-holds-p snap cut))
        (list :meta (plist-get snap :meta))
      (let* ((after (romacs-agent-log-ring--after first cut))
             (from (or after (max 0 (1- first))))
             (page (romacs-agent--fetch-ring session (list :after from :upto cut))))
        (cond ((null page) nil)
              ((romacs-agent-log-ring-holds-p page (1+ from)) (append (list :after after) page))
              ;; It let some of that go meanwhile, and answered with none.
              (t (romacs-agent-log-ring--page session page cut)))))))

(defun romacs-agent-log-ring-earlier (session window)
  "SESSION's ring snapshot of the page before WINDOW, its :after the seq
that page follows, nil at the ring's start.  Nil for no answer; without
:records when nothing is before WINDOW there any more."
  (when-let* ((snap (romacs-agent--fetch-ring session '(:meta-only t))))
    (romacs-agent-log-ring--page session snap (romacs-agent-log-ring-window-cut window))))

(defun romacs-agent-log-ring-selections (session)
  "The ring metadata of SESSION that lists the selections of its logged turns."
  (let ((meta (plist-get (romacs-agent--fetch-ring session '(:meta-only t)) :meta)))
    (if (and meta (eq (gethash "selections" meta 'unsaid) 'unsaid))
        ;; A host started before metadata listed them.
        (plist-get (romacs-agent--fetch-ring session) :meta)
      meta)))

(provide 'romacs-agent-log-ring)
;;; romacs-agent-log-ring.el ends here
