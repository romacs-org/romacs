;;; romacs-mcp-deferred.el --- The states of a deferred MCP request  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Purity: core

;;; Commentary:
;; A deferred request is polled until it has an answer.  A poll can wait,
;; and other turns then wake, withdraw or close the same request.  This
;; decides what each event does to it.  romacs-mcp-peer.el keeps the
;; entries and carries out the effects.

;;; Code:

(cl-defstruct (romacs-mcp--entry (:type list) (:copier nil)
                                 (:constructor romacs-mcp--make-entry))
  "An admitted request.  Keep the plain list shared by the index and polls
across reloads.  SLOT holds the poll function while idle, else its phase:
  :running  a turn is in its poll
  :again    the same, and a wake came meanwhile
  :retired  answered or dropped, for good"
  request id slot modern deadline cleanup)

(defun romacs-mcp-deferred--phase (slot)
  "The phase that SLOT of an entry says: its keyword, else `idle'."
  (if (keywordp slot) slot 'idle))

(defun romacs-mcp-deferred--next (phase event)
  "Return (NEW-PHASE . EFFECTS) for EVENT in PHASE, or nil when it changes nothing.
EVENT is one of
  `poll'    a pass found the request due and its peer alive
  `wake'    a wake's pass met a request with a deadline
  `empty'   the poll returned with no answer
  `answer'  the poll returned an answer, or failed
  `leave'   the turn is leaving the poll, however it ended
  `retire'  the request was withdrawn or its peer closed.
EFFECTS are in order: `poll' calls the poll, `cleanup' releases what the
request holds, `send' answers it."
  (pcase (cons event phase)
    ('(poll . idle) '(:running poll))
    ('(wake . :running) '(:again))
    ('(empty . :running) '(idle))
    ('(empty . :again) '(:running poll))
    (`(answer . ,(or :running :again)) '(:retired cleanup send))
    (`(leave . ,(or :running :again)) '(idle))
    (`(retire . ,(or 'idle :running :again)) '(:retired cleanup))))

(defun romacs-mcp-deferred--due-p (which deadline)
  "Whether the pass WHICH asks a request with DEADLINE, or nil for none.
The `clock' asks those without one, `woken' those with one, nil all."
  (or (null which) (eq which (if deadline 'woken 'clock))))

(defun romacs-mcp-deferred--timing (entries now)
  "Return (CLOCKED . ALARM-DELAY), what the idle ENTRIES need at time NOW.
CLOCKED is non-nil when one has no deadline.  ALARM-DELAY is the seconds
to the earliest deadline, 0 when past, or nil without one."
  (let (clocked earliest)
    (dolist (entry entries)
      (when (eq (romacs-mcp-deferred--phase (romacs-mcp--entry-slot entry)) 'idle)
        (if-let* ((deadline (romacs-mcp--entry-deadline entry)))
            (setq earliest (min deadline (or earliest deadline)))
          (setq clocked t))))
    (cons clocked (and earliest (max 0 (- earliest now))))))

(provide 'romacs-mcp-deferred)
;;; romacs-mcp-deferred.el ends here
