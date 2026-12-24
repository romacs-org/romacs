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

(require 'seq)
(require 'romacs-icons-roles)
(require 'romacs-truncate)
(require 'romacs-ui-card)

(defconst vc-ref-tag--looks
  '((current accent check) (head info commit)
    (bisect-first error error) (bisect-current warning search)
    (bisect-bad error error) (bisect-good success check) (bisect-skip muted missing)
    (branch info vc-branch) (remote muted remote) (tag note tag) (other muted vc-stash) (worktree muted worktree))
  "Each kind of ref in the order they show: (KIND TONE ICON-ROLE); last
`worktree', what a status says of a linked one.")

(defun vc-ref-tag--sign (role)
  "ROLE's icon, its plain symbol where the vc views show no icons."
  (if (romacs-icons-p 'vc) (romacs-icon role)
    (let ((romacs-icons-source 'text)) (romacs-icon role))))

(defun vc-ref-tag (kind name &optional width)
  "The ref NAME of KIND as a tag, NAME cut so that it takes at most WIDTH
columns: cut from outside, a tag would lose its right edge."
  (pcase-let* ((`(,tone ,role) (alist-get kind vc-ref-tag--looks))
               (sign (concat (vc-ref-tag--sign role) " "))
               (truncate-string-ellipsis "…")) ; One column, in every view.
    (romacs-ui-tag (concat sign (if width (romacs-truncate name (- width 2 (string-width sign))) name))
                   :look tone)))

(defun vc-ref-tag-order (refs)
  "REFS, each (KIND . NAME), in the order their tags show, kind by kind."
  (mapcan (lambda (look) (seq-filter (lambda (ref) (eq (car ref) (car look))) refs))
          vc-ref-tag--looks))

(provide 'vc-ref-tag)
;;; vc-ref-tag.el ends here
