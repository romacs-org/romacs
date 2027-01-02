;;; romacs-fit.el --- Text fitted to its windows, again as they change  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Whole-buffer fitting: a buffer whose rows are cut to its narrowest window
;; asks `romacs-fit-columns' as it draws a part of them, draws all of them in
;; `romacs-fit-draw', and asks `romacs-fit-watch' to have them fitted again
;; once its windows give it other columns.  At the same width nothing runs.
;;
;; Incremental piece fitting: a buffer whose pieces each carry a text property
;; holding a fitter `(FN POS WIDTH) -> NEW-END' registers with
;; `romacs-fit-watch-pieces'.  At a new width what visible windows show is
;; fitted first, anything they scroll to before redisplay, and the rest in
;; short idle slices.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'romacs-list)

(declare-function romacs--claim-text "crates/romacs-vm/src/prims/turn_claims.rs" ())

(defvar-local romacs-fit--function nil "What fits the buffer's text to its windows again.")
(defvar-local romacs-fit--drawn nil "The columns the buffer's text was last fitted to, nil before it was
drawn, or `unfinished' where that stopped midway.")

(defun romacs-fit-columns ()
  "The columns the current buffer's rows have now: its narrowest window's,
or, while none shows it, those they were last fitted to, if they were."
  ;; Measuring a window selects it, which moves the buffer's point to its:
  ;; a draw under way goes on where it was.
  (save-excursion
    (if (and (integerp romacs-fit--drawn) (null (romacs-list-windows (current-buffer)))) romacs-fit--drawn
      (romacs-list-columns (current-buffer)))))

(defun romacs-fit-draw (function)
  "Call FUNCTION with the columns the buffer's text is to fit in.
Only once it returns are they what the text fits: one that a quit or an
error stops is called for again."
  (let ((columns (romacs-fit-columns)))
    (setq romacs-fit--drawn 'unfinished)
    (prog1 (funcall function columns) (setq romacs-fit--drawn columns))))

(defun romacs-fit--due-p ()
  "Whether a window shows the buffer's text in other columns than it fits."
  (and romacs-fit--function romacs-fit--drawn (not (eql romacs-fit--drawn (romacs-fit-columns)))))

(defun romacs-fit--again ()
  "Fit the buffer's text again if a window shows it in other columns: all of
it, what a narrowing leaves out too.  A command waiting in the buffer goes on
first: it leaves point where it wants it, and may leave nothing to fit."
  (when (and (romacs-fit--due-p) (progn (romacs--claim-text) (romacs-fit--due-p)))
    (save-restriction
      (widen)
      (romacs-fit-draw romacs-fit--function))))

(defun romacs-fit--sized (window)
  "Fit the buffer's text again if WINDOW, whose size or buffer changed, shows it."
  (when (eq (window-buffer window) (current-buffer)) (romacs-fit--again)))

(defun romacs-fit-watch (function)
  "Call FUNCTION in the current buffer, with the columns, once its windows
give it others than `romacs-fit-draw' last drew its text for; with nil, no more."
  (setq romacs-fit--function function romacs-fit--drawn nil)
  (pcase-dolist (`(,hook . ,run) '((window-size-change-functions . romacs-fit--sized)
                                   (window-buffer-change-functions . romacs-fit--sized)
                                   (romacs-window-left-hook . romacs-fit--again)
                                   (text-scale-mode-hook . romacs-fit--again)))
    (if function (add-hook hook run nil t) (remove-hook hook run t))))

;;;; Incremental visible-first piece fitting

(defvar-local romacs-fit--pieces-spec nil
  "Plist `(:property PROP :width FN :end FN :after FN)' for piece refitting.")
(defvar-local romacs-fit--pieces-target nil
  "The last width requested for piece fitting in this buffer.")
(defvar-local romacs-fit--pieces-next nil
  "Marker where the idle piece-refit pass resumes, or nil when finished.")
(defvar-local romacs-fit--pieces-timer nil
  "Idle timer for the next piece-refit slice.")
(defvar-local romacs-fit--pieces-pass 0
  "Generation counter incremented on piece-refit start or cancel.")

(defun romacs-fit-pieces-target ()
  "The last width requested for piece fitting in the current buffer, or nil."
  romacs-fit--pieces-target)

(defun romacs-fit-pieces-to (width)
  "Record the current buffer as fitted to WIDTH columns."
  (setq romacs-fit--pieces-target width))

(defun romacs-fit--pieces-end ()
  "Upper bound for piece refitting in the current buffer, or nil if unready."
  (if-let* ((end-fn (plist-get romacs-fit--pieces-spec :end)))
      (funcall end-fn)
    (point-max)))

(defun romacs-fit--pieces-width ()
  "Target width for piece refitting in the current buffer."
  (funcall (or (plist-get romacs-fit--pieces-spec :width) #'romacs-fit-columns)))

(defun romacs-fit--merge-spans (a b)
  "Order spans A and B for refitting: one merged span when they overlap,
else later-first so replacing the later one keeps the earlier's positions."
  (if (and (<= (car a) (cdr b)) (<= (car b) (cdr a)))
      (list (cons (min (car a) (car b)) (max (cdr a) (cdr b))))
    (if (< (car a) (car b)) (list b a) (list a b))))

(defun romacs-fit--piece-one (property from to width)
  "Fit the first piece with PROPERTY in FROM..TO to WIDTH; return its new end."
  (when-let* (((< from to)) (at (text-property-not-all from to property nil)))
    (funcall (get-text-property at property) at width)))

(defun romacs-fit-pieces-range (from to width &optional property)
  "Fit every piece in FROM..TO to WIDTH, following its moving end.
PROPERTY defaults to the buffer's configured piece property."
  (when-let* ((limit (romacs-fit--pieces-end)))
    (let ((prop (or property (plist-get romacs-fit--pieces-spec :property) 'romacs-fit))
          (at from)
          (end (copy-marker (min to limit) t)))
      (unwind-protect
          (while (setq at (romacs-fit--piece-one prop at end width)))
        (set-marker end nil)))))

(defun romacs-fit--pieces-span (from above below)
  "The logical lines from ABOVE before FROM through BELOW after it."
  (save-excursion
    (goto-char from)
    (forward-line (- above))
    (cons (point) (progn (goto-char from) (forward-line below) (point)))))

(defun romacs-fit--pieces-shown (window width)
  "Fit the lines WINDOW could show at WIDTH, also around its point."
  (save-restriction
    (widen)
    (let* ((height (window-body-height window))
           (start (romacs-fit--pieces-span (window-start window) height (* 2 height)))
           (point (romacs-fit--pieces-span (window-point window) height height)))
      (dolist (span (romacs-fit--merge-spans start point))
        (romacs-fit-pieces-range (car span) (cdr span) width)))))

(defun romacs-fit--pieces-before-redisplay (window)
  "Fit what WINDOW reaches while the pass at the current width is pending."
  ;; A start moved beyond the span or a deferred frame can draw an old width until redisplay or idle.
  (when (and romacs-fit--pieces-next
             (eql romacs-fit--pieces-target (romacs-fit--pieces-width)))
    (romacs-fit--pieces-shown window romacs-fit--pieces-target)))

(defun romacs-fit-pieces-cancel ()
  "Stop this buffer's pending piece-refit pass and remove its redisplay hook."
  (setq romacs-fit--pieces-pass (1+ romacs-fit--pieces-pass))
  (when romacs-fit--pieces-timer (cancel-timer romacs-fit--pieces-timer))
  (when romacs-fit--pieces-next (set-marker romacs-fit--pieces-next nil))
  (setq romacs-fit--pieces-timer nil romacs-fit--pieces-next nil)
  (remove-hook 'pre-redisplay-functions #'romacs-fit--pieces-before-redisplay t))

(defun romacs-fit--pieces-schedule ()
  "Schedule the next idle slice for piece refitting in the current buffer."
  (when romacs-fit--pieces-timer (cancel-timer romacs-fit--pieces-timer))
  (setq romacs-fit--pieces-timer
        (run-with-idle-timer (time-add (or (current-idle-time) 0) 0.01) nil
                             #'romacs-fit--pieces-slice (current-buffer))))

(defun romacs-fit--pieces-active-p (buffer cursor)
  "Non-nil when BUFFER is live and still running the pass for CURSOR."
  (and cursor (buffer-live-p buffer)
       (eq (buffer-local-value 'romacs-fit--pieces-next buffer) cursor)
       (marker-buffer cursor)))

(defun romacs-fit--pieces-step (buffer prop cursor)
  "Fit one piece for CURSOR in BUFFER, guarding against cancel or restart."
  (if-let* ((end (romacs-fit--pieces-end)))
      (let ((next (romacs-fit--piece-one prop cursor end romacs-fit--pieces-target)))
        (when (romacs-fit--pieces-active-p buffer cursor)
          (with-current-buffer buffer
            (if next
                (set-marker cursor next)
              (romacs-fit-pieces-cancel)))))
    (setq romacs-fit--pieces-target nil)
    (romacs-fit-pieces-cancel)))

(defun romacs-fit--pieces-slice (buffer)
  "Fit another short slice of pieces in BUFFER, stopping for pending input."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq romacs-fit--pieces-timer nil)
      (if (not (get-buffer-window buffer 'visible))
          (progn
            (setq romacs-fit--pieces-target nil)
            (romacs-fit-pieces-cancel))
        (let ((cursor romacs-fit--pieces-next)
              (prop (or (plist-get romacs-fit--pieces-spec :property) 'romacs-fit))
              (deadline (+ (float-time) 0.002)))
          (save-restriction
            (widen)
            (if (null (romacs-fit--pieces-end))
                (progn
                  (setq romacs-fit--pieces-target nil)
                  (romacs-fit-pieces-cancel))
              (while (and (romacs-fit--pieces-active-p buffer cursor)
                          (not (input-pending-p)) (< (float-time) deadline))
                (romacs-fit--pieces-step buffer prop cursor))))
          (when (romacs-fit--pieces-active-p buffer cursor)
            (with-current-buffer buffer
              (romacs-fit--pieces-schedule))))))))

(defun romacs-fit--pieces-same-pass-p (buffer spec pass)
  "Non-nil when BUFFER is live and still owns piece-refit SPEC and PASS."
  (and (buffer-live-p buffer)
       (eq (buffer-local-value 'romacs-fit--pieces-spec buffer) spec)
       (eql (buffer-local-value 'romacs-fit--pieces-pass buffer) pass)))

(defun romacs-fit-pieces (&rest _)
  "At a new width fit visible spans of pieces, then schedule an idle pass."
  (when (and romacs-fit--pieces-spec (romacs-fit--pieces-end))
    (let ((width (romacs-fit--pieces-width)))
      (unless (eql width romacs-fit--pieces-target)
        (romacs-fit-pieces-cancel)
        (let ((buffer (current-buffer))
              (spec romacs-fit--pieces-spec)
              (pass (setq romacs-fit--pieces-pass (1+ romacs-fit--pieces-pass))))
          (setq romacs-fit--pieces-target nil)
          (dolist (window (get-buffer-window-list nil nil 'visible))
            (when (romacs-fit--pieces-same-pass-p buffer spec pass)
              (romacs-fit--pieces-shown window width)))
          (when (romacs-fit--pieces-same-pass-p buffer spec pass)
            (with-current-buffer buffer
              (let ((inhibit-quit t))
                (save-restriction
                  (widen)
                  (setq romacs-fit--pieces-next (copy-marker (point-min) t)))
                (add-hook 'pre-redisplay-functions #'romacs-fit--pieces-before-redisplay nil t)
                (romacs-fit--pieces-schedule)
                (setq romacs-fit--pieces-target width))
              (when-let* ((after (plist-get romacs-fit--pieces-spec :after)))
                (funcall after)))))))))

(defun romacs-fit--pieces-zoom ()
  "Refit pieces after font scaling; run `:after' even if columns stayed equal."
  (let ((before romacs-fit--pieces-target))
    (romacs-fit-pieces)
    ;; At the same column count only rows with pixel insets need fitting.
    (when (and (eql before romacs-fit--pieces-target)
               (romacs-fit--pieces-end))
      (when-let* ((after (plist-get romacs-fit--pieces-spec :after)))
        (funcall after)))))

(defun romacs-fit-pieces-again ()
  "Fit all pieces in the current buffer anew, whatever its width was."
  (when romacs-fit--pieces-spec
    (save-restriction
      (widen)
      (when-let* ((end (romacs-fit--pieces-end)))
        (romacs-fit-pieces-cancel)
        (setq romacs-fit--pieces-target nil)
        (if (get-buffer-window-list nil nil 'visible)
            (romacs-fit-pieces)
          (romacs-fit-pieces-range (point-min) end (romacs-fit--pieces-width)))))))

(cl-defun romacs-fit-watch-pieces (property &key width end after)
  "Keep pieces in the current buffer fitted to its windows' width.
PROPERTY is the text property holding each piece's fitter
`(FN POS WIDTH) -> NEW-END'; nil stops watching.  WIDTH (default
`romacs-fit-columns') returns the target column width.  END (default
`point-max') returns the upper bound, or nil when not ready.  AFTER, if
non-nil, runs after a width change or font-scale change."
  (romacs-fit-pieces-cancel)
  (setq romacs-fit--pieces-target nil
        romacs-fit--pieces-spec
        (and property (list :property property
                            :width (or width #'romacs-fit-columns)
                            :end end :after after)))
  (pcase-dolist (`(,hook . ,run)
                 '((text-scale-mode-hook . romacs-fit--pieces-zoom)
                   (window-size-change-functions . romacs-fit-pieces)
                   ;; A narrower pane can leave the buffer without resizing any pane still in it.
                   (window-configuration-change-hook . romacs-fit-pieces)
                   (kill-buffer-hook . romacs-fit-pieces-cancel)
                   (change-major-mode-hook . romacs-fit-pieces-cancel)))
    (if property (add-hook hook run nil t) (remove-hook hook run t))))

(provide 'romacs-fit)
;;; romacs-fit.el ends here
