;;; romacs-agent-test-activity.el --- Full worker projection for tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'romacs-agent-test-state)
(require 'romacs-agent-log-activity)

(defun romacs-agent-test-activity--delegated-lines (groups width)
  "Draw the live threads of delegated thread GROUPS within WIDTH: those
idle, done or failed are listed by `romacs-agent-menu-threads'."
  (let ((live (car groups)))
    (concat (romacs-agent-log-activity--heading "Threads" (length live) width)
            (mapconcat (lambda (row) (concat (romacs-agent-log-activity-delegated-line row width) "\n"))
                       live ""))))

(defun romacs-agent-test-activity-lines (rows width)
  "Render live delegated threads, active subagents and background commands
in ROWS within WIDTH."
  (let ((native (seq-filter #'romacs-agent-log-activity--running-p rows))
        (commands (seq-filter #'romacs-agent-log-activity--command-p rows)))
    (concat (romacs-agent-test-activity--delegated-lines (romacs-agent-log-activity-delegated-rows rows) width)
            (romacs-agent-log-activity--heading "Subagents" (length native) width)
            (mapconcat (lambda (row) (romacs-agent-log-activity--subagent-line row width))
                       (sort native #'romacs-agent-log-activity--before-p) "")
            (romacs-agent-log-activity--heading "Commands" (length commands) width)
            (mapconcat (lambda (row) (romacs-agent-log-activity--subagent-line row width "Command"))
                       (sort commands #'romacs-agent-log-activity--before-p) ""))))

(provide 'romacs-agent-test-activity)
;;; romacs-agent-test-activity.el ends here
