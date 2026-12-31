;;; romacs-agent-asks.el --- What a run asks of its user  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A request a run waits on, as its session keeps it: its id among
;; `romacs-agent-asks', and what it asks, for a list to show
;; and an answer given there to be about.  An approval's event registers
;; it or has the policy answer it, and its answer or its run's end lets it go.

;;; Code:

(require 'romacs-agent-core)
(require 'romacs-agent-journal)
(require 'romacs-agent-run-state)

(defvar romacs-agent--auto-answer-function nil
  "Function called with (SESSION REQUEST-ID) to answer an unasked approval.")

(defvar romacs-agent--forget-ask-function nil
  "Function called with (SESSION REQUEST-ID) to forget a parent approval notice.")

(defun romacs-agent--ask-says (event)
  "What EVENT asks as (TOOL TEXT KIND).
KIND is `command' for a whole command or `target' for a path or URL."
  (let ((input (plist-get event :input)) (questions (plist-get event :questions)) (tool (plist-get event :tool)))
    (cond (questions (list nil (car (split-string (or (car-safe (car questions)) "") "\n" t)) nil))
          ((plist-get event :plan) nil)
          ((hash-table-p input)
           (cl-loop for key in '("command" "file_path" "path" "url" "query" "description")
                    for value = (gethash key input)
                    when (and (stringp value) (not (string-blank-p value)))
                    return (list tool value
                                 (cond ((member key '("file_path" "path" "url")) 'target)
                                       ((plist-get event :whole-command) 'command)))
                    finally return (list tool)))
          (t (list tool)))))

(defun romacs-agent--add-ask (session id event)
  "Let SESSION wait for the user's answer to request ID, which EVENT makes."
  (romacs-agent--set-asks session (cons id (romacs-agent-asks session)))
  (romacs-agent--apply-driver-state session (list :ask-says (cons id (romacs-agent--ask-says event))))
  (when (plist-get event :questions)
    (romacs-agent--set-questions session (cons id (romacs-agent-questions session)))))

(defun romacs-agent--clear-approvals (session)
  "Forget and clear SESSION's pending approvals, asks and questions."
  (when romacs-agent--forget-ask-function
    (maphash (lambda (id _) (funcall romacs-agent--forget-ask-function session id))
             (romacs-agent-approvals session)))
  (clrhash (romacs-agent-approvals session))
  (romacs-agent--apply-driver-state session '(:asks nil :questions nil :turn-open nil)))

(defun romacs-agent--apply-approval-event (session event)
  "Register what the user must answer in EVENT or arrange the policy reply."
  (let ((id (plist-get event :request-id)))
    (if (romacs-agent--auto-answer-p session event)
        (when (and romacs-agent--auto-answer-function (romacs-agent--live-p session))
          (run-at-time 0 nil romacs-agent--auto-answer-function session id))
      (romacs-agent--add-ask session id event)
      (romacs-agent--set-run-state session 'waiting-approval))))

(defun romacs-agent--apply-answered-event (session id)
  "Remove request ID from SESSION's pending user answers."
  (let ((remaining (remove id (romacs-agent-asks session))))
    (romacs-agent--set-asks session remaining)
    (romacs-agent--set-questions session (remove id (romacs-agent-questions session)))
    (romacs-agent--set-run-state
     session (romacs-agent--approval-transition (romacs-agent-state session) remaining (romacs-agent-input-seq session)
                                                (romacs-agent-completed-seq session)
                                                (plist-get (romacs-agent-driver-state session) :turn-open)))))

(provide 'romacs-agent-asks)
;;; romacs-agent-asks.el ends here
