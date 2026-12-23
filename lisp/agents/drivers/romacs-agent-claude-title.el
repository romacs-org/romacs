;;; romacs-agent-claude-title.el --- Name a new Claude Code session -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Claude Code names a conversation only when asked.  The driver asks
;; once, as the first prompt is read, and keeps the prompt as the title
;; if no name comes back.

;;; Code:

(require 'romacs-agent-core)
(require 'romacs-agent-claude-decode)
(require 'romacs-agent-claude-messages)

(defcustom romacs-agent-claude-auto-title t
  "Ask Claude Code to name new, automatically titled sessions.
This uses one extra, small model request in the first turn.  If it
fails, the first prompt remains the title."
  :type 'boolean :group 'romacs-agent)

(defun romacs-agent--claude-title-next (session state)
  "Return the naming request SESSION's STATE wants, if it is still wanted."
  (when-let* ((romacs-agent-claude-auto-title)
              ((memq (romacs-agent-title-auto session) '(t prompt)))
              ((plist-get state :initialized))
              (prompt (plist-get state :naming)))
    (romacs-agent--claude-request
     (format "%s%d" romacs-agent--claude-title-prefix (romacs-agent-request-id session))
     "generate_session_title" "description" prompt "persist" t)))

(defun romacs-agent--claude-title-caught-up (session)
  "Let SESSION go on if its naming request's echo fell outside the host ring.
Its messages wait for that echo.  A name still wanted is asked for again."
  (let ((pending (romacs-agent-startup-pending session)))
    (when (and (stringp pending) (string-prefix-p romacs-agent--claude-title-prefix pending))
      (setf (romacs-agent-startup-pending session) nil))))

(add-hook 'romacs-agent-caught-up-functions #'romacs-agent--claude-title-caught-up)

(provide 'romacs-agent-claude-title)
;;; romacs-agent-claude-title.el ends here
