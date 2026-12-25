;;; romacs-agent-test-activity.el --- Full worker projection for tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'romacs-agent-test-state)
(require 'romacs-agent-log-activity)

(defun romacs-agent-test-activity-lines (rows width &optional since)
  "Render the threads of the round begun SINCE, active subagents and
background commands in ROWS within WIDTH, from a cold read."
  (let* ((romacs-agent-log-activity--card (or romacs-agent-log-activity--card width))
         (threads (mapconcat #'cadr (romacs-agent-log-activity--thread-entries (romacs-agent-log-threads-of rows since)) ""))
         (native (seq-filter #'romacs-agent-log-activity--running-p rows))
         (commands (seq-filter #'romacs-agent-log-activity--command-p rows)))
    (concat threads
            (and (not (string-empty-p threads)) (or native commands) "\n")
            (romacs-agent-log-activity--heading "Subagents" (length native) width)
            (mapconcat (lambda (row) (romacs-agent-log-activity--subagent-line row width))
                       (sort native #'romacs-agent-log-activity--before-p) "")
            (romacs-agent-log-activity--heading "Commands" (length commands) width)
            (mapconcat (lambda (row) (romacs-agent-log-activity--subagent-line row width "Command"))
                       (sort commands #'romacs-agent-log-activity--before-p) ""))))

(provide 'romacs-agent-test-activity)
;;; romacs-agent-test-activity.el ends here
