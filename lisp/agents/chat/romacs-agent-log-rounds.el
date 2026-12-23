;;; romacs-agent-log-rounds.el --- An agent chat's rounds, told at a glance  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A chat (romacs-agent-log.el) is a run of rounds: a message, and all
;; the agent did in answer.  Who each block is reads by shape and colour,
;; before any word:
;;
;; - the user's message opens a round: a bubble as wide as its words, in
;;   the theme's accent, after the prompt mark;
;; - a message from elsewhere (another session's, a delegated task's
;;   result, a background task's notice) opens one too, but is not the
;;   user: a card with a rail, in its sender's own hue, from its head, ←
;;   and whom it is from, to its first lines;
;; - the agent's work keeps its rows; its reply is the text as it is.
;; A round opens after a blank line more than its parts have between
;; them: air, not a rule.  A bubble and a card are each one `romacs-block'
;; however long, never a face run on each of their lines, which every
;; redraw of the chat would pay for.
;; When a round ends, the agent's words before its last are dimmed: its
;; answer stands out by what recedes, as in T3 Code's timeline (design:
;; the chat lane's rounds-design.md).

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-blocks)
(require 'romacs-agent-glyphs)
(require 'romacs-ui-card)
(require 'romacs-markdown)
(require 'romacs-markdown-links)

(defvar-local romacs-agent-log-rounds--hues nil
  "Each session this chat heard from to its hue (`romacs-ui-hue-assign').")

(defconst romacs-agent-log-rounds--state-tones
  '(("completed" . success) ("failed" . error) ("waiting" . warning) ("cancelled" . muted))
  "The tone of the pill saying a state: any other word is only said.")

(defcustom romacs-agent-log-rounds-other-lines 4
  "How many lines of a message from elsewhere show; RET shows all."
  :type 'natnum
  :group 'romacs-agent)

(defun romacs-agent-log-rounds-you (text)
  "Open a round with TEXT, its prompt mark and body, in a bubble."
  (romacs-agent-log-rounds-end)
  (let* ((body (string-trim-left text "\n+"))
         ;; A blank line more than between paragraphs, and at the top of the
         ;; chat room for the bubble's edge.
         (bubble (romacs-ui-bubble body :look 'accent))
         ;; Its lines hang from its words, past its mark.
         (hang "    ")
         (_ (put-text-property 0 (length bubble) 'wrap-prefix hang bubble))
         (_ (put-text-property (1+ (string-search "\n" bubble)) (length bubble) 'line-prefix hang bubble))
         (text (concat "\n" (substring text 0 (- (length text) (length body))) bubble "\n")))
    (put-text-property 0 1 'romacs-agent-log-round t text)
    text))

(defun romacs-agent-log-rounds--words (text width)
  "TEXT in WIDTH columns, cut at a word's end before an ellipsis, never
inside one (unless its first word is longer)."
  (if (<= (string-width text) width) text
    (let* ((ellipsis (truncate-string-ellipsis))
           (cut (truncate-string-to-width text (- width (string-width ellipsis))))
           ;; Cut inside a word: back to the end of the one before.
           (word (and (< (length cut) (length text)) (not (memq (aref text (length cut)) '(?\s ?\t)))
                      (string-match "[ \t]+[^ \t]*\\'" cut))))
      ;; Ends as a word does: no lone operator or separator before the
      ;; ellipsis (one a word ends with, as C++'s, stays).
      (concat (string-trim-right (if (and word (> word 0)) (substring cut 0 word) cut)
                                 "\\(?:[ \t]+[^[:alnum:] \t]+\\)*[ \t:,;·]*")
              ellipsis))))

(defun romacs-agent-log-rounds--hue (sender)
  "The hue SENDER, a session's name, keeps in this chat."
  (gethash sender (setq romacs-agent-log-rounds--hues
                        (romacs-ui-hue-assign (list sender) romacs-agent-log-rounds--hues romacs-ui-who-faces))))

(defun romacs-agent-log-rounds--look (incoming)
  "The look of INCOMING's card: its sender's hue, or what needs seeing to."
  (let ((tone (cdr (assoc (plist-get incoming :state) romacs-agent-log-rounds--state-tones))))
    (if (memq tone '(error warning)) tone
      (romacs-agent-log-rounds--hue (or (plist-get incoming :from) "elsewhere")))))

(defun romacs-agent-log-rounds--head (incoming look &optional time)
  "INCOMING's head in LOOK: a mark, whom it is from, its state, and TIME."
  (let ((state (plist-get incoming :state)))
    (romacs-ui-card-head
     ;; A session's title is as long as a name.
     (romacs-agent-log-rounds--words (or (plist-get incoming :from) "elsewhere") 60)
     :look look :icon (romacs-agent-glyph 'from)
     :state state :state-tone (cdr (assoc state romacs-agent-log-rounds--state-tones))
     :meta (and time (format-time-string "%H:%M" time)))))

(defun romacs-agent-log-rounds--quote (incoming width &optional depth)
  "Quote the first nonempty lines of INCOMING at WIDTH as they read.
A cut quote shows how to open the full message when the view supports it.
DEPTH is the subagent nesting depth (default 0) for live refreshes."
  (let* ((body (string-trim (or (plist-get incoming :text) "")))
         (has-links (and (or (string-search "[" body) (string-search "<" body))
                         (romacs-markdown-links-in-string body)))
         ;; Read as one document (a span or a fence across its lines),
         ;; rendering its first part while resolving definitions across all of BODY.
         (plain (if has-links
                    (romacs-markdown-plain-string-with-links body 4096)
                  (romacs-markdown-plain-string (substring body 0 (min (length body) 4096)))))
         (lines (split-string plain "\n" t "[ \t]*"))
         (shown (seq-take lines romacs-agent-log-rounds-other-lines))
         ;; How many lines it leaves out, when all of it was read.
         (more (and (<= (length body) 4096) (- (length lines) (length shown)))))
    (let ((rendered
           (concat (mapconcat (lambda (line)
                                (truncate-string-to-width line width nil nil (truncate-string-ellipsis)))
                              shown "\n")
                   (if (or (not more) (> more 0) (seq-some (lambda (line) (> (string-width line) width)) shown))
                       (concat "\n" (romacs-agent-log--omission more))
                     ""))))
      (if has-links
          (propertize rendered 'romacs-agent-log-rounds-quote
                      (list body width romacs-markdown-link-descriptive (or depth 0)))
        rendered))))

(defconst romacs-agent-log-rounds--quote-owned
  '(face invisible display fontified composition romacs-agent-decor
         romacs-agent-log-rounds-quote romacs-markdown-link-target
         romacs-agent-log-entry romacs-agent-log-round
         read-only front-sticky rear-nonsticky keymap)
  "Properties owned by a rendered incoming-message preview quote.")

(defun romacs-agent-log-rounds--replace-quote (beg end fresh)
  "Replace BEG..END with FRESH via diff so point and markers stay in place."
  (romacs-agent-log--writing
    (let ((inhibit-quit t))
      (replace-region-contents beg end fresh)
      (let ((at 0))
        (while (< at (length fresh))
          (let ((next (next-property-change at fresh (length fresh))))
            (set-text-properties (+ beg at) (+ beg next) (text-properties-at at fresh))
            (setq at next)))))))

(defun romacs-agent-log-rounds-refresh ()
  "Re-render incoming-message previews after link display changes."
  (when romacs-agent-log--end
    (save-restriction
      (widen)
      (let ((at (point-min)))
        (while (and (< at romacs-agent-log--end)
                    (setq at (text-property-not-all at romacs-agent-log--end 'romacs-agent-log-rounds-quote nil)))
          (let* ((end (next-single-property-change at 'romacs-agent-log-rounds-quote nil romacs-agent-log--end))
                 (info (get-text-property at 'romacs-agent-log-rounds-quote)))
            (if (eq (nth 2 info) romacs-markdown-link-descriptive)
                (setq at end)
              ;; Its last character: always its own words, never a
              ;; subagent's bar, which holds less.
              (let* ((outer (cl-loop for (k v) on (text-properties-at (1- end)) by #'cddr
                                     unless (memq k romacs-agent-log-rounds--quote-owned)
                                     append (list k v)))
                     (dimmed (or (plist-get outer 'romacs-agent-log-dimmed)
                                 (get-text-property at 'romacs-agent-log-dimmed)))
                     (depth (or (nth 3 info) 0))
                     ;; The card's own box; those on it are its words'.
                     (boxes (plist-get outer 'romacs-block))
                     (card (if (eq (car boxes) 'romacs-block) boxes (car boxes)))
                     (fresh (romacs-agent-log-rounds--quote (list :text (nth 0 info)) (nth 1 info) depth)))
                (cl-remf outer 'romacs-agent-log-dimmed)
                (cl-remf outer 'romacs-block)
                (add-text-properties 0 (length fresh) outer fresh)
                (when card (setq fresh (romacs-ui-on-block fresh card)))
                (setq fresh (romacs-agent-log--indent fresh depth))
                (when dimmed
                  (add-face-text-property 0 (length fresh) 'romacs-agent-log-note nil fresh)
                  (put-text-property 0 (length fresh) 'romacs-agent-log-dimmed t fresh))
                (setq fresh (romacs-agent-log--sealed (romacs-agent-log--shared-faces fresh)))
                (romacs-agent-log-rounds--replace-quote at end fresh)
                (setq at (+ at (length fresh)))))))))))

(defun romacs-agent-log-rounds--card (body head look depth)
  "BODY under HEAD on a card in LOOK, for a subagent's lines when DEPTH deep."
  (let ((card (romacs-ui-card body :head head :look look :column (and depth (1- (length (romacs-agent-log--card-indent depth)))))))
    (if depth (propertize card 'wrap-prefix (romacs-agent-log--card-indent depth)) card)))

(defun romacs-agent-log-rounds-incoming (event incoming)
  "Draw INCOMING, from EVENT, a message from elsewhere: a round of its own,
not the user's; its first lines dim, RET shows all.  Under a subagent's
call it is that call's, in its lines; else it opens a round, the one
before it ended."
  (pcase-let* ((`(,parent . ,depth) (romacs-agent-log--where event))
               (look (romacs-agent-log-rounds--look incoming))
               ;; One blank line before it: an arrival before ends in its own.
               (text (concat (if (and (not parent) (> romacs-agent-log--end (1+ (point-min))) (romacs-agent-log--blank-p)) "" "\n")
                             (romacs-agent-log-rounds--card
                              (romacs-agent-log-rounds--quote incoming romacs-agent-log-message-width depth)
                              (romacs-agent-log-rounds--head incoming look (plist-get event :at))
                              look (and parent depth))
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
