;;; romacs-agent-notify.el --- Background session notifications  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'subr-x)
(require 'romacs-agent-log-core)
(require 'romacs-agent-status)
(require 'romacs-layer)

(defgroup romacs-agent-notify nil
  "Notifications for sessions outside the selected windows.
A toast appears on the frame.  Desktop notifications go through
notify-send on the session bus only when the frame lacks focus."
  :group 'romacs-agent)

(defcustom romacs-agent-notify-approval '(toast desktop)
  "How to notify when a background session needs approval."
  :type '(set (const toast) (const desktop)) :group 'romacs-agent-notify)

(defcustom romacs-agent-notify-question '(toast desktop)
  "How to notify when a background session asks a question."
  :type '(set (const toast) (const desktop)) :group 'romacs-agent-notify)

(defcustom romacs-agent-notify-failed '(toast desktop)
  "How to notify when a background session fails."
  :type '(set (const toast) (const desktop)) :group 'romacs-agent-notify)

(defcustom romacs-agent-notify-limited '(toast desktop)
  "How to notify when a background session reaches its usage limit."
  :type '(set (const toast) (const desktop)) :group 'romacs-agent-notify)

(defcustom romacs-agent-notify-completed '(toast desktop)
  "How to notify when a background session completes."
  :type '(set (const toast) (const desktop)) :group 'romacs-agent-notify)

(defun romacs-agent-notify--channels (key)
  (pcase key
    ('approval romacs-agent-notify-approval)
    ('question romacs-agent-notify-question)
    ('failed romacs-agent-notify-failed)
    ('limited romacs-agent-notify-limited)
    ('completed romacs-agent-notify-completed)))

(defun romacs-agent-notify--selected-p (session)
  (when-let* ((chat (gethash (romacs-agent-id session) romacs-agent-log--chats))
              ((buffer-live-p chat)))
    (seq-some (lambda (frame) (eq chat (window-buffer (frame-selected-window frame))))
              (visible-frame-list))))

(defun romacs-agent-notify--desktop (text)
  (let ((default-directory temporary-file-directory))
    (make-process :name "romacs-agent-notify" :buffer nil :noquery t
                  :connection-type 'pipe :command (list "notify-send" "--app-name=Romacs" "--" text)
                  :sentinel (lambda (process event)
                              (when (and (memq (process-status process) '(exit signal))
                                         (not (zerop (process-exit-status process))))
                                (message "Agent desktop notification failed: %s" (string-trim event)))))))

(defun romacs-agent-notify--transition (session key event)
  "Notify on SESSION's live transition to KEY at EVENT or a worker update.
Starting a retry can expose the previous turn's unseen failure again."
  (when-let* (((not noninteractive))
              (channels (romacs-agent-notify--channels key))
              ((or (not (eq key 'failed)) (not (memq (romacs-agent-state session) '(starting running)))
                   (memq (plist-get event :type) '(done exit unstarted))))
              ((not (romacs-agent-notify--selected-p session)))
              (text (format "%s — %s" (nth 2 (romacs-agent-ui--state-of key))
                            (or (romacs-agent-title session) (romacs-agent-id session)))))
    (when (memq 'toast channels)
      (romacs-agent--call-guarded "agent toast" #'romacs-layer-toast text (and (eq key 'failed) 'error)))
    (when (and (memq 'desktop channels) (null (frame-focus-state (romacs-chrome-root-frame))))
      (romacs-agent--call-guarded "desktop notification" #'romacs-agent-notify--desktop text))))

(provide 'romacs-agent-notify)
;;; romacs-agent-notify.el ends here
