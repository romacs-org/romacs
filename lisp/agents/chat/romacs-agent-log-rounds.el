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
;; When a round ends, the agent's words before its last are dimmed: its
;; answer stands out by what recedes, as in T3 Code's timeline (design:
;; the chat lane's rounds-design.md).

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
  (romacs-agent-log-rounds-end)
  (let ((text (concat "\n" text "\n\n")))
    (put-text-property 0 1 'romacs-agent-log-round t text)
    text))

(defun romacs-agent-log-rounds--hue (sender)
  "The hue SENDER, a session's name, keeps in this chat."
  (gethash sender (setq romacs-agent-log-rounds--hues
                        (romacs-ui-hue-assign (list sender) romacs-agent-log-rounds--hues romacs-ui-who-faces))))

(defun romacs-agent-log-rounds--look (incoming)
  "The look of INCOMING's head: its sender's hue, or what needs seeing to."
  (let ((tone (cdr (assoc (plist-get incoming :state) romacs-agent-log-rounds--state-tones))))
    (if (memq tone '(error warning)) tone
      (romacs-agent-log-rounds--hue (or (plist-get incoming :from) "elsewhere")))))

(defun romacs-agent-log-rounds--head (incoming &optional time)
  "INCOMING's head: a mark, whom it is from, its state, and TIME."
  (let ((state (plist-get incoming :state)))
    (concat (romacs-ui-card-head
             ;; A session's title is as long as a name.
             (romacs-truncate-words (or (plist-get incoming :from) "elsewhere") 60)
             :look (romacs-agent-log-rounds--look incoming) :icon (romacs-agent-glyph 'from)
             :state state :state-tone (cdr (assoc state romacs-agent-log-rounds--state-tones)))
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
    (unless parent
      (romacs-agent-log-rounds-end))
    (let ((text (propertize (romacs-agent-log--shared-faces text)
                            'romacs-agent-log-full (cons nil (or (plist-get incoming :full)
                                                                 (string-trim (or (plist-get incoming :text) "")))))))
      (unless parent (put-text-property 0 1 'romacs-agent-log-round t text))
      ;; A journaled input's turn: diff and rollback read it.
      (when-let* ((request (plist-get event :request)))
        (setq text (propertize text 'romacs-agent-log-turn request)))
      (romacs-agent-log--line event 'arrival text))))

(defun romacs-agent-log-rounds--start ()
  "Where the round now ending began: its top-level opener, else the start."
  (let ((at romacs-agent-log--end) (found nil))
    (while (and (not found) (setq at (previous-single-property-change at 'romacs-agent-log-round nil (point-min)))
                (> at (point-min)))
      (when (get-text-property at 'romacs-agent-log-round) (setq found at)))
    (or found (and (get-text-property (point-min) 'romacs-agent-log-round) (point-min)) (point-min))))

(defun romacs-agent-log-rounds--ends-turn-p (at)
  "Whether the entry at AT ends a turn's words: a turn rule, or an arrival
that opened a round (one under a subagent's call is that call's)."
  (pcase (get-text-property at 'romacs-agent-log-entry)
    ('turn t)
    ('arrival (and (get-text-property at 'romacs-agent-log-round) t))))

(defun romacs-agent-log-rounds--turn-start (round)
  "Where the turn that ROUND's start falls in began: after the last turn
rule or arrival before ROUND, else at the transcript's start.  A prompt
sent while a turn runs opens a round inside that turn: its words before
the prompt are the turn's too."
  (let ((at round) (found nil))
    (while (and (not found) (> at (point-min))
                (setq at (previous-single-property-change at 'romacs-agent-log-entry nil (point-min))))
      (when (romacs-agent-log-rounds--ends-turn-p at)
        (setq found (next-single-property-change at 'romacs-agent-log-entry nil romacs-agent-log--end))))
    (if found (min found round) (point-min))))

(defun romacs-agent-log-rounds--turns (start)
  "The text entries from START to the transcript's end, grouped by turn: a
list, oldest first, of each turn's entry starts.  A turn ends at its rule
\(the `turn' entry) or where something from elsewhere arrived (an
`arrival'): the agent's words after it answer that."
  (let ((turns nil) (texts nil) (at start))
    (while (setq at (text-property-not-all at romacs-agent-log--end 'romacs-agent-log-entry nil))
      (cond ((eq (get-text-property at 'romacs-agent-log-entry) 'text) (push at texts))
            ((romacs-agent-log-rounds--ends-turn-p at) (when texts (push (nreverse texts) turns)) (setq texts nil)))
      (setq at (1+ at)))
    (nreverse (if texts (cons (nreverse texts) turns) turns))))

(defun romacs-agent-log-rounds-end ()
  "The round ending: in each of its turns, from the start of the turn it
opened in, the agent's words before its last recede, so each answer
stands out.  Faces only: no text moves."
  (romacs-agent-log--writing
    (dolist (turn (romacs-agent-log-rounds--turns
                   (romacs-agent-log-rounds--turn-start (romacs-agent-log-rounds--start))))
      (dolist (start (butlast turn))
        ;; An entry is marked at its first character: it runs to the next's.
        ;; Receded once: a round ends at its turn's end and again as the
        ;; next opens.
        (unless (memq 'romacs-agent-log-other (ensure-list (get-text-property start 'face)))
          (add-face-text-property start (or (text-property-not-all (1+ start) romacs-agent-log--end 'romacs-agent-log-entry nil)
                                            romacs-agent-log--end)
                                  'romacs-agent-log-other))))))

(provide 'romacs-agent-log-rounds)
;;; romacs-agent-log-rounds.el ends here
