;;; romacs-agent-log-rounds.el --- An agent chat's rounds, told at a glance  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A chat (romacs-agent-log.el) is a run of rounds: a message, and all
;; the agent did in answer.  Who each block is reads by shape and colour,
;; before any word:
;;
;; - the user's message opens a round, in the theme's accent, a short one
;;   large, as a heading;
;; - a message from elsewhere (another session's, a delegated task's
;;   result, a background task's notice) opens one too, but is not the
;;   user: a head, ← and whom it is from, in its sender's own hue, over its
;;   first lines, dim;
;; - the agent's work keeps its rows; its reply is the text as it is.
;; A round opens after a blank line more than its parts have between
;; them: air, neither a rule nor a box.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-blocks)
(require 'romacs-agent-log-quote)
(require 'romacs-agent-glyphs)
(require 'romacs-ui-card)
(require 'romacs-truncate)

(defvar-local romacs-agent-log-rounds--hues nil
  "Each session this chat heard from to its hue (`romacs-ui-hue-assign').")

(defconst romacs-agent-log-rounds--state-tones
  '(("completed" . success) ("failed" . error) ("waiting" . warning) ("cancelled" . muted))
  "The tone of the pill saying a state: any other word is only said.")

(defconst romacs-agent-log-rounds--short 160
  "The characters of a prompt that is short, when it is one line.")

(defun romacs-agent-log-rounds-you-face (text)
  "The face of prompt TEXT, by the text alone: one redrawn is the same."
  (if (or (> (length text) romacs-agent-log-rounds--short) (string-search "\n" text))
      'romacs-agent-log-prompt
    'romacs-agent-log-prompt-short))

(defun romacs-agent-log-rounds-you (text)
  "Open a round with TEXT, its prompt mark and body.
It stands a blank line further off than paragraphs do."
  (let ((text (concat "\n" text "\n\n")))
    (put-text-property 0 1 'romacs-agent-log-round t text)
    text))

(defun romacs-agent-log-rounds--hue (sender)
  "The hue SENDER, a session's name, keeps in this chat."
  (gethash sender (setq romacs-agent-log-rounds--hues
                        (romacs-ui-hue-assign (list sender) romacs-agent-log-rounds--hues romacs-ui-who-faces))))

(defun romacs-agent-log-rounds--head (incoming &optional time)
  "INCOMING's head: a mark in its sender's hue, or in the tone of a state
that needs seeing to, whom it is from, its state, and TIME."
  (let* ((state (plist-get incoming :state)) (from (or (plist-get incoming :from) "elsewhere"))
         (tone (cdr (assoc state romacs-agent-log-rounds--state-tones))))
    (concat (romacs-ui-card-head
             ;; A session's title is as long as a name.
             (romacs-truncate-words from 60)
             :icon (propertize (romacs-agent-glyph 'from) 'face (pcase tone
                                                                         ('error 'romacs-ui-error)
                                                                         ('warning 'romacs-ui-warning)
                                                                         (_ (romacs-agent-log-rounds--hue from))))
             :state state :state-tone tone)
            (and time (propertize (format-time-string "  %H:%M" time) 'face 'romacs-agent-log-note)))))

(defun romacs-agent-log-rounds-incoming (event incoming)
  "Draw INCOMING, from EVENT, a message from elsewhere: a round of its own,
not the user's; its first lines dim, RET shows all.  Under a subagent's
call it is that call's, in its lines; else it opens a round, the one
before it ended."
  (pcase-let* ((`(,parent . ,depth) (romacs-agent-log--where event))
               ;; One blank line before it: an arrival before ends in its own.
               (text (concat (if (and (not parent) (> romacs-agent-log--end (1+ (point-min))) (romacs-agent-log--blank-p)) "" "\n")
                             (romacs-agent-log-rounds--head incoming (plist-get event :at)) "\n"
                             (romacs-agent-log-quote (or (plist-get incoming :text) "") depth) "\n"
                             (if parent "" "\n"))))
    (let ((text (propertize (romacs-agent-log--shared-faces text)
                            'romacs-agent-log-full (cons nil (or (plist-get incoming :full)
                                                                 (romacs-agent-log-quote-body (or (plist-get incoming :text) "")))))))
      (unless parent (put-text-property 0 1 'romacs-agent-log-round t text))
      ;; A journaled input's turn: diff and rollback read it.
      (when-let* ((request (plist-get event :request)))
        (setq text (propertize text 'romacs-agent-log-turn request)))
      (romacs-agent-log--line event 'arrival text))))

(provide 'romacs-agent-log-rounds)
;;; romacs-agent-log-rounds.el ends here
