;;; romacs-agent-line.el --- Lines written to an attached harness -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Write messages, driver steps and control lines to a session's harness
;; through its attachment (`romacs-agent--line'), and interrupt its turn.

;;; Code:
(require 'json)
(require 'romacs-mcp)
(require 'romacs-agent-core)
(require 'romacs-agent-drivers)
(require 'romacs-agent-journal)
(require 'romacs-agent-delivery)
(require 'romacs-agent-attach)

(defun romacs-agent--line (session object &optional journal)
  "Write OBJECT as one line to SESSION's harness.
With JOURNAL, require the current attachment and record JOURNAL.  Pass
OBJECT itself to journal a driver step unchanged.  Without JOURNAL a
control line can attach to a detached session whose supervisor still
runs.  Resume an ended session with `romacs-agent-resume'."
  (let ((connection (romacs-agent-connection session))
        ;; The harness's line is text inside the envelope: serialized once.
        (line (concat (json-serialize
                       (if (and journal (not (eq journal object)))
                           (romacs-mcp--object "write" (romacs-agent--json object) "journal" (romacs-agent--json journal))
                         (romacs-mcp--object "write" (romacs-agent--json object))))
                      "\n")))
    (cond ((process-live-p connection)
           (romacs-agent--write-line session connection line (unless (eq object journal) journal)))
          ;; Messages and driver steps stay on the checked attachment.
          (journal (user-error "Session %s is not attached: its message waits" (romacs-agent-title session)))
          ;; A stopped supervisor leaves its socket: only a connection says it listens.
          ((and (file-exists-p (romacs-agent-host-socket session)) (processp (romacs-agent--attach session 0)))
           (process-send-string (romacs-agent-connection session) line))
          (t (romacs-agent--message-ended session)))))

(defun romacs-agent-interrupt (session)
  "Interrupt SESSION's turn; queued messages stay.  A per-turn harness's
run ends (its supervisor journals the exit): the next message continues
its thread."
  (let ((connection (romacs-agent-connection session)))
    (unless (or (romacs-agent--per-turn-p session) (romacs-agent--control-ready-p session connection))
      (unless (or (process-live-p connection) (and (romacs-agent-host-socket session)
                                                   (processp (romacs-agent--attach session 0))))
        (romacs-agent--message-ended session))
      (user-error "Try interrupting again once the session catches up"))
    (let ((how (funcall (romacs-agent--harness-get session :interrupt) session))
          (turn (and (memq (romacs-agent-state session) '(running waiting-approval))
                     (romacs-agent-turns session))))
      (pcase how
        ;; The harness alone: the supervisor goes on to journal its exit.
        ('signal (when-let* (((process-live-p (romacs-agent-connection session)))
                             (pid (romacs-agent-harness-pid session)))
                   (signal-process pid 'TERM)))
        ('nil (user-error "Session %s has no turn to interrupt yet" (romacs-agent-title session)))
        (_ (prog1 (romacs-agent--line session how)
             (when (and turn (romacs-agent--control-ready-p session connection)
                        (memq (romacs-agent-state session) '(running waiting-approval))
                        (eql (romacs-agent-turns session) turn))
               (romacs-agent--apply-driver-state session (list :stopping-turn turn)))))))))

(provide 'romacs-agent-line)
;;; romacs-agent-line.el ends here
