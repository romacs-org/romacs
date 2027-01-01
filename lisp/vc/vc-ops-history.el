;;; vc-ops-history.el --- Merging, rebasing, picking, resetting, tagging  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The popups that rewrite or extend history: merge, rebase, cherry-pick,
;; revert, reset and tag.  Each acts on the commit at point in a log or
;; status buffer (or the marked range, for picks and reverts), else on
;; one read; an interactive rebase is planned in vc-rebase.el.
;; Conflicts leave the operation in progress, which the status buffer's
;; banner shows with its continue, skip and abort actions.  A
;; hard reset names its target once by id and asks first, saying how
;; many changed files lose their changes and how many untracked files
;; the target tracks are overwritten.

;;; Code:

(require 'romacs-menu-registry)
(require 'vc-ops-core)
(require 'romacs-quantity)

;;;; Merge

(romacs-mode-menu-define-default vc-ops-merge-map
  "Merge"
  :group "Merge"
  "m" ("Merge" vc-ops-merge)
  "s" ("Squash merge" vc-ops-merge-squash)
  "n" ("No fast-forward" :switch vc-ops-merge-no-ff)
  :group ("In progress" :inapt-if #'vc-ops-idle-p)
  "c" ("Continue" vc-ops-continue)
  "a" ("Abort" vc-ops-abort))

(defun vc-ops-merge (revision)
  "Merge REVISION into HEAD: a fast-forward when it can be, unless the
popup's no-fast-forward switch is on."
  (interactive (list (vc-ops-ask-revision "Merge")))
  (vc-ops-act (vc-ops-root) (format "Merging %s" revision) (format "merged %s" revision)
              'ops-merge (list revision) (and vc-ops-merge-no-ff '(:no-ff t)) t))

(defun vc-ops-merge-squash (revision)
  "Stage REVISION's changes merged into HEAD, for one commit of them."
  (interactive (list (vc-ops-ask-revision "Squash merge")))
  (vc-ops-act (vc-ops-root) (format "Squashing %s" revision) (format "squashed %s into the index" revision)
              'ops-merge (list revision) '(:squash t) t))

;;;; Rebase

(romacs-mode-menu-define-default vc-ops-rebase-map
  "Rebase"
  :group "Rebase"
  "u" ("Onto upstream" vc-ops-rebase-upstream)
  "e" ("Onto elsewhere" vc-ops-rebase)
  "f" ("Fold fixups" vc-ops-rebase-autosquash)
  "i" ("Interactively" vc-rebase-interactive)
  :group ("In progress" :inapt-if #'vc-ops-idle-p)
  "c" ("Continue" vc-ops-continue)
  "s" ("Skip" vc-ops-skip)
  "a" ("Abort" vc-ops-abort))

(defun vc-ops-rebase (onto)
  "Rebase HEAD's commits onto ONTO."
  (interactive (list (vc-ops-ask-revision "Rebase onto")))
  (vc-ops-act (vc-ops-root) (format "Rebasing onto %s" onto) (format "rebased onto %s" onto)
              'ops-rebase (list onto) nil t))

(defun vc-ops-rebase-upstream ()
  "Rebase HEAD's commits onto its upstream."
  (interactive)
  (vc-ops-act (vc-ops-root) "Rebasing onto the upstream" "rebased onto the upstream" 'ops-rebase '(nil) nil t))

(defun vc-ops-rebase-autosquash (onto)
  "Rebase HEAD's commits since ONTO onto it, each fixup and squash commit
folded into the commit it names."
  (interactive (list (vc-ops-ask-revision "Fold fixups made since")))
  (vc-ops-act (vc-ops-root) "Folding fixups" "folded fixups" 'ops-rebase (list onto) '(:autosquash t) t))

;;;; Cherry-pick and revert

(defun vc-ops--picked (prompt)
  "What a pick or revert takes: (REVISION BASE), the marked range's ends,
else the commit at point or one read with PROMPT and nil."
  (if-let* ((range (vc-ops-range-at-point)))
      (list (cdr range) (car range))
    (list (vc-ops-read-revision prompt) nil)))

(defun vc-ops--picked-name (revision base)
  "REVISION, or the range after BASE up to it, short, for a message."
  (if base (format "%s..%s" (vc-change-short base) (vc-change-short revision)) (vc-change-short revision)))

(defun vc-ops-cherry-pick (revision &optional base)
  "Apply REVISION onto HEAD as a new commit; with BASE (the marked range
in a log), each commit after BASE up to REVISION."
  (interactive (vc-ops--picked "Cherry-pick: "))
  (let ((name (vc-ops--picked-name revision base)))
    (vc-ops-act (vc-ops-root) (format "Picking %s" name) (format "picked %s" name)
                'ops-cherry-pick (list revision) (and base (list :base base)) t)))

(defun vc-ops-revert (revision &optional base)
  "Commit the reverse of REVISION; with BASE (the marked range in a log),
of each commit after BASE up to REVISION."
  (interactive (vc-ops--picked "Revert: "))
  (let ((name (vc-ops--picked-name revision base)))
    (vc-ops-act (vc-ops-root) (format "Reverting %s" name) (format "reverted %s" name)
                'ops-revert (list revision) (and base (list :base base)) t)))

(romacs-mode-menu-define-default vc-ops-cherry-pick-map
  "Cherry-pick"
  :group "Cherry-pick"
  "A" ("Pick" vc-ops-cherry-pick)
  :group ("In progress" :inapt-if #'vc-ops-idle-p)
  "c" ("Continue" vc-ops-continue)
  "s" ("Skip" vc-ops-skip)
  "a" ("Abort" vc-ops-abort))

(romacs-mode-menu-define-default vc-ops-revert-map
  "Revert"
  :group "Revert"
  "V" ("Revert commit" vc-ops-revert)
  :group ("In progress" :inapt-if #'vc-ops-idle-p)
  "c" ("Continue" vc-ops-continue)
  "s" ("Skip" vc-ops-skip)
  "a" ("Abort" vc-ops-abort))

;;;; Reset

(defun vc-ops--reset (revision mode)
  "Move HEAD to REVISION, MODE `soft', `mixed' or `hard'."
  (vc-ops-act (vc-ops-root) (format "Resetting to %s" revision) (format "reset %s to %s" mode revision)
              'ops-reset (list revision mode)))

(defun vc-ops-reset-soft (revision)
  "Move HEAD to REVISION, the index and files kept as they are."
  (interactive (list (vc-ops-read-revision "Reset softly to: ")))
  (vc-ops--reset revision 'soft))

(defun vc-ops-reset-mixed (revision)
  "Move HEAD and the index to REVISION, the files kept as they are."
  (interactive (list (vc-ops-read-revision "Reset to: ")))
  (vc-ops--reset revision 'mixed))

(defun vc-ops--tracked-changes (root status)
  "The tracked files of ROOT that STATUS (the backend's `status') has
changed, each with its changes as they are: its index entries' ids, and
the file on disk."
  (mapcar (lambda (entries)
            (cons (vc-ops--on-disk root (car entries))
                  (mapcar (lambda (f) (list (plist-get f :section) (plist-get f :old-oid) (plist-get f :new-oid))) (cdr entries))))
          (seq-group-by (lambda (f) (plist-get f :file))
                        (seq-remove (lambda (f) (eq (plist-get f :section) 'untracked)) (plist-get status :files)))))

(defun vc-ops--hard-question (id lost overwritten)
  "The question before a hard reset to ID losing the changes of LOST files
and overwriting OVERWRITTEN untracked ones."
  (format "Reset hard to %s%s? " (vc-change-short id)
          (mapconcat #'identity
                     (delq nil (list (and (> lost 0) (concat ", losing the changes of " (romacs-counted lost "file")))
                                     (and (> overwritten 0)
                                          (format ", overwriting %s in its way" (romacs-counted overwritten "untracked path")))))
                     "")))

(defun vc-ops--hard-losses (root id finish then)
  "Give THEN what a hard reset of ROOT to ID takes now, as (HEAD BRANCH
CHANGED OVERWRITTEN): the tracked files with changes, as
`vc-ops--tracked-changes' has them, and the untracked ones in the way."
  (vc-ops-step
   finish root 'status nil
   (vc-ops-then
    finish
    (lambda (status)
      (vc-ops-step
       finish root 'ops-overwritten id
       (vc-ops-then
        finish
        (lambda (overwritten)
          (funcall then (list (plist-get status :oid) (plist-get status :branch)
                              (vc-ops--tracked-changes root status)
                              (mapcar (lambda (file) (vc-ops--on-disk root file)) overwritten))))))))))

(defun vc-ops--reset-hard-as-asked (root id losses finish)
  "Reset ROOT hard to ID, taking no more than LOSSES (`vc-ops--hard-losses'),
what the question was about: refused if they changed.  Then FINISH."
  (vc-ops--hard-losses
   root id finish
   (lambda (now)
     (if (equal now losses) (vc-ops-step finish root 'ops-reset id 'hard finish)
       (funcall finish "the files, HEAD or its branch changed meanwhile; left alone")))))

(defun vc-ops--reset-hard-step (root revision finish)
  "Name REVISION once by its id, count what a hard reset of ROOT to it
loses and overwrites, ask, and reset to that id; then FINISH."
  (vc-ops-step
   finish root 'change-resolve (list revision)
   (vc-ops-then
    finish
    (lambda (ids)
      (if-let* ((id (car ids)))
          (vc-ops--hard-losses
           root id finish
           (lambda (losses)
             (vc-ops-ask finish (romacs-icons-question 'delete (vc-ops--hard-question id (length (nth 2 losses)) (length (nth 3 losses))))
                         (lambda () (vc-ops--reset-hard-as-asked root id losses finish)))))
        (funcall finish (format "No revision %s" revision)))))))

(defun vc-ops-reset-hard (revision)
  "Move HEAD, the index and the files to REVISION, after asking; the
question says how many changed files lose their changes and how many
untracked files or directories in the way of REVISION's are overwritten."
  (interactive (list (vc-ops-read-revision "Reset hard to: ")))
  (let ((root (vc-ops-root)))
    (vc-ops-run root (format "Resetting to %s" revision) (format "reset hard to %s" revision)
                (lambda (finish) (vc-ops--reset-hard-step root revision finish)))))
(put 'vc-ops-reset-hard 'romacs-danger t)

(romacs-mode-menu-define-default vc-ops-reset-map
  "Reset"
  :popup-key "?"
  :group "Reset to the commit"
  "s" ("Soft: keep the index and files" vc-ops-reset-soft)
  "m" ("Mixed: keep the files" vc-ops-reset-mixed)
  "h" ("Hard: drop the changes" vc-ops-reset-hard))

;;;; Tags

(defun vc-ops-tag (name revision &optional message)
  "Tag REVISION (the commit at point, else one read) NAME; annotated with
MESSAGE when given."
  (interactive (let ((name (read-string "New tag: ")))
                 (list name (vc-ops-read-revision (format "Tag %s at: " name)))))
  (vc-ops-act (vc-ops-root) (format "Tagging %s" name) (format "tagged %s" name)
              'ops-tag-create (list name revision) (and message (list :message message))))

(defun vc-ops-tag-annotated (name revision message)
  "Tag REVISION (the commit at point, else one read) NAME, annotated with
MESSAGE."
  (interactive (let ((name (read-string "New annotated tag: ")))
                 (list name (vc-ops-read-revision (format "Tag %s at: " name))
                       (read-string (format "Message of %s: " name)))))
  (vc-ops-tag name revision message))

(defun vc-ops-tag-delete (name)
  "Delete tag NAME."
  (interactive (list (vc-ops-read "Delete tag: " 'ops-tags #'identity)))
  (vc-ops-act (vc-ops-root) (format "Deleting tag %s" name) (format "deleted tag %s" name)
              'ops-tag-delete (list name)))
(put 'vc-ops-tag-delete 'romacs-danger t)

(romacs-mode-menu-define-default vc-ops-tag-map
  "Tag"
  :group "Tag"
  "t" ("New" vc-ops-tag)
  "a" ("New annotated" vc-ops-tag-annotated)
  "x" ("Delete" vc-ops-tag-delete))

(provide 'vc-ops-history)
;;; vc-ops-history.el ends here
