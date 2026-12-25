;;; jit-lock-catch-up.el --- Show far text plain until its syntax is known  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is part of Romacs.

;;; Commentary:

;; What a text's colours are depends on all the text before it, and a mode may
;; take seconds a megabyte to read that.  Redisplay does not wait: it gives
;; that `jit-lock-budget' a frame.  Text it is late for keeps the faces it has,
;; marked `defer', while a timer reads on, a budget a round with keys served
;; between.  When the text a window shows is reached, redisplay fontifies it.

;;; Code:

(require 'syntax-propertize)

(defvar jit-lock-budget 0.004
  "Seconds of a frame that redisplay may read text before that shown.
Half a frame of 120 a second, the rest left for its layout.  If nil,
redisplay reads all of it at once.  Nearer text than one slice of
`syntax-propertize-slice-size' is always read, so a small file never shows
plain first.")

(defvar-local jit-lock--catch-up-timer nil
  "The timer that reads on to the text windows show, or nil if none waits.")

(defun jit-lock--deadline (end)
  "When to give up reading the text before END, or nil for never.
While the timer reads on, that is at once."
  (and jit-lock-budget (not noninteractive)
       (> (- end syntax-propertize--done) syntax-propertize-slice-size)
       (if jit-lock--catch-up-timer 0 (+ (float-time) jit-lock-budget))))

(defmacro jit-lock--in-time (end late &rest body)
  "Return BODY's value, or LATE's if reading the text before END takes long."
  (declare (indent 2) (debug t))
  (let ((value (make-symbol "value")))
    `(let (,value)
       (if (catch 'syntax-propertize-late
             (let ((syntax-propertize-deadline (jit-lock--deadline ,end)))
               (setq ,value (progn ,@body)))
             nil)
           ,late
         ,value))))

(defun jit-lock--defer (start end)
  "Leave START to END as it is until the text before it is read."
  (with-silent-modifications
    (put-text-property start end 'fontified 'defer))
  (jit-lock--catch-up-later))

(defun jit-lock--catch-up-later ()
  "Read on once keys had their turn, unless a timer waits for that already."
  (unless jit-lock--catch-up-timer
    (setq jit-lock--catch-up-timer
          (run-with-timer 0 nil #'jit-lock--catch-up (current-buffer)))))

(defun jit-lock--catch-up (buffer)
  "Read BUFFER's text for one budget, up to what windows show of it `defer'.
Then let redisplay fontify that, or wait for the next round."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq jit-lock--catch-up-timer nil)
      (let ((end (jit-lock--deferred-end)))
        (if (and end jit-lock-budget (jit-lock--read-on end))
            (jit-lock--catch-up-later)
          (jit-lock--undefer))))))

(defun jit-lock--read-on (end)
  "Read the text before END for one budget; return non-nil if some is left."
  (prog1 (catch 'syntax-propertize-late
           (let ((syntax-propertize-deadline (+ (float-time) jit-lock-budget)))
             (syntax-propertize end))
           nil)
    (jit-lock--carry-state)))

(defun jit-lock--carry-state ()
  "Take the parse state along to where the text is read.
Otherwise the last round would parse it all."
  (save-excursion (syntax-ppss (min syntax-propertize--done (point-max)))))

(defun jit-lock--deferred-end ()
  "The last window end over text marked `defer', or nil if no window shows any."
  (let (last)
    (dolist (window (get-buffer-window-list nil nil 'visible) last)
      (let ((end (min (window-end window) (point-max))))
        (when (text-property-any (min (window-start window) end) end 'fontified 'defer)
          (setq last (max end (or last 0))))))))

(defun jit-lock--undefer ()
  "Let redisplay fontify the text marked `defer'."
  (with-silent-modifications
    (let ((pos (point-min)) end)
      (while (setq pos (text-property-any pos (point-max) 'fontified 'defer))
        (setq end (next-single-property-change pos 'fontified nil (point-max)))
        (put-text-property pos end 'fontified nil)
        (setq pos end)))))

(provide 'jit-lock-catch-up)

;;; jit-lock-catch-up.el ends here
