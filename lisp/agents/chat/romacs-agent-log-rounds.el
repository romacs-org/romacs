;;; romacs-agent-log-rounds.el --- An agent chat's rounds, told at a glance  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A chat (romacs-agent-log.el) is a run of rounds: a message, and all
;; the agent did in answer.  Who each block is reads by shape and colour,
;; before any word:
;;
;; - the user's message opens a round, on a box as wide as the page: the
;;   composer's surface, where it was written, with a rail in the accent;
;; - a message from elsewhere (another session's, a delegated task's
;;   result, a background task's notice) opens one too, but is not the
;;   user: a head, ← and whom it is from, in its sender's own hue, over its
;;   first lines, dim;
;; - the agent's work keeps its rows; its reply is the text as it is.
;; A round opens after a blank line more than its parts have between
;; them.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-blocks)
(require 'romacs-agent-log-quote)
(require 'romacs-agent-log-work)
(require 'romacs-agent-glyphs)
(require 'romacs-ui-card)
(require 'romacs-truncate)

(defvar-local romacs-agent-log-rounds--hues nil
  "Each session this chat heard from to its hue (`romacs-ui-hue-assign').")

(defconst romacs-agent-log-rounds--state-tones
  '(("completed" . success) ("failed" . error) ("waiting" . warning) ("cancelled" . muted))
  "The tone of the pill saying a state: any other word is only said.")

(defconst romacs-agent-log-rounds--you-box
  (romacs-ui-box :face 'romacs-input-surface :rail 'romacs-layer-glow :radius 8
                :pad (cons romacs-agent-log-message-pad 9))
  "The box of what the user said: the composer's surface, with a rail.")

(defun romacs-agent-log-rounds-you (text)
  "Open a round with TEXT, its prompt mark and body, on a box of its own."
  (let* ((body (string-trim-left text "\n+"))
         (text (concat (substring text 0 (- (length text) (length body)))
                       (romacs-ui-on-block (concat body "\n") romacs-agent-log-rounds--you-box) "\n")))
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

(defun romacs-agent-log-rounds--report-box ()
  "The box of what another session said: a card's edge, and no rail."
  (romacs-ui-box :face (romacs-ui-surface-face nil) :edge t :radius 8 :pad (cons romacs-agent-log-message-pad 9)))

(defun romacs-agent-log-rounds--full (incoming)
  "What RET on INCOMING shows: all of it."
  (cons nil (or (plist-get incoming :full) (romacs-agent-log-quote-body (or (plist-get incoming :text) "")))))

(defun romacs-agent-log-rounds--row (event incoming)
  "Draw INCOMING, from EVENT, as one row of the work of the turn under way."
  (romacs-agent-log--close-stream)
  (romacs-agent-log--work-apart)
  (let ((said (romacs-first-line (romacs-agent-log-quote-first-line (or (plist-get incoming :text) "")) 200)))
    (romacs-agent-log--put-row
     (propertize (romacs-agent-log--entry
                  (romacs-agent-log--style-tool-row (concat (romacs-agent-log-rounds--head incoming) "  " said)) 'arrival event)
                 'romacs-agent-log-full (romacs-agent-log-rounds--full incoming))))
  ;; What the agent says next stands apart from it, as from a call.
  (romacs-agent-log--ended-in 'tool))

(defun romacs-agent-log-rounds-incoming (event incoming)
  "Draw INCOMING, from EVENT, a message from elsewhere: a row while a turn
goes on, on a card when it begins one, under a subagent's call in its lines."
  (if (and romacs-agent-log-work--now (not (car (romacs-agent-log--where event))))
      (romacs-agent-log-rounds--row event incoming)
    (romacs-agent-log-rounds--card event incoming)))

(defun romacs-agent-log-rounds--card (event incoming)
  "Draw INCOMING, from EVENT: a round of its own on a card, not the user's;
its first lines dim, RET shows all.  Under a subagent's call it is that
call's, in its lines."
  (pcase-let* ((`(,parent . ,depth) (romacs-agent-log--where event))
               ;; One blank line before it: an arrival before ends in its own.
               (said (concat (romacs-agent-log-rounds--head incoming (plist-get event :time)) "\n"
                             (romacs-agent-log-quote (or (plist-get incoming :text) "") depth) "\n"))
               (text (concat (if (and (not parent) (> romacs-agent-log--end (1+ (point-min))) (romacs-agent-log--blank-p)) "" "\n")
                             (if parent said (romacs-ui-on-block said (romacs-agent-log-rounds--report-box)))
                             (if parent "" "\n"))))
    (let ((text (propertize (romacs-agent-log--shared-faces text)
                            'romacs-agent-log-full (romacs-agent-log-rounds--full incoming))))
      (unless parent (put-text-property 0 1 'romacs-agent-log-round t text))
      ;; A journaled input's turn: diff and rollback read it.
      (when-let* ((request (plist-get event :request)))
        (setq text (propertize text 'romacs-agent-log-turn request)))
      (romacs-agent-log--line event 'arrival text))))

(provide 'romacs-agent-log-rounds)
;;; romacs-agent-log-rounds.el ends here
