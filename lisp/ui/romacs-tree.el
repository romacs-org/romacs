;;; romacs-tree.el --- Trees whose children come as they are asked for  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A tree is foldable sections (romacs-sections.el), a node each: its label
;; after a mark of whether it is open, and indented by its depth.  A node's
;; children are made the first time it opens, at once or when they come.
;;
;; A mode derived from `romacs-tree-mode' draws its roots with
;; `romacs-tree-draw' and `romacs-tree-insert'.  A node's FILL inserts its
;; children, or lines of text, with `romacs-tree-fill'.

;;; Code:

(require 'romacs-sections)
(require 'romacs-ui)

(defvar-local romacs-tree-open-function nil
  "Nil, or what `romacs-tree-open' runs on a line with no button.
Called with the section at point; nil folds it or unfolds it.")

(defun romacs-tree--heading (label depth state)
  "LABEL at DEPTH after the mark of STATE: `leaf', nil for folded, else open."
  (concat (make-string (* 2 depth) ?\s)
          (pcase state
            ('leaf (propertize "·" 'face 'romacs-ui-rule-label))
            (_ (propertize (if state "▾" "▸") 'face 'romacs-ui-rule-label
                           'mouse-face 'highlight 'romacs-tree-mark t)))
          ;; Fonts draw the marks at different widths: labels start in one column.
          (propertize " " 'display `(space :align-to ,(+ 3 (* 2 depth)))) label))

(defun romacs-tree-insert (label depth data &optional fill)
  "Insert a folded node at point, LABEL at DEPTH from the roots' 0.
DATA is kept in its section, which is returned.  FILL, a function of
the section, runs when the node first opens; without one it is a leaf."
  (romacs-sections-insert (lambda (open) (romacs-tree--heading label depth (if fill open 'leaf)))
                          :data data :fill fill))

(defun romacs-tree-fill (section insert)
  "Call INSERT to insert what is under SECTION's node: nothing makes it a leaf."
  (romacs-sections-fill section insert)
  (when (romacs-sections-live-p section)
    ;; What came may have come in any buffer.
    (with-current-buffer (marker-buffer (romacs-section-start section))
      (when (= (romacs-section-body section) (romacs-section-end section))
        (romacs-sections-set-heading section (funcall (romacs-section-heading section) 'leaf))
        (setf (romacs-section-heading section) nil)))))

(defun romacs-tree-draw (insert)
  "Draw this buffer's tree anew: INSERT inserts its roots."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (romacs-sections-reset)
    (funcall insert)
    (goto-char (point-min))))

(defun romacs-tree--button ()
  "Where the first button on point's line starts, or nil."
  (if (button-at (pos-bol)) (pos-bol)
    (let ((next (next-single-char-property-change (pos-bol) 'button nil (pos-eol))))
      (and (button-at next) (< next (pos-eol)) next))))

(defun romacs-tree-open (&optional event)
  "Follow the link on point's line, or on mouse EVENT's.
With no link there fold or unfold its node, as a click on its mark does."
  (interactive (list last-nonmenu-event) romacs-tree-mode)
  (when (mouse-event-p event) (posn-set-point (event-end event)))
  (let ((section (or (romacs-sections-at) (user-error "Nothing on this line"))) (button (romacs-tree--button)))
    (cond ((and (mouse-event-p event) (get-text-property (point) 'romacs-tree-mark)) (romacs-sections-toggle))
          (button (push-button button))
          (t (funcall (or romacs-tree-open-function (lambda (_) (romacs-sections-toggle))) section)))))

(defvar-keymap romacs-tree-mode-map
  :doc "Keys of a tree, besides those of its sections."
  :parent romacs-sections-mode-map
  "RET" #'romacs-tree-open
  "<mouse-2>" #'romacs-tree-open
  "<follow-link>" 'mouse-face)

(define-derived-mode romacs-tree-mode romacs-sections-mode "Tree"
  "A tree whose nodes make their children as they open.
\\{romacs-tree-mode-map}"
  :interactive nil
  (setq-local truncate-lines t
              buffer-undo-list t))

(provide 'romacs-tree)
;;; romacs-tree.el ends here
