;;; romacs-agent-test-activity.el --- Full worker projection for tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'romacs-agent-test-state)
(require 'romacs-agent-log-activity)

(defun romacs-agent-test-activity-lines (rows width &optional since)
  "Render the threads of the round begun SINCE, active subagents and
background commands in ROWS within WIDTH, from a cold read."
  (let ((romacs-agent-log-activity--card (or romacs-agent-log-activity--card width)) (above nil))
    (cl-flet ((card (entries)
                (when entries
                  (prog1 (concat (and above "\n") (mapconcat #'cadr entries "")) (setq above t)))))
      (apply #'concat
             (card (romacs-agent-log-activity--thread-entries (romacs-agent-log-threads-of rows since)))
             (mapcar (lambda (group) (card (romacs-agent-log-activity--group-entries (list group))))
                     (romacs-agent-log-activity--groups rows))))))

(provide 'romacs-agent-test-activity)
;;; romacs-agent-test-activity.el ends here
