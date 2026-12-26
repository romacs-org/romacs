;;; vc-worktree-rows.el --- What a worktree's row says, whichever view lists it  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Purity: core

;;; Commentary:
;; The rows `vc-review' and `vc-status' list are plists, a worktree or a
;; branch as the backend's `review-work' gave it with what was learnt
;; since.  These are the pure functions both make and order them with;
;; each view groups, caps and draws them its own way.

;;; Code:

(require 'cl-lib)
(require 'seq)

(defun vc-worktree-newest (rows)
  "ROWS sorted by :time, newest first, those without one last."
  (sort (copy-sequence rows)
        (lambda (a b) (> (or (plist-get a :time) -1) (or (plist-get b :time) -1)))))

(defun vc-worktree-against (work trunk)
  "WORK, a listing against TRUNK, its worktrees and branches each with the
commit TRUNK was at then as :trunk-id; nil when TRUNK is no local branch."
  (let ((id (plist-get (seq-find (lambda (b) (equal (plist-get b :name) trunk)) (plist-get work :branches)) :head)))
    (cl-flet ((against (rows) (mapcar (lambda (row) (append (list :trunk-id id) row)) rows)))
      (append (list :worktrees (against (plist-get work :worktrees)) :branches (against (plist-get work :branches)))
              work))))

(defun vc-worktree-changed-p (row)
  "Whether ROW's worktree is known to have uncommitted changes."
  (and (memq (plist-get row :dirty) '(modified untracked)) t))

(defun vc-worktree-settled-p (row)
  "Whether ROW is settled work: no commit known that the trunk lacks and,
for a worktree, no uncommitted change known.  A detached head is settled
until its counts, asked as it shows, say otherwise."
  (not (or (> (or (plist-get row :ahead) 0) 0) (vc-worktree-changed-p row))))

(defun vc-worktree-row (worktree probe)
  "WORKTREE as a row, with what PROBE learnt of it: its uncommitted state
and, detached, its counts; also its :target, a branch or a commit, and
whether it is :settled."
  (let ((row (append (list :target (or (plist-get worktree :branch) (plist-get worktree :head)))
                     ;; The listing counts a branch: counts probed are of the
                     ;; detached head it had before.
                     (if (plist-get worktree :branch) (list :dirty (plist-get probe :dirty)) probe)
                     worktree)))
    (append (list :settled (vc-worktree-settled-p row)) row)))

(provide 'vc-worktree-rows)
;;; vc-worktree-rows.el ends here
