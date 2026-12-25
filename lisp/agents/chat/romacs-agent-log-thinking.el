;;; romacs-agent-log-thinking.el --- Thoughts in a chat, seen as their first line  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; All of a thought is in the text.  Its tail, what is past its first lines
;; or past the columns there are, is hidden behind an ellipsis: a new width
;; only moves where the tail starts (romacs-agent-log-fit.el), and RET or a
;; change of the chat's display shows it.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'disp-table)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-fit)

(defconst romacs-agent-log--display-table
  (let ((table (make-display-table)))
    (set-display-table-slot table 'selective-display [?…])
    table)
  "How a chat shows characters: hidden text as one, in the face around it.")

(defconst romacs-agent-log--thinking-preview-invis '(romacs-agent-log-thinking-all)
  "Invisibility tags on the preview prefix and newline of a reasoning block.")

(defconst romacs-agent-log--thinking-tail-invis
  '(romacs-agent-log-thinking-body romacs-agent-log-thinking-all)
  "Invisibility tags on the folded tail of a reasoning block.")

(defconst romacs-agent-log--thinking-collapsed-invis
  '(romacs-agent-log-thinking-body romacs-agent-log-thinking-all romacs-agent-log-thinking-collapsed)
  "Invisibility tags on a reasoning block explicitly collapsed inline.")

(defun romacs-agent-log--thinking-line-cutoff (text start end max-width)
  "Return the character offset where line START..END of TEXT exceeds MAX-WIDTH,
at the end of a word if it can, or nil when the whole line fits."
  (let ((line (substring text start end)))
    (when (> (string-width line) max-width)
      (let* ((cut (truncate-string-to-width line max-width))
             (len (length cut))
             (word (and (< len (length line))
                        (not (memq (aref line len) '(?\s ?\t)))
                        (string-match "[ \t]+[^ \t]*\\'" cut))))
        (+ start (if (and word (> word 0)) word len))))))

(defun romacs-agent-log--thinking-cutoff (text max-lines max-width)
  "Return the character offset in TEXT where its reasoning summary ends,
or nil when TEXT fits within MAX-LINES lines and MAX-WIDTH columns.
An ellipsis follows it: no space or punctuation comes before that."
  (let ((len (length text)) (pos 0) (lines 0) (limit (max 1 max-lines)) (cutoff nil))
    (while (and (< pos len) (not cutoff))
      (let* ((nl (string-search "\n" text pos))
             (end (or nl len)))
        (setq lines (1+ lines))
        (cond
         ((setq cutoff (romacs-agent-log--thinking-line-cutoff text pos end max-width)))
         ((and nl (>= lines limit))
          (setq cutoff nl))
         (t (setq pos (if nl (1+ nl) len))))))
    (when cutoff
      (let ((words (length (string-trim-right (substring text pos cutoff) "[] \t.,;:!?…–—-]+"))))
        (if (> words 0) (+ pos words) cutoff)))))

(defun romacs-agent-log--thinking-tail-start (start end width)
  "Return the buffer position past the reasoning summary in START..END.
Return nil if all of the reasoning fits WIDTH columns."
  (when-let* (((< start end))
              (cutoff (romacs-agent-log--thinking-cutoff
                       (buffer-substring-no-properties start end)
                       romacs-agent-log-thinking-lines
                       ;; An ellipsis ends what redisplay cuts, and an emoji
                       ;; may be drawn wider than its columns.
                       (max 1 (- width 2)))))
    (+ start cutoff)))

(defun romacs-agent-log--thinking-tail-p (end)
  "Whether the reasoning that ends at END ends in a tail."
  (and (> end (point-min)) (get-text-property (1- end) 'romacs-agent-log-thinking-tail)))

(defun romacs-agent-log--tail-properties (&optional end)
  "What marks a tail, with the RET override of the one that ends at END."
  (list 'romacs-agent-log-thinking-tail t
        'invisible (or (and end (romacs-agent-log--thinking-tail-p end) (get-text-property (1- end) 'invisible))
                       romacs-agent-log--thinking-tail-invis)))

(defconst romacs-agent-log--thinking-shown
  `(romacs-agent-log-thinking t invisible ,romacs-agent-log--thinking-preview-invis
                              romacs-agent-log-fit romacs-agent-log--fit-thought)
  "What marks reasoning that is no tail.")

(defun romacs-agent-log--apply-thinking-display ()
  "Apply `romacs-agent-log--thinking-display' to `buffer-invisibility-spec'."
  (setq romacs-agent-log--thinking-applied t)
  (remove-from-invisibility-spec '(romacs-agent-log-thinking-body . t))
  (remove-from-invisibility-spec 'romacs-agent-log-thinking-all)
  (remove-from-invisibility-spec '(romacs-agent-log-thinking-collapsed . t))
  (when romacs-agent-log--thinking-overrides
    (add-to-invisibility-spec '(romacs-agent-log-thinking-collapsed . t)))
  (pcase (or romacs-agent-log--thinking-display romacs-agent-log-thinking-display)
    ('summary (add-to-invisibility-spec '(romacs-agent-log-thinking-body . t)))
    ('hide (add-to-invisibility-spec 'romacs-agent-log-thinking-all))))

(defun romacs-agent-log--ensure-thinking-display ()
  "Install reasoning invisibility rules once a chat carries or toggles reasoning."
  (unless romacs-agent-log--thinking-applied
    (romacs-agent-log--apply-thinking-display)))

(defun romacs-agent-log--thinking-bounds (pos)
  "Return (BEG . END) of the single reasoning block around POS, or nil."
  (when (get-text-property pos 'romacs-agent-log-thinking)
    (let* ((limit (marker-position romacs-agent-log--end))
           (run-beg (if (and (> pos (point-min)) (get-text-property (1- pos) 'romacs-agent-log-thinking))
                        (previous-single-property-change pos 'romacs-agent-log-thinking nil (point-min))
                      pos))
           (run-end (next-single-property-change pos 'romacs-agent-log-thinking nil limit))
           (beg pos))
      (while (and (> beg run-beg) (not (eq (get-text-property beg 'romacs-agent-log-entry) 'thinking)))
        (let ((prev (previous-single-property-change beg 'romacs-agent-log-entry nil run-beg)))
          (setq beg (if (and (> prev run-beg) (eq (get-text-property (1- prev) 'romacs-agent-log-entry) 'thinking))
                        (1- prev) prev))))
      (let* ((next-entry (next-single-property-change (min (1+ beg) run-end) 'romacs-agent-log-entry nil run-end))
             (end (if (and next-entry (< next-entry run-end)
                           (eq (get-text-property next-entry 'romacs-agent-log-entry) 'thinking))
                      next-entry run-end)))
        (cons beg end)))))

(defun romacs-agent-log--fold-thought (beg end width)
  "Have the tail of the reasoning BEG..END start where WIDTH columns do."
  (let ((tail (romacs-agent-log--thinking-tail-start beg end width))
        (now (text-property-any beg end 'romacs-agent-log-thinking-tail t)))
    (unless (eql tail now)
      (let ((marks (romacs-agent-log--tail-properties end)))
        (romacs-agent-log--writing
          (when now
            (add-text-properties now end (list 'romacs-agent-log-thinking-tail nil
                                               'invisible romacs-agent-log--thinking-preview-invis)))
          (when tail (add-text-properties tail end marks)))))))

(defun romacs-agent-log--fit-thought (at width)
  "Fit the thought at AT to WIDTH and return its end."
  (pcase-let ((`(,beg . ,end) (romacs-agent-log--thinking-bounds at)))
    ;; Its last newline is its line's.
    (when (< beg (1- end)) (romacs-agent-log--fold-thought beg (1- end) width))
    (max end (1+ at))))

(provide 'romacs-agent-log-thinking)
;;; romacs-agent-log-thinking.el ends here
