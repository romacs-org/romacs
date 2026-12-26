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
(require 'romacs-agent-log-ahead)
(require 'romacs-agent-log-blocks)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-fit)
(require 'romacs-agent-log-foot)
(require 'romacs-agent-log-replies)
(require 'romacs-agent-log-tally)
(require 'romacs-agent-log-thinking)
(require 'romacs-quantity)
(require 'romacs-ui)

(defvar romacs-agent-log--from)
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
  (message nil :documentation "The id of the message it is words of, if its harness says one.")
  (calls 0 :documentation "How many calls were made since the one before it of `talk'.")
  (text nil :documentation "Its first words, once it is over."))

;; SMELL(wide-struct): a turn that goes on becomes one that is over, and one
;; cut by a page is both, so what each holds is in the one record.
(cl-defstruct (romacs-agent-log-work (:constructor romacs-agent-log-work--make) (:copier nil))
  "A turn: the line its work is under, and what is after that."
  (head nil :documentation "A marker where its line begins.")
  (end nil :documentation "A marker where it ends, nil while it goes on.")
  (items nil :documentation "Its items, the last first: kept once it is over only by one that is `cut'.")
  (stands nil :documentation "Those of `items' that may stand on the page by themselves.")
  (talk nil :documentation "Those of `items' that `romacs-agent-log-replies-kept' reads, the last first.")
  (calls 0 :documentation "How many calls were made since the last of `talk'.")
  (said nil :documentation "The last of `items' that is words, the agent's or the user's.")
  (kept nil :documentation "Those of `items' whose words stay, as far as is known.")
  (told nil :documentation "What was put in it since and stays: (START END . GAP) each, markers.")
  (shows nil :documentation "All that shows of it once it is over, as `told'.")
  (cut nil :documentation "Whether nothing drawn before it says that it begins there.")
  (leads nil :documentation "The items before one that is `cut', of no turn known, the last first.")
  (steps 0 :documentation "How many calls it made.")
  (inputs nil :documentation "What each call that has not ended was given, by its id.")
  (unseen nil :documentation "Each call that ended and did not begin here: (ID ITEM EVENT), its row and its end.")
  (tally (romacs-agent-log-tally-make) :documentation "What came of it.")
  (facts nil :documentation "What its line says at the right, once it is over.")
  (folds nil :documentation "Whether it has work to show or hide.")
  (open nil :documentation "Whether its work shows: t, or `read' while a reader keeps it as it was.")
  (hides nil :documentation "The overlays that hide the rest."))

(defvar-local romacs-agent-log-work--now nil "The `romacs-agent-log-work' of the turn under way, or nil.")
(defvar-local romacs-agent-log-work--over nil "The `romacs-agent-log-work' of each turn that is over.")
(defvar-local romacs-agent-log-work--left nil "The turns that ended with a reader in their work, which shows until they leave.")
(defvar-local romacs-agent-log-work--led nil "Whether a turn began in this chat, or what the user asked shows.")
(defvar-local romacs-agent-log-work--loose nil "The items put before that, the last first.")
(defvar-local romacs-agent-log-work--came nil
  "What came since what shows was last seen to: `words' when it has a say
in which words stay and that is not read yet, t for anything else, or nil.")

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
  "Begin a turn at the transcript's end, over the prompts shown ahead: they
were sent while it goes on."
  (romacs-agent-log--close-stream)
  (if (seq-some #'romacs-agent-log-ahead-start romacs-agent-log--drawn-ahead)
      (romacs-agent-log-ahead-over (romacs-agent-log-work--begin-at-end))
    (romacs-agent-log-work--begin-at-end)))

(defun romacs-agent-log-work--begin-at-end ()
  "Put the line of a turn that begins, and have it be the one under way."
  (romacs-agent-log--apart)
  (let ((work (romacs-agent-log-work--make :head (copy-marker romacs-agent-log--end) :cut (not romacs-agent-log-work--led)
                                           :leads romacs-agent-log-work--loose)))
    (romacs-agent-log--put (concat (romacs-agent-log-work--line work) "\n" (propertize "\n" 'romacs-agent-decor t)))
    (setq romacs-agent-log-work--now work romacs-agent-log-work--led t romacs-agent-log-work--loose nil)))

;;; Its items

(defun romacs-agent-log-work--take (kind at)
  "An entry of KIND was put AT, at the transcript's end: one more of the
turn under way, or of one that began before what this chat shows."
  (when-let* (((not (eq kind 'work))) (work romacs-agent-log-work--now))
    (romacs-agent-log-work--drop-gone work at)
    (let ((item (romacs-agent-log-work--item kind at)))
      (romacs-agent-log-work--add work item)
      (setq romacs-agent-log-work--came
            (if (or (eq romacs-agent-log-work--came 'words) (romacs-agent-log-work--talk-p item)) 'words t))))
  (unless (or romacs-agent-log-work--led romacs-agent-log-work--now)
    (push (romacs-agent-log-work--item kind at) romacs-agent-log-work--loose)))

(defun romacs-agent-log-work--item (kind at)
  "The entry of KIND put AT.  A call there has a say of its row, a request
of its keys."
  (let ((ask (get-text-property at 'romacs-agent-log-request)))
    (romacs-agent-log-item--make
     :kind kind :start (copy-marker at) :ask ask
     :waits (or (eq kind 'plan)
                (and ask (or (get-text-property at 'romacs-agent-log-questions) (get-text-property at 'romacs-agent-log-plan)) t)))))

(defun romacs-agent-log-work--talk-p (item)
  "Whether ITEM has a say in which words of its turn stay."
  (or (memq (romacs-agent-log-item-kind item) '(text prompt arrival)) (romacs-agent-log-item-waits item)))

(defun romacs-agent-log-work--add (work item)
  "Make ITEM the last of WORK."
  (when-let* ((last (car (romacs-agent-log-work-items work))))
    (setf (romacs-agent-log-item-next last) item)
    (romacs-agent-log-work--read-words work last))
  (push item (romacs-agent-log-work-items work))
  (when (memq (romacs-agent-log-item-kind item) '(text prompt)) (setf (romacs-agent-log-work-said work) item))
  (when (romacs-agent-log-work--talk-p item)
    (push item (romacs-agent-log-work-talk work))
    (setf (romacs-agent-log-item-calls item) (romacs-agent-log-work-calls work) (romacs-agent-log-work-calls work) 0))
  (pcase (romacs-agent-log-item-kind item)
    ('tool (cl-incf (romacs-agent-log-work-steps work))
           (cl-incf (romacs-agent-log-work-calls work))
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
      (when (eq gone (car (romacs-agent-log-work-talk work)))
        (pop (romacs-agent-log-work-talk work))
        (cl-incf (romacs-agent-log-work-calls work) (romacs-agent-log-item-calls gone)))
      (when (eq gone (romacs-agent-log-work-said work))
        (setf (romacs-agent-log-work-said work)
              (seq-find (lambda (item) (memq (romacs-agent-log-item-kind item) '(text prompt))) (romacs-agent-log-work-talk work))))
      (set-marker (romacs-agent-log-item-start gone) nil)))
  (when-let* ((last (car (romacs-agent-log-work-items work)))) (setf (romacs-agent-log-item-next last) nil)))

(defun romacs-agent-log-work--item-start (item)
  "Where ITEM's text begins: what an earlier call put there since goes before it."
  (let ((at (marker-position (romacs-agent-log-item-start item))))
    (if (get-text-property at 'romacs-agent-log-entry) at
      (next-single-property-change at 'romacs-agent-log-entry nil romacs-agent-log--end))))

(defun romacs-agent-log-work--item-end (work item)
  "Where the text of ITEM, of WORK, ends."
  (if-let* ((next (romacs-agent-log-item-next item))) (romacs-agent-log-work--item-start next)
    (marker-position (or (romacs-agent-log-work-end work) romacs-agent-log--end))))

(defun romacs-agent-log-work--read-words (work item)
  "Keep the first words of ITEM, of WORK, which is over."
  (when (and (eq (romacs-agent-log-item-kind item) 'text) (not (romacs-agent-log-item-text item)))
    (let ((start (romacs-agent-log-work--item-start item)))
      (setf (romacs-agent-log-item-text item)
            (buffer-substring-no-properties start (min (+ start romacs-agent-log-replies-read)
                                                       (romacs-agent-log-work--item-end work item)))))))

(defun romacs-agent-log-work--entries (work &optional says)
  "WORK's items as `romacs-agent-log-replies-kept' takes them, those still
being said left out; with SAYS from the last SAYS of its words on.  Of the
calls between two it reads no more than whether there was one, or more."
  (let ((entries nil) (talk (romacs-agent-log-work-talk work)))
    (while (and talk (not (eql says 0)))
      (let* ((item (pop talk)) (text (romacs-agent-log-item-text item)))
        (pcase (romacs-agent-log-item-kind item)
          ('text (when says (cl-decf says))
                 (when text (push `(says ,item ,text . ,(romacs-agent-log-item-commentary item)) entries)))
          ('prompt (push '(asks) entries))
          ('arrival (push '(wakes) entries))
          (_ (push '(waits) entries)))
        (dotimes (_ (min 2 (romacs-agent-log-item-calls item))) (push '(work) entries))))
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

(defun romacs-agent-log-work--extent (work item)
  "What shows of ITEM, of WORK, (START . END), whole lines without the blank
ones around them: of a call its row."
  (save-excursion
    (let ((limit (romacs-agent-log-work--item-end work item)))
      (goto-char (romacs-agent-log-work--item-start item))
      (skip-chars-forward "\n" limit)
      (let ((start (point)))
        (if (memq (romacs-agent-log-item-kind item) '(tool note arrival)) (end-of-line)
          (goto-char limit)
          (skip-chars-backward "\n" start))
        (cons start (min limit (1+ (point))))))))

(defun romacs-agent-log-work--extents (work)
  "What the items of WORK show, and what it was told since, in order:
\(START END . GAP) each, GAP whether it stands apart from what shows before it."
  (let ((apart t))
    (sort (append (romacs-agent-log-work-told work)
                  (mapcar (lambda (item)
                            (let ((words (not (romacs-agent-log-work--row-p item))) (extent (romacs-agent-log-work--extent work item)))
                              (prog1 `(,(car extent) ,(cdr extent) . ,(or words apart)) (setq apart words))))
                          (romacs-agent-log-work--shown work)))
          :key #'car)))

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
            (romacs-agent-log-work--between (if end (romacs-agent-log-work-shows work) (romacs-agent-log-work--extents work))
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

(defun romacs-agent-log-work--bring-out (work)
  "Take the windows that are in what WORK hides now to its line."
  (let ((head (marker-position (romacs-agent-log-work-head work))))
    (dolist (window (get-buffer-window-list nil nil t))
      (unless (= (romacs-agent-log-work-at (window-start window)) (window-start window)) (romacs-agent-log-foot-start window head))
      (unless (= (romacs-agent-log-work-at (window-point window)) (window-point window)) (set-window-point window head)))))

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
           (romacs-agent-log-work--bring-out work)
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
  "Show what became of PATH: what the turn at point changed in it, from the
first the user asked in it to the last, where the session has the project
before and after; else its change since the last commit, or the file itself
when it has none."
  (let* ((session romacs-agent-log--session) (last (romacs-agent-log-turns-here)) (work (romacs-agent-log-work--of (point)))
         (turn (or (and work (save-excursion (goto-char (romacs-agent-log-work-head work)) (romacs-agent-log-turns-here))) last)))
    (cond ((romacs-agent-diff-shows-p session turn path) (romacs-agent-diff-turn session turn path last))
          ((not (file-exists-p path)) (user-error "%s is gone" (abbreviate-file-name path)))
          ((and (vc-backend path) (not (vc-up-to-date-p path)))
           (require 'vc-change)
           (let ((root (vc-call-backend (vc-backend path) 'root path)))
             (vc-change-show-file root (vc-call-backend (vc-backend path) 'change-head-revision) :worktree
                                  (file-relative-name path root))))
          (t (find-file-other-window path)))))

;;; Events

(defun romacs-agent-log-work-comes (event)
  "EVENT is about to be drawn: end a turn that said no end, and begin one.
In a chat that begins midway, what only a turn has is of one that began
before, until something says otherwise."
  (let* ((now romacs-agent-log-work--now) (type (plist-get event :type))
         (midway (and romacs-agent-log--from (not romacs-agent-log-work--led))))
    (cond ((romacs-agent-log--block (plist-get event :parent)))
          ((and (eq type 'input) (not (plist-get event :steer)))
           (when now (romacs-agent-log-work--close))
           (setq romacs-agent-log-work--led t romacs-agent-log-work--loose nil))
          (now)
          ;; A page begins at what woke the agent, and says no end of the turn before.
          ((eq type 'arrival) (setq romacs-agent-log-work--led t romacs-agent-log-work--loose nil))
          ((pcase type
             ('input t)
             ((or 'delta 'thinking) (not (string-blank-p (or (plist-get event :text) ""))))
             ('tool (or midway (eq (plist-get event :state) 'started)))
             ((or 'done 'steps 'plan 'approval 'answered 'attributed 'error) midway))
           (romacs-agent-log-work--begin)))))

(defun romacs-agent-log-work-came (event call)
  "Take in EVENT, just drawn: what it did to its turn.  CALL is the open
call it is of, as before it was drawn, or nil."
  (let ((type (plist-get event :type)))
    (when (eq type 'tool) (romacs-agent-log-work--call event call))
    (when (and (eq type 'exit) (not romacs-agent-log-work--now))
      ;; Whatever went on is over.
      (setq romacs-agent-log-work--led t romacs-agent-log-work--loose nil))
    (when-let* ((work romacs-agent-log-work--now) (type))
      (when (and (eq type 'delta) (romacs-agent-log-work-items work))
        (setf (romacs-agent-log-item-message (car (romacs-agent-log-work-items work))) (plist-get event :message)))
      (when (and (eq type 'message-end) (plist-get event :commentary)) (romacs-agent-log-work--mark-commentary work))
      (cond ((eq type 'done) (romacs-agent-log-work--done work event))
            ((eq type 'exit) (romacs-agent-log-work--close))
            (romacs-agent-log-work--at-once)
            ((or romacs-agent-log-work--came (not (memq type '(delta thinking message-end)))) (romacs-agent-log-work--refresh work)))))
  (romacs-agent-log-work--fold-left))

(defun romacs-agent-log-work--keep (work &optional says)
  "Note which words of WORK, which goes on, stay, when what came has a say in
it, once.  No rule looks back past the words before what it is about: of
those since the last were noted SAYS are enough, nil for all."
  (when (eq romacs-agent-log-work--came 'words)
    (let ((kept (romacs-agent-log-replies-kept (romacs-agent-log-work--entries work says))))
      (if says (dolist (item kept) (cl-pushnew item (romacs-agent-log-work-kept work)))
        (setf (romacs-agent-log-work-kept work) kept)))
    (setq romacs-agent-log-work--came t)))

(defun romacs-agent-log-work--refresh (work)
  "Show WORK, which goes on, as it is now, unless a reader is in it."
  (romacs-agent-log-work--keep work 3)
  (unless (romacs-agent-log-work--read-p work)
    (setq romacs-agent-log-work--came nil)
    (romacs-agent-log-work--lay-out work)))

(defun romacs-agent-log-work--of (pos)
  "The turn POS is in, or nil."
  (when-let* ((work (seq-find (lambda (work) (and work (<= (romacs-agent-log-work-head work) pos)))
                              (cons romacs-agent-log-work--now romacs-agent-log-work--over))))
    (and (< pos (or (romacs-agent-log-work-end work) (1+ romacs-agent-log--end))) work)))

(defun romacs-agent-log-work--caller (event call)
  "The turn the call of EVENT was made in, CALL its block if it began: a
subagent's in that of its own call, whichever turn goes on."
  (let ((parent (romacs-agent-log--block (plist-get event :parent))))
    (or (and call (romacs-agent-log-call-turn call)) (and parent (romacs-agent-log-call-turn parent)) romacs-agent-log-work--now)))

(defun romacs-agent-log-work--call (event call)
  "Count EVENT, a call that began or ended, CALL its block before, in its turn."
  (when-let* ((work (romacs-agent-log-work--caller event call)) (id (plist-get event :id)))
    (let ((given (assoc id (romacs-agent-log-work-inputs work))) (input (plist-get event :input)) (output (plist-get event :output)))
      (if (eq (plist-get event :state) 'started)
          (progn (push (cons id input) (romacs-agent-log-work-inputs work))
                 (when-let* ((block (romacs-agent-log--block id))) (setf (romacs-agent-log-call-turn block) work)))
        (setf (romacs-agent-log-work-inputs work) (delq given (romacs-agent-log-work-inputs work)))
        (when (and (not given) (romacs-agent-log-work-cut work) (not (plist-get event :parent)))
          (push (list id (car (romacs-agent-log-work-items work)) event) (romacs-agent-log-work-unseen work)))
        (when (and (eq (plist-get event :state) 'completed)
                   (romacs-agent-log-tally-call (romacs-agent-log-work-tally work) (or input (cdr given)) output)
                   (romacs-agent-log-work-end work))
          (romacs-agent-log-work--retell work)
          (romacs-agent-log-work--lay-out work))))))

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

(defun romacs-agent-log-work--close ()
  "The turn under way is over: fold its work, unless its reader is there."
  (let ((work romacs-agent-log-work--now))
    (setq romacs-agent-log-work--now nil romacs-agent-log-work--came nil)
    (romacs-agent-log-work--finish work romacs-agent-log--end)
    (push work romacs-agent-log-work--over)
    (if (and (not (romacs-agent-log-work-open work)) (romacs-agent-log-work--read-p work))
        ;; What its reader has before them stays as it is.
        (progn (setf (romacs-agent-log-work-open work) 'read)
               (push work romacs-agent-log-work--left)
               (romacs-agent-log-work--put-heading work))
      ;; Its overlays are made anew, to take what a call puts at its end yet.
      (romacs-agent-log-work--hide work nil)
      (romacs-agent-log-work--lay-out work))
    (romacs-agent-log-work--fell work)))

(defun romacs-agent-log-work--finish (work end)
  "WORK is over at END: settle what shows of it."
  (setf (romacs-agent-log-work-end work) (copy-marker end))
  (when-let* ((last (car (romacs-agent-log-work-items work)))) (romacs-agent-log-work--read-words work last))
  (setf (romacs-agent-log-work-kept work) (romacs-agent-log-replies-kept (romacs-agent-log-work--entries work) t)
        (romacs-agent-log-work-folds work) (or (romacs-agent-log-work-folds work)
                                               (length> (romacs-agent-log-work-items work) (length (romacs-agent-log-work--shown work))))
        (romacs-agent-log-work-shows work) (mapcar (pcase-lambda (`(,start ,end . ,gap)) `(,(copy-marker start) ,(copy-marker end) . ,gap))
                                                   (romacs-agent-log-work--extents work)))
  (unless (romacs-agent-log-work-cut work) (romacs-agent-log-work--let-go work)))

(defun romacs-agent-log-work--let-go (work)
  "Forget the items of WORK, which is over and whole."
  (dolist (item (append (romacs-agent-log-work-items work) (romacs-agent-log-work-leads work)))
    (set-marker (romacs-agent-log-item-start item) nil))
  (setf (romacs-agent-log-work-cut work) nil (romacs-agent-log-work-leads work) nil (romacs-agent-log-work-unseen work) nil
        (romacs-agent-log-work-items work) nil (romacs-agent-log-work-stands work) nil (romacs-agent-log-work-talk work) nil
        (romacs-agent-log-work-said work) nil (romacs-agent-log-work-kept work) nil))

(defun romacs-agent-log-work--fell (work)
  "WORK was folded: keep the end down in the windows that follow it."
  (when-let* (((not romacs-agent-log-work--at-once)) (last (car (romacs-agent-log-work-hides work))))
    (romacs-agent-log-foot-shrank (overlay-end last))))

(defun romacs-agent-log-work--fold-left ()
  "Fold the turns that ended under a reader who is no longer there."
  (dolist (work romacs-agent-log-work--left)
    (cond ((not (eq (romacs-agent-log-work-open work) 'read)) (setq romacs-agent-log-work--left (delq work romacs-agent-log-work--left)))
          ((not (romacs-agent-log-work--read-p work))
           (setq romacs-agent-log-work--left (delq work romacs-agent-log-work--left))
           (romacs-agent-log-work--open work nil)
           (romacs-agent-log-work--fell work)))))

(defun romacs-agent-log-work-tell (start end)
  "What is in START..END was put there now, to stay on the page.  What
began at START begins after it."
  (dolist (work (cons romacs-agent-log-work--now romacs-agent-log-work--over))
    (when (and work (>= (or (romacs-agent-log-work-end work) end) start))
      (dolist (at `(,(romacs-agent-log-work-head work) ,@(mapcar #'car (romacs-agent-log-work-shows work))
                    ,@(mapcar #'romacs-agent-log-item-start (romacs-agent-log-work-items work))))
        (when (= at start) (set-marker at end)))))
  (when-let* ((work (romacs-agent-log-work--of start)) (told `(,(copy-marker start) ,(copy-marker end) . t)))
    (push told (romacs-agent-log-work-told work))
    (when (romacs-agent-log-work-end work)
      (setf (romacs-agent-log-work-shows work) (sort (cons told (romacs-agent-log-work-shows work)) :key #'car)))
    (romacs-agent-log-work--lay-out work)))

(defun romacs-agent-log-work-forget ()
  "Forget the turns: the transcript goes."
  (dolist (work (cons romacs-agent-log-work--now romacs-agent-log-work--over))
    (when work (mapc #'delete-overlay (romacs-agent-log-work-hides work))))
  (setq romacs-agent-log-work--now nil romacs-agent-log-work--over nil romacs-agent-log-work--came nil
        romacs-agent-log-work--left nil romacs-agent-log-work--led nil romacs-agent-log-work--loose nil))

;;; Turns drawn elsewhere

(defun romacs-agent-log-work--move (work move)
  "Have the places of WORK be MOVE of what they are."
  (cl-flet ((extents (list) (mapcar (pcase-lambda (`(,start ,end . ,gap)) `(,(funcall move start) ,(funcall move end) . ,gap)) list)))
    (cl-callf2 funcall move (romacs-agent-log-work-head work))
    (when (romacs-agent-log-work-end work) (cl-callf2 funcall move (romacs-agent-log-work-end work)))
    (cl-callf extents (romacs-agent-log-work-told work))
    (cl-callf extents (romacs-agent-log-work-shows work))
    (romacs-agent-log-work--move-items (append (romacs-agent-log-work-items work) (romacs-agent-log-work-leads work)) move)))

(defun romacs-agent-log-work--move-items (items move)
  "Have the places of ITEMS be MOVE of what they are."
  (dolist (item items) (cl-callf2 funcall move (romacs-agent-log-item-start item))))

(cl-defstruct (romacs-agent-log-work-page (:constructor romacs-agent-log-work-page--make) (:copier nil))
  "The turns of a page to be put into a chat, their places from its start."
  now over led loose)

(defun romacs-agent-log-work-carry ()
  "The `romacs-agent-log-work-page' of the current chat."
  (let ((now romacs-agent-log-work--now) (from (lambda (at) (- at (point-min)))))
    (when-let* (now (last (car (romacs-agent-log-work-items now)))) (romacs-agent-log-work--read-words now last))
    (dolist (work (cons now romacs-agent-log-work--over))
      (when work
        (romacs-agent-log-work--hide work nil)
        (romacs-agent-log-work--move work from)))
    (romacs-agent-log-work--move-items romacs-agent-log-work--loose from)
    (romacs-agent-log-work-page--make :now now :over romacs-agent-log-work--over :led romacs-agent-log-work--led
                                      :loose romacs-agent-log-work--loose)))

(defun romacs-agent-log-work-adopt (page at end)
  "Have the turns of PAGE, now from AT to END, be this chat's.  Its last goes
on in this chat's first when nothing says that that one begins there."
  (let* ((to (lambda (place) (copy-marker (+ at place)))) (above (romacs-agent-log-work-page-now page)) (over (romacs-agent-log-work-page-over page))
         (first (or (car (last romacs-agent-log-work--over)) romacs-agent-log-work--now)) (cut (and first (romacs-agent-log-work-cut first))))
    (romacs-agent-log-work--shift first at end)
    (dolist (work (cons above over)) (when work (romacs-agent-log-work--move work to)))
    (romacs-agent-log-work--move-items (romacs-agent-log-work-page-loose page) to)
    (cond ((not (romacs-agent-log-work-page-led page))
           ;; No turn begins in it.
           (if cut (cl-callf append (romacs-agent-log-work-leads first) (romacs-agent-log-work-page-loose page))
             (unless romacs-agent-log-work--led (cl-callf append romacs-agent-log-work--loose (romacs-agent-log-work-page-loose page)))))
          ((not above) (when cut (romacs-agent-log-work--let-go-over first)))
          (cut (romacs-agent-log-work--join above first))
          (romacs-agent-log-work--led (romacs-agent-log-work--finish above end) (push above over))
          (t (romacs-agent-log-work--go-on above)))
    (mapc #'romacs-agent-log-work--lay-out over)
    (setq romacs-agent-log-work--over (append romacs-agent-log-work--over over)
          romacs-agent-log-work--led (or romacs-agent-log-work--led (romacs-agent-log-work-page-led page)))))

(defun romacs-agent-log-work--shift (first at end)
  "A page was put AT, up to END, before what was there, not into it: FIRST,
the chat's first turn or nil, and what is before any."
  (cl-flet ((shift (marker) (when (<= marker at) (set-marker marker end))))
    (when first
      (shift (romacs-agent-log-work-head first))
      (dolist (item (romacs-agent-log-work-leads first)) (shift (romacs-agent-log-item-start item))))
    (dolist (item romacs-agent-log-work--loose) (shift (romacs-agent-log-item-start item)))))

(defun romacs-agent-log-work--let-go-over (work)
  "Nothing goes on in WORK, whatever was cut off before it."
  (if (romacs-agent-log-work-end work) (romacs-agent-log-work--let-go work)
    (setf (romacs-agent-log-work-cut work) nil (romacs-agent-log-work-leads work) nil)))

(defun romacs-agent-log-work--go-on (work)
  "WORK, the last turn of a page put above all this chat shows, goes on here."
  (dolist (item (reverse romacs-agent-log-work--loose)) (romacs-agent-log-work--add work item))
  (setq romacs-agent-log-work--now work romacs-agent-log-work--loose nil romacs-agent-log-work--came 'words)
  (romacs-agent-log-work--keep work)
  (romacs-agent-log-work--lay-out work))

(defun romacs-agent-log-work--join (above under)
  "Have UNDER, the end of a turn, begin where ABOVE, its beginning, does."
  (let ((halved (romacs-agent-log-work--halved above under)))
    (romacs-agent-log-work--join-text above under halved)
    (when halved (romacs-agent-log-work--join-words above under halved)))
  (romacs-agent-log-work--join-calls above under)
  (let ((tally (romacs-agent-log-work-tally under))
        (items (append (romacs-agent-log-work-items under) (romacs-agent-log-work-leads under) (romacs-agent-log-work-items above))))
    (setf (romacs-agent-log-work-head under) (romacs-agent-log-work-head above)
          (romacs-agent-log-work-cut under) (romacs-agent-log-work-cut above)
          (romacs-agent-log-work-leads under) (romacs-agent-log-work-leads above)
          (romacs-agent-log-work-told under) (append (romacs-agent-log-work-told above) (romacs-agent-log-work-told under))
          (romacs-agent-log-work-items under) nil (romacs-agent-log-work-stands under) nil (romacs-agent-log-work-talk under) nil
          (romacs-agent-log-work-calls under) 0 (romacs-agent-log-work-steps under) 0)
    (dolist (item (nreverse items)) (romacs-agent-log-work--add under item))
    (let ((more (romacs-agent-log-tally-join (romacs-agent-log-work-tally above) tally)) (end (romacs-agent-log-work-end under)))
      (cond (end (when more (romacs-agent-log-work--retell under))
                 (romacs-agent-log-work--finish under (romacs-agent-log-work-end under)))
            (t (setq romacs-agent-log-work--came 'words)
               (romacs-agent-log-work--keep under)))))
  (romacs-agent-log-work--lay-out under))

(defun romacs-agent-log-work--halved (above under)
  "The first item of UNDER, when its words go on a message that ABOVE ends in."
  (let ((last (car (romacs-agent-log-work-items above))) (first (car (last (romacs-agent-log-work-items under)))))
    (and last first (not (romacs-agent-log-work-leads under))
         (eq (romacs-agent-log-item-kind last) 'text) (eq (romacs-agent-log-item-kind first) 'text)
         (romacs-agent-log-item-message last) (equal (romacs-agent-log-item-message last) (romacs-agent-log-item-message first))
         first)))

(defun romacs-agent-log-work--join-words (above under first)
  "Have the last item of ABOVE be all of its message, of which FIRST, of
UNDER, is the rest."
  (let ((last (car (romacs-agent-log-work-items above))))
    (cl-callf2 delq first (romacs-agent-log-work-items under))
    ;; Its words are read anew, whole.
    (setf (romacs-agent-log-item-text last) nil
          (romacs-agent-log-item-commentary last) (romacs-agent-log-item-commentary first))))

(defun romacs-agent-log-work--join-text (above under halved)
  "Take the line of UNDER off, and have what is under it follow ABOVE, which
it goes on in the middle of a message when HALVED."
  (romacs-agent-log--writing
    (save-excursion
      (goto-char (romacs-agent-log-work-head under))
      (delete-region (save-excursion (skip-chars-backward "\n") (1+ (point))) (pos-bol 3))
      ;; Two rows stand close, all else apart.
      (let ((last (car (or (romacs-agent-log-work-leads under) (romacs-agent-log-work-items above)))))
        (unless (or halved
                    (and last (romacs-agent-log-work--row-p last)
                         (memq (get-text-property (point) 'romacs-agent-log-entry) romacs-agent-log-work--rows)))
          (insert (romacs-agent-log--sealed "\n")))))))

(defun romacs-agent-log-work--join-calls (above under)
  "Count in ABOVE the calls that began in it and ended in UNDER, a row of
which each has in both; those that go on are UNDER's."
  (pcase-dolist (`(,id ,item ,event) (reverse (romacs-agent-log-work-unseen under)))
    (when-let* ((given (assoc id (romacs-agent-log-work-inputs above))))
      (when item (setf (romacs-agent-log-item-kind item) 'note))
      (cl-callf2 delq given (romacs-agent-log-work-inputs above))
      (cl-callf2 assoc-delete-all id (romacs-agent-log-work-unseen under))
      ;; One that said its input is counted.
      (when (and (eq (plist-get event :state) 'completed) (not (plist-get event :input)))
        (romacs-agent-log-tally-call (romacs-agent-log-work-tally above) (cdr given) (plist-get event :output)))))
  (cl-callf append (romacs-agent-log-work-inputs under) (romacs-agent-log-work-inputs above))
  (cl-callf append (romacs-agent-log-work-unseen under) (romacs-agent-log-work-unseen above)))

(defun romacs-agent-log-work--retell (work)
  "Say anew what came of WORK, a turn that is over: more is known of it."
  (let* ((told (seq-find (pcase-lambda (`(,start . ,_)) (eq (get-text-property start 'romacs-agent-log-entry) 'outcome))
                         (romacs-agent-log-work-shows work)))
         (rows (romacs-agent-log-tally-rows (romacs-agent-log-work-tally work) (expand-file-name default-directory))))
    (romacs-agent-log--writing
      (save-excursion
        (if told (progn (goto-char (car told)) (delete-region (point) (cadr told)))
          (goto-char (romacs-agent-log-work--outcome-place work)))
        (let ((at (copy-marker (point))))
          (insert (romacs-agent-log--sealed (romacs-agent-log-work--outcome rows nil)))
          (romacs-agent-log-fit--range (cons at (point)) (romacs-agent-log-fit-known-width))
          (when (< (romacs-agent-log-work-end work) (point)) (set-marker (romacs-agent-log-work-end work) (point)))
          (cl-callf2 delq told (romacs-agent-log-work-shows work))
          (cl-callf append (romacs-agent-log-work-shows work) `((,at ,(point-marker) . t)))
          (when (and (not told) (romacs-agent-log-work-items work))
            (romacs-agent-log-work--add work (romacs-agent-log-work--item 'outcome at))))))))

(defun romacs-agent-log-work--outcome-place (work)
  "Make room at the end of WORK and return where what came of it goes:
before the blank line there, if it ends in one."
  (goto-char (romacs-agent-log-work-end work))
  (when (and (eq (char-before) ?\n) (eq (char-before (1- (point))) ?\n)) (backward-char))
  (insert (romacs-agent-log--sealed "\n"))
  (point))

(setq romacs-agent-log--entry-function #'romacs-agent-log-work--take)

(provide 'romacs-agent-log-work)
;;; romacs-agent-log-work.el ends here
