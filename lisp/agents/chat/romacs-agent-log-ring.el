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
;; call is drawn by the page its result is in.

;;; Code:

(require 'cl-lib)
(require 'seq)

(declare-function romacs-agent--fetch-ring "romacs-agent-journal" (session &optional query))

(defcustom romacs-agent-log-ring-records 800
  "How many of the records a live session's host holds its chat draws at a
time: as it opens, and for each page of earlier ones."
  :type 'natnum :group 'romacs-agent)

(cl-defstruct (romacs-agent-log-ring-window (:constructor romacs-agent-log-ring-window--make) (:copier nil))
  "What to draw of the ring records after seq AFTER.
CUT is the last seq left to an earlier page.  HELD are the events since
AFTER, newest first, while no entry has begun; STARTED says one has.
FIRST is the seq of the first event drawn past AFTER, the next one until
then.  CALLS are the ids of the calls drawn from before AFTER; those in
DRAWN a later page drew."
  after cut held started first calls drawn)

(defun romacs-agent-log-ring-window (after &optional later)
  "A window on the ring records after seq AFTER, the page before window LATER."
  (romacs-agent-log-ring-window--make
   :after after :cut after :first (1+ after)
   :drawn (and later (append (romacs-agent-log-ring-window-calls later) (romacs-agent-log-ring-window-drawn later)))))

(defconst romacs-agent-log-ring--entries
  '(input arrival tool approval plan done error compacted rolled-back)
  "The types of the events that begin an entry of a chat.")

(defun romacs-agent-log-ring--split-held (held seq)
  "Split HELD, events newest first, into (OF-SEQ . BEFORE) at SEQ's own."
  (let ((mine (seq-take-while (lambda (event) (eql (plist-get event :seq) seq)) held)))
    (cons mine (nthcdr (length mine) held))))

(defun romacs-agent-log-ring--begin (window events)
  "Say WINDOW's first entry begins with EVENTS, and return them."
  (setf (romacs-agent-log-ring-window-started window) t
        (romacs-agent-log-ring-window-held window) nil
        (romacs-agent-log-ring-window-first window) (plist-get (car events) :seq))
  events)

(defun romacs-agent-log-ring--take-held (window event)
  "The events WINDOW draws at EVENT, when no entry has begun before it.
A record is drawn whole by one page: what it held with an entry's start
goes with it, and a message's end leaves all of its record behind."
  (pcase-let* ((seq (plist-get event :seq))
               (`(,mine . ,before) (romacs-agent-log-ring--split-held (romacs-agent-log-ring-window-held window) seq))
               (last (plist-get (car before) :seq))
               (ended (and last (seq-some (lambda (held) (eq (plist-get held :type) 'message-end))
                                          (car (romacs-agent-log-ring--split-held before last))))))
    (cond ((or ended (memq (plist-get event :type) romacs-agent-log-ring--entries))
           (when last (setf (romacs-agent-log-ring-window-cut window) last))
           (romacs-agent-log-ring--begin window (reverse (cons event mine))))
          (t (push event (romacs-agent-log-ring-window-held window)) nil))))

(defun romacs-agent-log-ring-take (window event)
  "The events, oldest first, WINDOW draws now that EVENT has come."
  (let ((seq (plist-get event :seq))
        (call (and (eq (plist-get event :type) 'tool) (plist-get event :id))))
    (cond ((and call (member call (romacs-agent-log-ring-window-drawn window))) nil)
          ((null seq) (and (romacs-agent-log-ring-window-started window) (list event)))
          ((<= seq (romacs-agent-log-ring-window-after window))
           (when (and call (eq (plist-get event :state) 'started))
             (push call (romacs-agent-log-ring-window-calls window))
             (list event)))
          ((romacs-agent-log-ring-window-started window) (list event))
          (t (romacs-agent-log-ring--take-held window event)))))

(defun romacs-agent-log-ring-rest (window)
  "The events WINDOW still held at the end of its records, oldest first:
all since its AFTER, when one message fills it."
  (when-let* ((held (romacs-agent-log-ring-window-held window)))
    (romacs-agent-log-ring--begin window (reverse held))))

(defun romacs-agent-log-ring--after (first end)
  "The seq a page ending at END reads after, of a ring holding FIRST on;
nil when it reads all that is before END."
  (let ((after (- end romacs-agent-log-ring-records)))
    (and (integerp first) (<= first after) after)))

(defun romacs-agent-log-ring-snapshot (session)
  "SESSION's ring snapshot (`romacs-agent--fetch-ring'), of its last
records alone when it holds more than `romacs-agent-log-ring-records':
its :after is then the seq they follow.  Nil for none."
  (when-let* ((meta (plist-get (romacs-agent--fetch-ring session '(:meta-only t)) :meta)))
    (let* ((after (romacs-agent-log-ring--after (gethash "firstSeq" meta) (gethash "seq" meta 0)))
           (tail (and after (romacs-agent--fetch-ring session (list :after after :upto most-positive-fixnum)))))
      ;; Logged and let go since: what is left is no more than was asked.
      (if (and tail (romacs-agent-log-ring-holds-p tail (1+ after)))
          (append (list :after after) tail)
        (romacs-agent--fetch-ring session)))))

(defun romacs-agent-log-ring-holds-p (snap seq)
  "Whether the ring SNAP is of still holds what it had from SEQ on."
  (let ((first (gethash "firstSeq" (plist-get snap :meta))))
    (and (integerp first) (<= first seq))))

(defun romacs-agent-log-ring-earlier (session window)
  "SESSION's ring snapshot of the page before WINDOW, its :after the seq
that page follows, nil at the ring's start.  Nil for no answer; without
:records when nothing is before WINDOW there any more."
  (let* ((cut (romacs-agent-log-ring-window-cut window))
         (snap (romacs-agent--fetch-ring session '(:meta-only t)))
         (first (and snap (gethash "firstSeq" (plist-get snap :meta)))))
    (if (not (and (integerp first) (<= first cut)))
        snap
      (let ((after (romacs-agent-log-ring--after first cut)))
        (when-let* ((page (romacs-agent--fetch-ring session (list :after (or after (max 0 (1- first))) :upto cut))))
          ;; A page's own says nothing of these: its chat may go on to the log.
          (puthash "selections" (gethash "selections" (plist-get snap :meta)) (plist-get page :meta))
          (append (list :after after) page))))))

(provide 'romacs-agent-log-ring)
;;; romacs-agent-log-ring.el ends here
