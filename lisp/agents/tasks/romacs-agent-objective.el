;;; romacs-agent-objective.el --- What a session works on now  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A session keeps the title it was given while its work moves on.  Its
;; objective says in one line what it does now.  The session's agent
;; writes it with romacs_task_objective, romacs_task_list shows it beside
;; the title and titleContains finds it.  It is kept with the session's
;; options in its manifest, so a restart, renewal or switch keeps it.
;; Nothing is taken from a transcript.

;;; Code:

(require 'subr-x)
(require 'romacs-mcp)
(require 'romacs-agent-core)
(require 'romacs-agent-state)
(require 'romacs-agent-relay)

(defconst romacs-agent-objective-max 200
  "The most characters of a session's objective.")

(defun romacs-agent-set-objective (session text)
  "Make TEXT, on one line, what SESSION works on now, and return it.
A blank TEXT clears it and returns nil.  Its title stays."
  (let ((line (string-join (split-string (substring-no-properties text)) " ")))
    (when (length> line romacs-agent-objective-max)
      (user-error "An objective has at most %d characters, not %d" romacs-agent-objective-max (length line)))
    (let ((objective (unless (string-empty-p line) line)))
      (romacs-agent--set-options
       session (append (and objective (list :objective objective))
                       (romacs-agent--without (romacs-agent-options session) '(:objective))))
      objective)))

(defun romacs-agent-tools--objective (arguments)
  "Set the calling session's objective from ARGUMENTS and say it."
  (romacs-mcp-check-instance arguments)
  (let* ((id (or (romacs-agent-tools--caller) (user-error "This caller is no session: only a session has an objective")))
         (session (or (romacs-agent-get id) (user-error "No task %s" id)))
         (text (gethash "objective" arguments)))
    (unless (stringp text) (user-error "objective must be a string"))
    (let ((objective (romacs-agent-set-objective session text)))
      (romacs-mcp--object "taskId" id "title" (romacs-agent-title session) "objective" (or objective :null)))))

(romacs-mcp-register-tool
 "romacs_task_objective"
 "Say in one short line (at most 200 characters) what your own session works on now, e.g. \"Rewrite the regexp engine\". \
Set it when you start and again when your work moves on: it replaces the last one, and an empty one clears it. Your title stays. \
Other sessions read it in romacs_task_list and find you by it with titleContains, so put nothing private in it."
 (romacs-mcp--schema '(("instance" . "string") ("objective" . "string")) '("objective"))
 #'romacs-agent-tools--objective)

(provide 'romacs-agent-objective)
;;; romacs-agent-objective.el ends here
