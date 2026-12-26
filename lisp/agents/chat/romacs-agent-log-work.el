;;; romacs-agent-log-work.el --- An agent's turn as one object of its chat  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A chat is a list of turns.  A turn that is over reads:
;;
;;   what the user asked, in its box
;;   ▸ Work 12 ──────────────────────── 2m12s · 17:50
;;   the answer
;;   what came of it: files and commits, as VC shows them
;;
;; The work is all else: calls, thoughts, what other sessions reported and
;; the sentences between them.  RET or a click on its line shows it, in the
;; order it came.  While the turn goes on, what the agent said last and its
;; last few rows show in place of all of them.
;;
;; All of it stays in the transcript where it was written, hidden by
;; overlays: search opens what it finds, copies and agents have the whole.
;; `romacs-agent-log-replies-kept' says which words stay on the page.
;;
;; A turn is known by its items, one for each entry put at the transcript's
;; end (`romacs-agent-log--entry-function').  An event costs what shows of
;; its turn and a turn's end what the turn holds, never what the transcript
;; does.  Nothing is folded under a reader (`romacs-agent-log-foot-readers').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'romacs-agent-diff)
(require 'romacs-agent-log-blocks)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-fit)
(require 'romacs-agent-log-foot)
(require 'romacs-agent-log-replies)
(require 'romacs-agent-log-tally)
(require 'romacs-agent-log-thinking)
(require 'romacs-quantity)
(require 'romacs-ui)

(declare-function vc-change-show-file "vc-change" (root base target file &optional title))
(declare-function vc-change-show-revision "vc-change" (revision &optional title))
(declare-function romacs-agent-log-turns-here "romacs-agent-log-turns" ())

(defcustom romacs-agent-log-work-rows 3
  "How many rows of the work under way show."
  :type 'natnum :group 'romacs-agent)

(defface romacs-agent-log-work '((t :inherit romacs-ui-muted))
  "The line a turn's work is under.")

(cl-defstruct (romacs-agent-log-item (:constructor romacs-agent-log-item--make) (:copier nil))
  "An entry of the turn under way.  It ends where the next begins."
  (kind nil :documentation "Its entry's kind.")
  (start nil :documentation "A marker where it was put.")
  (next nil :documentation "The item after it, nil for the last.")
  (waits nil :documentation "Whether it is a question or a plan, the user's to answer.")
  (ask nil :documentation "The id of the request it is, or nil.")
  (commentary nil :documentation "Whether its harness marks it as said between calls.")
  (text nil :documentation "Its first words, once it is over."))

(cl-defstruct (romacs-agent-log-work (:constructor romacs-agent-log-work--make) (:copier nil))
  "A turn: the line its work is under, and what is after that."
  (head nil :documentation "A marker where its line begins.")
  (end nil :documentation "A marker where it ends, nil while it goes on.")
  (items nil :documentation "Its items, the last first, while it goes on.")
  (stands nil :documentation "Those of `items' that may stand on the page by themselves.")
  (said nil :documentation "The last of `items' that is words, the agent's or the user's.")
  (kept nil :documentation "Those of `items' whose words stay, as far as is known.")
  (shows nil :documentation "What shows of it, but of `items': (START END . GAP) each, markers.")
  (goes nil :documentation "Its last entry's kind when it goes on in what a chat shows under its page.")
  (steps 0 :documentation "How many calls it made.")
  (inputs nil :documentation "What each call that has not ended was given, by its id.")
  (tally (romacs-agent-log-tally-make) :documentation "What came of it.")
  (facts nil :documentation "What its line says at the right, once it is over.")
  (folds nil :documentation "Whether it has work to show or hide.")
  (open nil :documentation "Whether its work shows: t, or `read' while a reader keeps it as it was.")
  (hides nil :documentation "The overlays that hide the rest."))

(defvar-local romacs-agent-log-work--now nil "The `romacs-agent-log-work' of the turn under way, or nil.")
(defvar-local romacs-agent-log-work--over nil "The `romacs-agent-log-work' of each turn that is over.")
(defvar-local romacs-agent-log-work--came nil
  "What came since what shows was last seen to: `words' when it has a say
in which words stay, t for anything else, or nil.")

(defvar romacs-agent-log-work--at-once nil "Whether many events are being drawn, and what shows waits for the last.")

(defmacro romacs-agent-log-work-at-once (&rest body)
  "BODY, which draws many events in the current chat: what shows of a turn
that goes on is seen to once, after them."
  (declare (indent 0))
  `(prog1 (let ((romacs-agent-log-work--at-once t)) ,@body)
     (when (and romacs-agent-log-work--now (not romacs-agent-log-work--at-once))
       (romacs-agent-log-work--keep romacs-agent-log-work--now)
       (romacs-agent-log-work--refresh romacs-agent-log-work--now))))

;;; Its line

(defvar-keymap romacs-agent-log-work-map
  :doc "The mouse on the line of a turn's work and on what came of it."
  "<mouse-1>" #'romacs-agent-log-work-click)

(defun romacs-agent-log-work--opens (text)
  "TEXT as a line the mouse opens, the transcript's keys on it."
  (propertize text 'keymap (make-composed-keymap romacs-agent-log-work-map (or romacs-agent-log--text-map romacs-agent-log-transcript-map))
              'mouse-face 'highlight 'pointer 'hand))

(defun romacs-agent-log-work--heading (work)
  "What WORK's line says: how many calls and, while it goes on, the lines
they changed; how long it took once it is over."
  (let ((live (not (romacs-agent-log-work-end work))) (steps (romacs-agent-log-work-steps work)))
    (concat (when (romacs-agent-log-work-folds work)
              (concat (propertize (if (or live (romacs-agent-log-work-open work)) "▾ " "▸ ") 'face 'romacs-ui-rule-label)
                      (propertize "Work" 'face 'romacs-agent-log-work)
                      (and (> steps 0) (concat " " (romacs-ui-tag (number-to-string steps) :look 'muted)))
                      (when-let* ((counts (and live (romacs-agent-log-tally-counts (romacs-agent-log-work-tally work)))))
                        (concat "  " counts))
                      " "))
            (romacs-ui-rule :align-to 'right :meta (romacs-agent-log-work-facts work)))))

(defun romacs-agent-log-work--put-heading (work)
  "Write WORK's line anew.  Its line break stays, and what follows its place."
  (romacs-agent-log--writing
    (save-excursion
      (goto-char (romacs-agent-log-work-head work))
      (let ((line (romacs-agent-log--sealed (romacs-agent-log-work--line work))) (at (point)))
        (unless (equal-including-properties line (buffer-substring at (pos-eol)))
          (delete-region at (pos-eol))
          (insert line)
          (set-marker (romacs-agent-log-work-head work) at))))))

(defun romacs-agent-log-work--line (work)
  "WORK's line without its end."
  (let ((line (romacs-agent-log-work--opens (romacs-agent-log-work--heading work))))
    (add-text-properties 0 1 '(romacs-agent-log-entry work) line)
    (propertize line 'romacs-agent-log-work work)))

(defun romacs-agent-log-work--begin ()
  "Begin a turn at the transcript's end."
  (romacs-agent-log--close-stream)
  (romacs-agent-log--apart)
  (let ((work (romacs-agent-log-work--make :head (copy-marker romacs-agent-log--end))))
    (romacs-agent-log--put (concat (romacs-agent-log-work--line work) "\n" (propertize "\n" 'romacs-agent-decor t)))
    (setq romacs-agent-log-work--now work)))

;;; Its items

(defun romacs-agent-log-work--take (kind at)
  "An entry of KIND was put AT, at the transcript's end: one more of the
turn under way.  A call here has a say of its row, a request of its keys."
  (when-let* ((work romacs-agent-log-work--now) ((not (eq kind 'work))))
    (let ((ask (get-text-property at 'romacs-agent-log-request))
          (item (romacs-agent-log-item--make :kind kind :start (copy-marker at))))
      (setf (romacs-agent-log-item-ask item) ask
            (romacs-agent-log-item-waits item) (or (eq kind 'plan)
                                                   (and ask (or (get-text-property at 'romacs-agent-log-questions)
                                                                (get-text-property at 'romacs-agent-log-plan))
                                                        t)))
      (romacs-agent-log-work--drop-gone work at)
      (romacs-agent-log-work--add work item)
      (setq romacs-agent-log-work--came
            (if (or (eq romacs-agent-log-work--came 'words) (memq kind '(text prompt arrival)) (romacs-agent-log-item-waits item))
                'words t)))))

(defun romacs-agent-log-work--add (work item)
  "Make ITEM the last of WORK."
  (when-let* ((last (car (romacs-agent-log-work-items work))))
    (setf (romacs-agent-log-item-next last) item)
    (romacs-agent-log-work--read-words last))
  (push item (romacs-agent-log-work-items work))
  (when (memq (romacs-agent-log-item-kind item) '(text prompt)) (setf (romacs-agent-log-work-said work) item))
  (pcase (romacs-agent-log-item-kind item)
    ('tool (cl-incf (romacs-agent-log-work-steps work))
           (setf (romacs-agent-log-work-folds work) t))
    ((or 'thinking 'arrival) (setf (romacs-agent-log-work-folds work) t))
    ((or 'text 'note 'answer))
    (_ (push item (romacs-agent-log-work-stands work)))))

(defun romacs-agent-log-work--drop-gone (work at)
  "Drop of WORK the items past AT: a prompt shown before its record is taken
off the chat while what comes before it is drawn (`romacs-agent-log-ahead')."
  (while (when-let* ((last (car (romacs-agent-log-work-items work)))) (>= (romacs-agent-log-item-start last) at))
    (let ((gone (pop (romacs-agent-log-work-items work))))
      (setf (romacs-agent-log-work-stands work) (delq gone (romacs-agent-log-work-stands work)))
      (when (eq gone (romacs-agent-log-work-said work))
        (setf (romacs-agent-log-work-said work)
              (seq-find (lambda (item) (memq (romacs-agent-log-item-kind item) '(text prompt))) (romacs-agent-log-work-items work))))
      (set-marker (romacs-agent-log-item-start gone) nil)))
  (when-let* ((last (car (romacs-agent-log-work-items work)))) (setf (romacs-agent-log-item-next last) nil)))

(defun romacs-agent-log-work--item-start (item)
  "Where ITEM's text begins: what an earlier call put there since goes before it."
  (let ((at (marker-position (romacs-agent-log-item-start item))))
    (if (get-text-property at 'romacs-agent-log-entry) at
      (next-single-property-change at 'romacs-agent-log-entry nil romacs-agent-log--end))))

(defun romacs-agent-log-work--item-end (item)
  "Where ITEM's text ends."
  (if-let* ((next (romacs-agent-log-item-next item))) (romacs-agent-log-work--item-start next)
    (marker-position romacs-agent-log--end)))

(defun romacs-agent-log-work--read-words (item)
  "Keep the first words of ITEM, which is over."
  (when (eq (romacs-agent-log-item-kind item) 'text)
    (let ((start (romacs-agent-log-work--item-start item)))
      (setf (romacs-agent-log-item-text item)
            (buffer-substring-no-properties start (min (+ start romacs-agent-log-replies-read) (romacs-agent-log-work--item-end item)))))))

(defun romacs-agent-log-work--entries (work &optional says)
  "WORK's items as `romacs-agent-log-replies-kept' takes them, those still
being said left out; with SAYS from the last SAYS of its words on."
  (let ((entries nil) (items (romacs-agent-log-work-items work)))
    (while (and items (not (eql says 0)))
      (let* ((item (pop items)) (text (romacs-agent-log-item-text item)))
        (pcase (romacs-agent-log-item-kind item)
          ('text (when says (cl-decf says))
                 (when text (push `(says ,item ,text . ,(romacs-agent-log-item-commentary item)) entries)))
          ('prompt (push '(asks) entries))
          ('arrival (push '(wakes) entries))
          ('tool (push '(work) entries))
          (_ (push (if (romacs-agent-log-item-waits item) '(waits) '(thinks)) entries)))))
    entries))

;;; What shows

(defconst romacs-agent-log-work--rows '(tool note answer arrival thinking outcome)
  "The kinds of entries that are rows, which stand close to each other.")

(defun romacs-agent-log-work--row-p (item)
  "Whether ITEM is a row."
  (memq (romacs-agent-log-item-kind item) romacs-agent-log-work--rows))

(defun romacs-agent-log-work--stands-p (item over)
  "Whether ITEM stands on the page by itself, in a turn that is OVER or not:
a request until it is answered and the list of steps until the turn is over."
  (pcase (romacs-agent-log-item-kind item)
    ('steps (not over))
    ('ask (or (romacs-agent-log-item-waits item) (romacs-agent-log--ask-of (romacs-agent-log-item-ask item))))
    (_ t)))

(defun romacs-agent-log-work--last-rows (work)
  "Of WORK what is said last and the last few rows after it."
  (let ((items (romacs-agent-log-work-items work)) (said (romacs-agent-log-work-said work)) (rows nil))
    (while (and items (not (eq (car items) said)) (< (length rows) romacs-agent-log-work-rows))
      (let ((item (pop items))) (when (romacs-agent-log-work--row-p item) (push item rows))))
    (if (and said (eq (romacs-agent-log-item-kind said) 'text)) (cons said rows) rows)))

(defun romacs-agent-log-work--shown (work)
  "The items of WORK that show, in order."
  (let* ((over (romacs-agent-log-work-end work))
         (stands (seq-filter (lambda (item) (romacs-agent-log-work--stands-p item over)) (romacs-agent-log-work-stands work))))
    (sort (delete-dups (append stands (romacs-agent-log-work-kept work)
                               (unless over (romacs-agent-log-work--last-rows work))))
          :key (lambda (item) (marker-position (romacs-agent-log-item-start item))) :in-place t)))

(defun romacs-agent-log-work--extent (item)
  "What shows of ITEM, (START . END), whole lines without the blank ones
around them: of a call its row."
  (save-excursion
    (let ((limit (romacs-agent-log-work--item-end item)))
      (goto-char (romacs-agent-log-work--item-start item))
      (skip-chars-forward "\n" limit)
      (let ((start (point)))
        (if (memq (romacs-agent-log-item-kind item) '(tool note arrival)) (end-of-line)
          (goto-char limit)
          (skip-chars-backward "\n" start))
        (cons start (min limit (1+ (point))))))))

(defun romacs-agent-log-work--extents (work)
  "What shows of WORK, (START END . GAP) each, GAP whether it stands apart
from what shows before it."
  (let ((apart t))
    (append (romacs-agent-log-work-shows work)
            (mapcar (lambda (item)
                      (let ((words (not (romacs-agent-log-work--row-p item))) (extent (romacs-agent-log-work--extent item)))
                        (prog1 `(,(car extent) ,(cdr extent) . ,(or words apart)) (setq apart words))))
                    (romacs-agent-log-work--shown work)))))

(defun romacs-agent-log-work--body (work)
  "Where what is under WORK's line begins."
  (save-excursion (goto-char (romacs-agent-log-work-head work)) (pos-bol 2)))

(defun romacs-agent-log-work--between (shows from end over)
  "What of FROM..END is hidden for SHOWS, extents in order, to show:
\(START . END) each.  A line break stays before what stands apart and, in a
turn that is OVER, at its end."
  (let ((hidden nil))
    (cl-flet ((hide (start end) (when (< start end) (push (cons start end) hidden))))
      (pcase-dolist (`(,start ,stop . ,gap) shows)
        (hide from (if gap (1- start) start))
        (setq from (max from stop)))
      (hide from (if over (1- end) end)))
    (nreverse hidden)))

(defun romacs-agent-log-work--hide (work hidden)
  "Have WORK's overlays hide HIDDEN, (START . END) each, and nothing else."
  (let ((free (romacs-agent-log-work-hides work)) (over (and (romacs-agent-log-work-end work) t)) (used nil))
    (pcase-dolist (`(,start . ,end) hidden)
      (if free (move-overlay (car free) start end)
        ;; What a call still puts at the end of a turn that is over is work.
        (let ((overlay (make-overlay start end nil nil over)))
          (overlay-put overlay 'invisible t)
          (overlay-put overlay 'romacs-agent-log-work work)
          (overlay-put overlay 'isearch-open-invisible #'romacs-agent-log-work--found)
          (push overlay free)))
      (push (pop free) used))
    (mapc #'delete-overlay free)
    (setf (romacs-agent-log-work-hides work) used)))

(defun romacs-agent-log-work--lay-out (work)
  "Write WORK's line and hide of what is under it what does not show."
  (romacs-agent-log-work--put-heading work)
  (let ((end (romacs-agent-log-work-end work)))
    (romacs-agent-log-work--hide
     work (unless (romacs-agent-log-work-open work)
            (romacs-agent-log-work--between (romacs-agent-log-work--extents work)
                                            (romacs-agent-log-work--body work) (or end romacs-agent-log--end) end)))))

(defun romacs-agent-log-work--read-p (work)
  "Whether a reader is in WORK, or a region reaches into it."
  (let ((start (marker-position (romacs-agent-log-work-head work))) (end (or (romacs-agent-log-work-end work) romacs-agent-log--end)))
    (or (and mark-active (mark t) (< (mark t) end) (> (max (point) (mark t)) start))
        (seq-some (lambda (window) (and (< (window-start window) end) (>= (window-point window) start)))
                  (romacs-agent-log-foot-readers)))))

;;; Opening

(defun romacs-agent-log-work--open (work open)
  "Show WORK's work when OPEN, else hide it."
  (romacs-agent-log-work--hide work nil)
  (setf (romacs-agent-log-work-open work) open)
  (romacs-agent-log-work--lay-out work))

(defun romacs-agent-log-work--found (overlay)
  "Search ended in what OVERLAY hides: open the work it is of."
  (romacs-agent-log-work--open (overlay-get overlay 'romacs-agent-log-work) t))

(defun romacs-agent-log-work-at (pos)
  "The line of the work that hides POS, or POS when it shows."
  (if-let* ((hides (seq-find (lambda (overlay) (overlay-get overlay 'romacs-agent-log-work)) (overlays-at pos))))
      (marker-position (romacs-agent-log-work-head (overlay-get hides 'romacs-agent-log-work)))
    pos))

(defun romacs-agent-log-work-hidden-p (pos)
  "Whether the entry at POS is hidden: a turn's work, or reasoning.  A
prompt's mark is not: its line shows."
  (and (invisible-p pos)
       (or (/= pos (romacs-agent-log-work-at pos)) (get-text-property pos 'romacs-agent-log-thinking))))

(defun romacs-agent-log-work-toggle (pos)
  "Open or close the work whose line POS is on, or show the file or commit
of the row there; nil when it is neither."
  (let ((work (get-text-property pos 'romacs-agent-log-work)))
    (cond ((and work (romacs-agent-log-work-folds work))
           (romacs-agent-log-work--open work (not (romacs-agent-log-work-open work)))
           (goto-char (romacs-agent-log-work-head work))
           t)
          (work t)
          ((pcase (get-text-property pos 'romacs-agent-log-outcome)
             (`(file . ,path) (romacs-agent-log-work--show-file path) t)
             (`(commit . ,id) (vc-change-show-revision id) t))))))

(defun romacs-agent-log-work-click (event)
  "Open or close what the line EVENT clicked stands for."
  (interactive "e")
  (let ((at (event-start event)))
    (select-window (posn-window at))
    (goto-char (posn-point at))
    (romacs-agent-log-work-toggle (point))))

(defun romacs-agent-log-work--show-file (path)
  "Show what became of PATH: what the turn at point changed in it, where the
session has the project before and after; else its change since the last
commit, or the file itself when it has none."
  (let ((session romacs-agent-log--session) (turn (romacs-agent-log-turns-here)))
    (cond ((romacs-agent-diff-shows-p session turn path) (romacs-agent-diff-turn session turn path))
          ((not (file-exists-p path)) (user-error "%s is gone" (abbreviate-file-name path)))
          ((and (vc-backend path) (not (vc-up-to-date-p path)))
           (require 'vc-change)
           (let ((root (vc-call-backend (vc-backend path) 'root path)))
             (vc-change-show-file root (vc-call-backend (vc-backend path) 'change-head-revision) :worktree
                                  (file-relative-name path root))))
          (t (find-file-other-window path)))))

;;; Events

(defun romacs-agent-log-work-comes (event)
  "EVENT is about to be drawn: end a turn that said no end, and begin one."
  (unless (romacs-agent-log--block (plist-get event :parent))
    (pcase (plist-get event :type)
      ('input (when (and romacs-agent-log-work--now (not (plist-get event :steer))) (romacs-agent-log-work--close)))
      ((guard romacs-agent-log-work--now))
      ('tool (when (eq (plist-get event :state) 'started) (romacs-agent-log-work--begin)))
      ((or 'delta 'thinking)
       (unless (string-blank-p (or (plist-get event :text) "")) (romacs-agent-log-work--begin))))))

(defun romacs-agent-log-work-came (event)
  "Take in EVENT, just drawn: what it did to the turn under way."
  (when-let* ((work romacs-agent-log-work--now) (type (plist-get event :type)))
    (pcase type
      ('tool (romacs-agent-log-work--call work event))
      ('message-end (when (plist-get event :commentary) (romacs-agent-log-work--mark-commentary work))))
    (cond ((eq type 'done) (romacs-agent-log-work--done work event))
          ((eq type 'exit) (romacs-agent-log-work--close))
          (romacs-agent-log-work--at-once)
          ((or romacs-agent-log-work--came (not (memq type '(delta thinking message-end)))) (romacs-agent-log-work--refresh work))))
  (romacs-agent-log-work--fold-left))

(defun romacs-agent-log-work--keep (work &optional says)
  "Note which words of WORK, which goes on, stay, when what came has a say in
it.  No rule looks back past the words before what it is about: of those
since the last were noted SAYS are enough, nil for all."
  (when (eq romacs-agent-log-work--came 'words)
    (setf (romacs-agent-log-work-kept work)
          (seq-union (romacs-agent-log-replies-kept (romacs-agent-log-work--entries work says)) (romacs-agent-log-work-kept work) #'eq))))

(defun romacs-agent-log-work--refresh (work)
  "Show WORK, which goes on, as it is now, unless a reader is in it."
  (romacs-agent-log-work--keep work 3)
  (unless (romacs-agent-log-work--read-p work)
    (setq romacs-agent-log-work--came nil)
    (romacs-agent-log-work--lay-out work)))

(defun romacs-agent-log-work--call (work event)
  "Count EVENT, a call of WORK or of its subagents, that began or ended."
  (let* ((id (plist-get event :id)) (given (assoc id (romacs-agent-log-work-inputs work))))
    (if (eq (plist-get event :state) 'started) (push (cons id (plist-get event :input)) (romacs-agent-log-work-inputs work))
      (setf (romacs-agent-log-work-inputs work) (delq given (romacs-agent-log-work-inputs work)))
      (when (eq (plist-get event :state) 'completed)
        (romacs-agent-log-tally-call (romacs-agent-log-work-tally work) (or (plist-get event :input) (cdr given))
                                     (plist-get event :output))))))

(defun romacs-agent-log-work--mark-commentary (work)
  "The harness marks what WORK said last as said between calls."
  (when-let* ((says (romacs-agent-log-work-said work)) ((eq (romacs-agent-log-item-kind says) 'text)))
    (setf (romacs-agent-log-item-commentary says) t)))

(defun romacs-agent-log-work-tells-end-p (event)
  "Whether the turn under way says EVENT, its end, on its own line: how long
it took.  Why it went wrong is said where it did."
  (and romacs-agent-log-work--now
       (not (or (plist-get event :interrupted) (plist-get event :error) (plist-get event :reason)))))

(defun romacs-agent-log-work--facts (event)
  "What a turn's line says of EVENT, its end; its cost on hover."
  (let ((facts (string-join (delq nil (list (when-let* ((seconds (plist-get event :duration))) (romacs-duration seconds))
                                            (when-let* ((time (plist-get event :time))) (format-time-string "%H:%M" time))))
                            " · ")))
    (if-let* ((cost (plist-get event :cost))) (propertize facts 'help-echo (format "Reported cost so far $%.2f." cost)) facts)))

(defun romacs-agent-log-work--outcome (rows event)
  "ROWS, what came of a turn that ended at EVENT, as one entry's text."
  (mapconcat (lambda (row) (romacs-agent-log-work--opens (romacs-agent-log--entry (propertize row 'romacs-agent-log-fit #'romacs-agent-log--fit-row) 'outcome event)))
             rows))

(defun romacs-agent-log-work--done (work event)
  "WORK ended at EVENT: say what came of it after its answer, and fold it."
  (when-let* ((rows (romacs-agent-log-tally-rows (romacs-agent-log-work-tally work) (expand-file-name default-directory))))
    (romacs-agent-log--apart)
    (let ((at (marker-position romacs-agent-log--end)))
      (romacs-agent-log--put (romacs-agent-log-work--outcome rows event))
      (romacs-agent-log-fit--range (cons at romacs-agent-log--end) (romacs-agent-log-fit-known-width)))
    (romacs-agent-log--put "\n"))
  (when (romacs-agent-log-work-tells-end-p event) (setf (romacs-agent-log-work-facts work) (romacs-agent-log-work--facts event)))
  (romacs-agent-log-work--close))

(defun romacs-agent-log-work--close (&optional goes)
  "The turn under way is over: fold its work, unless its reader is there.
With GOES it goes on in what is under this page, so none of its words here
are its last."
  (let* ((work romacs-agent-log-work--now) (items (romacs-agent-log-work-items work)))
    (when items (romacs-agent-log-work--read-words (car items)))
    (setf (romacs-agent-log-work-goes work) (and goes items (romacs-agent-log-item-kind (car items)))
          (romacs-agent-log-work-kept work) (romacs-agent-log-replies-kept (romacs-agent-log-work--entries work) (not goes))
          (romacs-agent-log-work-end work) (copy-marker romacs-agent-log--end)
          (romacs-agent-log-work-folds work) (or (romacs-agent-log-work-folds work) (length> items (length (romacs-agent-log-work--shown work))))
          (romacs-agent-log-work-shows work) (mapcar (pcase-lambda (`(,start ,end . ,gap)) `(,(copy-marker start) ,(copy-marker end) . ,gap))
                                                     (romacs-agent-log-work--extents work)))
    (dolist (item items) (set-marker (romacs-agent-log-item-start item) nil))
    (setf (romacs-agent-log-work-items work) nil (romacs-agent-log-work-said work) nil (romacs-agent-log-work-stands work) nil
          (romacs-agent-log-work-kept work) nil (romacs-agent-log-work-inputs work) nil)
    (setq romacs-agent-log-work--now nil romacs-agent-log-work--came nil)
    (push work romacs-agent-log-work--over)
    (if (and (not (romacs-agent-log-work-open work)) (romacs-agent-log-work--read-p work))
        ;; What its reader has before them stays as it is.
        (progn (setf (romacs-agent-log-work-open work) 'read) (romacs-agent-log-work--put-heading work))
      ;; Its overlays are made anew, to take what a call puts at its end yet.
      (romacs-agent-log-work--hide work nil)
      (romacs-agent-log-work--lay-out work))
    (romacs-agent-log-work--fell work)))

(defun romacs-agent-log-work--fell (work)
  "WORK was folded: keep the end down in the windows that follow it."
  (when-let* (((not romacs-agent-log-work--at-once)) (last (car (romacs-agent-log-work-hides work))))
    (romacs-agent-log-foot-shrank (overlay-end last))))

(defun romacs-agent-log-work--fold-left ()
  "Fold the turn that ended under a reader who is no longer there."
  (when-let* ((work (car romacs-agent-log-work--over))
              ((eq (romacs-agent-log-work-open work) 'read))
              ((not (romacs-agent-log-work--read-p work))))
    (romacs-agent-log-work--open work nil)
    (romacs-agent-log-work--fell work)))

(defun romacs-agent-log-work-forget ()
  "Forget the turns: the transcript goes."
  (dolist (work (cons romacs-agent-log-work--now romacs-agent-log-work--over))
    (when work (mapc #'delete-overlay (romacs-agent-log-work-hides work))))
  (setq romacs-agent-log-work--now nil romacs-agent-log-work--over nil romacs-agent-log-work--came nil))

;;; Turns drawn elsewhere

(defun romacs-agent-log-work--move (work move)
  "Have the places of WORK be MOVE of what they are."
  (setf (romacs-agent-log-work-head work) (funcall move (romacs-agent-log-work-head work))
        (romacs-agent-log-work-end work) (funcall move (romacs-agent-log-work-end work))
        (romacs-agent-log-work-shows work)
        (mapcar (pcase-lambda (`(,start ,end . ,gap)) `(,(funcall move start) ,(funcall move end) . ,gap)) (romacs-agent-log-work-shows work))))

(defun romacs-agent-log-work-carry ()
  "The turns of the current chat, a page to be put into another, their
places as numbers from its start.  Its last goes on there unless it ended."
  (when romacs-agent-log-work--now (romacs-agent-log-work--close t))
  (dolist (work romacs-agent-log-work--over romacs-agent-log-work--over)
    (romacs-agent-log-work--hide work nil)
    (romacs-agent-log-work--move work (lambda (at) (- at (point-min))))))

(defun romacs-agent-log-work-adopt (works at end)
  "Have WORKS, the turns of a page now from AT to END, be this chat's.  Its
last goes on in this chat's first where nothing is between them."
  (dolist (work works) (romacs-agent-log-work--move work (lambda (place) (copy-marker (+ at place)))))
  (let* ((above (car works)) (under (or (car (last romacs-agent-log-work--over)) romacs-agent-log-work--now)))
    ;; The page was put before its line, not into it.
    (when (and under (<= (romacs-agent-log-work-head under) at)) (set-marker (romacs-agent-log-work-head under) end))
    (when (and above under (romacs-agent-log-work-goes above)
               (eql (text-property-not-all end romacs-agent-log--end 'romacs-agent-log-entry nil)
                    (marker-position (romacs-agent-log-work-head under))))
      (pop works)
      (romacs-agent-log-work--join above under)))
  (mapc #'romacs-agent-log-work--lay-out works)
  (setq romacs-agent-log-work--over (append romacs-agent-log-work--over works)))

(defun romacs-agent-log-work--join (above under)
  "Have UNDER, the end of a turn, begin where ABOVE, its beginning, does."
  (romacs-agent-log--writing
    (save-excursion
      (goto-char (romacs-agent-log-work-head under))
      (delete-region (save-excursion (skip-chars-backward "\n") (1+ (point))) (pos-bol 3))
      ;; Two rows stand close, all else apart.
      (unless (and (memq (romacs-agent-log-work-goes above) romacs-agent-log-work--rows)
                   (memq (get-text-property (point) 'romacs-agent-log-entry) romacs-agent-log-work--rows))
        (insert (romacs-agent-log--sealed "\n")))))
  (cl-callf2 append (romacs-agent-log-work-shows above) (romacs-agent-log-work-shows under))
  (cl-incf (romacs-agent-log-work-steps under) (romacs-agent-log-work-steps above))
  (setf (romacs-agent-log-work-head under) (romacs-agent-log-work-head above)
        (romacs-agent-log-work-folds under) (or (romacs-agent-log-work-folds under) (romacs-agent-log-work-folds above)))
  (when (romacs-agent-log-tally-join (romacs-agent-log-work-tally above) (romacs-agent-log-work-tally under))
    (when (romacs-agent-log-work-end under) (romacs-agent-log-work--retell under)))
  (romacs-agent-log-work--lay-out under))

(defun romacs-agent-log-work--retell (work)
  "Say anew what came of WORK, a turn that is over: more is known of it."
  (let* ((told (seq-find (pcase-lambda (`(,start . ,_)) (eq (get-text-property start 'romacs-agent-log-entry) 'outcome))
                         (romacs-agent-log-work-shows work)))
         (rows (romacs-agent-log-tally-rows (romacs-agent-log-work-tally work) (expand-file-name default-directory))))
    (romacs-agent-log--writing
      (save-excursion
        (if told (progn (goto-char (car told)) (delete-region (point) (cadr told)))
          ;; Before the blank line the turn ends in.
          (goto-char (1- (romacs-agent-log-work-end work)))
          (insert (romacs-agent-log--sealed "\n")))
        (let ((at (point)))
          (insert (romacs-agent-log--sealed (romacs-agent-log-work--outcome rows nil)))
          (romacs-agent-log-fit--range (cons at (point)) (romacs-agent-log-fit-known-width))
          (cl-callf2 delq told (romacs-agent-log-work-shows work))
          (cl-callf append (romacs-agent-log-work-shows work) `((,(copy-marker at) ,(point-marker) . t))))))))

(setq romacs-agent-log--entry-function #'romacs-agent-log-work--take)

(provide 'romacs-agent-log-work)
;;; romacs-agent-log-work.el ends here
