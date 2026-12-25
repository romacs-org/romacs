;;; romacs-ui-card.el --- Cards and bubbles: text on one drawn box  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A card is ordinary text on a rounded box the GPU draws behind it:
;;
;;   `romacs-ui-block'   TEXT on a box, the `romacs-block' property as data
;;   `romacs-ui-card'    a head (icon, title, state, meta), a body, a footer
;;   `romacs-ui-bubble'  a short message on a box as wide as its words
;;   `romacs-ui-tag'     a state, or a key and its action, within a line
;;   `romacs-ui-table-box' a table's card, `romacs-ui-table-row' a row in it
;;   `romacs-ui-ruled-row' a row of a table on none, a hairline under it
;;   `romacs-ui-row-box'  a row of a list, or a section's heading
;;   `romacs-ui-band'     a row's whole lines, square or as a layer's
;;   `romacs-ui-selection' either, as the selected one: it moves
;;   `romacs-ui-box-code' the one look of a block of code, in an edited file,
;;                       and `romacs-ui-box-shown-code' in a view
;;
;; The box is a property of the whole stretch, one record however many
;; lines it has: no face marks its lines, no character draws its edge.  So
;; a card costs a view what its words cost, and copying, searching or
;; reading it as an agent does gives the words alone.  The room inside it
;; is `line-prefix' and `wrap-prefix'; the room above and below is the box
;; growing into the blank lines around it, which its caller leaves.
;; Batch shows the text.
;; A header or mode line draws no box: a badge there is a pill or a chip
;; of lisp/ui/romacs-ui.el, drawn by its face.

;; A view says which of these it shows.  How far a box grows, how round it
;; is and where its lines go is decided here alone.

;;; Code:

(require 'romacs-ui)
(autoload 'romacs-style-token "romacs-chrome")

(defconst romacs-ui-card--pad "  "
  "What a card's lines stand in from its box's left edge.")

(defconst romacs-ui-card--bleed 6
  "How far, in pixels, a card's box grows past its first and last rows:
half a blank line, so two cards one blank line apart do not touch.")

(defun romacs-ui-card--air (ascent)
  "A space a pixel wide and a line high, ASCENT percent of it over the text's
baseline: more than text has makes its line taller above, less below."
  (propertize " " 'display `(space :width (1) :height 1.0 :ascent ,ascent)))

(defun romacs-ui-on-block (text block)
  "TEXT on BLOCK, the very `romacs-block' value of the box it joins.
The boxes TEXT has already are drawn on it."
  (let* ((end (length text))
         (at (text-property-not-all 0 end 'romacs-block nil text))
         (on (propertize text 'romacs-block block)))
    (while at
      (let ((inner (get-text-property at 'romacs-block text))
            (next (next-single-property-change at 'romacs-block text end)))
        (put-text-property at next 'romacs-block (if (eq (car inner) 'romacs-block) (list block inner) (cons block inner)) on)
        (setq at (text-property-not-all next end 'romacs-block nil text))))
    on))

(defun romacs-ui-block (text &rest look)
  "TEXT on one box of its own drawn behind it: LOOK is `romacs-block's plist,
as :face, :edge, :rail, :radius, :extent and :id."
  (romacs-ui-on-block text (cons 'romacs-block look)))

(cl-defun romacs-ui-tag (text &key look on)
  "TEXT in a small rounded box within its line, in LOOK, a tone: a state, or
a key and what it does.  Without one its text keeps its own faces, on the
surface of ON, the look of the card it is on: an edge and no fill."
  (let ((text (concat " " text " ")))
    (romacs-ui-block (if look (propertize text 'face (romacs-ui-card--ink look)) text)
                     :face (romacs-ui-surface-face (or look on)) :edge t :radius 9 :extent 'inline
                     ;; So that those of two rows, one over the other, do not touch.
                     :bleed '(0 . -1))))

(defun romacs-ui-card--padded (text)
  "TEXT, its lines and those they wrap onto standing in from the box."
  (propertize text 'line-prefix romacs-ui-card--pad 'wrap-prefix romacs-ui-card--pad))

(defun romacs-ui-card--ink (look)
  "The text face of LOOK, a tone or a hue face; nil for none."
  (or (cadr (assq look romacs-ui-looks)) look))

(defun romacs-ui-card--meta (meta)
  "META, muted, at a card's right edge."
  (concat (propertize " " 'display `(space :align-to (- right ,(+ 2 (string-width meta)))))
          (romacs-ui--muted meta 'romacs-ui-card-note)))

(cl-defun romacs-ui-card-head (title &key look icon state state-tone meta)
  "A card's head line: ICON (a string or a `romacs-icon' role), TITLE bold in
LOOK's colour, STATE as a tag in STATE-TONE, or muted words without one,
and META at the right."
  (let ((ink (romacs-ui-card--ink look)))
    (concat (romacs-ui--icon (if (and ink (stringp icon)) (propertize icon 'face ink) icon) ink)
            (propertize title 'face (if ink (list 'bold ink) 'bold))
            (cond ((member state '(nil "")) "")
                  (state-tone (concat "  " (romacs-ui-tag state :look state-tone)))
                  (t (concat "  " (propertize state 'face 'romacs-ui-card-note))))
            (if meta (romacs-ui-card--meta meta) ""))))

(cl-defun romacs-ui-card-look (look &key id outline column)
  "The `romacs-block' of a card in LOOK: ID, OUTLINE and COLUMN as
`romacs-ui-card's.  A view gives it to a card's text to change its look."
  (let ((ink (romacs-ui-card--ink look)))
    `(romacs-block ,@(and id (list :id id)) ,@(and column (list :left column :inset-right '(10)))
                   :face ,(romacs-ui-surface-face (if outline 'muted look)) :edge t
                   ,@(and ink (not outline) (not (eq look 'muted)) (list :rail ink))
                   :radius 8 :bleed ,(cons (if column 10 0) romacs-ui-card--bleed))))

(cl-defun romacs-ui-card (body &key head footer look id outline column airy)
  "BODY on a card: a rounded surface tinted toward LOOK, a tone of
`romacs-ui-surface-tones' or a face of `romacs-ui-who-faces', with a rail in
its colour; plain without one.  HEAD (`romacs-ui-card-head') is its first
line, FOOTER, muted, its last.  OUTLINE draws the edge alone, no surface
nor rail: what goes out, beside what comes in.  COLUMN stands the box in
from the left, its lines written from there by the caller.  ID names the
box where its properties may be copied apart.  AIRY parts HEAD from the
lines under it, and FOOTER, less, from those above it.  Ends in a newline; its
caller leaves a blank line above and below."
  (when airy
    (setq head (and head (concat head (romacs-ui-card--air 50))) footer (and footer (concat (romacs-ui-card--air 95) footer))))
  (let ((text (concat (string-join (delq nil (list head (and body (string-trim-right body "\n"))
                                                   (and footer (romacs-ui--muted footer 'romacs-ui-card-note))))
                                   "\n")
                      "\n")))
    (apply #'romacs-ui-block (if column text (romacs-ui-card--padded text))
           (cdr (romacs-ui-card-look look :id id :outline outline :column column)))))

(cl-defun romacs-ui-bubble (text &key look id column)
  "TEXT on a rounded box as wide as its longest line, tinted toward LOOK as
a card is.  With COLUMN, where its caller starts its lines, the box stands
round them there, no taller than its rows: words above would cut its edge.
ID is as `romacs-ui-card's.  Ends in a newline."
  (let ((text (concat (string-trim-right text "\n") "\n")))
    (apply #'romacs-ui-block (if column text (romacs-ui-card--padded text))
           `(,@(and id (list :id id)) :face ,(romacs-ui-surface-face look) :edge t :radius 10 :extent fit
             ;; Its left edge on the text's, as a card's is.
             :left ,(or column '(14)) :bleed (14 . ,(if column 0 romacs-ui-card--bleed))))))

;;;; Rows

(cl-defun romacs-ui-table-box (columns &key (face 'romacs-ui-table-surface) left filled)
  "The `romacs-block' of a whole table in FACE: a card with a hairline down
at each of COLUMNS, and starting at LEFT, both in the units of `:left'.
Its rows are FILLED when some are drawn in a face of their own: they then
go from edge to edge of it, else it leaves air over the first."
  `(romacs-block :face ,face :edge t :radius 8 :extent fit ,@(and left (list :left left)) :columns ,columns
                 :bleed (0 . ,(if filled '(0 . 3) romacs-ui-card--bleed))))

(cl-defun romacs-ui-table-row (table &key fill ruled)
  "The `romacs-block' of one row of TABLE, a `romacs-ui-table-box': on the
table's own card, drawn in the face FILL, with a hairline under it when
RULED.  Each call is another row, so give one value to a whole row."
  (cl-flet ((box (&rest look) `(romacs-block :radius 0 :extent fit :left ,(plist-get (cdr table) :left) ,@look)))
    ;; A fill grows as the table does.  Over the next row's text none does,
    ;; so the last one alone goes on to the card's foot.
    (if (not (or fill ruled)) table
      `(,table ,@(and fill (list (box :face fill :bleed (plist-get (cdr table) :bleed))))
               ,@(and ruled (list (box :rule (plist-get (cdr table) :face))))))))

(defun romacs-ui-ruled-row ()
  "The `romacs-block' of one row of a table that stands on no card: a
hairline under it, as wide as its text.  Each call is another row."
  (list 'romacs-block :radius 0 :extent 'fit :rule 'romacs-ui-table-surface))

(defface romacs-ui-row-tall '((t :height 1.4))
  "The face of a space that makes its line taller below its text: the air
in a card's box and between two of them."
  :group 'romacs-ui)

(cl-defun romacs-ui-row-box (id face &key edge card on-card spaced)
  "The `romacs-block' of the row ID of a list in FACE, outlined with EDGE.
A CARD, whose last line is taller (`romacs-ui-row-tall'), stands clear of
the next row's; the box of a plain row takes the whole of its last line,
for letters that go below it.  ON-CARD it is a row of a card, and stands in
from that one's sides.  A row SPACED starts with a blank line, which its box
leaves out."
  (let ((above (- (if card 0 -1) (if spaced (default-line-height) 0)))
        (below (if card -8 0)))
    `(romacs-block :id ,id :face ,face :edge ,edge :radius 8 :bleed (,(if on-card (- romacs-ui-card--bleed) 0) . ,(cons above below)))))

(defun romacs-ui-band (id face &optional round)
  "The `romacs-block' of the row ID as FACE's background across its lines
shows it: from side to side, with no edge, and corners only when ROUND,
as a layer's row has them, for text that stands in from its side."
  (list 'romacs-block :id id :face face :radius (if round (romacs-style-token :radius-band) 0)))

(defun romacs-ui-selection (block)
  "BLOCK, a row's box or a tile's (`:extent inline'), as the selected one's.
On an overlay it lies on the row's own card, and as it goes to another
`:id', the row it leaves glows a while, as the theme's `:motion-selection'
says."
  (append block '(:motion selection)))

;;;; Code, in a buffer

(defun romacs-ui-code-box (left &optional face id marked)
  "The `romacs-block' of code whose text starts LEFT columns in, in FACE
instead of `romacs-ui-code-surface', with ID.  Its text stands in from it
by `romacs-ui-card--pad', but for code MARKED, with a quote's or an item's
mark right beside it: there it leaves the mark out."
  (let ((edge (max 0 (- left (length romacs-ui-card--pad)))))
    `(romacs-block ,@(and id (list :id id)) :face ,(or face 'romacs-ui-code-surface) :radius 8
                   ,@(cond (marked `(:left ,left :inset-right (8) :bleed (8 . 4)))
                           ;; Code moved in has no `:left': its box tells it
                           ;; from code that stands two columns in itself.
                           ((zerop left) '(:bleed (0 . 4)))
                           (t `(:left ,edge :bleed (0 . 4)))))))

(defun romacs-ui-box-shown-code (beg end left &optional marked)
  "Stand BEG..END of the current buffer, the whole lines of a block of code
shown and not edited, on a box of its own.  Its text starts LEFT columns
in, MARKED or not (`romacs-ui-code-box'); at the left edge it is moved in
from the box."
  (let ((pad (and (zerop left) romacs-ui-card--pad)))
    (add-text-properties beg end `(romacs-block ,(romacs-ui-code-box left nil nil marked) line-prefix ,pad wrap-prefix ,pad))))

(defconst romacs-ui-card--code-pad `(space :width ,(length romacs-ui-card--pad))
  "What code at the left edge stands in from its box in an edited file.
The width of `romacs-ui-card--pad', and a value of the box's own: a prefix
like this is taken off with the box, a string is someone else's and stays.")

(defun romacs-ui-card--same-p (beg end key value)
  "Whether KEY is VALUE all through BEG..END."
  (and (equal (get-text-property beg key) value)
       (= (next-single-property-change beg key nil end) end)))

(defun romacs-ui-card--unpad (beg end)
  "Take `romacs-ui-card--code-pad' off BEG..END, and no other prefix."
  (dolist (key '(line-prefix wrap-prefix))
    (let ((at beg))
      (while (setq at (text-property-not-all at end key nil))
        (let ((next (next-single-property-change at key nil end)))
          (when (equal (get-text-property at key) romacs-ui-card--code-pad)
            (remove-text-properties at next (list key nil)))
          (setq at next))))))

(defun romacs-ui-card--prefixed-p (pos)
  "Whether the line at POS stands in already, by a prefix not a box's."
  (not (member (or (get-text-property pos 'line-prefix) line-prefix) `(nil "" ,romacs-ui-card--code-pad))))

(defun romacs-ui-box-code (beg end left &optional face marked)
  "Stand BEG..END of the current buffer, a block of code in an edited file,
on a box in FACE, writing it only where it is not there.  Its text starts
LEFT columns in, MARKED or not (`romacs-ui-code-box').  At the left edge
it is shown moved in from the box, unless its lines have a prefix that
does so.  END is before the last line break: a fold ending there leaves
that on its heading's line, and no two boxes touch.  So all have one ID,
and a box Font Lock's worker hands over in pieces is one."
  (when (< beg end)
    (let ((block (romacs-ui-code-box left face 'code marked))
          (pad (and (zerop left) (not (romacs-ui-card--prefixed-p beg)) romacs-ui-card--code-pad)))
      (unless (and (romacs-ui-card--same-p beg end 'romacs-block block)
                   (or (> left 0)
                       (and pad (romacs-ui-card--same-p beg end 'line-prefix pad)
                            (romacs-ui-card--same-p beg end 'wrap-prefix pad))))
        (unless pad (romacs-ui-card--unpad beg end))
        (add-text-properties beg end `(romacs-block ,block ,@(and pad (list 'line-prefix pad 'wrap-prefix pad))))))))

(defun romacs-ui-code-at (pos)
  "The look of the box `romacs-ui-box-code' put at POS, or nil."
  (let ((block (get-text-property pos 'romacs-block)))
    (and (eq (car block) 'romacs-block) (eq (plist-get (cdr block) :id) 'code) (cdr block))))

(defun romacs-ui-join-code (beg end)
  "Stand the lines BEG..END on the box of the code right above them."
  (let ((look (romacs-ui-code-at (1- beg))))
    (romacs-ui-box-code beg end
                        (if (equal (get-text-property (1- beg) 'line-prefix) romacs-ui-card--code-pad) 0
                          (+ (or (plist-get look :left) 0) (length romacs-ui-card--pad)))
                        (plist-get look :face))))

(defun romacs-ui-unbox-code (beg end &optional shown)
  "Take the boxes of `romacs-ui-box-code' off BEG..END, or with SHOWN those
of `romacs-ui-box-shown-code', and the room they gave their text."
  (while (setq beg (text-property-not-all beg end 'romacs-block nil))
    (let ((next (next-single-property-change beg 'romacs-block nil end))
          (look (cdr-safe (get-text-property beg 'romacs-block))))
      (cond (shown
             (when (eq (plist-get look :face) 'romacs-ui-code-surface)
               (remove-text-properties beg next '(romacs-block nil line-prefix nil wrap-prefix nil))))
            ((eq (plist-get look :id) 'code)
             (remove-text-properties beg next '(romacs-block nil))
             ;; One round its text's own indentation gave it no room.
             (unless (plist-get look :left) (romacs-ui-card--unpad beg next))))
      (setq beg next))))

(provide 'romacs-ui-card)
;;; romacs-ui-card.el ends here
