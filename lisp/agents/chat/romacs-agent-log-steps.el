;;; romacs-agent-log-steps.el --- A turn's step list in an agent chat  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A harness tells the steps of its turn again each time one moves on
;; (the `steps' event).  A turn has one block of them, rewritten where it
;; is.  It folds to its first line once its turn ends, never before: what
;; is under it would move while it is read.  RET shows all of it.
;; An update costs what the block holds, never the transcript.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'romacs-agent-glyphs)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-blocks)
(require 'romacs-agent-log-fit)
(require 'romacs-agent-log-quote)
(require 'romacs-truncate)

(cl-defstruct (romacs-agent-log-step-list (:constructor romacs-agent-log-steps--make) (:copier nil))
  "A step list drawn in the turn under way."
  (tag (list 'steps) :documentation "What marks its text as its own.")
  (event nil :documentation "The event it was first drawn for: where it is in the transcript.")
  (depth 0 :documentation "How deep under subagents' calls it is.")
  (lead "" :documentation "The blank line it was drawn after, if it brought one.")
  (start nil :documentation "A marker where it begins.")
  (end nil :documentation "A marker where it ends.")
  (shown nil :documentation "What it shows: (STEPS NOTE OPEN)."))

(defvar-local romacs-agent-log-steps--blocks nil
  "The step lists of the turn under way, an alist of the subagent's call
each is under, nil for the session's own, to its `romacs-agent-log-step-list'.")

;;; Text

(defun romacs-agent-log-steps--done-p (step)
  "Whether STEP is done."
  (equal (plist-get step :status) "done"))

(defun romacs-agent-log-steps--mark (step)
  "The mark before STEP's words, as wide as any step's."
  (let* ((role (pcase (plist-get step :status) ("done" 'ok) ("doing" 'step-doing) (_ 'step-todo)))
         (mark (romacs-agent-glyph-padded role 'ok 'step-doing 'step-todo)))
    (concat (propertize mark 'face (or (romacs-agent-glyph-face role) 'romacs-agent-log-note)) " ")))

(defconst romacs-agent-log-steps--indent "  "
  "What a step and the note are set in by, under their plan's line.")

(defun romacs-agent-log-steps--row (mark text &optional face)
  "MARK and TEXT in FACE as one row, set in under its plan's line and cut to
the page as a tool's row is."
  (let ((text (romacs-agent-log--one-line text)))
    (propertize (concat romacs-agent-log-steps--indent mark (if face (propertize text 'face face) text))
                'romacs-agent-log-fit #'romacs-agent-log--fit-row)))

(defun romacs-agent-log-steps--step-row (step)
  "STEP's row, dim unless it is under way."
  (romacs-agent-log-steps--row (romacs-agent-log-steps--mark step) (plist-get step :text)
                               (unless (equal (plist-get step :status) "doing") 'romacs-agent-log-note)))

(defun romacs-agent-log-steps--full (steps note)
  "All of STEPS and NOTE, uncut, as RET shows them."
  (mapconcat #'identity
             (append (ensure-list note)
                     (mapcar (lambda (step) (concat (romacs-agent-log-steps--mark step) (plist-get step :text))) steps))
             "\n"))

(defun romacs-agent-log-steps--text (shown)
  "What SHOWN, (STEPS NOTE OPEN), reads as: a line that counts the steps
done, a tick when all are, and, OPEN, its note and a row for each step."
  (pcase-let* ((`(,steps ,note ,open) shown)
               (done (cl-count-if #'romacs-agent-log-steps--done-p steps))
               (all (= done (length steps)))
               (face (if (and open (not all)) 'romacs-agent-log-other 'romacs-agent-log-note)))
    (string-join
     (cons (concat (if all (romacs-agent-glyph-styled 'ok)
                     (propertize (romacs-agent-glyph 'plan) 'face face))
                   (propertize (format " Plan · %d/%d %s" done (length steps)
                                       (romacs-agent-glyph (if open 'board-open 'board-closed)))
                               'face face))
           (when open
             (append (when note (list (romacs-agent-log-steps--row "" note 'romacs-agent-log-note)))
                     (mapcar #'romacs-agent-log-steps--step-row steps))))
     "\n")))

(defun romacs-agent-log-steps--render (block)
  "BLOCK's text for the transcript, a blank line around a session's own."
  (pcase-let* ((`(,steps ,note ,_) (romacs-agent-log-step-list-shown block))
               (depth (romacs-agent-log-step-list-depth block))
               (text (concat (romacs-agent-log-step-list-lead block)
                             (romacs-agent-log-steps--text (romacs-agent-log-step-list-shown block))
                             "\n" (if (zerop depth) "\n" "")))
               (text (romacs-agent-log--indent
                      (romacs-agent-log--entry text 'steps (romacs-agent-log-step-list-event block)) depth)))
    (propertize text 'romacs-agent-log-steps (romacs-agent-log-step-list-tag block)
                'romacs-agent-log-full (cons nil (romacs-agent-log-steps--full steps note)))))

;;; The block in the transcript

(defun romacs-agent-log-steps--fit (block)
  "Cut BLOCK's rows to the width there is."
  (romacs-agent-log-fit--range (cons (marker-position (romacs-agent-log-step-list-start block))
                                     (marker-position (romacs-agent-log-step-list-end block)))
                               (romacs-agent-log-fit-known-width)))

(defun romacs-agent-log-steps--there-p (block)
  "Whether BLOCK's text is still where it was drawn."
  (save-restriction
    (widen)
    (let ((start (marker-position (romacs-agent-log-step-list-start block)))
          (end (marker-position (romacs-agent-log-step-list-end block)))
          (tag (romacs-agent-log-step-list-tag block)))
      (and (< start end)
           (eq (get-text-property start 'romacs-agent-log-steps) tag)
           (eq (get-text-property (1- end) 'romacs-agent-log-steps) tag)))))

(defun romacs-agent-log-steps--release (block)
  "Let go of BLOCK's markers: its text stays as it is."
  (set-marker (romacs-agent-log-step-list-start block) nil)
  (set-marker (romacs-agent-log-step-list-end block) nil))

(defun romacs-agent-log-steps--insert (event shown)
  "Draw SHOWN as a new block where EVENT goes, and return it."
  (pcase-let ((`(,parent . ,depth) (romacs-agent-log--where event)))
    (if parent (romacs-agent-log--flush parent) (romacs-agent-log--close-stream))
    (let* ((block (romacs-agent-log-steps--make
                   :event event :depth depth :shown shown
                   :lead (if (or parent (romacs-agent-log--blank-p)) "" "\n")))
           (start (copy-marker (if parent (romacs-agent-log-call-under parent) romacs-agent-log--end)))
           (text (romacs-agent-log-steps--render block)))
      (romacs-agent-log--put text parent)
      (setf (romacs-agent-log-step-list-start block) start
            (romacs-agent-log-step-list-end block) (copy-marker (+ start (length text))))
      (romacs-agent-log-steps--fit block)
      ;; What an earlier call puts after it goes before the block.
      (set-marker-insertion-type start t)
      block)))

(defun romacs-agent-log-steps--rewrite (block shown)
  "Make BLOCK show SHOWN where it is, point and windows left in place."
  (unless (equal shown (romacs-agent-log-step-list-shown block))
    (setf (romacs-agent-log-step-list-shown block) shown)
    (let ((start (marker-position (romacs-agent-log-step-list-start block)))
          (end (romacs-agent-log-step-list-end block))
          (text (romacs-agent-log--sealed (romacs-agent-log-steps--render block))))
      ;; Its first and last characters stay: the markers of what is
      ;; before and after it are at its edges.
      (romacs-agent-log--writing
        (romacs-agent-log-quote--replace (1+ start) (1- end) (substring text 1 -1))
        ;; Its mark became another: put after the old one, which then goes.
        (if (eq (char-after start) (aref text 0))
            (put-text-property start (1+ start) 'face (get-text-property 0 'face text))
          (save-excursion (goto-char (1+ start)) (insert (substring text 0 1)))
          (delete-region start (1+ start)))
        (put-text-property start end 'romacs-agent-log-full (get-text-property 0 'romacs-agent-log-full text)))
      (romacs-agent-log-steps--fit block))))

;;; The divider

(defconst romacs-agent-log-steps-label-width 48
  "Columns the divider gives the step under way, in a narrow split's half.")

(defun romacs-agent-log-steps-label (&optional word)
  "WORD, what the session does (\"Working\"), with its step under way, so
the divider says it once the list scrolled away.  WORD alone when no step
is.  How many are done is the list's to say: a second count would differ."
  (let* ((block (alist-get nil romacs-agent-log-steps--blocks))
         (steps (and block (car (romacs-agent-log-step-list-shown block))))
         (step (cl-find "doing" steps :key (lambda (step) (plist-get step :status)) :test #'equal)))
    (if (not step) word
      (format "%s · %s" (or word "Working")
              (romacs-one-line (plist-get step :text) romacs-agent-log-steps-label-width)))))

;;; Events

(defun romacs-agent-log-steps-draw (event)
  "Draw the step list EVENT gives: in the turn's block when the chat still
has it, else in a new one."
  (let* ((parent (plist-get event :parent)) (steps (plist-get event :steps))
         (shown (list steps (plist-get event :note) t))
         (block (alist-get parent romacs-agent-log-steps--blocks nil nil #'equal)))
    (if (and block (romacs-agent-log-steps--there-p block))
        (progn
          (romacs-agent-log-steps--rewrite block shown)
          ;; Work came between the agent's words, though not under them.
          (unless (or parent romacs-agent-log--stream) (setq romacs-agent-log--root-kind 'tool)))
      (when block (romacs-agent-log-steps--release block))
      (setf (alist-get parent romacs-agent-log-steps--blocks nil nil #'equal)
            (romacs-agent-log-steps--insert event shown)))))

(defun romacs-agent-log-steps-forget ()
  "Forget the turn's step lists: a later one is drawn anew."
  (dolist (entry romacs-agent-log-steps--blocks) (romacs-agent-log-steps--release (cdr entry)))
  (setq romacs-agent-log-steps--blocks nil))

(defun romacs-agent-log-steps-end ()
  "The turn is over: fold its step lists, and leave them."
  (pcase-dolist (`(,_ . ,block) romacs-agent-log-steps--blocks)
    (when (romacs-agent-log-steps--there-p block)
      (pcase-let ((`(,steps ,note ,_) (romacs-agent-log-step-list-shown block)))
        (romacs-agent-log-steps--rewrite block (list steps note nil)))))
  (romacs-agent-log-steps-forget))

(defun romacs-agent-log-steps-turn (event)
  "End the step lists of the turn before when EVENT ends it, or begins
another: a turn cut short may have told no end."
  (when (and romacs-agent-log-steps--blocks
             (pcase (plist-get event :type)
               ((or 'done 'exit 'run) t)
               ('input (not (plist-get event :steer)))))
    (romacs-agent-log-steps-end)))

(provide 'romacs-agent-log-steps)
;;; romacs-agent-log-steps.el ends here
