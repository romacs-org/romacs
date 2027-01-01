;;; vc-change-rows.el --- The rows of change and status views  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A row is a section's heading line, but a hunk's: a file, a commit, a
;; stash, a worktree, or the heading over them.  What names one outlives a
;; refresh, which makes every section anew.  A file's fits the narrowest
;; window of its buffer: as it shows, `display' properties shorten what is
;; too long there and put its icon before its status, and its text stays as it
;; is: what icons and widths change costs only the rows that show.

;;; Code:

(require 'romacs-sections)
(require 'romacs-list-select)
(require 'vc-change-marks)
(require 'vc-file-row)
(require 'romacs-fit)
(require 'vc-icon)

(defvar vc-change--change)               ; Of vc-change.el, which requires this.

;;;; What names a row

(defun vc-change-row-kind (section)
  "The kind of the top section SECTION is in, nil in a view without kinds."
  (plist-get (romacs-section-data (romacs-sections-top section)) :kind))

(defun vc-change-row-key (section)
  "What names SECTION over a refresh: (KIND . ID)."
  (let ((data (romacs-section-data section)))
    (cons (vc-change-row-kind section)
          (or (plist-get (plist-get data :commit) :id)
              (plist-get data :file)
              (plist-get (plist-get data :worktree) :path)
              (and (plist-get data :worktrees-more) 'more)))))

(defun vc-change-row-name ()
  "What names the row whose line starts at point, or nil: a hunk's lines
have their own colours."
  (when-let* ((section (romacs-sections-at))
              ((romacs-sections-heading-p section))
              ((not (plist-get (romacs-section-data section) :hunk))))
    (vc-change-row-key section)))

;;;; A file's row

(defvar-local vc-change--reviewed nil "Files marked reviewed: `vc-change--review-key' keys to t.")

(defun vc-change--reviewed-p (entry)
  "Whether ENTRY is marked reviewed."
  (and vc-change--reviewed (gethash (vc-change--review-key entry) vc-change--reviewed)))

(defun vc-change--file-heading (entry)
  "ENTRY's heading line, dimmed when marked reviewed."
  (let* ((reviewed (vc-change--reviewed-p entry)) (rows (plist-get entry :rows))
         (line (concat (if reviewed (propertize "+" 'vc-file-part 'mark) " ") " "
                       (vc-file-row entry rows t))))
    (when reviewed (add-face-text-property 0 (length line) 'vc-change-reviewed t line))
    line))

(defun vc-change-file-rows (files columns)
  "How FILES' rows are laid out in a buffer of COLUMNS, the :rows of each
one's section."
  (let ((rows (vc-file-rows files)))
    (setf (vc-file-rows-layout rows) (vc-file-rows-layout-in rows (- columns 2)))
    rows))

(defun vc-change-keep-row (section)
  "Have the row of SECTION, a file's not unfolded yet, never wrap; return SECTION.
Scrolling measures rows that never showed, so not drawn shorter yet.  Each is
a tile, by a list of its own: a run of one list is read whole at each motion."
  (unless truncate-lines
    (let ((inhibit-read-only t))
      (put-text-property (romacs-section-start section) (romacs-section-end section)
                         'romacs-tiles (list :min 1 :max 1))))
  section)

(defun vc-change--draw-again (sections)
  "Have the rows of SECTIONS, files', drawn anew, each as it shows."
  (with-silent-modifications
    (dolist (section sections)
      (let ((start (romacs-section-start section))) (put-text-property start (1+ start) 'fontified nil)))))

(defun vc-change-redraw-icons (draw)
  "Show icons as they are wanted now, in a view of files that has its change:
in its headings, then where DRAW, a function, draws, and in each file's row as
it shows."
  (when vc-change--change
    (save-restriction
      (widen)
      (dolist (top (romacs-sections-roots))
        (when-let* ((heading (romacs-section-heading top)))
          (romacs-sections-set-heading top (funcall heading (not (romacs-section-hidden top)))))
        (vc-change--draw-again (seq-filter (lambda (section) (plist-get (romacs-section-data section) :rows))
                                           (cons top (romacs-section-children top)))))
      (funcall draw))))

(defun vc-change-fit-files (sections columns)
  "Have the rows of SECTIONS, files' of one `vc-change-file-rows', drawn anew
to fit COLUMNS, each as it shows."
  (when-let* ((sections) (rows (plist-get (romacs-section-data (car sections)) :rows)))
    (let ((layout (vc-file-rows-layout-in rows (- columns 2))))
      (unless (equal layout (vc-file-rows-layout rows))
        (vc-change--draw-again sections)
        (setf (vc-file-rows-layout rows) layout)))))

(defun vc-change--draw-icons (entry end)
  "Draw the icons of ENTRY's row, from point to END: its reviewed mark's, and
its file's before its status."
  (let ((dimmed (and (vc-change--reviewed-p entry) 'vc-change-reviewed))
        (mark (text-property-any (point) end 'vc-file-part 'mark))
        (status (text-property-any (point) end 'vc-file-part 'status)))
    (when-let* ((mark) (check (vc-icon 'check dimmed))) (put-text-property mark (1+ mark) 'display check))
    (when-let* ((status) (drawn (vc-file-row-drawn-status entry (buffer-substring status (1+ status)))))
      (when dimmed (add-face-text-property 0 (- (length drawn) 2) dimmed t drawn))
      (put-text-property status (1+ status) 'display drawn))))

(defun vc-change--draw-row (entry end)
  "Draw ENTRY's row, from point to END, as its rows are now."
  (remove-list-of-text-properties (point) end '(display help-echo))
  (vc-change--draw-icons entry end)
  (when-let* ((path (vc-file-row-fit entry (plist-get entry :rows) 2 (point) end)))
    (put-text-property path (next-single-property-change path 'vc-file-part nil end) 'help-echo
                       (substring-no-properties (vc-file-row-path entry)))))

(defun vc-change--draw-rows (start end)
  "Draw the files' rows between START and END as they show, for `jit-lock-mode'."
  (save-excursion
    (goto-char start)
    (forward-line 0)
    (with-silent-modifications
      (while (< (point) end)
        (let* ((section (romacs-sections-at)) (entry (and section (romacs-section-data section))))
          (when (and (plist-get entry :rows) (= (point) (romacs-section-start section)))
            (vc-change--draw-row entry (pos-eol))))
        (forward-line 1)))))

(defun vc-change-whole-rows (text)
  "TEXT, copied from a view, with its files' rows drawn whole."
  (let ((pos 0))
    (while (setq pos (text-property-not-all pos (length text) 'vc-file-part nil text))
      (let ((end (next-single-property-change pos 'vc-file-part text (length text))))
        (remove-list-of-text-properties pos end '(display help-echo vc-file-part) text)
        (setq pos end)))
    text))

(provide 'vc-change-rows)
;;; vc-change-rows.el ends here
