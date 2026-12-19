;;; romacs-agent-complete-slash.el --- Commands in the agent composer  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Submitted commands stay in the draft.  Picker actions use the chat's
;; existing commands, including their checks and cancellation behavior.

;;; Code:

(require 'romacs-agent-complete-engine)
(require 'romacs-agent-log-attach)

(declare-function romacs-agent-composer--with-chat "romacs-agent-composer" (fn &rest args))
(declare-function romacs-agent-composer-menu "romacs-agent-composer" ())
(declare-function romacs-agent-composer-attach "romacs-agent-composer" (&optional ask))

(defun romacs-agent-complete--context (session)
  "Show SESSION's reported context usage."
  (if-let* ((percent (romacs-agent-context-percent session)))
      (message "Context used: %d%% (%d tokens)" percent (romacs-agent-context-used session))
    (message "No context usage reported yet")))

(defconst romacs-agent-complete--commands
  '(("model" . romacs-agent-chat-model)
    ("effort" . romacs-agent-chat-effort)
    ("mode" . romacs-agent-chat-permission-mode)
    ("attach" . attach)
    ("context" . context)
    ("handoff" . romacs-agent-chat-handoff)
    ("help" . help)
    ("contact" . romacs-agent-chat-contact)))

(defun romacs-agent-complete--picker (row)
  "Translate the picker ID in ROW into a composer action."
  (if-let* ((command (cdr (assoc (nth 2 row) romacs-agent-complete--commands))))
      (list (car row) (cadr row)
            (lambda (session beg end)
              (when (and (eq command 'romacs-agent-chat-contact) (eq (char-before beg) ?\n))
                (setq beg (1- beg)))
              (delete-region beg end)
              (pcase command
                ('attach (romacs-agent-composer-attach t))
                ('help (romacs-agent-composer-menu))
                ('context (romacs-agent-complete--context session))
                (_
                 (require 'romacs-agent-menu)
                 (romacs-agent-composer--with-chat #'call-interactively command)))))
    row))

(defun romacs-agent-complete--facts (start)
  "Describe the slash token from START to point."
  (let ((plan (romacs-attach-plan 'agent-chat nil romacs-attach-items)))
    (list :pickers (mapcar #'car romacs-agent-complete--commands)
          :has-native-images (seq-some (lambda (item) (eq (plist-get (cdr item) :kind) 'image)) plan)
          :appends-text (seq-some
                         (lambda (item)
                           (and (eq (plist-get (cdr item) :kind) 'path)
                                (not (assoc (plist-get (car item) :id) romacs-agent-log-attach--shown))))
                         plan)
          :at-start (save-excursion (goto-char start) (skip-chars-backward " \t\n\r") (bobp))
          :at-end (save-excursion (skip-chars-forward " \t\n\r") (eobp))
          :line-start (= start (line-beginning-position))
          :has-directive (save-excursion
                           (goto-char start)
                           (re-search-backward "^/\\(?:contact \\|settle[ \t]*$\\)" nil t)))))

(defun romacs-agent-complete-slash (session query)
  "Return slash candidates for SESSION at point after / and QUERY."
  (let ((start (- (point) (length query) 1)))
    (when (and session (>= start (point-min)))
      (mapcar #'romacs-agent-complete--picker
              (romacs-agent-complete--slash-rows session (romacs-agent-complete--facts start))))))

(provide 'romacs-agent-complete-slash)
;;; romacs-agent-complete-slash.el ends here
