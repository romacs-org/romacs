;;; romacs-agent-log-render.el --- Event dispatch, approvals, and chat chrome  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `romacs-agent-log-draw' routes each event to the part of the chat it
;; changes. Draw approvals, prompts, endings and the separator.
;; Keep visible chats' activity marks current.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'romacs-agent-glyphs)
(require 'romacs-working)
(require 'romacs-truncate)
(require 'romacs-agent-log-images)
(require 'romacs-agent-composer)
(require 'romacs-agent-log-foot)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-activity)
(require 'romacs-agent-log-header)
(require 'romacs-agent-state)
(require 'romacs-agent-watch-state)
(require 'romacs-agent-log-ahead)
(require 'romacs-agent-log-blocks)
(require 'romacs-agent-log-plan)
(require 'romacs-agent-log-question)
(require 'romacs-agent-log-turns)
(require 'romacs-agent-log-rounds)
(require 'romacs-agent-log-steps)
(require 'romacs-agent-log-work)
(require 'romacs-ui-card)

;;; Approvals and events

(defun romacs-agent-log--ask (session event)
  "Draw approval EVENT: a block at the end that waits on the user, unless
Romacs answers it by its policy, which draws that answer and who gave it.
Live, in a chat no window shows, the echo area says so too."
  (unless (romacs-agent-log-source-answers-p romacs-agent-log--source session event)
    (romacs-agent-log--ask-block event)
    (when (and (romacs-agent--live-p session) (not (get-buffer-window (current-buffer) 'visible)))
      (message "%s %s waits on you: %s"
               (propertize (romacs-agent-glyph 'asks) 'face 'romacs-agent-log-ask) (romacs-agent-title session)
               (substitute-command-keys "\\[romacs-agents] shows it")))))

(defun romacs-agent-log--ask-head (event)
  "What EVENT, a request, asks of the user, in a few words: (OPEN . SETTLED),
as it waits for an answer and once it has one."
  (let ((who (if (plist-get event :parent) "A subagent" "The agent")))
    (pcase-let ((`(,open . ,settled)
                 (cond ((plist-get event :questions) '("asks you:" . "asked you:"))
                       ((plist-get event :plan) '("presents its plan: proceed?" . "presented its plan"))
                       (t (let ((tool (romacs-agent-rows-name (plist-get event :tool))))
                            (cons (format "wants to run %s:" tool)
                                  (concat "asked to run: " (romacs-agent-log--one-line
                                                            (romacs-agent-log--call-row tool (plist-get event :input))))))))))
      (cons (concat who " " open) (concat who " " settled)))))

(defun romacs-agent-log--ask-command (event)
  "The exact command approval EVENT is for, with its directory or description.
Keep the JSON view for other arguments or ambiguous control characters."
  (when-let* (((equal (plist-get event :tool) "Bash"))
              (input (plist-get event :input)) ((hash-table-p input))
              (command (gethash "command" input)) ((stringp command))
              ((not (string-match-p "[[:cntrl:]]" (string-replace "\n" "" command)))))
    (let ((cwd (gethash "cwd" input)) (note (gethash "description" input)))
      (when (and (= (hash-table-count input) (+ 1 (if cwd 1 0) (if note 1 0)))
                 (cl-every (lambda (s) (and (stringp s) (not (string-match-p "[[:cntrl:]]" s))))
                           (delq nil (list cwd note))))
        (let* ((prefix (concat (romacs-agent-glyph 'shell) " "))
               (continuation (concat "\n" (romacs-agent-glyph-hang prefix))))
          (concat (and note (not (equal note (plist-get event :description))) (concat note "\n"))
                  (propertize (concat prefix (string-replace "\n" continuation command)) 'face 'default)
                  (and cwd (concat "\n  in " cwd))))))))

(defun romacs-agent-log--ask-body (event)
  "What EVENT, a request, asks about: its questions and their options, a
call's input, or nil for a plan, shown above it."
  (let ((questions (plist-get event :questions)))
    (cond (questions (romacs-agent-log--question-text questions))
          ((plist-get event :plan) nil)
          ((romacs-agent-log--ask-command event))
          (t (let ((json (romacs-agent-log--json (plist-get event :input))))
               (pcase-let ((`(,shown . ,count) (romacs-agent-log--lines json 30)))
                 (if-let* ((more (romacs-agent-log--more count 30 json)))
                     (concat shown "\n" more)
                   shown)))))))

(defun romacs-agent-log--ask-keys (event)
  "The keys that answer EVENT, a request, and what each does."
  (cond ((when-let* ((questions (plist-get event :questions)))
           (concat (romacs-agent-log--option-buttons questions)
                   (when-let* ((word (romacs-agent-log--layer-word questions)))
                     (concat (romacs-agent-log--keys 'romacs-agent-log-allow word) " "))
                   (romacs-agent-log--keys 'romacs-agent-log-deny "decline"))))
        ((plist-get event :plan)
         (romacs-agent-log--keys 'romacs-agent-log-allow "proceed" 'romacs-agent-log-deny "keep planning, saying why"))
        ((plist-get event :once-only)
         (romacs-agent-log--keys 'romacs-agent-log-allow "allow" 'romacs-agent-log-deny "deny"))
        (t (romacs-agent-log--keys 'romacs-agent-log-allow "allow" 'romacs-agent-log-allow-always "allow for this session"
                                   'romacs-agent-log-deny "deny"))))

(defun romacs-agent-log--ask-row (event)
  "The buttons that answer EVENT."
  (concat "  " (romacs-agent-log--ask-keys event)))

(defun romacs-agent-log--ask-text (event)
  "The approval block of EVENT, a request: heading, why, what it asks, keys."
  (let ((why (plist-get event :description))
        (body (romacs-agent-log--ask-body event))
        (head (romacs-agent-log--ask-head event)))
    (concat (propertize (romacs-ui-card-head (car head) :look 'warning :icon (romacs-agent-glyph 'asks))
                        'romacs-agent-log-settled (cdr head))
            (if why (concat "\n  " (propertize why 'face 'romacs-ui-card-note)) "")
            ;; Its question and choices in the text's own face: the
            ;; decision reads first, after the heading.
            (when body
              (let ((text (replace-regexp-in-string "^" "  " body)))
                (add-face-text-property 0 (length text)
                                        (if (plist-get event :questions) 'default 'romacs-ui-card-note) t text)
                (concat "\n" (if (plist-get event :questions) text (propertize text 'romacs-agent-log-keys 'open)))))
            ;; Half a row over its buttons.
            (propertize (romacs-ui-card-air 50) 'romacs-agent-log-air t)
            "\n" (propertize (concat (romacs-agent-log--ask-row event) "\n") 'romacs-agent-log-keys t))))

(defun romacs-agent-log--ask-block (event)
  "Draw EVENT, a request, as a block its keys answer."
  (romacs-agent-log--close-stream)
  ;; A harness may reuse an id after silently withdrawing its previous request.
  (romacs-agent-log--settle-ask (plist-get event :request-id))
  (let ((id (plist-get event :request-id))
        (start (copy-marker romacs-agent-log--end)))
    (romacs-agent-log--put (if (romacs-agent-log--blank-p) "" "\n"))
    (set-marker start romacs-agent-log--end)
    (romacs-agent-log--put-row (propertize (romacs-agent-log--entry
                                            (romacs-ui-card (romacs-agent-log--ask-text event) :look 'warning :below 12) 'ask event)
                                           'romacs-agent-log-request id
                                           'romacs-agent-log-full (list (plist-get event :input))
                                           'romacs-agent-log-questions (plist-get event :questions)
                                           'romacs-agent-log-once-only (plist-get event :once-only)
                                           'romacs-agent-log-plan (plist-get event :plan)
                                           'keymap romacs-agent-log-ask-map))
    (push (romacs-agent-log-ask--make :id id :start start :end (copy-marker romacs-agent-log--end))
          romacs-agent-log--asks)
    (romacs-agent-log--put "\n")))

(defun romacs-agent-log-refresh-approval-keys ()
  "Refresh only the key rows of pending approvals in this chat."
  (when romacs-agent-log--asks
    (save-excursion
      (save-restriction
        (widen)
        (romacs-agent-log--writing
          (dolist (ask romacs-agent-log--asks)
            (when-let* ((start (romacs-agent-log-ask-start ask))
                        (end (romacs-agent-log-ask-end ask))
                        (at (text-property-any start end 'romacs-agent-log-keys t)))
              (let* ((props (text-properties-at at))
                     (event (list :questions (plist-get props 'romacs-agent-log-questions)
                                  :once-only (plist-get props 'romacs-agent-log-once-only)
                                  :plan (plist-get props 'romacs-agent-log-plan)))
                     (row (romacs-ui-on-block (romacs-agent-log--ask-row event)
                                              (plist-get props 'romacs-block))))
                (cl-remf props 'romacs-block)
                ;; Keep the newline so point and window markers stay on this request.
                (add-text-properties 0 (length row) props row)
                (goto-char at)
                (delete-region at (1- (next-single-property-change at 'romacs-agent-log-keys nil end)))
                (insert row)))))))))

(defun romacs-agent-log--settle-head (start)
  "Say of the request whose card is at START that it was asked, and what for."
  (when-let* ((text (get-text-property start 'romacs-agent-log-settled)))
    (let ((first (text-properties-at start)) (rest (text-properties-at (1+ start))))
      (save-excursion
        (goto-char start)
        (delete-region start (line-end-position))
        (insert (apply #'propertize (substring-no-properties text 0 1) first)
                (apply #'propertize (substring-no-properties text 1) rest))
        (put-text-property start (point) 'romacs-agent-log-fit #'romacs-agent-log--fit-row)))))

(defun romacs-agent-log--settle-lines (start end)
  "Take the card's indentation off what the request START..END says under
its heading."
  (save-excursion
    (goto-char start)
    (while (and (zerop (forward-line 1)) (< (point) end)
                (not (get-text-property (point) 'romacs-agent-log-answer))
                (looking-at "  "))
      (delete-region (point) (match-end 0)))))

(defun romacs-agent-log--settle-ask (id)
  "The request ID answered: a few quiet lines of the page, no card."
  (when-let* ((ask (romacs-agent-log--ask-of id)))
    (let ((start (romacs-agent-log-ask-start ask)) (end (romacs-agent-log-ask-end ask)) (at nil))
      (romacs-agent-log--writing
        (when (setq at (text-property-any start end 'romacs-agent-log-air t))
          (delete-region at (1+ at)))
        (romacs-agent-log--settle-head start)
        ;; What helped to answer goes: its keys, and all of its input but the
        ;; heading's line, which RET shows.
        (while (setq at (text-property-not-all start end 'romacs-agent-log-keys nil))
          (save-excursion
            (goto-char at)
            (delete-region (max start (pos-bol)) (min end (pos-bol 2)))))
        (romacs-agent-log--settle-lines start end)
        ;; Its answer stays as it reads, the rest steps back, heading and all.
        (put-text-property start (or (text-property-any start end 'romacs-agent-log-answer t) end) 'face 'romacs-ui-card-note)
        ;; It answers nothing any more: no card, no keys, no request.
        (remove-list-of-text-properties start end '(romacs-block line-prefix wrap-prefix romacs-agent-log-request))
        (put-text-property start end 'keymap (or romacs-agent-log--text-map romacs-agent-log-transcript-map))
        (romacs-agent-log--fit-row start (romacs-agent-log-fit-known-width))))
    (setq romacs-agent-log--asks (delq ask romacs-agent-log--asks))))

(defun romacs-agent-log--close-asks (session event how)
  "SESSION's turn ended or its harness exited (HOW, `turn-end' or `exit',
at EVENT) with approvals drawn open: each it no longer waits on (then,
in a replay) settled, and said why, an entry of kind `stop': that stays on
the page.  One answered was not delivered: a recorded answer settles its
block."
  (let ((approvals (if romacs-agent-log--replaying (romacs-agent-approvals romacs-agent-log--replaying)
                     (romacs-agent-log-source-approvals romacs-agent-log--source session))))
    (dolist (ask romacs-agent-log--asks)
      (let* ((id (romacs-agent-log-ask-id ask))
             (why (cond ((and (not romacs-agent-log--replaying)
                              (or (member id (plist-get event :submitted-answers))
                                  (member id (plist-get (romacs-agent-driver-state session) :answered))))
                         "answer submitted, delivery unconfirmed")
                        ((member id romacs-agent-log--attributed) "an answer not delivered: the harness never took it")
                        ((eq how 'exit) "the harness exited with it unanswered")
                        (t "the turn ended with it unanswered"))))
        (cond ((and (not (gethash id approvals)) (not romacs-agent-log--closes-deferred))
               (romacs-agent-log--settle-ask id)
               (romacs-agent-log--note event why 'stop)
               (romacs-agent-log--drop-ended id))
              ;; Still listed by a source that says so later, or drawn
              ;; from a source's history before what it waits on now:
              ;; said, where it first ended, once it lets it go, unless
              ;; an answer settles it.  A later turn's end is not its.
              ((and (not romacs-agent-log--replaying) (not (romacs-agent-log--owed id)))
               (romacs-agent-log--close-stream)
               (push (romacs-agent-log-owed--make
                      :id id :entry (romacs-agent-log--entry (propertize (concat "· " why) 'face 'romacs-agent-log-note) 'stop event)
                      :at (copy-marker romacs-agent-log--end))
                     romacs-agent-log--ended-asks)))))))

(defun romacs-agent-log--answers-text (by answers)
  "What BY answered to questions, ANSWERS a table of question to answer:
one question, its answer; more, each question with its own."
  (concat (pcase by ("user" "answered: ") ("policy" "answered by Romacs: ")
                 ("harness" "answered by the harness: ") (_ "answered: "))
          (let ((one (= (hash-table-count answers) 1)))
            (mapconcat (lambda (question)
                         (if one (format "%s" (gethash question answers))
                           (format "%s → %s" question (gethash question answers))))
                       (hash-table-keys answers) " · "))))

(defun romacs-agent-log--decision-text (by allowed)
  "Who decided, BY, and whether ALLOWED."
  (pcase by
    ("user" (if allowed "allowed by you" "denied by you"))
    ("policy" (if allowed "allowed by Romacs (romacs-agent-approval-policy)" "denied by Romacs"))
    ("harness" (if allowed "allowed by the harness" "denied by the harness"))
    (_ (if allowed "allowed" "denied"))))

(defun romacs-agent-log--answer-text (actor decision scope reason &optional answers)
  "Who answered, and how: ACTOR a plist of :kind (\"user\", \"policy\",
\"harness\" or \"unknown\"), :login and :client; DECISION allow or deny;
ANSWERS, a table of question to answer, what was answered: a question's
answer says what was chosen, never that a tool was allowed.  An answer
from a client other than this editor says which."
  (let* ((by (plist-get actor :kind))
         (client (plist-get actor :client))
         (via (if (and client (not (equal client "editor"))) (format " (via %s)" client) ""))
         (allowed (equal decision "allow")))
    (if (and (hash-table-p answers) allowed)
        (concat (propertize (concat (romacs-agent-glyph 'allowed) " ") 'face 'romacs-agent-log-allowed) (romacs-agent-log--answers-text by answers) via)
      ;; To deny is no failure.
      (concat (propertize (concat (romacs-agent-glyph (if allowed 'allowed 'denied)) " ") 'face (if allowed 'romacs-agent-log-allowed 'romacs-agent-log-note))
              (romacs-agent-log--decision-text by allowed)
              via
              (if (equal scope "session") " for this session" "")
              (if (and reason (not (string-empty-p reason))) (concat ": " reason) "")))))

(defun romacs-agent-log--put-answer (event text)
  "Draw TEXT, how EVENT's request was answered: the last line of the
request's card, or a line of its own when no card is open for it."
  (if-let* ((ask (romacs-agent-log--ask-of (plist-get event :request-id)))
            (end (romacs-agent-log-ask-end ask)))
      (romacs-agent-log--writing
        (let ((line (concat text "\n")) (card (text-properties-at (1- end))))
          (dolist (key '(face romacs-agent-log-keys romacs-agent-log-entry)) (cl-remf card key))
          (add-text-properties 0 (length line) `(romacs-agent-log-answer t ,@card) line)
          (save-excursion
            (goto-char end)
            (insert (romacs-agent-log--sealed line))
            (set-marker end (point)))))
    (romacs-agent-log--line event 'answer text)))

(defun romacs-agent-log--answered (event)
  "Draw answer EVENT, from the harness's records: its block settled, and,
unless a note said who gave it, that it was answered."
  (let* ((id (plist-get event :request-id))
         (attributed (member id romacs-agent-log--attributed))
         (harness (eq (plist-get event :how) 'harness)))
    (unless attributed
      (romacs-agent-log--put-answer
       event (pcase (plist-get event :behavior)
               ("allow" (concat (propertize (concat (romacs-agent-glyph 'allowed) " ") 'face 'romacs-agent-log-allowed) "allowed (who: not recorded)"))
               ("deny" (concat (propertize (concat (romacs-agent-glyph 'denied) " ") 'face 'romacs-agent-log-note) "denied (who: not recorded)"))
               (_ (propertize (if harness "· settled by the harness: no longer asked"
                                "· settled: the harness no longer asks")
                              'face 'romacs-agent-log-note)))))
    (romacs-agent-log--settle-ask id)
    ;; Settled: no longer left to say its turn ended with it open.
    (romacs-agent-log--drop-ended id)
    ;; Settled by the harness over an answer it never took.
    (when (and harness attributed)
      (romacs-agent-log--note event "an answer not delivered: the harness settled it first" 'stop))))

(defun romacs-agent-log--incomings (event)
  "What input EVENT brought from elsewhere, as plists of :from :state
:text (`romacs-agent-log-rounds-incoming'), or nil for the user's own
words.  Older journal inputs carry their decoded arrivals."
  (if-let* ((messages (plist-get event :messages)))
      ;; Each as Romacs delivered it: whom from, a wake's state or the
      ;; message's kind, its own body.
      (mapcar (lambda (m) (list :from (or (plist-get (plist-get m :from) :name) "a session")
                                :state (or (plist-get (plist-get m :wake) :state) (plist-get m :kind))
                                :text (or (plist-get m :text) (plist-get event :text))))
              messages)
    (plist-get event :arrivals)))

(defun romacs-agent-log--prompt (event)
  "Draw input EVENT: the user's message, opening a round, or what came
from elsewhere, opening one of its own.  One drawn as it was
sent (`romacs-agent-log--drawn-ahead') is not drawn again."
  (if-let* ((incomings (romacs-agent-log--incomings event)))
      (dolist (incoming incomings) (romacs-agent-log-rounds-incoming event incoming))
    (if-let* ((drawn (romacs-agent-log-ahead-came event)))
        (pcase-let ((`(,start . ,end) drawn))
          ;; What goes on above it ends: the rest of it was said after.
          (when-let* ((stream romacs-agent-log--stream) (at (romacs-agent-log-stream-at stream)) ((< at start)))
            (romacs-agent-log--close-stream))
          (romacs-agent-log--writing
            (when-let* ((seq (plist-get event :seq))) (put-text-property start end 'romacs-agent-log-seq seq))
            (when-let* ((request (plist-get event :request))) (put-text-property start end 'romacs-agent-log-turn request)))
          (set-marker start nil)
          (set-marker end nil))
      (romacs-agent-log--prompt-own event))))

(defun romacs-agent-log--unconfirmed ()
  "Show that intake was never confirmed and where to recall the prompt."
  (concat (propertize " · unconfirmed" 'face 'romacs-agent-log-queued-mark)
          (substitute-command-keys "\\<romacs-agent-log-mode-map> · \\[romacs-agent-log-history-previous] recalls")))

(defun romacs-agent-log--prompt-own (event)
  "Draw input EVENT, the user's own message, the images it links under it."
  (let* ((text (string-trim (or (plist-get event :text) "")))
         (images (plist-get event :images))
         (_ (push text romacs-agent-log--prompts))
         (shown (romacs-agent-log-images-message (romacs-markdown-hang-items text)))
         (head (if (plist-get event :steer) (propertize (concat (romacs-agent-glyph 'steer) " ") 'face 'romacs-agent-log-prompt)
                 ;; Its box says whose it is; the mark says so in the text.
                 (propertize (concat (romacs-agent-glyph 'prompt) " ") 'face 'romacs-agent-log-prompt-mark
                             'invisible t 'romacs-agent-decor t))))
    (romacs-agent-log--line event 'prompt
                            (let ((line (concat (if (romacs-agent-log--blank-p) "" "\n")
                                                head
                                                (car shown)
                                                (when (plist-get event :unconfirmed)
                                                  (romacs-agent-log--unconfirmed))
                                                (if images (propertize (concat "  " (romacs-agent-transcript-with-images "" (length images)))
                                                                       'face 'romacs-agent-log-note)
                                                  "")
                                                (if (cdr shown) (concat "\n" (cdr shown)) ""))))
                              ;; The turn it starts, by its request, on all of it
                              ;; (where prompt motion lands too): a diff or a
                              ;; rollback of the turn at point reads it.
                              (let ((line (if (plist-get event :unconfirmed)
                                              (progn
                                                (add-face-text-property 0 (length line) 'romacs-agent-log-queued t line)
                                                line)
                                            (romacs-agent-log-rounds-you line))))
                                (if-let* ((request (plist-get event :request)))
                                    (propertize line 'romacs-agent-log-turn request)
                                  line))))))

(defun romacs-agent-log--done (session event)
  "Close SESSION's turn at EVENT.  Its line says how long it took
\(`romacs-agent-log-work'); how it failed is drawn at its end, and RET there
shows the cost."
  (setq romacs-agent-log--current nil romacs-agent-log--early nil)
  (romacs-agent-log--close-asks session event 'turn-end)
  (romacs-agent-log--close-stream)
  (romacs-agent-log--apart)
  (if (romacs-agent-log-work-tells-end-p event)
      (romacs-agent-log--ended-in (if (plist-get event :interrupted) 'interrupted 'turn))
    (let* ((cost (plist-get event :cost))
           (reason (or (plist-get event :reason) (and (plist-get event :error) (plist-get event :text))))
           (facts (delq nil (list (and (plist-get event :interrupted) "interrupted")
                                  (when-let* ((s (plist-get event :duration))) (romacs-duration s))
                                  (when-let* ((time (plist-get event :time))) (format-time-string "%H:%M" time))
                                  (and (stringp reason) (not (string-blank-p reason))
                                       (propertize reason 'face 'romacs-agent-log-denied 'romacs-agent-log-failure t)))))
           (text (concat " " (string-join facts " · "))))
      (if (null facts) (romacs-agent-log--mark-end 'turn event)
        (add-face-text-property 0 (length text) 'romacs-agent-log-rule t text)
        (romacs-agent-log--line event 'turn
                                (propertize (concat (romacs-agent-glyph-styled 'turn-end) text)
                                            'romacs-agent-log-full (and cost (cons nil (format "Reported cost so far $%.2f." cost)))))))))

(defun romacs-agent-log--attributed (event)
  "Draw EVENT, who answered a request: said, its block settled once its
answer is written."
  (push (plist-get event :request-id) romacs-agent-log--attributed)
  (romacs-agent-log--put-answer
   event
   ;; A service older than :actor says who alone.
   (romacs-agent-log--answer-text (or (plist-get event :actor) (list :kind (or (plist-get event :by) "unknown")))
                                  (plist-get event :decision) (plist-get event :scope) (plist-get event :reason)
                                  (plist-get event :answers))))

(defun romacs-agent-log--excerpt (event shown more full)
  "Draw EVENT as a note of SHOWN, what MORE says it leaves out under it, if
anything, and FULL on RET from anywhere in the entry."
  (romacs-agent-log--line event 'note
                          (propertize (concat "· " shown (and more (concat "\n" more)))
                                      'romacs-agent-log-full (cons nil full))
                          'romacs-agent-log-note))

(defun romacs-agent-log--status (event)
  "Draw EVENT, what a harness says, as a note: its excerpt when it has a
`:full'.  What a session's state says (the header shows it) is no line."
  (let ((text (plist-get event :text)) (full (plist-get event :full)))
    (cond ((member text '(nil "requesting" "selection armed")))
          (full (romacs-agent-log--excerpt
                 event text (romacs-agent-log--omission nil (romacs-agent-rows-size full)) full))
          (t (romacs-agent-log--note event text)))))

(defun romacs-agent-log--compacted (event)
  "Preview EVENT's summary, keeping the whole text on RET."
  (if-let* ((summary (plist-get event :text)))
      (let* ((start (plist-get event :preview-start))
             (preview (if (and (natnump start) (<= start (length summary))) (substring summary start) summary))
             (lines (romacs-agent-log--lines preview romacs-agent-log-output-lines)))
        (romacs-agent-log--excerpt event (concat "context compacted\n" (car lines))
                                   (romacs-agent-log--more (cdr lines) romacs-agent-log-output-lines summary) summary))
    (romacs-agent-log--note event "context compacted")))

(defun romacs-agent-log--exit (session event)
  "Draw EVENT, SESSION's harness exited: a turn it cut is a round ended,
and an exit a per-turn driver's turn did not mean is said."
  (setq romacs-agent-log--current nil romacs-agent-log--early nil)
  (romacs-agent-log--close-asks session event 'exit)
  (romacs-agent-log--close-stream)
  (unless (and (romacs-agent--per-turn-p session) (eql (plist-get event :status) 0))
    (romacs-agent-log--note event (format "harness exited (%s)" (plist-get event :status)) 'stop)))

(defun romacs-agent-log--unknown (event)
  "Draw EVENT, what Romacs does not read of its harness: named, its whole
on RET."
  (let* ((raw (plist-get event :raw))
         (name (or (plist-get event :method)
                   (and (hash-table-p raw) (stringp (gethash "type" raw)) (gethash "type" raw))
                   (and (stringp raw) (truncate-string-to-width (car (split-string raw "\n")) 100
                                                                nil nil (truncate-string-ellipsis)))
                   "a line Romacs does not read")))
    (romacs-agent-log--line event 'note
                            (propertize (concat "· " name)
                                        'romacs-agent-log-full (cons nil (if (stringp raw) raw (romacs-agent-log--json raw))))
                            'romacs-agent-log-note)))

(defun romacs-agent-log--attachments (event)
  "Draw each file in EVENT as an openable transcript entry."
  (dolist (item (plist-get event :attachments))
    (let* ((file (plist-get item :path))
           (label (or (plist-get item :alt) (file-name-nondirectory file))))
      (romacs-agent-log--line event 'attachment
                              (propertize label 'romacs-markdown-link-target (cons label file)
                                          'mouse-face 'highlight 'help-echo file)
                              'romacs-agent-log-image-link))))

(defun romacs-agent-log-draw (session event)
  "Draw SESSION's EVENT in the current chat, wherever the user narrowed it."
  (save-restriction
    (widen)
    (if (and (plist-get event :unconfirmed) (memq romacs-agent-log--root-kind '(turn interrupted)))
        ;; A late acknowledgement adds a recallable row, not a new turn.
        (let ((ended romacs-agent-log--root-kind))
          (romacs-agent-log--draw-event session event)
          (romacs-agent-log--ended-in ended))
      (romacs-agent-log-work-comes event)
      (let ((call (romacs-agent-log--block (plist-get event :id))))
        (romacs-agent-log--draw-event session event)
        (romacs-agent-log-work-came event call)))))

(defun romacs-agent-log--draw-event (session event)
  "Draw SESSION's EVENT in the current chat, all of it in reach."
  (romacs-agent-log-steps-turn event)
  (pcase (plist-get event :type)
    ('input (romacs-agent-log--prompt event))
    ('attachments (romacs-agent-log--attachments event))
    ;; A per-turn driver's delivery waiting: its `input' draws it.
    ('incoming nil)
    ('arrival (romacs-agent-log-rounds-incoming event event))
    ('delta (when-let* ((text (plist-get event :text))) (romacs-agent-log--stream event 'text text)))
    ('thinking (when-let* ((text (plist-get event :text))) (romacs-agent-log--stream event 'thinking text)))
    ('message-end (if-let* ((block (romacs-agent-log--block (plist-get event :parent))))
                      (romacs-agent-log--flush block)
                    (romacs-agent-log--close-stream)))
    ((or 'tool 'task)
     (when-let* ((id (romacs-agent-log--draw-call session event)))
       (romacs-agent-log-activity-call-changed id)))
    ('tool-output (romacs-agent-log--tool-output event))
    ('run (romacs-agent-log--close-asks session event 'exit))
    ('approval (romacs-agent-log--ask session event))
    ;; Who answered: said, the block settled once its answer is written.
    ('attributed (romacs-agent-log--attributed event))
    ('answered (romacs-agent-log--answered event))
    ('plan (romacs-agent-log--plan session event))
    ('steps (romacs-agent-log-steps-draw event))
    ('done (romacs-agent-log--done session event))
    ('error (romacs-agent-log--line event 'error (concat (romacs-agent-glyph 'denied) " " (or (plist-get event :text) "error")) 'romacs-agent-log-denied))
    ('unstarted (romacs-agent-log--line event 'error (concat (romacs-agent-glyph 'denied) " " (or (plist-get event :text) "never started"))
                                        'romacs-agent-log-denied))
    ('status (romacs-agent-log--status event))
    ('compacted (romacs-agent-log--compacted event))
    ;; A harness transcript's line not going on from the one above it.
    ('seam (romacs-agent-log--note event "goes on from an earlier point"))
    ('large (romacs-agent-log--note event (format "a record of %s (%d bytes), not shown"
                                                  (file-size-human-readable (plist-get event :bytes)) (plist-get event :bytes))))
    ('exit (romacs-agent-log--exit session event))
    ('renewed (romacs-agent-log--note event (romacs-agent-log--renewed-text event)))
    ('forked (romacs-agent-log--note event (format "forked from %s" (or (plist-get event :title) (plist-get event :from)))))
    ('rolled-back (romacs-agent-log-turns-rolled-back event))
    ('replied (romacs-agent-log--note event (format "replied to %s" (plist-get event :message))))
    ('selection (romacs-agent-log--note event (romacs-agent-log--selection-text event)))
    ('unknown (romacs-agent-log--unknown event))
    ;; State, not content: the header and separator say it.
    (_ nil)))

;;; The separator and header

(defun romacs-agent-log--quiet-context (session)
  "Describe a quiet wait near SESSION's context limit, without guessing its cause."
  (when-let* (((eq (romacs-agent-state session) 'running))
              ((not romacs-agent-log--current))
              ((> (or (romacs-agent-input-seq session) 0) (romacs-agent-done-seq session)))
              (last (romacs-agent-last-time session))
              ((>= (- (float-time) last) 15))
              (pct (romacs-agent-context-percent session))
              ((>= pct 90)))
    (format "Waiting · last reported context %d%%" pct)))

(defun romacs-agent-log--working-label (session)
  "Describe SESSION's current work beside the divider."
  (let ((state (romacs-agent-driver-state session)))
    (cond ((plist-get state :compaction) "Compacting context")
          ((plist-get state :thinking) (romacs-agent-log-steps-label "Thinking"))
          ((romacs-agent-log--quiet-context session))
          (t (romacs-agent-log-steps-label)))))

(defun romacs-agent-log--doing (session)
  "What SESSION does now, as the separator says it: (STATE . WORDS).
This chat's own facts come first: a request it shows still pending, or
a plan it offers, waits on the user, though the session's state may not
say so yet (a remote mirror's row comes after its requests).  Else STATE
is the session's own (`romacs-agent-doing').  WORDS is nil when the
divider supplies its own default."
  (let* ((state (romacs-agent-state session))
         (pending (romacs-agent-log--pending))
         (doing (if pending 'waiting (romacs-agent-ui--shown-doing session (romacs-agent-doing session)))))
    (cond
     ((eq doing 'waiting)
      (let ((question (when-let* ((ask (car pending)))
                        (get-text-property (romacs-agent-log-ask-start ask) 'romacs-agent-log-questions))))
        (cons 'waiting (substitute-command-keys
                        (concat (romacs-agent-glyph 'asks) " Waits on you · \\<romacs-agent-log-mode-map>"
                                (and question "\\[romacs-agent-log-allow] choose · \\[romacs-agent-log-deny] decline · ")
                                "\\[romacs-agent-log-next-ask] goes to it")))))
     ((and (eq doing 'idle) (eq state 'idle) (romacs-agent-plan-offer-waits session))
      (cons 'waiting (substitute-command-keys
                      (concat (romacs-agent-glyph 'asks) " Plan ready: \\<romacs-agent-log-mode-map>\\[romacs-agent-log-allow] proceeds, leaving plan mode · type to keep planning"))))
     ((romacs-agent-composer-slash-doing (current-buffer)))
     ;; Busy or idle, the divider's motion says; what runs, its row does.
     ((eq doing 'working) (cons 'working (romacs-agent-log--working-label session)))
     ((and (eq doing 'failed) (eq romacs-agent-log--root-kind 'interrupted)) '(idle))
     ;; Keep the word unless the transcript ends with the failure itself.
     ((eq doing 'failed)
      (let ((end romacs-agent-log--end))
        (cons 'failed (unless (and end (<= (+ (point-min) 2) end (point-max))
                                   (get-text-property (- end 2) 'romacs-agent-log-failure))
                        "Failed"))))
     (t (cons 'idle (unless (or (eq state 'idle) (romacs-agent--background-waiting-p session))
                      (capitalize (symbol-name state))))))))

(defvar romacs-agent-log-separator-rows-function nil
  "A function of no arguments giving the rows the separator shows between
its rule and the composer's prompt, each ending in a newline (what waits
to be sent: romacs-agent-log-queue.el), or nil for none.")

(defvar-local romacs-agent-log--jobs nil
  "Watched jobs last shown on this chat's separator.")

(defun romacs-agent-log--job-label (session)
  "Describe SESSION's background units, keeping full names on hover."
  (when-let* ((units (and (eq romacs-agent-log--source romacs-agent-log-local)
                         (plist-get (romacs-agent-watch-waits session) :units))))
    (propertize (if (cdr units) (format "%d background jobs" (length units))
                  ;; The eight-cell track, spaces and label fit a 40-column split.
                  (concat "Job · " (romacs-truncate-middle (string-remove-suffix ".service" (car units)) 22)))
                'romacs-agent-log-job-unit (and (not (cdr units)) (car units))
                'face 'romacs-agent-log-background 'help-echo (string-join units "\n"))))

(defun romacs-agent-log--accent (doing)
  "Theme accent for DOING, or nil for a quiet divider."
  (pcase (car doing)
    ('working 'romacs-working-running)
    ('background 'romacs-agent-log-background)
    ('waiting 'romacs-working-waiting)
    ('failed 'romacs-working-failed)))

(defconst romacs-agent-log--label-column 8
  "The columns of rule before what the divider says, moving or still.")

(defun romacs-agent-log--track-width (doing)
  "Columns of moving light before DOING's label, or nil at rest."
  (and (memq (car doing) '(working background)) romacs-agent-log--label-column))

(defun romacs-agent-log--sweep-picture (front)
  "The divider's line with the light on it, its FRONT so many columns along.
The light falls off fast before its front and slowly behind it."
  (cons 0 (cl-loop for i to (* 4 romacs-agent-log--label-column)
                   for x = (/ i 4.0)
                   for light = (exp (* -0.5 (expt (* (if (> x front) 6.0 1.3) (- x front)) 2)))
                   ;; Half a pixel up, where the line of most fonts falls on whole ones.
                   collect (list x -0.05 (+ 0.1 (* 0.2 light)) (+ 0.4 (* 0.6 light))))))

(defun romacs-agent-log--sweep ()
  "The film of a light that goes along the divider's line, over and over.
Drawn when first asked for.  At rest it is the line alone."
  (let ((film 'romacs-agent-log-sweep) (cols romacs-agent-log--label-column))
    (unless (get film 'romacs-film)
      ;; Held as a working mark's pictures are, so both move in the same frames;
      ;; the light has gone from one end before it comes in at the other.
      (define-film film :columns cols
        :frames (cl-loop for i below 20 collect
                         (list 66 (romacs-agent-log--sweep-picture (- (/ (* i (+ cols 3)) 20.0) 0.5))))))
    film))

(defun romacs-agent-log--divider-text (doing)
  "Hairline for DOING.  A steady label keeps activity clear without motion.
The line itself has the state's colour only where light moves on it."
  (let ((accent (romacs-agent-log--accent doing))
        (label (or (cdr doing) (and (eq (car doing) 'working) "Working")))
        (line 'romacs-agent-log-rule-line))
    (concat (if-let* ((cols (romacs-agent-log--track-width doing)))
                (propertize (make-string cols ?\s) 'face accent 'romacs-film (romacs-agent-log--sweep))
              (when label
                ;; A stretch, as what a window extends is: text would take
                ;; its line's height from a label's icon.
                (propertize " " 'face line 'display `(space :width ,romacs-agent-log--label-column))))
            (when label
              (let ((face (pcase (car doing)
                            ('waiting 'romacs-agent-log-ask)
                            ('failed 'romacs-agent-log-denied)
                            (_ (or accent 'romacs-agent-log-rule)))))
                (concat " " (propertize label 'face (list face 'bold)) " ")))
            (propertize "\n" 'face line))))

(defun romacs-agent-log--write-separator (divider rows)
  "Write DIVIDER and ROWS below the live activity, preserving the composer."
  (let* ((marker (romacs-agent-log--divider-marker))
         (end (marker-position romacs-agent-log--end))
         (bounds (romacs-agent-log-activity-bounds))
         (start (if bounds (marker-position (cdr bounds)) end))
         (gap (concat (and (not bounds) "\n")
                      (and romacs-agent-log--jobs (not (eq (car romacs-agent-log--state) 'background))
                           (concat romacs-agent-log--jobs "\n"))))
         (old (- (if romacs-agent-log--floating (point-max) romacs-agent-log--input) start))
         (prompt (if romacs-agent-log--floating
                     (concat rows romacs-agent-log-foot-row)
                   (concat rows (propertize (concat (romacs-agent-glyph 'composer) " ")
                                            'face (if romacs-agent-log--sending 'romacs-agent-compose-sending
                                                    'romacs-agent-log-prompt))))))
    (goto-char start)
    (insert (romacs-agent-log--separator-field (concat gap divider prompt)))
    (delete-region (point) (+ (point) old))
    (set-marker romacs-agent-log--input (point))
    (set-marker marker (+ start (length gap)))
    (when bounds (set-marker (cdr bounds) start))
    (set-marker romacs-agent-log--end end)
    (romacs-agent-log--sync-gap)
    (when romacs-agent-log--floating
      (romacs-agent-log-foot-place)
      (romacs-agent-composer-refresh-foot (current-buffer)))))

(defun romacs-agent-log--activity-refresh ()
  "Show the round's threads and the active subagents above the divider."
  (when romacs-agent-log--input
    (save-restriction
      (widen)
      (let ((prior (romacs-agent-log-activity-bounds))
            (text (buffer-chars-modified-tick))
            (end (marker-position romacs-agent-log--end)))
        (romacs-agent-log--writing
          (romacs-agent-log-activity-set romacs-agent-log--session end)
          (set-marker romacs-agent-log--end end))
        (when (romacs-agent-log-activity-bounds) (romacs-agent-log--tick-start))
        (cond ((not (eq (null prior) (null (romacs-agent-log-activity-bounds)))) (romacs-agent-log--separator t))
              ((/= text (buffer-chars-modified-tick)) (romacs-agent-log-foot-keep-down)))))))

(defun romacs-agent-log--separator (&optional force)
  "Write the separator again when what the session does, or what waits to
be sent, changed; a plan row its session no longer offers takes y no
more (`romacs-agent-log--offer-moved')."
  (romacs-agent-log--offer-moved)
  (let* ((jobs (romacs-agent-log--job-label romacs-agent-log--session))
         (doing (romacs-agent-log--doing romacs-agent-log--session))
         (doing (if (and jobs (equal doing '(idle))) (cons 'background jobs) doing))
         (rows (and romacs-agent-log-separator-rows-function (funcall romacs-agent-log-separator-rows-function))))
    (when (or force (not (equal-including-properties jobs romacs-agent-log--jobs))
              (not (equal doing romacs-agent-log--state))
              (not (equal-including-properties rows romacs-agent-log--rows)))
      (let ((on (romacs-agent-log-queue--item-at)) (others (romacs-agent-log-queue--on)))
        (setq romacs-agent-log--state doing romacs-agent-log--rows rows romacs-agent-log--jobs jobs)
        (romacs-agent-log--writing
          (save-restriction
            (widen)
            (save-excursion
              ;; The new one put before the old one goes: a point in the
              ;; composer stays there, one at the transcript's end stays there.
              (romacs-agent-log--write-separator (romacs-agent-log--divider-text doing) rows)))
          (romacs-agent-log-attach-place))
        (romacs-agent-log-queue--goto on)
        (pcase-dolist (`(,window . ,item) others)
          (when-let* ((at (romacs-agent-log-queue--at item))) (set-window-point window at)))
        (romacs-agent-log-foot-keep-down)))))

(defun romacs-agent-log--marks-changed ()
  "A mark of `romacs-agent-glyph-alist' changed: every chat's separator,
the composer's mark in it, is written again, a narrowed chat's too."
  (dolist (buffer (buffer-list))
    (when (markerp (buffer-local-value 'romacs-agent-log--input buffer))
      (with-current-buffer buffer
        (if (not (buffer-narrowed-p))
            (romacs-agent-log--separator t)
          ;; The narrowing's end stays before the separator written at it.
          (let ((beg (point-min-marker)) (end (copy-marker (point-max))))
            (unwind-protect (progn (widen) (romacs-agent-log--separator t))
              (narrow-to-region beg end)
              (set-marker beg nil)
              (set-marker end nil))))))))

(add-hook 'romacs-agent-glyph-alist-changed-hook #'romacs-agent-log--marks-changed)

;;; Activity in visible chats

;; One timer checks for quiet turns and workers once a second.  The
;; header changes only when its inputs do.  The timer stops when no
;; visible turn or worker is active.
(defvar romacs-agent-log--ticker nil
  "Timer refreshing activity in visible running chats.")

(defun romacs-agent-log--tick ()
  "Refresh headers and marks of visible running chats and stop when none run."
  (let ((running nil))
    (dolist (window (window-list-1 nil 'nomini 'visible))
      (with-current-buffer (window-buffer window)
        (when (and (derived-mode-p 'romacs-agent-log-mode)
                   (romacs-agent-log--writing (romacs-agent-log-activity-tick)))
          (setq running t))
        (when (and (derived-mode-p 'romacs-agent-log-mode)
                   (romacs-agent-composer--busy-p (current-buffer)))
          (setq running t)
          (when (and (equal romacs-agent-log--state '(working))
                     (romacs-agent-log--quiet-context romacs-agent-log--session))
            (romacs-agent-log--separator))
          (romacs-agent-log--header-show))))
    (unless (or running (not (timerp romacs-agent-log--ticker)))
      (cancel-timer romacs-agent-log--ticker)
      (setq romacs-agent-log--ticker nil))))

(defun romacs-agent-log--tick-start ()
  "Start the activity ticker if it is not already running."
  (unless (timerp romacs-agent-log--ticker)
    (setq romacs-agent-log--ticker (run-at-time 1 1 #'romacs-agent-log--tick))))

(provide 'romacs-agent-log-render)
;;; romacs-agent-log-render.el ends here
