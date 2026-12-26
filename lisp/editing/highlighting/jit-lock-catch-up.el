;;; jit-lock-catch-up.el --- Show far text plain until its syntax is known  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is part of Romacs.

;;; Commentary:

;; What a text's colours are depends on all the text before it, and a mode may
;; take seconds a megabyte to read that.  Redisplay does not wait: it gives
;; that a budget, `jit-lock-jump-budget' once and then none.  Text it is late
;; for keeps the faces it has, marked `defer', while a timer reads on, a
;; `jit-lock-budget' a round with keys served between.  When the text a window
;; shows is reached, redisplay fontifies it.
;;
;; `jit-lock--waiting' is all there is to know of that wait.  A buffer enters it
;; with the first text marked, not before, along with the range that is.  One
;; timer serves all that wait, and each round takes its buffer out and either
;; puts it back or removes the marks of its range.

;;; Code:

(require 'syntax-propertize)

(defvar jit-lock-mode)
(defvar font-lock-dont-widen)

(defvar jit-lock-budget 0.004
  "Seconds that reading text before that shown may take, a round or a question.
A round is one of the timer that reads on after redisplay gave up; Show Paren
and the antiblink hook ask within a key.  Half a frame of 120 a second: the
rest is left for keys and layout, so typing goes on meanwhile.  If nil,
everyone reads all of it at once.  Nearer text than one slice of
`syntax-propertize-slice-size' is always read, so a small file never shows
plain first.")

(defvar jit-lock-jump-budget 0.03
  "Seconds redisplay may read text before that shown, once after a jump.
All text and windows of that frame share it.  Enough for a jump within a file
of 1 MB in a mode that reads fast, on a busy machine: that shows its colours at
once, not a frame later.  More would hold every jump into cold text a mode
reads slowly, which shows plain first anyway.")

(defvar jit-lock--waiting nil
  "What has text marked `defer', the next to be read on first.
Each is (BUFFER START . END), markers around all the text marked.")

(defvar jit-lock--catch-up-timer nil
  "The timer that reads on in the first of `jit-lock--waiting', if any.")

(defvar jit-lock--frame-deadline nil
  "When redisplay gives up reading in this frame, or nil if it has read none.
The timer clears it, set along with it.")

(defun jit-lock--waiting-p ()
  "This buffer's element of `jit-lock--waiting', if the timer reads on here."
  (assq (current-buffer) jit-lock--waiting))

(defun jit-lock--unread (end)
  "How much text before END is still to be read, 0 if reading it is free."
  (if (and jit-lock-budget (not noninteractive)
           (not (memq syntax-propertize-function '(nil ignore))))
      (max 0 (- end syntax-propertize--done))
    0))

(defun jit-lock--far-p (end)
  "Whether reading the text before END may take longer than a slice does."
  (> (jit-lock--unread end) syntax-propertize-slice-size))

(defun jit-lock--parsing-p (end)
  "Whether reading the text before END may wait for its first tree.
A mode can ask the tree for its syntax, however near END is."
  (and (> (jit-lock--unread end) 0) (romacs--treesit-first-parse-p)))

(defun jit-lock--deadline (end)
  "When to give up reading the text before END, or nil for never.
That is at once while the timer reads on or the text's first parse runs."
  (cond ((jit-lock--parsing-p end) 0)
        ((jit-lock--far-p end)
         (if (jit-lock--waiting-p) 0 (+ (float-time) jit-lock-budget)))))

(defun jit-lock--redisplay-deadline (end)
  "When redisplay gives up reading the text before END, or nil for never."
  (and (jit-lock--far-p end)
       (cond (jit-lock--frame-deadline)
             ((jit-lock--waiting-p) 0)
             (t (jit-lock--catch-up-arm)
                (setq jit-lock--frame-deadline (+ (float-time) jit-lock-jump-budget))))))

(defmacro jit-lock--in-time (deadline late &rest body)
  "Return BODY's value, or LATE's if reading text is not done by DEADLINE.
That is for this buffer's text.  A hidden one that BODY fills and fontifies, as
Org does for source blocks, starts anew each time: cut short, it never ends."
  (declare (indent 2) (debug t))
  (let ((value (make-symbol "value")))
    `(let (,value)
       (make-local-variable 'syntax-propertize-deadline) ; So the `let' is local.
       (if (catch 'syntax-propertize-late
             (let ((syntax-propertize-deadline ,deadline))
               (setq ,value (progn ,@body)))
             nil)
           ,late
         ,value))))

(defun jit-lock--defer (start end)
  "Leave START to END as it is until the text before it is read."
  (pcase (jit-lock--waiting-p)
    (`(,_ ,from . ,to)
     (when (< start from) (set-marker from start))
     (when (> end to) (set-marker to end)))
    (_ (jit-lock--wait `(,(current-buffer) ,(copy-marker start) . ,(copy-marker end)))))
  (with-silent-modifications
    (put-text-property start end 'fontified 'defer)))

(defun jit-lock--wait (wait)
  "Have the timer read on for WAIT, behind the others in `jit-lock--waiting'."
  (setq jit-lock--waiting (append jit-lock--waiting (list wait)))
  (jit-lock--catch-up-arm))

(defun jit-lock--catch-up-arm ()
  "Set the timer for the next round, unless it is set."
  (unless jit-lock--catch-up-timer
    (setq jit-lock--catch-up-timer (run-with-timer 0 nil #'jit-lock--catch-up))))

(defun jit-lock--catch-up ()
  "Do one round in the first of the buffers waiting, and see to the next."
  (setq jit-lock--catch-up-timer nil jit-lock--frame-deadline nil)
  (let ((wait (pop jit-lock--waiting)))
    (unwind-protect
        (when (buffer-live-p (car wait))
          (with-current-buffer (car wait) (jit-lock--catch-up-round wait)))
      (when jit-lock--waiting (jit-lock--catch-up-arm)))))

(defun jit-lock--catch-up-round (wait)
  "Read this buffer for one budget, up to what windows show of it `defer'.
Then put WAIT back for the next round, or else let redisplay fontify its
text: when it is read, when nobody shows it or Jit Lock is off, and when
reading fails."
  (let ((left nil))
    (unwind-protect
        (condition-case quit
            (setq left (jit-lock--read-on))
          (quit (setq left t) (signal (car quit) (cdr quit))))
      (if left (jit-lock--wait wait) (jit-lock--undefer (cdr wait))))))

(defun jit-lock--read-on ()
  "Read for one budget; return non-nil if text marked `defer' is still ahead.
As Font Lock does, read what is before a narrowing too."
  (save-restriction
    (unless font-lock-dont-widen (widen))
    (when-let* ((end (and jit-lock-mode jit-lock-budget (jit-lock--deferred-end)))
                (deadline (+ (float-time) jit-lock-budget)))
      ;; One slice whatever the time, so that no round leaves things as they were.
      (syntax-propertize (min end (+ (max syntax-propertize--done (point-min))
                                     syntax-propertize-chunk-size)))
      (prog1 (jit-lock--in-time deadline t
               (syntax-propertize end)
               nil)
        (jit-lock--carry-state)))))

(defun jit-lock--carry-state ()
  "Take the parse state along to where the text is read.
Otherwise the last round would parse it all."
  (when (>= syntax-propertize--done (point-min))
    (save-excursion (syntax-ppss (min syntax-propertize--done (point-max))))))

(defun jit-lock--deferred-end ()
  "The last window end over text marked `defer', or nil if no window shows any."
  (let (last)
    (dolist (window (get-buffer-window-list nil nil 'visible) last)
      (let ((end (min (window-end window) (point-max))))
        (when (text-property-any (min (window-start window) end) end 'fontified 'defer)
          (setq last (max end (or last 0))))))))

(defun jit-lock--undefer (range)
  "Let redisplay fontify the text marked `defer' in RANGE, a pair of markers.
That may be outside a narrowing."
  (save-restriction
    (widen)
    (with-silent-modifications
      (let ((pos (car range)) (last (cdr range)) end)
        (while (setq pos (text-property-any pos last 'fontified 'defer))
          (setq end (next-single-property-change pos 'fontified nil last))
          (put-text-property pos end 'fontified nil)
          (setq pos end)))
      (set-marker (car range) nil)
      (set-marker (cdr range) nil))))

(provide 'jit-lock-catch-up)

;;; jit-lock-catch-up.el ends here
