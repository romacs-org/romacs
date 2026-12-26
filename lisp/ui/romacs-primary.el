;;; romacs-primary.el --- The primary selection  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; What was last selected, in any program, a middle click pastes.  Romacs
;; offers its own once the selecting ends: `romacs-primary-delay' after the
;; region last moved, or as it is deactivated, whichever comes first, and
;; once only, so another program's later selection is not taken back.  A
;; change copies nothing: a region selected and changed within the delay is
;; not offered.  `mouse-set-region' ends the region and sets it again, so a
;; drag may offer its text twice, 0.1 s apart, which is harmless.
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

(defvar-local romacs-primary--tick nil
  "The buffer's change count as its active region was last looked at, or nil.")

(defvar-local romacs-primary--offered nil
  "What was offered of the active region, or nil.
It is ((START END TICK RECTANGLE) . TEXT).")

(defun romacs-primary-offer ()
  "Offer the region to other programs, unless what it holds was offered."
  (when (and (region-active-p)
             (if (eq select-active-regions 'only) (eq (car-safe transient-mark-mode) 'only) select-active-regions)
             (<= 1 (- (region-end) (region-beginning)) romacs-primary-limit))
    (let ((region (list (region-beginning) (region-end) (buffer-chars-modified-tick)
                        (bound-and-true-p rectangle-mark-mode))))
      (unless (equal region (car romacs-primary--offered))
        (let ((text (funcall region-extract-function nil)) (last (cdr romacs-primary--offered)))
          (setq romacs-primary--offered (cons region text))
          (unless (or (equal text last) (not (<= 1 (length text) romacs-primary-limit)))
            (gui-set-selection 'PRIMARY text)
            (with-demoted-errors "Error in post-select-region-hook: %S"
              (run-hook-with-args 'post-select-region-hook text))))))))

(defun romacs-primary-offer-last ()
  "Offer the region as it ends, unless its buffer changed since it was looked at."
  (when (eql romacs-primary--tick (buffer-chars-modified-tick)) (romacs-primary-offer)))

(defun romacs-primary--idle ()
  "Offer the selected window's region; without one, stop looking."
  (with-current-buffer (window-buffer)
    (cond (track-mouse nil)             ; still dragging
          ((region-active-p)
           (setq romacs-primary--tick (buffer-chars-modified-tick))
           (romacs-primary-offer))
          ;; A prompt may go back to a buffer whose region is still active.
          ((and romacs-primary--timer (not (active-minibuffer-window)))
           (cancel-timer romacs-primary--timer)
           (setq romacs-primary--timer nil)))))

(defun romacs-primary--watch ()
  "Look for the end of the selecting that began.
Coming back to a buffer whose region is still active gets here too."
  (unless romacs-primary--tick (setq romacs-primary--tick (buffer-chars-modified-tick)))
  (unless (or romacs-primary--timer (not (display-selections-p)))
    (setq romacs-primary--timer (run-with-idle-timer romacs-primary-delay t #'romacs-primary--idle))))

(defun romacs-primary--ended ()
  "The region is active no more: the next one is offered whatever it holds."
  (setq romacs-primary--tick nil romacs-primary--offered nil))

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
        (if (member text '(nil ""))
            (message "Nothing pasted: nothing is selected")
          (funcall use text)))
    ((error quit) (message "Nothing pasted: %s" (error-message-string error)))))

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
    (let ((there (= (point) place))
          (windows (seq-filter (lambda (window) (= (window-point window) place)) (get-buffer-window-list nil nil t))))
      (undo-boundary)
      (save-excursion
        (goto-char place)
        (when there (push-mark nil t))
        (insert-for-yank text)
        (setq last-command nil)         ; what \[yank-pop] would replace is no more the last
        (setq place (point)))
      (undo-boundary)
      (when there (goto-char place))
      (dolist (window windows) (set-window-point window place)))))

(provide 'romacs-primary)

;;; romacs-primary.el ends here
