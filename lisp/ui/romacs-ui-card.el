;;; romacs-ui-card.el --- Cards and bubbles: text on one drawn box  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A card is ordinary text on a rounded box the GPU draws behind it:
;;
;;   `romacs-ui-block'   TEXT on a box, the `romacs-block' property as data
;;   `romacs-ui-card'    a head (icon, title, state, meta), a body, a footer
;;   `romacs-ui-cards'   cards side by side, stacking when narrow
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
(require 'romacs-truncate)
(autoload 'romacs-style-token "romacs-chrome")

(defconst romacs-ui-card--pad "  "
  "What a card's lines stand in from its box's left edge.")

(defconst romacs-ui-card--bleed 6
  "How far, in pixels, a card's box grows past its first and last rows:
half a blank line, so two cards one blank line apart do not touch.")

(defun romacs-ui-card-air (ascent)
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

(defun romacs-ui-box (&rest look)
  "The `romacs-block' of a box of LOOK, its plist, as :face, :edge, :rail,
:radius, :extent and :id: for an overlay, or a list that draws one.
:pad is the room it keeps free around its lines, in pixels: N on every
side, (SIDES . ENDS) beside them and over and under them, or (LEFT TOP
RIGHT BOTTOM).  It moves the text, so a box with a :pad and nothing to draw
is a margin.  An inline box keeps none, nor does a selection.  The box of
an overlay is drawn in place of the text's boxes under it, whose room stays:
no text moves unless that box has a :pad of its own, which then counts
instead.  A `:align-to' counts from the inside of the room."
  (cons 'romacs-block look))

(defun romacs-ui-block (text &rest look)
  "TEXT on one box of its own drawn behind it, of LOOK (`romacs-ui-box')."
  (romacs-ui-on-block text (apply #'romacs-ui-box look)))

;;;; Where a box shows

(defun romacs-ui-box--pads (box)
  "The room BOX keeps free around its lines, as (LEFT TOP RIGHT BOTTOM)."
  (pcase (plist-get (cdr box) :pad)
    ('nil '(0 0 0 0))
    ((and pad (pred numberp)) (list pad pad pad pad))
    ((and pads `(,_ ,_ ,_ ,_)) pads)
    (`(,sides . ,ends) (list sides ends sides ends))))

(defun romacs-ui-box--bounds (boxes body row column)
  "The place of the innermost of BOXES, `romacs-ui-box-place''s, or nil.
BODY is the text area, (LEFT TOP RIGHT BOTTOM), ROW the (TOP . HEIGHT) of the
line in it, and COLUMN how wide a column is."
  (pcase-let* ((look (cdar (last boxes)))
               (`(,_ ,over ,_ ,under) (romacs-ui-box--pads (car (last boxes))))
               (outer (mapcar #'romacs-ui-box--pads (butlast boxes)))
               (inset (lambda (key side)
                        (let ((size (or (plist-get look key) 0)))
                          (apply #'+ (truncate (if (consp size) (car size) (* size column)))
                                 (mapcar (lambda (pads) (nth side pads)) outer)))))
               (left (+ (nth 0 body) (funcall inset :left 0)))
               (right (- (nth 2 body) (funcall inset :inset-right 2)))
               (top (- (car row) over))
               (bottom (+ (car row) (cdr row) under)))
    (when (and (<= (nth 1 body) top) (<= bottom (nth 3 body)) (< left right))
      (list left top (- right left) (- bottom top) (plist-get look :radius)))))

(defun romacs-ui-box-place (at window)
  "Where WINDOW shows the box of the one line that begins AT, or nil unless
the whole of it is in view: (LEFT TOP WIDTH HEIGHT RADIUS), in pixels of its
frame.  Around another it is the innermost box, which does not :bleed.
A function that returns this is a `romacs-complete-position': a field drawn
in a page is then where its input opens."
  (when-let* ((boxes (get-text-property at 'romacs-block (window-buffer window)))
              (posn (posn-at-point at window)))
    (let* ((body (window-edges window t nil t))
           (line (window-default-line-height window))
           ;; What `line-spacing' has over the text, the odd pixel too.
           (over (ceiling (- line (cdr (posn-object-width-height posn))) 2)))
      (romacs-ui-box--bounds (if (eq (car boxes) 'romacs-block) (list boxes) boxes) body
                             (cons (- (+ (nth 1 body) (cdr (posn-x-y posn))) over) line)
                             (frame-char-width (window-frame window))))))

(cl-defun romacs-ui-tag (text &key look on face (edge t) (bleed '(0 . -1)))
  "TEXT in a small rounded box within its line, in LOOK, a tone: a state, or
a key and what it does.  Without one its text keeps its own faces, on the
surface of ON, the look of the card it is on: an edge and no fill.  FACE is
another surface, EDGE nil draws no outline, and BLEED is the box's, by
default a pixel inside its line, so that those of two rows do not touch."
  (let ((text (concat " " text " ")))
    (romacs-ui-block (if look (propertize text 'face (romacs-ui-card--ink look)) text)
                     :face (or face (romacs-ui-surface-face (or look on)))
                     :edge edge :radius 9 :extent 'inline :bleed bleed)))

(defun romacs-ui-card--padded (text &optional inset)
  "TEXT, its lines and those they wrap onto standing in from the box, which
stands INSET columns in from the window."
  ;; A space of no text is no higher than what it is before, a progress bar.
  (let ((pad (if inset `(space :width ,(+ inset (length romacs-ui-card--pad))) romacs-ui-card--pad)))
    (propertize text 'line-prefix pad 'wrap-prefix pad)))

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

(cl-defun romacs-ui-card-look (look &key id outline quiet inset (below romacs-ui-card--bleed))
  "The `romacs-block' of a card in LOOK: ID, OUTLINE, QUIET, INSET and BELOW as
`romacs-ui-card's.  A view gives it to a card's text to change its look."
  (let ((ink (romacs-ui-card--ink look)))
    `(romacs-block ,@(and id (list :id id))
                   ,@(and inset (list :left inset :inset-right inset))
                   :face ,(romacs-ui-surface-face (cond (outline 'muted) (quiet nil) (t look)))
                   :edge t
                   ,@(and ink (not outline) (not (eq look 'muted)) (list :rail ink))
                   :radius 8 :bleed (0 . (,romacs-ui-card--bleed . ,below)))))

(cl-defun romacs-ui-card (body &key head footer look id outline quiet inset airy (below romacs-ui-card--bleed))
  "BODY on a card: a rounded surface tinted toward LOOK, a tone of
`romacs-ui-surface-tones' or a face of `romacs-ui-who-faces', with a rail in
its colour; plain without one.  HEAD (`romacs-ui-card-head') is its first
line, FOOTER, muted, its last.  OUTLINE draws the edge alone, no surface
nor rail: what goes out, beside what comes in.  QUIET keeps the plain
surface beside LOOK's rail.  INSET stands the box and its lines that many
columns in from both edges of the window.  ID names the box where its
properties may be copied apart.  AIRY parts HEAD from the lines under it,
and FOOTER, less, from those above it.  BELOW is the pixels of the card
under its last row, more where that has buttons.  Ends in a newline; its caller
leaves a blank line above and below."
  (when airy
    (setq head (and head (concat head (romacs-ui-card-air 50))) footer (and footer (concat (romacs-ui-card-air 95) footer))))
  ;; A body that ends in a newline keeps it, with the looks it gave it.
  (let* ((ended (and body (string-suffix-p "\n" body)))
         (text (concat head (and head body "\n") body
                       (and footer (concat (and (or head body) (not ended) "\n")
                                           (romacs-ui--muted footer 'romacs-ui-card-note)))
                       (and (or footer (not ended)) "\n"))))
    (apply #'romacs-ui-block (romacs-ui-card--padded text inset)
           (cdr (romacs-ui-card-look look :id id :outline outline :quiet quiet :inset inset :below below)))))

(defconst romacs-ui-cards--max-depth 4
  "Most boxes `romacs-block' nests at one character (blocks.rs NESTED).")

(defun romacs-ui-cards--block-depth (text)
  "Maximum `romacs-block' nesting depth present inside TEXT."
  (let ((at 0) (len (length text)) (best 0))
    (while (< at len)
      (let* ((blk (get-text-property at 'romacs-block text))
             (depth (cond ((null blk) 0) ((eq (car blk) 'romacs-block) 1) (t (length blk)))))
        (when (> depth best) (setq best depth)))
      (setq at (next-single-property-change at 'romacs-block text len)))
    best))

(defun romacs-ui-cards--normalize (card)
  "CARD, a string, a list of lines or a plist, as a plist with :lines."
  (cond ((stringp card) (list :lines (split-string card "\n")))
        ((keywordp (car-safe card)) card)
        (t (list :lines card))))

(defun romacs-ui-cards-layout (count available &optional left gap min-width max-width cap)
  "Return (COLUMNS . CARD-WIDTH) for COUNT cards in AVAILABLE columns.
LEFT (default 2) is the horizontal margin, GAP (default 2) the space
between cards, MIN-WIDTH (default 28) the minimum column width before
stacking, MAX-WIDTH an optional column width cap, and CAP (default 3)
the maximum columns per row."
  (let* ((left (or left 2))
         (gap (or gap 2))
         (min-width (or min-width 28))
         (cap (max 1 (min romacs-ui-cards--max-depth (or cap 3))))
         (usable (max 8 (- available (* 2 left))))
         (cols (max 1 (min cap count)))
         (width (/ (- usable (* (1- cols) gap)) cols)))
    (while (and (> cols 1) (< width min-width))
      (setq cols (1- cols)
            width (/ (- usable (* (1- cols) gap)) cols)))
    (cons cols (max 8 (if max-width (min width max-width) width)))))

(defun romacs-ui-cards--fit-line (line width props)
  "Fit LINE within WIDTH columns, adding PROPS.
An image is kept whole, and so is a bar (`romacs-ui-progress'), which in
zoomed text has more of the frame's columns than the card has of its own."
  (let* ((line (or line ""))
         (shown (and (> (length line) 0) (get-text-property 0 'display line)))
         (image-p (or (eq (car-safe shown) 'image)
                      (and (eq (car-safe shown) 'space) (plist-get (cdr shown) :height))))
         (fit (if (or image-p (<= (string-width line) width))
                  line
                (romacs-truncate line width)))
         (out (if (and props (not image-p) (< (string-width fit) width))
                  (concat fit (make-string (- width (string-width fit)) ?\s))
                (copy-sequence fit))))
    (when props (add-text-properties 0 (length out) props out))
    out))

(defun romacs-ui-cards--row-boxes (cards row-idx col-w available left gap default-look default-id
                                         &optional scale)
  "Build the `romacs-block' descriptors for one horizontal row of CARDS.
When SCALE is a cons (CHAR-PX . BODY-PX), emit pixel `:left' and
`:inset-right' so cards stay aligned under `text-scale-mode'."
  (cl-loop for card in cards for i from 0
           for c-left = (+ left (* i (+ col-w gap)))
           for c-right = (+ c-left col-w)
           for face = (if (plist-get card :selected)
                          (romacs-ui-selected-face)
                        (romacs-ui-surface-face (or (plist-get card :look) default-look)))
           for cid = (or (plist-get card :id) (list (or default-id 'romacs-ui-cards) row-idx i))
           for b-left = (if scale (list (round (* c-left (car scale)))) c-left)
           for b-right = (if scale (list (max 0 (round (- (cdr scale) (* c-right (car scale))))))
                           (max 0 (- available c-right)))
           collect (list 'romacs-block :id cid :face face :edge t :radius 10
                         :left b-left :inset-right b-right
                         :bleed (cons 0 romacs-ui-card--bleed))))

(defun romacs-ui-cards--row (cards row-idx col-w available left gap default-look default-id
                                   &optional scale)
  "Render one horizontal row of CARDS, each COL-W columns wide."
  (let* ((boxes (romacs-ui-cards--row-boxes cards row-idx col-w available left gap
                                            default-look default-id scale))
         (vecs (mapcar (lambda (c) (vconcat (plist-get c :lines))) cards))
         (height (apply #'max 1 (mapcar #'length vecs)))
         (inner-w (max 4 (- (floor col-w) 4)))
         (lines nil))
    (dotimes (r height)
      (push (concat (cl-loop for card in cards for vec in vecs for i from 0
                             for c-left = (+ left (* i (+ col-w gap)))
                             for align = (if scale
                                             (list (round (* (+ c-left 2) (car scale))))
                                           (+ c-left 2))
                             for raw = (and (< r (length vec)) (aref vec r))
                             concat (concat
                                     (propertize " " 'display `(space :align-to ,align))
                                     (romacs-ui-cards--fit-line raw inner-w
                                                                (plist-get card :props))))
                    "\n")
            lines))
    (let ((text (apply #'concat (nreverse lines))))
      (dolist (box (nreverse boxes) text)
        (setq text (romacs-ui-on-block text box))))))

(defun romacs-ui-cards--text-scale ()
  "Return the active `text-scale-mode' factor in this buffer, or 1.0."
  (let ((amount (bound-and-true-p text-scale-mode-amount)))
    (if (and (bound-and-true-p text-scale-mode) (numberp amount) (/= amount 0))
        (expt (or (bound-and-true-p text-scale-mode-step) 1.2) amount)
      1.0)))

(defun romacs-ui-cards--scale ()
  "Return (CHAR-PX . BODY-PX) when the buffer is text-scaled, else nil."
  (let ((factor (romacs-ui-cards--text-scale)))
    (when (and (display-graphic-p) (not noninteractive) (/= factor 1.0))
      (let ((fw (frame-char-width))
            (px (window-body-width nil t)))
        (when (and fw px (> fw 0))
          (cons (max 1 (round (* fw factor))) px))))))

(defun romacs-ui-cards--box-width (layout available left gap max-width scale)
  "The columns of a card of LAYOUT, none left over: all are as wide.
In text of SCALE the columns are its window's, where AVAILABLE is all it has.
The rest is `romacs-ui-cards-layout''s."
  (let* ((window (if scale (/ (cdr scale) (float (car scale))) available))
         (columns (if (= (floor window) available) window available)))
    (if max-width (cdr layout)
      (max 8 (/ (- columns (* 2 left) (* gap (1- (car layout)))) (float (car layout)))))))

(cl-defun romacs-ui-cards (cards &key width (gap 2) (left 2) (min-width 28)
                                 max-width (max-columns 3) look id)
  "CARDS side by side on rounded boxes, stacking into rows when narrow.
Each element of CARDS is a list of lines, a string, or a plist with
`:lines' (and optional `:look', `:id', `:selected', and `:props' attached
to the card's text).  A character has at most four boxes, so there are at
most three cards a row when a card's text has a box, and none can hold text
that has four already.  Avoid rules and table rows inside these cards.
WIDTH is the container width in columns (default `window-body-width').
Stacked rows are separated by a blank line; the caller leaves a blank
line above and below the returned text."
  (when cards
    (let* ((norm (mapcar #'romacs-ui-cards--normalize cards))
           (inner (apply #'max 0
                         (mapcar (lambda (c)
                                   (apply #'max 0
                                          (mapcar #'romacs-ui-cards--block-depth
                                                  (plist-get c :lines))))
                                 norm)))
           (cap (if (>= inner romacs-ui-cards--max-depth)
                    (error "A card's text has %d boxes in one another: no room for its own" inner)
                  (max 1 (min (or max-columns 3) (- romacs-ui-cards--max-depth inner)))))
           (scale (romacs-ui-cards--scale))
           (available (or width (if scale (/ (cdr scale) (car scale)) (window-body-width))))
           (layout (romacs-ui-cards-layout (length norm) available left gap
                                           min-width max-width cap))
           (cols (car layout))
           (col-w (romacs-ui-cards--box-width layout available left gap max-width scale))
           (rows nil)
           (row-idx 0))
      (while norm
        (push (romacs-ui-cards--row (seq-take norm cols) row-idx col-w
                                    available left gap look id scale)
              rows)
        (setq norm (nthcdr cols norm)
              row-idx (1+ row-idx)))
      (string-join (nreverse rows) "\n"))))

(defun romacs-ui-card--with-face (block face)
  "Return a copy of single `romacs-block' spec BLOCK with `:face' set to FACE."
  (cons 'romacs-block (plist-put (copy-sequence (cdr block)) :face face)))

(defun romacs-ui-cards-highlight (block index)
  "Return `romacs-ui-cards' row BLOCK with card INDEX selected."
  (let ((face (romacs-ui-selected-face)))
    (if (eq (car-safe block) 'romacs-block)
        (if (zerop index) (romacs-ui-card--with-face block face) block)
      (cl-loop for b in block for i from 0
               collect (if (= i index) (romacs-ui-card--with-face b face) b)))))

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

;;;; A page's

(defconst romacs-ui-spaces '((xs . 6) (s . 8) (m . 12) (l . 16) (xl . 24))
  "The pixels of each space a page has between and inside its boxes.")

(defun romacs-ui-space (name)
  "The pixels of the space NAME, of `romacs-ui-spaces'."
  (or (cdr (assq name romacs-ui-spaces)) (error "No space is called %S" name)))

(defun romacs-ui-field (line id around &optional columns)
  "LINE, a whole one, as a field to type in, a box that ID names.
AROUND is the room round it, as `:pad' in `romacs-ui-box', and COLUMNS what
the box stands in from the sides besides."
  (romacs-ui-block
   (apply #'romacs-ui-block line :id id :face 'romacs-ui-surface :edge t :radius 14
          :pad (cons (romacs-ui-space 'l) (romacs-ui-space 'm))
          (and columns (list :left columns :inset-right columns)))
   :id (list 'around id) :pad around))

(defun romacs-ui-field-mark ()
  "What the line of a field to search in begins with, typed in or not."
  (concat (or (romacs-icon 'search 'romacs-ui-accent) "/") "  "))

(defun romacs-ui-at-right (note unit &rest margins)
  "NOTE, which ends a line, at the right edge of its box in each window.
UNIT is how wide a column of the text is and MARGINS what is kept free after
it, all as `:align-to' has them.  One that is too long wraps."
  (concat (propertize "· " 'display `(space :align-to (- right (,(string-width note) . ,unit) ,@margins))) note))

(defconst romacs-ui-row-room '(14 . 4)
  "The pixels a row of a card keeps free inside its outline, (SIDES . ENDS).
An icon is drawn up to two past its place, and stands clear of it by the rest.")

(defun romacs-ui-rows-card (id)
  "The `romacs-block' of a card, which ID names, of rows (`romacs-ui-inner-row').
Their boxes stand in from its edge a little, on all sides alike."
  (romacs-ui-box :id id :face 'romacs-ui-surface :edge t :radius 10 :pad (romacs-ui-space 'xs)))

(defun romacs-ui-inner-row (id &optional face edge)
  "The `romacs-block' of the row ID of a `romacs-ui-rows-card': the room it
keeps free around its text.  In FACE, outlined with EDGE, the box over all of
that for an overlay: it keeps none, so nothing moves."
  ;; Each has a surface, the card's: that of an overlay lies where it is.
  (apply #'romacs-ui-box :id id :radius 7 :face (or face 'romacs-ui-surface) (if face (list :edge edge) (list :pad romacs-ui-row-room))))

(defun romacs-ui-item-chip (id face &optional edge)
  "The `romacs-block' of the chip ID, something to open, in FACE and outlined
with EDGE."
  (romacs-ui-box :id id :face face :edge edge :radius 9 :extent 'inline :bleed '(0 . -3)))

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
hairline under it, as wide as its text, midway between its letters and the
next row's.  Each call is another row."
  (list 'romacs-block :radius 0 :extent 'fit :bleed '(0 . (0 . 2)) :rule 'romacs-ui-table-surface))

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
