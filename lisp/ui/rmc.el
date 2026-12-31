;;; rmc.el --- read from a multiple choice question -*- lexical-binding: t -*-

;; Copyright (C) 2016-2026 Free Software Foundation, Inc.

;; Maintainer: emacs-devel@gnu.org

;; This file is part of Romacs.

;; Romacs is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; Romacs is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with Romacs.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A question answered with one key.  Its help is a card by it, which
;; changes no window; without layers, in batch, it is a message.

;;; Code:

(require 'rmc-answers)
(require 'rmc-card)

(autoload 'romacs-truncate-middle-part "romacs-truncate")
(autoload 'romacs-truncate-middle "romacs-truncate")
(declare-function romacs-chrome-root-frame "romacs-chrome" (&optional frame))
(declare-function romacs-complete--prompt-follow "romacs-complete" (buffer))
(declare-function romacs-complete--given-placement "romacs-complete-panel" (frame rows))
(declare-function romacs-complete--measure-prompt "romacs-complete-panel" (buffer column room))
(declare-function romacs-complete--prompt-box "romacs-complete-panel" (widest room column))
(declare-function romacs-complete--room "romacs-complete-panel" (frame root ch))
(declare-function romacs-complete--prompt-room "romacs-complete-panel" (frame))
(declare-function romacs-complete--window-placement "romacs-complete-panel" (frame rows))
(declare-function romacs-layer--toast-area "romacs-layer" ())
(declare-function romacs-layer-question "romacs-layer" (text))
(declare-function romacs-layer-toast "romacs-layer" (text &optional kind))
(declare-function romacs-layer-toast-hide-text "romacs-layer" (text))
(declare-function romacs-popup-kind-p "romacs-popup" (kind buffer))
(declare-function romacs-popup-room "romacs-popup" (kind))
(defvar romacs-complete-position)
(defvar romacs-layer--question)
(defvar romacs-layer--question-depths)
(defvar romacs-layer-toast-lines)

(defun rmc--add-key-description (elem)
  "ELEM, a (CHAR NAME), as (CHAR . TEXT): NAME with CHAR marked in it.
CHAR comes before a NAME without it, and where it is a special character."
  (pcase-let* ((`(,char ,name . ,_) elem)
               (pos (seq-position name char))
               (desc (key-description (char-to-string char))))
    (if (or (not pos) (member desc '("ESC" "TAB" "RET" "DEL" "SPC")))
        (cons char (format "%s %s" (propertize desc 'face 'read-multiple-choice-face) name))
      (setq name (copy-sequence name))
      (put-text-property pos (1+ pos) 'face 'read-multiple-choice-face name)
      (cons char name))))

(defun rmc--open-help (help name key say)
  "Return (SHOW DRAW HIDE . DONE) for HELP by a question about to be asked.
HELP, KEY and SAY are as in `rmc--card'.  It is in a buffer of this question
alone, named by NAME.  On a display with layers it is a card; else a message.
SHOW shows it.  It takes whether to turn to the next page, or `again' for the
card put away while another asked, or `refused' for that and to say that a key
was no choice, or `heard' for that and to say so no more.  The others are as
`rmc--while-asking' takes them.  SAY is called when the question's room changes
too."
  (let* (buffer aside refused me
         (stands (lambda () (and (buffer-live-p buffer) (romacs-popup-kind-p 'card buffer))))
         ;; A refusal can take one more row: the card is laid out by the question with it.
         ;; Whether another is asked over this one is looked up at every drawing.
         (keep (lambda (how) (funcall say how (if (rmc--under-p me) 'under refused))))
         (refuse (lambda (how)
                   (let ((card (and (funcall stands) buffer)))
                     (setq refused (if (rmc--card-foot card) 'foot t))
                     (when-let* ((said (funcall keep how))) (rmc--refuse-in-card said card)))))
         (show (lambda (&optional turn)
                 (when (and (eq turn 'heard) refused)
                   (setq refused nil)
                   (when (funcall stands) (rmc--draw-card buffer)))
                 (if (memq turn '(again refused heard))
                     (let ((back (and aside (buffer-live-p buffer))) (how (unless (eq turn 'refused) 'same)))
                       ;; The card's place is by the question: that has the screen first.
                       (when back (unless how (funcall keep nil)) (rmc--draw-card buffer))
                       (when (or (not how) (and back refused)) (funcall refuse how)))
                   (setq refused nil)
                   (if (not (rmc--card-p)) (message "%s" (string-join (rmc--help-lines (rmc--help-by help nil) 80) "\n"))
                     (unless (buffer-live-p buffer) (setq buffer (generate-new-buffer name)))
                     (rmc--show-card buffer help key keep turn)))
                 (setq aside nil)))
         (draw (lambda () (if (funcall stands) (rmc--draw-card buffer) (funcall keep 'full)) (when refused (funcall refuse 'same))))
         ;; What another question interrupts is no longer the last key's: the refusal goes.
         (hide (lambda (&optional look)
                 (let ((was refused) (card (and (not look) (funcall stands))))
                   (setq refused nil)
                   (cond (card (setq aside t) (rmc--hide-card buffer))
                         (was (funcall say 'same)))
                   (when look (funcall keep 'same))))))
    (setq me hide)
    `(,show ,draw ,hide . ,(lambda () (when (buffer-live-p buffer) (rmc--close-card buffer))))))

(defun rmc--ask-by-help (help name key say ask)
  "Call ASK with what shows HELP, and remove the help after.
All are as in `rmc--open-help', and ASK's argument is its SHOW."
  (pcase-let ((`(,show ,draw ,hide . ,done) (rmc--open-help help name key say)))
    (rmc--make-way)
    (rmc--while-asking draw hide (lambda () (funcall ask show)) done)))

(defun rmc--help-text (string) "STRING, unless it is none or blank." (and (stringp string) (not (string-blank-p string)) string))

(defun rmc--with-help (prompt choices help-string show-help say ask)
  "Call ASK with a function that shows the help, and remove the help after.
It is what CHOICES do, but for those that have a name alone, which the question
says, then HELP-STRING unless blank.  With nothing to say none shows.
SHOW-HELP names its buffer if it is a string, and PROMPT heads it as a
message.  The function and SAY are as in `rmc--open-help'."
  (rmc--ask-by-help `(,prompt ,choices . ,(rmc--help-text help-string))
                    (if (stringp show-help) show-help "*Multiple Choice Help*") (rmc--help-key choices) say ask))

(defvar-local rmc--form-help nil
  "The help of the question this minibuffer asks, or nil before any: (HELP . SHOW).
Both are as in `rmc--open-help'.")

(defun rmc-help-form (text)
  "Show TEXT, a `help-form''s, in a card by the question this minibuffer asks.
Called again it turns to the card's next page.  The card goes with the
question, and says it whole where the minibuffer does not.  Return nil, with
nothing shown, where no minibuffer asks or no card can show."
  (when (and (minibufferp nil t) (rmc--card-p))
    (unless rmc--form-help
      (pcase-let* ((asks (current-buffer)) (prompt (string-trim-right (or (minibuffer-prompt) ""))) (help (list prompt nil))
                   (say (lambda (&rest _)
                          (with-current-buffer asks (if (apply #'rmc--fits-p prompt `(,@(rmc--prompt-room) t)) (rmc--number prompt) ""))))
                   (`(,show ,draw ,hide . ,done) (rmc--open-help help " *Char Help*" help-char say))
                   (end (progn (rmc--make-way) (rmc--follow-question draw hide))))
        (setq rmc--form-help (cons help show))
        (rmc--look-again (cdr rmc--asking))
        (add-hook 'post-command-hook (lambda () (funcall show 'again)) nil t)
        (add-hook 'minibuffer-exit-hook
                  (lambda ()
                    (setq rmc--form-help nil)
                    (funcall end)
                    (unwind-protect (funcall done) (rmc--look-again rmc--asking)))
                  nil t)))
    (setcdr (cdar rmc--form-help) text)
    (funcall (cdr rmc--form-help) t)
    t))

(defun rmc-read-key (prompt &optional choices refused)
  "Read a key as `read-key' does with PROMPT, for a question.
CHOICES, as in `rmc-yes-no-choices', show after it, and REFUSED says that the
last key was none.  Those of a PROMPT that names its keys, each (KEY), show only
where it is cut and its end does not name them all, in place of that end.
PROMPT shows over an open minibuffer too, in a toast, where the echo area says
nothing.  For `help-char' a string from `help-form' shows, and stays until
another key, which is the answer: in a card by the question, whose pages
`help-char' turns, or without layers in a window.  `?' does as it does where
CHOICES have names (`rmc--asks-help-p').
A toast has the rows PROMPT needs, up to the pane's.  Where those do not say it
whole it ends in its keys, and in one that is free, whose card does."
  ;; Its toast is its own by this very string: another can ask the same words.
  (let* ((layers (rmc--card-p)) (choices (rmc--key-choices choices)) (help (cadr (assq 'help choices)))
         (helps (cons help (and help (rmc--asks-help-p query-replace-map choices) '(??))))
         (named (car-safe (cdar choices)))
         ;; Its choices say the keys that its end has no room for.
         (lost (and layers (not named) (not (rmc--whole-in-toast-p prompt)) (rmc--keys-lost-p prompt choices)))
         (prompt (if lost (rmc--without-keys prompt choices) prompt))
         (lay (lambda (how)
                (let ((full (eq how 'full)))
                  (cond ((or named lost) (cdr (rmc--lay-in-toast prompt choices how (and full refused))))
                        (layers (rmc--cut-to-keys prompt (and full help) choices)) (prompt)))))
         (asked (copy-sequence (funcall lay 'full))) me
         ;; The help's key answers nothing, nor is it refused where there is none.
         (read (lambda ()
                 (let (key)
                   (while (progn (setq key (rmc--read-key-or-help asked prompt helps lay)) (and layers named (memq key helps))))
                   key))))
    (if (not layers) (funcall read)
      (rmc--make-way)
      ;; Another over it took its toast down: that is back once nothing is over it.
      (setq me (lambda (&optional look) (when (and look (not (rmc--under-p me))) (rmc--put-toast asked asked 'same))))
      (rmc--while-asking #'ignore me
                         (lambda () (rmc--put-toast asked asked) (funcall read))
                         (lambda () (rmc--take-toast asked))))))

(defun rmc--key-choices (choices)
  "CHOICES with their help, if they have none: a `help-form' has its key first."
  (if (assq 'help choices) choices
    `(,@choices ,(rmc-help-choice (lambda (key) (and (assq key choices) (not (and help-form (eq key help-char))))) 'cut))))

(defun rmc--asks-help-p (map choices)
  "Whether `?', by MAP, is for help and none of CHOICES, which have names.
A prompt that names its own keys can have a use for it."
  (and (eq (lookup-key map [??] t) 'help) (not (assq ?? choices)) (not (rmc--nameless-p choices))))

(defun rmc--read-key-or-help (asked prompt helps lay)
  "Read a key with ASKED, and for one of HELPS, keys, show the help until another.
That is `help-form', and PROMPT where ASKED, as its toast says it, is cut.
LAY is as in `rmc--read-key-by-card'."
  (let* ((key (read-key asked)) (helped (and key (memq key helps))) (text (and helped help-form (eval help-form t))) (text (and (stringp text) text)))
    (cond ((and helped (rmc--card-p) (or text (not (rmc--told-p asked prompt)))) (rmc--read-key-by-card asked prompt text helps lay))
          ((not text) key)
          (t (save-window-excursion
               ;; Made once: another time it can say something else, or fail.
               (let ((help-form text)) (help-form-show))
               (unwind-protect (rmc-read-key prompt)
                 (when (get-buffer " *Char Help*") (kill-buffer " *Char Help*"))))))))

(defun rmc--read-key-by-card (asked prompt text helps lay)
  "Ask ASKED with TEXT in a card by it, and return the key that answers.
HELPS turn its pages, which name the first.  LAY returns the question by HOW, as
in `rmc--question': by the card it has no key of the help.
ASKED is a string of this question alone, as `rmc--put-toast' takes it: PROMPT,
of which the card says what is cut there.  By the card it is as wide as that."
  (let* ((full asked) (columns (rmc--widest (split-string asked "\n"))) gone key
         (by (lambda (wide) (rmc--sized (funcall lay 'named) (max columns (or wide 0)) 1)))
         (say (lambda (how &optional refused)
                (if (eq refused 'under) (when (rmc--take-toast asked) (setq gone t) nil)
                  (let ((back gone))
                    (when (or gone (not how) (eq asked romacs-layer--question))
                      (setq gone nil asked (rmc--put-toast (cond ((memq how '(nil same)) asked) ((eq how 'full) full) ((funcall by (cdr-safe how))))
                                                           asked how)))
                    (unless (and back (eq how 'same))
                      (with-local-quit (if (rmc--told-p asked prompt) (rmc--number prompt)
                                         (string-join (rmc--card-rows (split-string asked "\n") (caar (rmc--toast-rooms))) "\n")))))))))
    (rmc--ask-by-help
     `(,prompt nil . ,text) " *Char Help*" (car helps) say
     (lambda (show)
       ;; Its toast goes before one that it is over comes back.
       (unwind-protect
           (while (progn (funcall say nil)
                         (funcall show t)
                         (memq (setq key (read-key asked)) helps)))
         (rmc--take-toast asked))
       key))))

(defun rmc--refit-prompt (buffer)
  "Give the prompt in BUFFER the rows it needs now, no more."
  ;; Another prompt over it has the box then.
  (when (and (fboundp 'romacs-complete--prompt-follow) (eq (window-buffer (minibuffer-window)) buffer))
    (let ((resize-mini-windows t)) (romacs-complete--prompt-follow buffer))))

(defun rmc--dim (text) "TEXT as one of a question under another."
  (let ((text (copy-sequence text))) (add-face-text-property 0 (length text) 'shadow nil text) text))

(defun rmc--cover (under live over end)
  "Leave the question of the overlays OVER and END its words alone if UNDER.
Else put back LIVE, its caret and texts before that, as this returned them.
Neither waits for a new layout, which can fail."
  (cond ((and under (not live))
         (prog1 (list cursor-type (overlay-get over 'before-string) (overlay-get end 'after-string))
           (setq-local cursor-type nil)
           (overlay-put over 'before-string (rmc--dim (or (overlay-get over 'before-string) "")))
           (overlay-put end 'after-string nil)))
        ((and live (not under))
         (setq-local cursor-type (nth 0 live))
         (overlay-put over 'before-string (nth 1 live))
         (overlay-put end 'after-string (nth 2 live))
         nil)
        (live)))

(defun rmc--say-in-minibuffer (prompt choices)
  "A function that shows PROMPT and CHOICES in a minibuffer, as in `rmc--card'.
HOW `open' is for the call in its setup: till then nothing is said, whatever
another setup hook asks.  Its own prompt is hidden, never edited, under the
question as it is laid out for the room and font of now: what was typed, its
undo and every position stay.  The keys and a refusal are after the cursor.
Choices without names are said only where the prompt is cut.
REFUSED `under' is for one that another is asked over: its words alone, dim.
That it is, or no more, is said first, and laid out if its room changed then."
  (let (over end live moved (now 'full))
    (lambda (how &optional refused)
      (when (eq how 'open)
        (setq how 'full)
        (let ((at (if (rmc--nameless-p choices) (minibuffer-prompt-end) (max (point-min) (1- (minibuffer-prompt-end))))))
          (setq over (make-overlay (point-min) at) end (make-overlay at (point-max) nil nil t)))
        (overlay-put over 'invisible t)
        (dolist (overlay (list over end)) (overlay-put overlay 'evaporate t))
        ;; A Chinese question has wide blanks, no mistyped ones to mark.
        (with-current-buffer (overlay-buffer over)
          (setq-local nobreak-char-display nil)
          (romacs-faces-remap '(minibuffer-prompt) 'bold)
          (rmc--grow-room)))
      (when (and over (overlay-buffer over))
        (with-current-buffer (overlay-buffer over)
          (unless (memq how '(nil same)) (setq now how))
          (let ((was live) (under (eq refused 'under)))
            (setq live (rmc--cover under live over end))
            (when (and was under) (setq moved t))
            (with-local-quit
              (unwind-protect
                  (unless (if under (not was) (and was (not moved)))
                    (prog1 (rmc--lay-in-minibuffer prompt choices (if under 'under now) refused over end)
                      (setq moved under)))
                (rmc--refit-prompt (current-buffer))))))))))

(defun rmc--lay-in-minibuffer (prompt choices how refused over end)
  "Lay out PROMPT and CHOICES by the overlays OVER and END, and return that.
HOW is as in `rmc--question', or `under' for its words alone, dim; REFUSED as
in `rmc--refuse'."
  (let* ((room (rmc--prompt-room prompt)) (under (eq how 'under)) (how (if under 'alone how)) (nameless (rmc--nameless-p choices))
         (cut (and nameless (rmc--cut-in room prompt choices how)))
         (said (rmc--at-edge (rmc--refuse (cond (cut) (nameless (concat (rmc--number prompt) (propertize " " 'cursor t)))
                                                (t (rmc--question-in room prompt choices how)))
                                          (and (not under) refused)
                                          (minibuffer-contents) (car room))))
         (said (if under (rmc--dim said) said))
         (at (rmc--cursor said)))
    (overlay-put over 'invisible (or (not nameless) (and cut t)))
    ;; Between the two are the hidden prompt's last blank and what is typed.
    ;; A key alone is never seen typed: its prompt is hidden whole, or not at all.
    (cl-loop for (overlay side text) in (if nameless `((,over before-string ,(and cut said)))
                                          `((,over before-string ,(substring said 0 (1- at))) (,end after-string ,(substring said at))))
             unless (equal-including-properties text (overlay-get overlay side)) do (overlay-put overlay side text))
    said))

(defun rmc--read-with-help (show say at-once read)
  "Call READ, which asks in the minibuffer, with keys for the help SHOW shows.
`?' and `help-char' show it and turn its pages, where READ takes neither.
Once the question shows SAY lays it out, and AT-ONCE the help shows by it."
  (let ((depth (1+ (minibuffer-depth))))
    (minibuffer-with-setup-hook
        ;; Another setup hook can ask first, in a minibuffer over this one.
        (:append (lambda () (when (= (minibuffer-depth) depth) (rmc--set-up-help show say at-once))))
      (funcall read))))

(defun rmc--set-up-help (show say at-once)
  "Set up the minibuffer of a question, as `rmc--read-with-help' has it."
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map (current-local-map))
    (dolist (key (list help-char ??))
      (unless (lookup-key (current-local-map) (vector key))
        (define-key map (vector key) (lambda () (interactive) (funcall show t)))))
    (use-local-map map))
  (rmc--set-up-say show say)
  (when at-once (funcall show)))

(defun rmc--set-up-say (show say)
  "Have SAY lay out the question of this minibuffer, whose help SHOW shows."
  (when (rmc--card-p)
    (funcall say 'open)
    ;; After a command that asked, however that ended.
    (add-hook 'post-command-hook (lambda () (funcall show 'again)) nil t)))

(defun rmc-yes-no-choices (map yes no)
  "The choices of a question whose keys MAP reads, as its commands YES and NO.
A list of (KEY NAME), and the help (`rmc-help-choice').  KEY is one that MAP
answers by, which `query-replace-map' has where it is not the usual one: a name
without any is left out.  A `help-form' has `help-char' before MAP."
  (let* ((run (lambda (key)
                (let ((command (lookup-key map (vector key))))
                  (cond ((and help-form (eq key help-char)) 'help)
                        ((symbolp command) (or (command-remapping command nil map) command))))))
         (key (lambda (usual answer command)
                (seq-find (lambda (key) (eq (funcall run key) command))
                          (cons usual (mapcar (lambda (keys) (aref keys 0))
                                              (seq-filter (lambda (keys) (length= keys 1)) (where-is-internal answer (list query-replace-map)))))))))
    `(,@(seq-filter #'car `((,(funcall key ?y 'act yes) "yes") (,(funcall key ?n 'skip no) "no")))
      ,(rmc-help-choice (lambda (key) (memq (funcall run key) (list yes no))) 'cut))))

(defun rmc--refuse-to-leave (map refuse depth)
  "Have MAP do as the command REFUSE where a key would end the question unanswered.
DEPTH is the `recursion-depth' of its minibuffer: an edit begun in there is left
by that key as ever."
  (define-key map [remap exit-recursive-edit]
              (lambda () (interactive) (if (> (recursion-depth) depth) (exit-recursive-edit) (call-interactively refuse)))))

(defun rmc--answer-keys (prompt choices show)
  "This minibuffer's keys, but what refuses one says so by CHOICES.
Unless a `help-form' has it, the key of their help has SHOW say what is hidden,
if any, and `?' does as that key does (`rmc--asks-help-p').
With CHOICES without names only that key is new, and only where PROMPT is cut."
  (let* ((map (make-sparse-keymap)) (keys (current-local-map))
         (refuse (romacs-refusing-command
                  (lambda () (interactive) (delete-minibuffer-contents) (discard-input) (rmc--refuse-key show)))))
    (set-keymap-parent map keys)
    (rmc--refuse-to-leave map (if (rmc--nameless-p choices) #'read-char-from-minibuffer-insert-other refuse) (recursion-depth))
    (unless (rmc--nameless-p choices)
      (map-keymap (lambda (command refused)
                    (when (memq refused '(y-or-n-p-insert-other read-char-from-minibuffer-insert-other))
                      (define-key map (vector 'remap command) refuse)))
                  (lookup-key keys [remap])))
    (pcase (assq 'help choices)
      ((and `(help ,(and key (guard key)) . ,when) (guard (not (eq when t))))
       (define-key map (vector key)
                   (if (rmc--nameless-p choices)
                       `(menu-item "" ,(lambda () (interactive) (funcall show t))
                                   :filter ,(lambda (command) (if (apply #'rmc--fits-p prompt `(,@(rmc--prompt-room prompt) t)) (lookup-key keys (vector key)) command)))
                     (lambda () (interactive)
                       (when (rmc--hides-p (rmc--question prompt choices (rmc--prompt-room prompt)) prompt choices) (funcall show t)))))))
    (when-let* (((rmc--asks-help-p keys choices)) (key (cadr (assq 'help choices))))
      (define-key map [??] (lookup-key map (vector key))))
    map))

(defvar rmc--dialog-help nil
  "The help of the dialog about to ask, or nil: (CHOICES HELP-STRING SHOW-HELP).
They are as `read-multiple-choice' takes them.")

(defun rmc-read-answer (prompt choices read)
  "Call READ, which reads the answer to PROMPT in the minibuffer.
It takes the prompt to read with, which says CHOICES too, laid out as those of
`read-multiple-choice'.  Its keys are READ's (`rmc--answer-keys').  Their
help is the caller's in `rmc--dialog-help', if any.  CHOICES without names are
as in `rmc-read-key', and READ takes PROMPT itself."
  (pcase-let* ((`(,described ,text ,at-once) rmc--dialog-help) (rmc--dialog-help nil)
               (plain (assq-delete-all 'help (copy-sequence choices))) (nameless (rmc--nameless-p choices))
               (choices (cond (described (rmc--offer-help plain (or (rmc--help-text text) (seq-some #'caddr described)))) (nameless (rmc--key-choices choices)) (choices)))
               (`(,_ ,key . ,when) (assq 'help choices))
               (help (list (if (and nameless (rmc--keys-lost-p prompt choices)) (rmc--without-keys prompt choices) prompt) (and (not (eq when 'cut)) (not nameless) plain)))
               (say (rmc--say-in-minibuffer prompt choices)) (depth (1+ (minibuffer-depth)))
               (ask (lambda (show)
                      (minibuffer-with-setup-hook
                          (:append (lambda ()
                                     (when (= (minibuffer-depth) depth)
                                       (when (rmc--card-p) (use-local-map (rmc--answer-keys prompt choices show)))
                                       (if described (rmc--set-up-help show say at-once)
                                         (setq rmc--form-help (cons help show))
                                         (rmc--set-up-say show say)))))
                        ;; The mini-window heeds an overlay that hides only in a text with a
                        ;; property that can: this says nothing, and shows as PROMPT does.
                        (funcall read (if nameless (propertize prompt 'invisible nil) (rmc--whole-prompt prompt choices)))))))
    (if described (rmc--with-help prompt described text at-once say ask)
      (rmc--ask-by-help help " *Char Help*" key say ask))))

(defun rmc--prompt-width (host column)
  "The pixels that this minibuffer's text has in its layer, HOST.
A box its place gives it, or its window's, is as wide whatever it says.  Else
it goes by the prompt it has, COLUMN pixels a character."
  (or (nth 2 (or (romacs-complete--given-placement host 0)
                 (and (eq romacs-complete-position 'window) (romacs-complete--window-placement host 0))))
      (let ((room (romacs-complete--prompt-room host)))
        (romacs-complete--prompt-box (romacs-complete--measure-prompt (current-buffer) column room) room column))))

(defconst rmc--prompt-share 0.25 "What `max-mini-window-height' is where nobody has another.")
(defconst rmc--question-share 0.5 "What it is for a question: its card has the rest of the frame.")

(defvar-local rmc--grown nil "Whether `max-mini-window-height' here is of `rmc--grow-room'.")

(defun rmc--grow-room ()
  "Let the question of this minibuffer have more of the frame than a prompt has.
A `max-mini-window-height' of the user's own stays."
  (when (equal max-mini-window-height rmc--prompt-share)
    (setq-local max-mini-window-height rmc--question-share rmc--grown t)))

(defun rmc--question-height (root host)
  "The pixels of `rmc--question-share' on ROOT, less where its card has no rows.
HOST is the minibuffer's layer, if any: two rows of its room under the top are
the card's."
  (let ((ch (frame-char-height root)) (half (floor (* rmc--question-share (frame-native-height root)))))
    (if (not (and host (fboundp 'romacs-complete--room))) half
      (max (* ch 2) (min half (- (romacs-complete--room host root ch) rmc--card-gap rmc--card-air (* 2 (romacs-popup-padding 'card))
                                 romacs-layer-margin (* 2 ch)))))))

(defun rmc--prompt-room (&optional prompt)
  "The room a question in this minibuffer can have: (COLUMNS ROWS HEIGHT BUFFER).
COLUMNS and ROWS are of plain text in its font and HEIGHT is in pixels, as
`rmc--fits-p' takes them.  A card open by it is as wide, and takes no height.
A PROMPT of one line with names (`rmc--parts') has no more than another prompt:
they give way before the card does, but not one that says whose it is."
  (let* ((root (romacs-chrome-root-frame))
         (names (and prompt (not (string-search "\n" prompt)) (delq nil (mapcar #'cddr (rmc--parts prompt)))))
         (names (and names (not (seq-some #'stringp names))))
         (most (or (if (and rmc--grown names) rmc--prompt-share max-mini-window-height) rmc--prompt-share))
         (host (romacs--minibuffer-host root))
         ;; The box goes by this buffer's text, which the question hides.
         (width (if (and host (fboundp 'romacs-complete--prompt-room)) (rmc--prompt-width host (frame-char-width root))
                  (* (frame-char-width root) (car (romacs-popup-room 'card)))))
         (height (cond ((integerp most) (* most (frame-char-height root)))
                       ((and rmc--grown (not names)) (rmc--question-height root host))
                       ((floor (* most (frame-native-height root)))))))
    (list (max 1 (1- (floor width (if (assq 'default face-remapping-alist) (default-font-width) (frame-char-width root)))))
          (max 1 (floor height (if (assq 'default face-remapping-alist) (default-font-height) (frame-char-height root))))
          height (current-buffer))))

(defun rmc--toast-rooms ()
  "The rooms, (COLUMNS ROWS . HEIGHT), a question in a toast can have.
The first that says it whole is its own: `romacs-layer-toast-lines', else all
that the pane has.  The last is for one that none does, half of those: its card
says it whole.  None takes the two rows of the pane that the card needs."
  (pcase-let* ((`(,_ ,top ,_ ,bottom ,columns) (romacs-layer--toast-area)) (line (frame-char-height (romacs-chrome-root-frame)))
               (height (- bottom top rmc--card-gap rmc--card-air (* 4 romacs-layer--toast-padding) (* 2 (+ romacs-layer-margin line))))
               (most (max 1 (/ height line))) (few (max 1 (min most romacs-layer-toast-lines))))
    (mapcar (lambda (rows) `(,columns ,rows ,height)) (if (= few most) (list few) (list few most (max few (/ most 2)))))))

;;;###autoload
(defun read-multiple-choice (prompt choices &optional help-string show-help
                                    long-form)
  "Ask user to select an entry from CHOICES, prompting with PROMPT.
This function is used to ask the user a question with multiple
choices.

CHOICES should be a list of the form (KEY NAME [DESCRIPTION]).
KEY is a character the user should type to select the entry.
NAME is a short name for the entry to be displayed while prompting
\(if there's no room, it might be shortened).
DESCRIPTION is an optional longer description of the entry; it will
be displayed in a card by the question, or in batch as a message,
if the user requests more help.  The optional argument HELP-STRING
is a string with more to say.  It comes after the descriptions;
where no entry has one it is all the help, and should say what each
of the choices does.
If optional argument SHOW-HELP is non-nil, show the help screen
immediately, before any user input.  If SHOW-HELP is a string,
use it as the name of the help buffer.

By default, this function uses the minibuffer to read the key
non-modally (see `read-from-minibuffer').  However, if
`read-char-choice-use-read-key' is non-nil, the modal `read-key'
function is used instead.

In case of using the modal `read-key', this function translates user
input into responses by consulting the bindings in `query-replace-map';
see the documentation of that variable for more information.  The
relevant bindings for the purposes of this function are `recenter',
`scroll-up', `scroll-down', and `edit'.
If the user types the `recenter', `scroll-up', or `scroll-down'
responses, the function performs the requested window recentering or
scrolling, and then asks the question again.  If the user enters `edit',
the function starts a recursive edit.  When the user exit the recursive
edit, the multiple-choice prompt gains focus again.

When `use-dialog-box' is t (the default), and the command using this
function was invoked via the mouse, this function pops up a GUI dialog
to collect the user input, but only if Romacs is capable of using GUI
dialogs.  Otherwise, the function will always use text-mode dialogs.

The return value is the matching entry from the CHOICES list.

If LONG-FORM is non-nil, do a `completing-read' over the NAME elements
in CHOICES instead.  In this case, GUI dialog is not used, regardless
of the value of `use-dialog-box' and whether the function was invoked
via a mouse gesture.

Usage example:

\(read-multiple-choice \"Continue connecting?\"
                      \\='((?a \"always\")
                        (?s \"session only\")
                        (?n \"no\")))"
  (cond (long-form
         (read-multiple-choice--long-answers prompt choices))
        ((or read-char-choice-use-read-key (use-dialog-box-p))
         (read-multiple-choice--short-answers
          prompt choices help-string show-help))
        (t
         (read-multiple-choice--from-minibuffer
          prompt choices help-string show-help))))

(defun rmc--read-dialog (prompt choices)
  "The key of the one of CHOICES picked in a dialog that asks PROMPT."
  (x-popup-dialog
   t (cons prompt (mapcar (lambda (elem) (romacs-menu-answer (car elem) (capitalize (cadr elem)) (car elem)))
                          choices))))

(defun rmc--read-key (choices)
  "Read a key, one of CHOICES or of `query-replace-map', or nil.
\\`C-g' quits, and Escape where it is no choice."
  (condition-case nil
      ;; Do NOT use read-event here.  That function does not consult
      ;; input-decode-map (bug#75886).  `rmc--make-way' watches the others.
      (let ((key (romacs-key-or-latin
                  (read-key)
                  (lambda (key) (or (assq key choices) (lookup-key query-replace-map (vector key) t))))))
        (when (or (eq key ?\C-g) (and (eq key ?\e) (not (assq key choices))))
          (signal 'quit nil))
        key)
    (error nil)))

(defun rmc--obey-key (key)
  "Scroll, recenter or edit as KEY asks in `query-replace-map', if it does."
  (pcase (lookup-key query-replace-map (vector key) t)
    ('recenter (recenter) t)
    ('scroll-up (ignore-errors (scroll-up-command)) t)
    ('scroll-down (ignore-errors (scroll-down-command)) t)
    ('scroll-other-window (ignore-errors (scroll-other-window)) t)
    ('scroll-other-window-down (ignore-errors (scroll-other-window-down)) t)
    ('edit (rmc--edit) t)))

(defun rmc--edit ()
  "Edit with the question put away until that ends."
  (rmc--make-way)
  ;; Its keys answer nothing in there: the read says it again after.
  (when (fboundp 'romacs-layer-question) (romacs-layer-question nil))
  (let ((rmc--edit-said (substitute-command-keys "Recursive edit: \\[exit-recursive-edit] returns to the question")))
    (message "%s" rmc--edit-said)
    (unwind-protect (save-match-data (save-excursion (recursive-edit)))
      (when (rmc--card-p) (romacs-layer-toast-hide-text rmc--edit-said)))))

(defun rmc--sized (text columns rows)
  "TEXT with blanks to COLUMNS and ROWS, before a refusal in it."
  (let* ((lines (split-string text "\n"))
         (columns (max 0 (- columns (rmc--widest (last lines)))))
         (at (or (text-property-any 0 (length text) 'rmc-gap t text) (length text))))
    (concat (substring text 0 at) (make-string columns ?\s) (substring text at)
            (string-join (make-list (max 0 (- rows (length lines))) "\n ")))))

(defun rmc--put-toast (text &optional asked how)
  "Ask TEXT in the toast of the question asked, and return it, or ASKED.
That is the string this question has asked, still up if it says the same.
Whose the toast is goes by the very string: another can say the same too.
With HOW it is only drawn again: a message since, maybe a prompt, stays."
  (let ((since (and how asked (rmc--card-p) (not (member (current-message) (list nil asked)))))
        (depth (and asked (boundp 'romacs-layer--question-depths) (gethash asked romacs-layer--question-depths))))
    ;; Drawn while another reads, it is still asked where it was.
    (when depth (puthash text depth romacs-layer--question-depths))
    (if (and asked (eq asked (bound-and-true-p romacs-layer--question)) (equal-including-properties text asked)) (setq text asked)
      (when (fboundp 'romacs-layer-question) (romacs-layer-question text)))
    (unless since (message "%s" text))
    ;; Its toast now, not at the next wait: the card goes by it.
    ;; The echo area shows nothing while a minibuffer is active.
    (cond ((or since (and (> (minibuffer-depth) 0) (rmc--card-p))) (romacs-layer-toast text))
          ((fboundp 'romacs--echo-sync) (romacs--echo-sync))))
  (rmc--tell-question)
  text)

(defun rmc--lay-in-toast (prompt choices how refused)
  "PROMPT and CHOICES, laid out for a toast: (SAID . TEXT), TEXT of its size.
That is of the question with all it says, but by a card as many rows as it has.
HOW is as in `rmc--card' and REFUSED as in `rmc--refuse'."
  (pcase-let* ((`(,how . ,wide) (if (consp how) how (list how)))
               (room (rmc--card-p)) (rooms (if room (rmc--toast-rooms) '(nil)))
               (full (or (seq-some (lambda (room) (let ((full (rmc--question prompt choices room))) (and (not (rmc--left-out full prompt)) full))) (butlast rooms))
                         (rmc--question-in (car (last rooms)) prompt choices nil)))
               (rows (split-string full "\n")) (columns (max (or wide 0) (rmc--widest rows))) (by-card (and room (not (memq how '(nil full)))))
               (laid (if by-card (rmc--question-in (list columns (length rows)) prompt choices how) full))
               (said (rmc--refuse laid refused)))
    (cons said (if room (rmc--sized said columns (if by-card 1 (length rows))) (copy-sequence said)))))

(defun rmc--take-toast (asked)
  "Take down the toast of ASKED, a question's very string, and return if it was up."
  (when (and asked (eq asked (bound-and-true-p romacs-layer--question))) (romacs-layer-question nil) t))

(defun rmc--say-in-toast (prompt choices)
  "A function that asks PROMPT and CHOICES in a toast, as in `rmc--card'.
When the read calls it this is the question asked, whatever was asked or
searched in a recursive edit.  Else it is only laid out again, if it is still
asked.
REFUSED `under' takes its toast down, which is back once nothing is over it:
as it was, and laid out if its room changed then."
  (let (asked gone (now 'full))
    (lambda (how &optional refused)
      (unless (memq how '(nil same)) (setq now how))
      (let ((up (and asked (eq asked (bound-and-true-p romacs-layer--question)))) (was gone))
        (cond
         ((eq refused 'under)
          (cond (up (setq gone t) (romacs-layer-question nil))
                (gone (setq gone 'moved)))
          nil)
         ((or up gone (not how))
          (when gone (setq gone nil) (rmc--put-toast asked))
          (unless (and (eq was t) (eq how 'same))
            (with-local-quit
              (pcase-let ((`(,said . ,text) (rmc--lay-in-toast prompt choices now refused)))
                ;; Asked anew, a question takes down the toast of the last one.
                (setq asked (rmc--put-toast text asked how))
                said)))))))))

(defun rmc--ask-with-keys (choices say show help)
  "Ask with SAY until a key of one of CHOICES is read, and return it.
SHOW shows the help, first of all with HELP (`rmc--with-help')."
  (let (answer wrong)
    (unwind-protect
        (while (not answer)
          (if wrong (funcall show 'refused)
            (funcall say nil)
            (funcall show (cond ((not help) 'heard) ((eq help 'turn)))))
          (setq help nil wrong nil)
          (let ((key (rmc--read-key (append choices '((??))))))
            (cond ((null key))
                  ((rmc--obey-key key))
                  ((assq key choices) (setq answer key))
                  ((memq key `(?? ,help-char)) (setq help 'turn))
                  (t (ding) (setq wrong t)))))
      (when (fboundp 'romacs-layer-question) (romacs-layer-question nil)))
    answer))

(defun read-multiple-choice--short-answers (prompt choices help-string show-help)
  (save-window-excursion
    (save-excursion
      (assq (if (use-dialog-box-p)
                (let ((rmc--dialog-help (list choices help-string show-help))) (rmc--read-dialog prompt choices))
              (let ((say (rmc--say-in-toast prompt (rmc--offer-help choices (rmc--help-text help-string)))))
                (rmc--with-help prompt choices help-string show-help say
                                (lambda (show) (rmc--ask-with-keys choices say show show-help)))))
            choices))))

(defun read-multiple-choice--long-answers (prompt choices)
  (let ((answer
         (completing-read
          (concat prompt " ("
                  (mapconcat #'identity (mapcar #'cadr choices) "/")
                  ") ")
          (mapcar #'cadr choices) nil t)))
    (seq-find (lambda (elem)
                (equal (cadr elem) answer))
              choices)))

(defvar overriding-text-conversion-style)

(defun rmc--refuse-key (show)
  "Say with SHOW that the key typed is no choice, till the next help or answer."
  (ding)
  (if (rmc--card-p) (funcall show 'refused) (minibuffer-message rmc--refusal)))

(defun rmc--minibuffer-map (choices show answer)
  "The keys of a question in the minibuffer.
Those of CHOICES but \\`C-g', which quits, call ANSWER with the key.
`help-char' and `?', where they are none, call SHOW for the help's next page.
Another key is refused (`rmc--refuse-key')."
  (let ((map (make-sparse-keymap))
        (help (lambda () (interactive) (funcall show t)))
        (refuse (romacs-refusing-command (lambda () (interactive) (rmc--refuse-key show)))))
    (set-keymap-parent map minibuffer-local-map)
    (define-key map (vector help-char) help)
    (define-key map [??] help)
    (pcase-dolist (`(,key . ,_) choices)
      (let ((pick (lambda () (interactive) (funcall answer key))))
        (unless (eq key ?\C-g) (define-key map (vector key) pick))
        ;; The parent quits with the key itself.
        (when (eq key ?\e) (define-key map [escape] pick))))
    ;; Return would answer with nothing, which no caller expects.
    (dolist (command '(self-insert-command exit-minibuffer)) (define-key map (vector 'remap command) refuse))
    (rmc--refuse-to-leave map refuse (1+ (recursion-depth)))
    map))

(defun rmc--whole-prompt (prompt choices)
  "PROMPT and CHOICES in one row, for a minibuffer."
  ;; Hidden, its width is the box's: with room for a refusal.
  (concat (rmc--question prompt choices) (and (rmc--card-p) (make-string rmc--refusal-room ?\s)) " "))

(defun read-multiple-choice--from-minibuffer (prompt choices help-string show-help)
  ;; Read short answers from the minibuffer.
  (let ((this-command this-command)
        (real-this-command real-this-command)
        (enable-recursive-minibuffers t)
        (overriding-text-conversion-style nil)
        (say (rmc--say-in-minibuffer prompt (rmc--offer-help choices (rmc--help-text help-string))))
        answer)
    (rmc--with-help
     prompt choices help-string show-help say
     (lambda (show)
       (when (fboundp 'set-text-conversion-style)
         (set-text-conversion-style text-conversion-style))
       (let ((map (rmc--minibuffer-map choices show (lambda (key) (setq answer key) (exit-minibuffer)))))
         (rmc--read-with-help show say show-help
                              (lambda () (read-from-minibuffer (rmc--whole-prompt prompt choices) nil map))))))
    (assq answer choices)))

(provide 'rmc)

;;; rmc.el ends here
