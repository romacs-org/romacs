;;; romacs-ui-card.el --- Cards and bubbles: text on one drawn box  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A card is ordinary text on a rounded box the GPU draws behind it:
;;
;;   `romacs-ui-block'   TEXT on a box, the `romacs-block' property as data
;;   `romacs-ui-card'    a head (icon, title, state, meta), a body, a footer
;;   `romacs-ui-bubble'  a short message on a box as wide as its words
;;
;; The box is a property of the whole stretch, one record however many
;; lines it has: no face marks its lines, no character draws its edge.  So
;; a card costs a view what its words cost, and copying, searching or
;; reading it as an agent does gives the words alone.  The room inside it
;; is `line-prefix' and `wrap-prefix'; the room above and below is the box
;; growing into the blank lines around it, which its caller leaves.
;; Batch shows the text.

;;; Code:

(require 'romacs-ui)

(defconst romacs-ui-card--pad "  "
  "What a card's lines stand in from its box's left edge.")

(defconst romacs-ui-card--bleed '(0 . 6)
  "How far, in pixels, a card's box grows past its rows: (SIDES . ENDS).
Half a blank line, so two cards one blank line apart do not touch.")

(defun romacs-ui-block (text &rest look)
  "TEXT on one box drawn behind it: LOOK is `romacs-block's plist, as :face,
:edge, :rail, :radius, :extent and :id.  A box TEXT has already is drawn
on this one."
  (let ((text (copy-sequence text)) (at 0) (block (cons 'romacs-block look)))
    (while (< at (length text))
      (let ((inner (get-text-property at 'romacs-block text))
            (next (next-single-property-change at 'romacs-block text (length text))))
        (put-text-property at next 'romacs-block
                           (cond ((null inner) block)
                                 ((eq (car inner) 'romacs-block) (list block inner))
                                 (t (cons block inner)))
                           text)
        (setq at next)))
    text))

(defun romacs-ui-card--padded (text)
  "TEXT, its lines and those they wrap onto standing in from the box."
  (propertize text 'line-prefix romacs-ui-card--pad 'wrap-prefix romacs-ui-card--pad))

(defun romacs-ui-card--ink (look)
  "The text face of LOOK, a tone or a hue face; nil for none."
  (cond ((null look) nil)
        ((memq look romacs-ui-surface-tones) (if (eq look 'note) 'romacs-ui-callout-rail-note
                                               (intern (format "romacs-ui-%s" look))))
        (t look)))

(defun romacs-ui-card--meta (meta)
  "META, muted, at a card's right edge."
  (concat (propertize " " 'display `(space :align-to (- right ,(+ 2 (string-width meta)))))
          (romacs-ui--muted meta 'romacs-ui-rule-label)))

(cl-defun romacs-ui-card-head (title &key look icon state state-tone meta)
  "A card's head line: ICON (a string or a `romacs-icon' role), TITLE bold in
LOOK's colour, STATE as a pill in STATE-TONE, or muted words without one,
and META at the right."
  (let ((ink (romacs-ui-card--ink look)))
    (concat (romacs-ui--icon (if (and ink (stringp icon)) (propertize icon 'face ink) icon) ink)
            (propertize title 'face (if ink (list 'bold ink) 'bold))
            (cond ((or (null state) (string-empty-p state)) "")
                  (state-tone (concat "  " (romacs-ui-pill state :tone state-tone)))
                  (t (concat "  " (propertize state 'face 'romacs-ui-rule-label))))
            (if meta (romacs-ui-card--meta meta) ""))))

(cl-defun romacs-ui-card-look (look &key id outline column)
  "The `romacs-block' of a card in LOOK: ID, OUTLINE and COLUMN as
`romacs-ui-card's.  A view gives it to a card's text to change its look."
  (let ((ink (romacs-ui-card--ink look)))
    `(romacs-block ,@(and id (list :id id)) ,@(and column (list :left column))
                   :face ,(romacs-ui-surface-face (if outline 'muted look)) :edge t
                   ,@(and ink (not outline) (not (eq look 'muted)) (list :rail ink))
                   :radius 8 :bleed ,romacs-ui-card--bleed)))

(cl-defun romacs-ui-card (body &key head footer look id outline column)
  "BODY on a card: a rounded surface tinted toward LOOK, a tone of
`romacs-ui-surface-tones' or a face of `romacs-ui-hue-faces', with a rail in
its colour; plain without one.  HEAD (`romacs-ui-card-head') is its first
line, FOOTER, muted, its last.  OUTLINE draws the edge alone, no surface
nor rail: what goes out, beside what comes in.  COLUMN stands the box in
from the left, its lines written from there by the caller.  ID names the
box where its properties may be copied apart.  Ends in a newline; its
caller leaves a blank line above and below."
  (let ((text (concat (string-join (delq nil (list head (and body (string-trim-right body "\n"))
                                                   (and footer (romacs-ui--muted footer 'romacs-ui-rule-label))))
                                   "\n")
                      "\n")))
    (apply #'romacs-ui-block (if column text (romacs-ui-card--padded text))
           (cdr (romacs-ui-card-look look :id id :outline outline :column column)))))

(cl-defun romacs-ui-bubble (text &key look id)
  "TEXT on a rounded box as wide as its longest line, tinted toward LOOK as a
card is.  ID is as `romacs-ui-card's.  Ends in a newline."
  (apply #'romacs-ui-block (romacs-ui-card--padded (concat (string-trim-right text "\n") "\n"))
         `(,@(and id (list :id id)) :face ,(romacs-ui-surface-face look) :edge t
           :radius 10 :extent fit :bleed (14 . 6))))

(provide 'romacs-ui-card)
;;; romacs-ui-card.el ends here
