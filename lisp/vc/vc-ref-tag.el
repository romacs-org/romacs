;;; vc-ref-tag.el --- Refs as tags in the views of a repository  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A commit's refs, (KIND . NAME) each as `log-graph-parse' gives them
;; (vc-log-graph.el), and a bisect's marks on it (vc-log-bisect.el), as
;; `romacs-ui-tag's: the one look they have in a log and in a status.  A
;; tag says its kind by a sign as well as a tone: the line at point is
;; drawn over its box, where its name would read as the subject's.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'romacs-icons-roles)
(require 'romacs-truncate)
(require 'romacs-ui-card)

(defconst vc-ref-tag--looks
  '((current accent branch "*") (head accent commit)
    (bisect-first error error) (bisect-current warning search)
    (bisect-bad error error) (bisect-good success check) (bisect-skip muted missing)
    (branch info branch) (remote muted remote) (tag note tag) (other muted vc-stash) (worktree muted worktree) (commit muted commit))
  "Each kind of ref in the order they show: (KIND TONE ICON-ROLE PLAIN), PLAIN
its sign without icons where the role's symbol is another kind's: Git's own
star for the branch checked out.  Last, what a status says of a linked
`worktree', and the lone `commit' another worktree has checked out.")

(defun vc-ref-tag--sign (kind)
  "Keep KIND's plain marker when decorative VC icons are off."
  (pcase-let ((`(,_ ,role ,plain) (alist-get kind vc-ref-tag--looks)))
    (cond ((and plain (not (romacs-icons-p 'vc))) (concat plain " "))
          ((romacs-icons-show-p 'vc) (concat (romacs-icon role) " "))
          (t ""))))

(defun vc-ref-tag (kind name &optional width)
  "The ref NAME of KIND as a tag, NAME cut so that it takes at most WIDTH
columns: cut from outside, a tag would lose its right edge."
  (let ((sign (vc-ref-tag--sign kind))
        (truncate-string-ellipsis "…")) ; One column, in every view.
    (romacs-ui-tag (concat sign (if width (romacs-truncate name (- width 2 (string-width sign))) name))
                   :look (car (alist-get kind vc-ref-tag--looks)))))

(defun vc-ref-tag-header-names (name)
  "Short to full forms of NAME in a Log or Status header, before escaping."
  (let ((truncate-string-ellipsis "…"))
    (delete-dups (list (romacs-truncate-middle name 24) name))))

(defun vc-ref-tag-words (kind name)
  "What the tag of the ref NAME of KIND says, in its colour, where no box is
drawn: in a header line."
  (propertize (concat (vc-ref-tag--sign kind) name)
              'face (intern (format "romacs-ui-%s" (car (alist-get kind vc-ref-tag--looks))))))

(defun vc-ref-tag-affixate (names)
  "NAMES as an `affixation-function' gives them, the sign of each one's kind,
its `vc-ref-kind', before it."
  (mapcar (lambda (name)
            (let ((kind (get-text-property 0 'vc-ref-kind name)))
              (list name (if kind (vc-ref-tag-words kind "") "") "")))
          names))

(defun vc-ref-tag-order (refs)
  "REFS, each (KIND . NAME), in the order their tags show, kind by kind."
  (and refs ; Most commits have none.
       (let ((kinds (seq-group-by #'car refs)))
         (mapcan (lambda (look) (alist-get (car look) kinds)) vc-ref-tag--looks))))

(defun vc-ref-tag--prioritize (refs trunk)
  "Keep the current ref first, then TRUNK and its remotes, then other REFS."
  (let (head local remote other)
    (dolist (ref refs)
      (cond ((memq (car ref) '(head current)) (push ref head))
            ((and (eq (car ref) 'branch) (equal (cdr ref) trunk)) (push ref local))
            ((and (eq (car ref) 'remote) (string-suffix-p (concat "/" trunk) (cdr ref)))
             (push ref remote))
            (t (push ref other))))
    (nconc (nreverse head) (nreverse local) (nreverse remote) (nreverse other))))

(defun vc-ref-tag-fit (refs room &optional trunk)
  "REFS as tags, a space after each, in ROOM columns (nil: any): the first
that fit whole, else the first cut to fit, then how many are left out.
Prefer TRUNK and its remotes.  Tags past ROOM are never made:
a commit may have hundreds."
  (let* ((ordered (vc-ref-tag-order refs))
         (refs (if (and trunk ordered) (vc-ref-tag--prioritize ordered trunk) ordered)) (left refs) (tags nil) (used 0))
    (while (and left (or (null room) (<= used room)))
      (push (concat (vc-ref-tag (caar left) (cdar left)) " ") tags)
      (cl-incf used (string-width (car tags)))
      (pop left))
    (if (or (null room) (<= used room)) (apply #'concat (nreverse tags))
      (while (and tags (> used (- room 4))) ; The count takes four.
        (cl-decf used (string-width (pop tags))))
      (when (and (null tags) (>= room 16))
        (push (concat (vc-ref-tag (caar refs) (cdar refs) (- room 5)) " ") tags))
      (let ((out (- (length refs) (length tags))))
        (when (> out 0) (push (propertize (format "+%d " out) 'face 'romacs-ui-rule-label) tags)))
      (apply #'concat (nreverse tags)))))

(provide 'vc-ref-tag)
;;; vc-ref-tag.el ends here
