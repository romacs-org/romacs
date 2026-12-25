;;; romacs-primary.el --- The primary selection  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; What was last selected, in any program, a middle click pastes.  Romacs
;; offers its own once the selecting ends: `romacs-primary-delay' after the
;; region last moved, or as it is deactivated, whichever comes first, and
;; once only, so another program's later selection is not taken back.
;;
;; A paste waits for the program that owns the text and holds nothing up:
;; it marks its place, asks, and inserts when the answer comes.  What is
;; typed meanwhile stays after it.  An owner that does not answer within a
;; second, or a place that is gone by then, gets nothing pasted, and says so.

;;; Code:

(require 'simple)

(declare-function romacs-pgtk-primary "romacs-pgtk" ())

(defconst romacs-primary-delay 0.1
  "Seconds of idleness that end a selecting.")

(defconst romacs-primary-limit (* 16 1024 1024)
  "The largest region offered, in characters: offering copies it.")

(defvar romacs-primary--timer nil
  "The idle timer that offers the region, while one may be active.")

(defvar romacs-primary--offered nil
  "What was offered since there last was no region for a while, or nil.
\(TEXT BUFFER START END TICK), TICK being the buffer's when it was.")

(defvar romacs-primary--size nil
  "How many characters the region held when the command that runs began.")

(defun romacs-primary--region ()
  "The region that may be offered, as (BUFFER START END TICK), or nil."
  (when (and (region-active-p)
             (if (eq select-active-regions 'only) (eq (car-safe transient-mark-mode) 'only) select-active-regions)
             (<= 1 (- (region-end) (region-beginning)) romacs-primary-limit))
    (list (current-buffer) (region-beginning) (region-end) (buffer-chars-modified-tick))))

(defun romacs-primary-offer (&optional before)
  "Offer the region to other programs, unless what it holds was offered.
BEFORE is what `saved-region-selection' held, if a change saved it.  It is
the region only if the command had not moved point before its first change."
  (when-let* ((region (if before (eql (length before) romacs-primary--size) (romacs-primary--region)))
              ((not (equal region (cdr romacs-primary--offered))))
              (text (or before (funcall region-extract-function nil)))
              ((<= 1 (length text) romacs-primary-limit))
              ((not (equal text (car romacs-primary--offered)))))
    (setq romacs-primary--offered (cons text (unless before region)))
    (gui-set-selection 'PRIMARY text)
    (run-hook-with-args 'post-select-region-hook text)))

(defun romacs-primary--idle ()
  "Offer the selected window's region; without one, stop looking.
The next region is then offered whatever it holds."
  (with-current-buffer (window-buffer)
    (cond (track-mouse nil)             ; still dragging
          ((region-active-p) (romacs-primary-offer))
          (t (cancel-timer romacs-primary--timer)
             (setq romacs-primary--timer nil romacs-primary--offered nil)))))

(defun romacs-primary--command ()
  "A command begins: what was saved before is not its region."
  (setq saved-region-selection nil
        romacs-primary--size (and mark-active (mark t) (abs (- (point) (mark t))))))

(defun romacs-primary--watch ()
  "Look for the end of the selecting that began."
  (add-hook 'pre-command-hook #'romacs-primary--command)
  (unless (or romacs-primary--timer (not (display-selections-p)))
    (setq romacs-primary--timer (run-with-idle-timer romacs-primary-delay t #'romacs-primary--idle))))

(defun romacs-primary--ended ()
  "The region is active no more, or not until its command sets it again, as
`mouse-set-region' does: what was offered of it still was."
  (remove-hook 'pre-command-hook #'romacs-primary--command))

(add-hook 'activate-mark-hook #'romacs-primary--watch)
(add-hook 'deactivate-mark-hook #'romacs-primary--ended)

(defun romacs-primary-ask (use)
  "Call USE with the primary selection's text once its owner gives it.
Return at once.  With no text, or an error in USE, say so."
  (run-at-time 0 nil #'romacs-primary--deliver use))

(defun romacs-primary--deliver (use)
  "Wait for the primary selection's text and call USE with it.
Wait in a buffer of its own: a buffer some turn waits in cannot be killed."
  (condition-case error
      (let ((text (with-temp-buffer (romacs-pgtk-primary))))
        (if (member text '(nil "")) (message "Nothing pasted: nothing is selected")
          (funcall use text)))
    ((error quit) (message "Nothing pasted: %s" (error-message-string error)))))

(defun romacs-primary-yank ()
  "Paste the primary selection at point once its owner gives it.
The mark is then set before it.  Point moves past it if it is still there."
  (barf-if-buffer-read-only)
  (let ((place (point-marker)))
    (romacs-primary-ask (lambda (text) (romacs-primary--insert place text)))))

(defun romacs-primary--insert (place text)
  "Insert TEXT at PLACE, a marker."
  (unless (buffer-live-p (marker-buffer place)) (user-error "Its buffer is gone"))
  (with-current-buffer (marker-buffer place)
    (let ((there (= (point) place))
          (windows (seq-filter (lambda (window) (= (window-point window) place)) (get-buffer-window-list nil nil t))))
      (undo-boundary)
      (save-excursion
        (goto-char place)
        (push-mark nil t)
        (insert-for-yank text)
        (setq place (point)))
      (undo-boundary)
      (when there (goto-char place))
      (dolist (window windows) (set-window-point window place)))))

(provide 'romacs-primary)

;;; romacs-primary.el ends here
