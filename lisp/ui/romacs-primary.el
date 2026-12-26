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
(declare-function romacs--claim-text "crates/romacs-vm/src/prims/turn_claims.rs" ())

(defconst romacs-primary-delay 0.1
  "Seconds of idleness that end a selecting.")

(defconst romacs-primary-limit 4000000
  "The largest region offered, in characters.
X11 hands a selection over in one request of at most 16 MB, and a
character takes up to four bytes.")

(defvar romacs-primary--timer nil
  "The idle timer that offers the region, while one may be active.")

(defvar romacs-primary--offered nil
  "What was offered of each region still active: a list of (BUFFER TEXT REGION).
REGION is (START END TICK), TICK being the buffer's when it was offered.")

(defvar romacs-primary--size nil
  "How many characters the region held when the command that runs began.")

(defun romacs-primary--region ()
  "The region that may be offered, as (START END TICK), or nil."
  (when (and (region-active-p)
             (if (eq select-active-regions 'only) (eq (car-safe transient-mark-mode) 'only) select-active-regions)
             (<= 1 (- (region-end) (region-beginning)) romacs-primary-limit))
    (list (region-beginning) (region-end) (buffer-chars-modified-tick))))

(defun romacs-primary--due ()
  "The region that is still to be offered, as (START END TICK), or nil."
  (when-let* ((region (romacs-primary--region))
              ((not (equal region (nth 2 (assq (current-buffer) romacs-primary--offered))))))
    region))

(defun romacs-primary-offer (&optional before)
  "Offer the region to other programs, unless what it holds was offered.
BEFORE is what `saved-region-selection' held, if a change saved it.  It is
the region only if the command had not moved point before its first change."
  (when-let* ((region (if before (and (stringp before) (eql (length before) romacs-primary--size)) (romacs-primary--due)))
              (text (or before (funcall region-extract-function nil)))
              ((<= 1 (length text) romacs-primary-limit))
              (last (or (nth 1 (assq (current-buffer) romacs-primary--offered)) t)))
    (setf (alist-get (current-buffer) romacs-primary--offered) (list text (unless before region)))
    (unless (equal text last)
      (gui-set-selection 'PRIMARY text)
      (run-hook-with-args 'post-select-region-hook text))))

(defun romacs-primary--forget ()
  "Forget what was offered of the regions that are no more.
The next region there is then offered whatever it holds."
  (setq romacs-primary--offered
        (seq-filter (lambda (offered) (and (buffer-live-p (car offered)) (buffer-local-value 'mark-active (car offered))))
                    romacs-primary--offered)))

(defun romacs-primary--idle ()
  "Offer the selected window's region; without one, stop looking."
  (with-current-buffer (window-buffer)
    (cond (track-mouse nil)             ; still dragging
          ((region-active-p) (romacs-primary-offer) (romacs-primary--spare))
          (t (cancel-timer romacs-primary--timer)
             (setq romacs-primary--timer nil)
             (romacs-primary--forget)))))

(defun romacs-primary--spare ()
  "Have the next change save the region only if it is still to be offered.
A change copies it while `saved-region-selection' is nil."
  (setq saved-region-selection (not (romacs-primary--due))))

(defun romacs-primary--command ()
  "A command begins: what was saved before is not its region."
  (romacs-primary--spare)
  (setq romacs-primary--size (and mark-active (mark t) (abs (- (point) (mark t))))))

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

(defvar romacs-primary--asked nil
  "What waits for the primary selection's text: `romacs-primary-ask''s USEs.")

(defun romacs-primary-ask (use)
  "Call USE with the primary selection's text once its owner gives it.
Return at once.  With no text, or an error in USE, say so.  A \`C-g' typed
meanwhile drops it."
  (push use romacs-primary--asked)
  (add-hook 'pre-command-hook #'romacs-primary--drop)
  (run-at-time 0 nil #'romacs-primary--deliver use))

(defun romacs-primary--drop ()
  "Drop what waits for the primary selection's text if the command is a quit."
  (when (eq last-input-event ?\C-g) (setq romacs-primary--asked nil))
  (unless romacs-primary--asked (remove-hook 'pre-command-hook #'romacs-primary--drop)))

(defun romacs-primary--deliver (use)
  "Wait for the primary selection's text and call USE with it.
Wait in a buffer of its own: a buffer some turn waits in cannot be killed."
  (condition-case error
      (let ((text (with-temp-buffer (romacs-pgtk-primary))))
        (cond ((not (memq use romacs-primary--asked)))
              ((member text '(nil "")) (message "Nothing pasted: nothing is selected"))
              (t (funcall use text))))
    ((error quit) (message "Nothing pasted: %s" (error-message-string error))))
  (setq romacs-primary--asked (delq use romacs-primary--asked)))

(defun romacs-primary-yank ()
  "Paste the primary selection at point once its owner gives it.
If point is still there, it moves past it and the mark is set before it."
  (barf-if-buffer-read-only)
  (let ((place (point-marker)))
    (romacs-primary-ask (lambda (text) (romacs-primary--insert place text)))))

(defun romacs-primary--insert (place text)
  "Insert TEXT at PLACE, a marker."
  (unless (buffer-live-p (marker-buffer place)) (user-error "Its buffer is gone"))
  (with-current-buffer (marker-buffer place)
    (romacs--claim-text)                ; a `yank' may be waiting in it for its text
    (unless (<= (point-min) place (point-max)) (user-error "Its place is outside the narrowing"))
    (setq last-command nil)             ; what \[yank-pop] would replace is no more the last
    (let ((there (= (point) place))
          (windows (seq-filter (lambda (window) (= (window-point window) place)) (get-buffer-window-list nil nil t))))
      (undo-boundary)
      (save-excursion
        (goto-char place)
        (when there (push-mark nil t))
        (insert-for-yank text)
        (setq place (point)))
      (undo-boundary)
      (when there (goto-char place))
      (dolist (window windows) (set-window-point window place)))))

(provide 'romacs-primary)

;;; romacs-primary.el ends here
