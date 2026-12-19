;;; romacs-agent-complete-slash.el --- Commands in the agent composer  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Submitted commands stay in the draft.  Picker actions use the chat's
;; existing commands, including their checks and cancellation behavior.

;;; Code:

(require 'romacs-agent-composer-slash)
(require 'romacs-agent-drivers)

(defvar romacs-agent-slash-commands)
(declare-function romacs-agent-composer--with-chat "romacs-agent-composer" (fn &rest args))
(declare-function romacs-agent-composer-menu "romacs-agent-composer" ())
(declare-function romacs-agent-composer-attach "romacs-agent-composer" (&optional ask))

(defun romacs-agent-complete--submitted (session)
  "Commands submitted to SESSION, with the same summaries as its header."
  (let (rows)
    (dolist (entry romacs-agent-composer-slash-commands)
      (unless (and (equal (car entry) "compact")
                   (or (romacs-agent-brief session)
                       (not (romacs-agent--harness-get session :compact-input))))
        (push (list (concat "/" (car entry)) (plist-get (cdr entry) :summary)) rows)))
    (dolist (entry (bound-and-true-p romacs-agent-slash-commands))
      (unless (romacs-agent-composer-slash-spec (car entry))
        (push (list (concat "/" (car entry)) (nth 2 entry)) rows)))
    rows))

(defun romacs-agent-complete--context (session)
  "Show SESSION's reported context usage."
  (if-let* ((percent (romacs-agent-context-percent session)))
      (message "Context used: %d%% (%d tokens)" percent (romacs-agent-context-used session))
    (message "No context usage reported yet")))

(defun romacs-agent-complete--picker (name description command)
  "Offer NAME with DESCRIPTION to run COMMAND on selection."
  (list name description
        (lambda (session beg end)
          (delete-region (if (and (eq command 'romacs-agent-chat-contact) (eq (char-before beg) ?\n))
                             (1- beg) beg) end)
          (pcase command
            ('attach (romacs-agent-composer-attach t))
            ('help (romacs-agent-composer-menu))
            ('context (romacs-agent-complete--context session))
            (_
             (require 'romacs-agent-menu)
             (romacs-agent-composer--with-chat #'call-interactively command))))))

(defun romacs-agent-complete--pickers (session)
  "Picker actions available in SESSION."
  (delq nil
        (list
         (romacs-agent-complete--picker "/model" "Choose model" 'romacs-agent-chat-model)
         (romacs-agent-complete--picker "/effort" "Choose reasoning effort" 'romacs-agent-chat-effort)
         (when (romacs-agent-modes session)
           (romacs-agent-complete--picker "/mode" "Choose permission mode" 'romacs-agent-chat-permission-mode))
         (romacs-agent-complete--picker "/attach" "Choose a file" 'attach)
         (romacs-agent-complete--picker "/context" "Show context usage" 'context)
         (romacs-agent-complete--picker "/handoff" "Choose harness and model" 'romacs-agent-chat-handoff)
         (romacs-agent-complete--picker "/help" "Open chat actions" 'help))))

(defun romacs-agent-complete--directives (session start)
  "Offer final-line directives at START in a root SESSION."
  (when (and (= start (line-beginning-position))
             (not (plist-get (romacs-agent-options session) :parent))
             (save-excursion
               (goto-char start)
               (not (re-search-backward "^/\\(?:contact \\|settle[ \t]*$\\)" nil t))))
    (list (romacs-agent-complete--picker "/contact" "Choose a session to message" 'romacs-agent-chat-contact)
          '("/settle" "Settle after the reply"))))

(defun romacs-agent-complete-slash (session query)
  "Return slash candidates for SESSION at point after / and QUERY."
  (let ((start (- (point) (length query) 1)))
    (when (and session (>= start (point-min))
               (save-excursion (skip-chars-forward " \t\n\r") (eobp)))
      (append (when (save-excursion (goto-char start) (skip-chars-backward " \t\n\r") (bobp))
                (romacs-agent-complete--submitted session))
              (romacs-agent-complete--directives session start)
              (romacs-agent-complete--pickers session)))))

(provide 'romacs-agent-complete-slash)
;;; romacs-agent-complete-slash.el ends here
