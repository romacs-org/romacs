;;; vc-review-view.el --- Rows and columns of a repository review  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Select rows from the backend answer and probes.  Plan columns from
;; explicit widths for `romacs-list-cells'.  Only the cell formatters
;; consult display options.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'romacs-list)
(require 'vc-change)

(defgroup vc-review nil
  "The work in flight in a repository, for review."
  :group 'vc)

(defface vc-review-group '((t :inherit bold))
  "A group's title: Worktrees, Branches.")
(defface vc-review-path '((t :inherit font-lock-function-name-face))
  "A worktree's directory.")
(defface vc-review-branch '((t :inherit font-lock-constant-face))
  "A branch's name.")
(defface vc-review-detached '((t :inherit font-lock-comment-face))
  "A detached worktree's commit.")
(defface vc-review-ahead '((t :inherit success))
  "The commits a branch has that the trunk lacks.")
(defface vc-review-behind '((t :inherit warning))
  "The commits the trunk has that a branch lacks.")
(defface vc-review-age '((t :inherit shadow))
  "How old a branch's last commit is.")
(defface vc-review-dirty '((t :inherit vc-edited-state))
  "The mark of a worktree with uncommitted changes.")
(defface vc-review-untracked '((t :inherit vc-locally-added-state))
  "The mark of a worktree whose only changes are new files.")
(defface vc-review-chip '((t :inherit (vc-review-branch romacs-layer-glass) :weight bold))
  "A ref set off as a chip, the trunk in the header: bold in the branch
colour on the glass background.")
(defface vc-review-owner '((t :inherit font-lock-keyword-face))
  "Who works in a worktree.")
(defface vc-review-merged '((t :inherit shadow))
  "A row whose branch the trunk holds whole.")
(defface vc-review-hint '((t :inherit shadow))
  "The hint line and quiet notes.")

;;; Rows: pure

(defun vc-review--newest-first (entries)
  "ENTRIES sorted by :time, newest first, those without one last."
  (sort (copy-sequence entries)
        (lambda (a b) (> (or (plist-get a :time) -1) (or (plist-get b :time) -1)))))

(defun vc-review--settled-p (row)
  "Whether ROW is settled work: no commit known that the trunk lacks and,
for a worktree, no uncommitted change known.  A detached head is settled
until its counts, asked as it shows, say otherwise."
  (not (or (> (or (plist-get row :ahead) 0) 0) (memq (plist-get row :dirty) '(modified untracked)))))

(defun vc-review--worktree-row (worktree probes)
  "WORKTREE as a row, with what PROBES learnt of it: its uncommitted state
and, detached, its counts."
  (let ((row (append (list :id (list 'worktree (plist-get worktree :path)) :kind 'worktree
                           :target (or (plist-get worktree :branch) (plist-get worktree :head)))
                     (gethash (plist-get worktree :path) probes)
                     worktree)))
    (append (list :settled (vc-review--settled-p row)) row)))

(defun vc-review--branch-row (branch)
  "BRANCH as a row."
  (append (list :id (list 'branch (plist-get branch :name)) :kind 'branch
                :target (plist-get branch :name) :settled (vc-review--settled-p branch))
          branch))

(defun vc-review-rows (work trunk show-settled probes)
  "The rows of WORK, what the backend's `review-work' gave, against TRUNK.
The work to review first: a group row, then a row per worktree but the
main one with commits the trunk lacks or uncommitted changes; a group
row, then a row per branch other than TRUNK with no worktree and commits
the trunk lacks.  Then a group row of the settled rest, its rows only
with SHOW-SETTLED.  Each newest first.  PROBES maps a worktree to what
was learnt of it as it showed (`vc-review--probes').  Nil while there is
no WORK."
  (when (and work (not (plist-get work :error)))
    (let* ((held (cons trunk (mapcar (lambda (w) (plist-get w :branch)) (plist-get work :worktrees))))
           (worktrees (mapcar (lambda (w) (vc-review--worktree-row w probes))
                              (vc-review--newest-first
                               (seq-remove (lambda (w) (plist-get w :main)) (plist-get work :worktrees)))))
           (branches (mapcar #'vc-review--branch-row
                             (vc-review--newest-first
                              (seq-remove (lambda (b) (member (plist-get b :name) held))
                                          (plist-get work :branches)))))
           (settled (append (seq-filter #'vc-review--settled-p worktrees)
                            (seq-filter #'vc-review--settled-p branches))))
      (cl-flet ((group (id title icon rows &rest props)
                  (append (list :id (list 'group id) :kind 'group :title title :icon icon
                                :count (length rows))
                          props)))
        (append
         (when worktrees
           (let ((rows (seq-remove #'vc-review--settled-p worktrees)))
             (cons (group 'worktrees "Worktrees to review" 'worktree rows) rows)))
         (when branches
           (let ((rows (seq-remove #'vc-review--settled-p branches)))
             (cons (group 'branches "Branches to review" 'vc-branch rows) rows)))
         (when settled
           (cons (group 'settled "Settled" 'vc-settled settled :folded (not show-settled))
                 (and show-settled settled))))))))

(defun vc-review-tally (rows)
  "What ROWS hold: (WORKTREES BRANCHES DIRTY), DIRTY the worktrees known
to have uncommitted changes, nil while none was asked."
  (let ((worktrees (seq-filter (lambda (r) (eq (plist-get r :kind) 'worktree)) rows)))
    (list (length worktrees)
          (cl-count 'branch rows :key (lambda (r) (plist-get r :kind)))
          (and (seq-some (lambda (r) (memq (plist-get r :dirty) '(modified untracked clean))) worktrees)
               (cl-count-if (lambda (r) (memq (plist-get r :dirty) '(modified untracked))) worktrees)))))

(defun vc-review-next-row (rows id)
  "The row of ROWS to review after the one ID names, wrapping round: not
settled, a worktree or branch, never ID's own.  Without ID among ROWS,
the first such."
  (let* ((candidates (seq-filter (lambda (r) (and (memq (plist-get r :kind) '(worktree branch))
                                                  (not (plist-get r :settled))
                                                  (not (equal (plist-get r :id) id))))
                                 rows))
         (after (cdr (seq-drop-while (lambda (r) (not (equal (plist-get r :id) id))) rows))))
    (or (seq-find (lambda (r) (memq r candidates)) after) (car candidates))))

(defun vc-review--with-progress (row marks now)
  "ROW with NOW, and its review progress in MARKS when its change view
recorded its files at the commit ROW is at."
  (let ((progress (and marks (vc-change-marks-progress marks (plist-get row :target) (plist-get row :head)))))
    (append (list :now now) (and progress (list :progress progress)) row)))

(defun vc-review--display-rows (rows marks now)
  "Add progress from MARKS and the reference time NOW to non-group ROWS."
  (mapcar (lambda (row)
            (if (eq (plist-get row :kind) 'group) row
              (vc-review--with-progress row marks now)))
          rows))

;;; Column layout

(defun vc-review-count-widths (rows)
  "The widths (AHEAD . BEHIND) of the ahead and behind parts of ROWS' counts
cells: each its widest, at least one column for the ahead part."
  (let ((ahead 1) (behind 0))
    (dolist (row rows (cons ahead behind))
      (when (and (numberp (plist-get row :ahead)) (> (plist-get row :ahead) 0))
        (setq ahead (max ahead (1+ (length (number-to-string (plist-get row :ahead)))))))
      (when (and (numberp (plist-get row :behind)) (> (plist-get row :behind) 0))
        (setq behind (max behind (1+ (length (number-to-string (plist-get row :behind))))))))))

(defun vc-review--count-width (widths)
  "The columns a counts cell of WIDTHS (`vc-review-count-widths') takes."
  (+ (car widths) (if (> (cdr widths) 0) (1+ (cdr widths)) 0)))

(defconst vc-review--subject-room 24
  "The columns a line keeps for its subject before the others shrink.")

(defun vc-review--share (room fraction low high)
  "FRACTION of ROOM columns, within LOW and HIGH."
  (max low (min high (floor (* room fraction)))))

(defun vc-review-worktree-widths (width owners counts)
  "The widths (PATH BRANCH OWNER) of a worktree line WIDTH wide, OWNERS
whether it has an owner column, COUNTS the counts cell's width: they
shrink first, the subject keeping `vc-review--subject-room'."
  (let ((room (max 0 (- width 4 1 counts 4 (if owners 6 5) vc-review--subject-room))))
    (list (vc-review--share room (if owners 0.3 0.4) 10 24)
          (vc-review--share room (if owners 0.4 0.6) 8 32)
          (and owners (vc-review--share room 0.25 6 16)))))

(defun vc-review--progress-columns (progress)
  "Columns occupied by a PROGRESS cell and its preceding space."
  (if (> progress 0) (1+ progress) 0))

(defun vc-review--trailing-columns (counts columns progress &optional owner)
  "Plan the columns from counts through subject.
COUNTS gives the two count widths, COLUMNS their combined width.
PROGRESS is zero when absent and OWNER is nil when absent."
  (append (list (cons (lambda (row) (vc-review--counts row counts)) columns)
                (cons #'vc-review--age-cell 4))
          (when (> progress 0) (list (cons #'vc-review-progress-text progress)))
          (when owner (list (cons #'vc-review--owner owner)))
          (list (cons #'vc-review--subject 'fill))))

(defun vc-review--worktree-columns (width owners counts progress)
  "Plan a worktree line of WIDTH with OWNERS, COUNTS widths and PROGRESS width."
  (pcase-let* ((columns (vc-review--count-width counts))
               (`(,path ,branch ,owner)
                (vc-review-worktree-widths width owners (+ columns (vc-review--progress-columns progress)))))
    (append (list (cons #'vc-review--dirty-mark 1)
                  (cons (lambda (row) (vc-review--path-cell row path)) path)
                  (cons #'vc-review--where branch))
            (vc-review--trailing-columns counts columns progress owner))))

(defun vc-review--branch-columns (width counts progress)
  "Plan a branch line of WIDTH with COUNTS widths and PROGRESS width."
  (let* ((columns (vc-review--count-width counts))
         (room (- width 4 columns (vc-review--progress-columns progress) 4 3 vc-review--subject-room)))
    (cons (cons #'vc-review--where (vc-review--share room 0.6 10 36))
          (vc-review--trailing-columns counts columns progress))))

;;; Cell formatting

(defun vc-review--icon (role &optional face)
  "ROLE's icon for the vc surface, or nil while icons do not show there."
  (and (bound-and-true-p romacs-icons-mode)
       (memq 'vc (bound-and-true-p romacs-icons-surfaces))
       (fboundp 'romacs-icon)
       (romacs-icon role face)))

(defun vc-review--icon-space (role &optional face)
  "ROLE's icon in FACE and a space, or the empty string without icons."
  (if-let* ((icon (vc-review--icon role face))) (concat icon " ") ""))

(defun vc-review--face (row face)
  "FACE for a cell of ROW, the merged face for a merged ROW."
  (if (plist-get row :settled) 'vc-review-merged face))

(defun vc-review--count-part (row count role mark face width)
  "COUNT of ROW after ROLE's icon (MARK without icons) in FACE, right
aligned in WIDTH columns; blank when COUNT is zero."
  (let* ((face (vc-review--face row face))
         (text (if (> count 0)
                   (concat (or (vc-review--icon role face) (propertize mark 'face face))
                           (propertize (number-to-string count) 'face face))
                 "")))
    (concat (make-string (max 0 (- width (string-width text))) ?\s) text)))

(defun vc-review--counts (row widths)
  "ROW's commits ahead of and behind the trunk, each part right aligned in
its width of WIDTHS, so the columns after stay put; ≡ when even."
  (let ((ahead (plist-get row :ahead)) (behind (plist-get row :behind)))
    (cond ((not (numberp ahead)) "")
          ((and (zerop ahead) (zerop behind))
           (concat (make-string (1- (car widths)) ?\s) (propertize "≡" 'face (vc-review--face row 'vc-review-age))
                   (make-string (if (> (cdr widths) 0) (1+ (cdr widths)) 0) ?\s)))
          (t (concat (vc-review--count-part row ahead 'vc-ahead "+" 'vc-review-ahead (car widths))
                     (and (> (cdr widths) 0)
                          (concat " " (vc-review--count-part row behind 'vc-behind "-" 'vc-review-behind
                                                             (cdr widths)))))))))

(defun vc-review--dirty-mark (row)
  "ROW's mark of uncommitted changes: one for changed files, another for
new files alone, a question when that could not be told."
  (pcase (plist-get row :dirty)
    ('modified (or (vc-review--icon 'vc-modified 'vc-review-dirty) (propertize "*" 'face 'vc-review-dirty)))
    ('untracked (or (vc-review--icon 'vc-untracked 'vc-review-untracked)
                    (propertize "+" 'face 'vc-review-untracked)))
    ('unknown (propertize "?" 'face 'vc-review-age))
    (_ "")))

(defun vc-review--where (row)
  "ROW's branch, or a detached worktree's short commit."
  (if-let* ((branch (or (plist-get row :branch) (plist-get row :name))))
      (propertize branch 'face (vc-review--face row 'vc-review-branch))
    (propertize (substring (or (plist-get row :head) "") 0 (min 10 (length (or (plist-get row :head) ""))))
                'face 'vc-review-detached)))

(defun vc-review--owner (row)
  "Who works in ROW's worktree: its line's icon marks it."
  (when-let* ((owner (plist-get row :owner)))
    (propertize owner 'face 'vc-review-owner)))

(defun vc-review-progress-text (row)
  "ROW's review progress, its files reviewed of those its change view
listed (:progress), as `3/12' after a check icon; nil when unknown."
  (when-let* ((progress (plist-get row :progress)))
    (let ((face (if (= (car progress) (cdr progress)) 'vc-review-ahead 'vc-review-age)))
      (propertize (concat (vc-review--icon-space 'check face) (format "%d/%d" (car progress) (cdr progress)))
                  'face face
                  'help-echo (format "%d of %d files reviewed" (car progress) (cdr progress))))))

(defun vc-review--subject (row)
  "ROW's last commit's subject."
  (propertize (or (plist-get row :subject) "") 'face (vc-review--face row 'default)))

(defun vc-review--age-cell (row)
  "How old ROW's last commit is."
  (propertize (vc-change-age (plist-get row :time) (plist-get row :now)) 'face 'vc-review-age))

(defun vc-review--head (row role)
  "The start of ROW's line: its ROLE icon, two columns, or indent alone.
A worktree an agent works in shows the agent's icon instead."
  (concat "  " (romacs-list-cell (vc-review--icon-space (if (plist-get row :owner) 'vc-agent role)
                                                         (if (plist-get row :owner) 'vc-review-owner
                                                           (vc-review--face row nil)))
                                 2)))

(defun vc-review--path-cell (row width)
  "ROW's worktree directory's own name in WIDTH columns, its start cut
first; the whole path as its help."
  (let ((name (file-name-nondirectory (directory-file-name (plist-get row :path)))))
    (propertize (if (<= (string-width name) width) name
                  (concat "…" (substring name (- (length name) (max 0 (1- width))))))
                'face (vc-review--face row 'vc-review-path)
                'help-echo (abbreviate-file-name (plist-get row :path)))))

(defun vc-review--group-line (row width)
  "ROW, a group's title and count, WIDTH wide."
  (romacs-list-cell
   (concat (vc-review--icon-space (plist-get row :icon) 'vc-review-group)
           (propertize (plist-get row :title) 'face 'vc-review-group)
           (propertize (format "  %d" (plist-get row :count)) 'face 'vc-review-hint)
           (when (plist-get row :folded) (propertize " · hidden" 'face 'vc-review-hint)))
   width))

(defun vc-review--widest-progress (rows)
  "Return the widest rendered progress cell in ROWS, or zero."
  (apply #'max 0 (mapcar (lambda (row) (string-width (or (vc-review-progress-text row) ""))) rows)))

(provide 'vc-review-view)
;;; vc-review-view.el ends here
