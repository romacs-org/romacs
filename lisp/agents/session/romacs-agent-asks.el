;;; romacs-agent-asks.el --- What a run asks of its user  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A request a run waits on, as its session keeps it: its id among
;; `romacs-agent-asks', and in one line what it asks, for a list to show
;; and an answer given there to be about.

;;; Code:

(require 'romacs-agent-core)
(require 'romacs-agent-journal)
(require 'romacs-truncate)

(defun romacs-agent--ask-says (event)
  "What EVENT, a request, asks in a line, as (TOOL . TEXT): the call it
wants to make, by what it acts on; TOOL nil for a question or a plan."
  (let ((input (plist-get event :input)) (questions (plist-get event :questions)))
    (cond (questions (cons nil (car (split-string (or (car-safe (car questions)) "") "\n" t))))
          ((plist-get event :plan) (cons nil nil))
          (t (cons (plist-get event :tool)
                   (when-let* (((hash-table-p input))
                               (text (cl-loop for key in '("command" "file_path" "path" "url" "query" "description")
                                              for value = (gethash key input)
                                              when (and (stringp value) (not (string-blank-p value))) return value)))
                     (romacs-first-line text)))))))

(defun romacs-agent--add-ask (session id event)
  "Let SESSION wait for the user's answer to request ID, which EVENT makes."
  (romacs-agent--set-asks session (cons id (romacs-agent-asks session)))
  (romacs-agent--apply-driver-state session (list :ask-says (cons id (romacs-agent--ask-says event))))
  (when (plist-get event :questions)
    (romacs-agent--set-questions session (cons id (romacs-agent-questions session)))))

(provide 'romacs-agent-asks)
;;; romacs-agent-asks.el ends here
