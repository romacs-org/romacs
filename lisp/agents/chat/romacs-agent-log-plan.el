;;; romacs-agent-log-plan.el --- A plan an agent presents, in its chat  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A presented plan reads as a reply does.  The one its session offers to
;; proceed with takes y on its text, until another is offered or none.

;;; Code:

(require 'romacs-agent-glyphs)
(require 'romacs-agent-log-blocks)
(require 'romacs-agent-log-core)
(require 'romacs-agent-state)
(require 'romacs-markdown)
(require 'romacs-ui-card)

(defun romacs-agent-log--as-read (text)
  "TEXT, Markdown said at once, with the faces a reply has, its marks hidden."
  (with-temp-buffer
    (insert text "\n")
    (romacs-markdown-fontify-region (point-min) (point-max) nil t)
    (buffer-substring (point-min) (1- (point-max)))))

(defun romacs-agent-log--plan (session event)
  "Draw EVENT, SESSION's plan; the one it offers to proceed with, its text
alone takes y, for that plan (`romacs-agent-proceed'), until it offers
another or none (`romacs-agent-log--offer-moved')."
  (let ((text (concat (if (romacs-agent-log--blank-p) "" "\n")
                      (romacs-ui-card-head "Plan" :icon (romacs-agent-glyph 'plan))
                      "\n" (romacs-agent-log--as-read (string-trim-right (plist-get event :text) "\n")) "\n\n"))
        (seq (plist-get event :seq)))
    (when (and seq (eql seq (romacs-agent-plan-offered session)))
      (when romacs-agent-log--offered (romacs-agent-log--retire-offer))
      (setq text (propertize text 'romacs-agent-log-offer seq 'keymap romacs-agent-log-plan-map)
            romacs-agent-log--offered seq))
    (romacs-agent-log--line event 'plan text)))

(defun romacs-agent-log--retire-offer ()
  "The plan row drawn taking y offers nothing more: its keys are the
transcript's again, as any other row's."
  (save-restriction
    (widen)
    (let ((at (point-min)))
      (while (setq at (text-property-not-all at (point-max) 'romacs-agent-log-offer nil))
        (let ((end (next-single-property-change at 'romacs-agent-log-offer nil (point-max))))
          (romacs-agent-log--writing
            (remove-text-properties at end '(romacs-agent-log-offer nil))
            (put-text-property at end 'keymap (or romacs-agent-log--text-map romacs-agent-log-transcript-map)))
          (setq at end)))))
  (setq romacs-agent-log--offered nil))

(defun romacs-agent-log--offer-moved ()
  "Retire the plan row drawn taking y once its session no longer offers
that plan: replaced, proceeded with or taken back."
  (when (and romacs-agent-log--offered (not (eql romacs-agent-log--offered (romacs-agent-log--proceed-offered))))
    (romacs-agent-log--retire-offer)))

(defun romacs-agent-log--proceed-offered ()
  "The plan the chat's session offers to proceed with by leaving plan
mode, its event's seq, or nil: the session's own fact
\=(`romacs-agent-proceed')."
  (and romacs-agent-log--session (romacs-agent-plan-offered romacs-agent-log--session)))

(provide 'romacs-agent-log-plan)
;;; romacs-agent-log-plan.el ends here
