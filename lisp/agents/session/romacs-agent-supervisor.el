;;; romacs-agent-supervisor.el --- Decide a supervisor's start and stop from plain values -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; Purity: core

;;; Commentary:
;; How a session's supervisor is tracked, what a pending stop does next and
;; what a launch past its deadline means.  The callers read the facts, own the
;; timers and tables, and act.

;;; Code:

(defun romacs-agent--host-tracking (system tracked)
  "How a supervisor started on SYSTEM is run and tracked.
TRACKED is non-nil when the start must be tracked.  On macOS
\(`darwin') it is `supervisor' when TRACKED: started directly, ready and
stopped by its verified supervisor record; else `direct'.  Elsewhere it
is `unit' when TRACKED: a user unit or no start; else `unit-or-setsid'."
  (if (eq system 'darwin)
      (if tracked 'supervisor 'direct)
    (if tracked 'unit 'unit-or-setsid)))

(defun romacs-agent--stop-action (cancelled attached state tries)
  "Choose how to stop a supervisor in STATE, or nil to let the request expire.
A CANCELLED task stays eligible after detaching.  An ordinary stop
requires the original connection still ATTACHED, but can wait for the
supervisor during startup.  TRIES is nil on the initial request."
  (cond ((or cancelled attached) 'stop)
        ((and (null tries) (eq state 'starting)) 'wait)))

(defun romacs-agent--next-stop-retry (tries expected limit)
  "Return the next retry count, `exhausted', or nil to let the stop expire.
Start with LIMIT tries only for an EXPECTED supervisor.  Once retrying,
keep counting down TRIES even if the attachment disappears."
  (cond ((eql tries 0) 'exhausted)
        ((or tries expected) (1- (or tries limit)))))

(defun romacs-agent--stop-step (target live check unit)
  "What a pending stop for TARGET does now, or nil to let it expire.
TARGET is `wait' for a starting supervisor, else the original connection.
LIVE is the live connection, if any.  CHECK is nil before an attempt, t
after one, `success' after its UNIT was stopped."
  (when (if live (or (eq target 'wait) (eq target live))
          (or (and (eq target 'wait) (not (eq check 'success)))
              (and (not check) (not unit))))
    (cond (check 'retry)
          (unit 'unit)
          ((not (eq target 'wait)) 'target)
          (live 'attached)
          (t 'detached))))

(defun romacs-agent--overdue-launch (state ran)
  "What a launch past its deadline is, or nil if STATE says it came up.
`lost' when no run began, `silent' when one did (RAN) and never came up."
  (cond ((eq state 'starting) (if ran 'silent 'lost))
        ((and (eq state 'detached) (not ran)) 'lost)))

(provide 'romacs-agent-supervisor)
;;; romacs-agent-supervisor.el ends here
