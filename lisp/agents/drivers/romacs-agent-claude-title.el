;;; romacs-agent-claude-title.el --- Name a new Claude Code session -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Claude Code names a conversation only when asked.  The driver asks
;; once, as the first prompt is read, and keeps the prompt as the title
;; if no name comes back.

;;; Code:

(require 'romacs-agent-core)
(require 'romacs-agent-line)
(require 'romacs-agent-claude-decode)
(require 'romacs-agent-claude-messages)

(defcustom romacs-agent-claude-auto-title t
  "Ask Claude Code to name new, automatically titled sessions.
This uses one extra, small model request in the first turn.  If it
fails, the first prompt remains the title."
  :type 'boolean :group 'romacs-agent)

(defun romacs-agent--claude-title-request (session prompt)
  "The request for a title for SESSION from its first PROMPT."
  (romacs-agent--claude-request
   (format "%s%d" romacs-agent--claude-title-prefix (romacs-agent-request-id session))
   "generate_session_title" "description" prompt "persist" t))

(defun romacs-agent--claude-title-on-event (session event)
  "Ask for SESSION's title when EVENT reports the first prompt to name it.
Written beside its turn, not as a startup step: no message waits for it."
  (when-let* (((eq (romacs-agent-harness session) 'claude))
              ((eq (romacs-agent--own-type session event) 'handshake))
              (prompt (plist-get (plist-get event :state) :naming)))
    (romacs-agent--apply-driver-state session '(:naming nil))
    (when (and romacs-agent-claude-auto-title (romacs-agent--live-p session)
               (eq (romacs-agent-title-auto session) 'prompt))
      (with-demoted-errors "romacs-agent: asking for a title: %S"
        (romacs-agent--line session (romacs-agent--claude-title-request session prompt))))))

(add-hook 'romacs-agent-event-functions #'romacs-agent--claude-title-on-event)

(provide 'romacs-agent-claude-title)
;;; romacs-agent-claude-title.el ends here
