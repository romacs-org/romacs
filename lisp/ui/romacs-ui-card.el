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
;;   `romacs-ui-row-box'  a row of a list, or a section's heading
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

(defconst romacs-ui-card--pad "  "
  "What a card's lines stand in from its box's left edge.")

(defconst romacs-ui-card--bleed 6
  "How far, in pixels, a card's box grows past its first and last rows:
half a blank line, so two cards one blank line apart do not touch.")

(defun romacs-ui-on-block (text block)
  "TEXT on BLOCK, the very `romacs-block' value of the box it joins.
The boxes TEXT has already are drawn on it."
  (let ((text (copy-sequence text)) (at 0))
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

(defun romacs-ui-block (text &rest look)
  "TEXT on one box of its own drawn behind it: LOOK is `romacs-block's plist,
as :face, :edge, :rail, :radius, :extent and :id."
  (romacs-ui-on-block text (cons 'romacs-block look)))

(cl-defun romacs-ui-tag (text &key look on (edge t) face)
  "TEXT in a small rounded box within its line, in LOOK, a tone: a state, or
a key and what it does.  Without one its text keeps its own faces, on the
surface of ON, the look of the card it is on (or FACE when given).  With
EDGE nil, draws a soft fill alone without an outline.  Inset 3 px top and
bottom so adjacent rows of tags keep clear air."
  (let ((text (concat " " text " ")))
    (romacs-ui-block (if look (propertize text 'face (romacs-ui-card--ink look)) text)
                     :face (or face (romacs-ui-surface-face (or look on)))
                     :edge edge :radius 9 :extent 'inline :bleed '(0 . -3))))

(defun romacs-ui-card--padded (text)
  "TEXT, its lines and those they wrap onto standing in from the box."
  (propertize text 'line-prefix romacs-ui-card--pad 'wrap-prefix romacs-ui-card--pad))

(defun romacs-ui-card--ink (look)
  "The text face of LOOK, a tone or a hue face; nil for none."
  (cond ((null look) nil)
        ((memq look romacs-ui-surface-tones) (intern (format "romacs-ui-%s" look)))
        (t look)))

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

(cl-defun romacs-ui-card-look (look &key id outline column quiet inset)
  "The `romacs-block' of a card in LOOK: ID, OUTLINE, COLUMN, QUIET and INSET
as `romacs-ui-card's.  A view gives it to a card's text to change its look."
  (let ((ink (romacs-ui-card--ink look)))
    `(romacs-block ,@(and id (list :id id))
                   ,@(cond (column (list :left column :inset-right '(10)))
                           (inset (list :left inset :inset-right inset)))
                   :face ,(romacs-ui-surface-face (cond (outline 'muted) (quiet nil) (t look)))
                   :edge t
                   ,@(and ink (not outline) (not (eq look 'muted)) (list :rail ink))
                   :radius 8 :bleed ,(cons (if column 10 0) romacs-ui-card--bleed))))

(cl-defun romacs-ui-card (body &key head footer look id outline column quiet inset)
  "BODY on a card: a rounded surface tinted toward LOOK, a tone of
`romacs-ui-surface-tones' or a face of `romacs-ui-who-faces', with a rail in
its colour; plain without one.  HEAD (`romacs-ui-card-head') is its first
line, FOOTER, muted, its last.  OUTLINE draws the edge alone, no surface
nor rail: what goes out, beside what comes in.  QUIET keeps the neutral
card surface while keeping LOOK's left rail.  INSET stands the box INSET
columns in from both window edges and indents its lines to match.  COLUMN
stands the box in from the left, its lines written from there by the caller.
ID names the box where its properties may be copied apart.  Ends in a
newline; its caller leaves a blank line above and below."
  (let* ((pad-w (+ (or inset 0) (length romacs-ui-card--pad)))
         (pad (if (display-graphic-p) `(space :width ,pad-w) (make-string pad-w ?\s)))
         (text (concat (string-join
                        (delq nil (list head
                                        (and body (string-trim-right body "\n"))
                                        (and footer (romacs-ui--muted footer 'romacs-ui-card-note))))
                        "\n")
                       "\n")))
    (apply #'romacs-ui-block
           (if column text (propertize text 'line-prefix pad 'wrap-prefix pad))
           (cdr (romacs-ui-card-look look :id id :outline outline :column column
                                     :quiet quiet :inset inset)))))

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
  "Normalize CARD into a plist with :lines (prepending :cover if given)."
  (let* ((plist (cond ((stringp card) (list :lines (split-string card "\n")))
                      ((and (consp card) (keywordp (car card))) card)
                      (t (list :lines card))))
         (lines (plist-get plist :lines))
         (cover (plist-get plist :cover)))
    (list :lines (if cover (cons cover lines) lines)
          :look (plist-get plist :look)
          :id (plist-get plist :id)
          :selected (plist-get plist :selected)
          :props (plist-get plist :props))))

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
  "Fit LINE within WIDTH columns, keeping image displays intact and adding PROPS."
  (let* ((line (or line ""))
         (image-p (and (> (length line) 0)
                       (eq (car-safe (get-text-property 0 'display line)) 'image)))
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
  (let* ((n (length cards))
         (span (+ left (* n col-w) (* (max 0 (1- n)) gap)))
         (flush-right (<= (abs (- (- available left) span)) n)))
    (cl-loop for card in cards for i from 0
             for c-left = (+ left (* i (+ col-w gap)))
             for c-right = (if (and flush-right (= i (1- n)))
                               (- available left)
                             (+ c-left col-w))
             for face = (if (plist-get card :selected)
                            (romacs-ui-selected-face)
                          (romacs-ui-surface-face (or (plist-get card :look) default-look)))
             for cid = (or (plist-get card :id) (list (or default-id 'romacs-ui-cards) row-idx i))
             for b-left = (if scale (list (* c-left (car scale))) c-left)
             for b-right = (if scale (list (max 0 (- (cdr scale) (* c-right (car scale)))))
                             (max 0 (- available c-right)))
             collect (list 'romacs-block :id cid :face face :edge t :radius 10
                           :left b-left :inset-right b-right
                           :bleed (cons 0 romacs-ui-card--bleed)))))

(defun romacs-ui-cards--row (cards row-idx col-w available left gap default-look default-id
                                   &optional scale)
  "Render one horizontal row of CARDS, each COL-W columns wide."
  (let* ((boxes (romacs-ui-cards--row-boxes cards row-idx col-w available left gap
                                            default-look default-id scale))
         (vecs (mapcar (lambda (c) (vconcat (plist-get c :lines))) cards))
         (height (apply #'max 1 (mapcar #'length vecs)))
         (inner-w (max 4 (- col-w 4)))
         (lines nil))
    (dotimes (r height)
      (push (concat (cl-loop for card in cards for vec in vecs for i from 0
                             for c-left = (+ left (* i (+ col-w gap)))
                             for align = (if scale
                                             (list (* (+ c-left 2) (car scale)))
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

(cl-defun romacs-ui-cards (cards &key width (gap 2) (left 2) (min-width 28)
                                 max-width (max-columns 3) look id)
  "CARDS side by side on rounded boxes, stacking into rows when narrow.
Each element of CARDS is a list of lines, a string, or a plist with
`:lines' (and optional `:cover' prepended above `:lines', `:look', `:id',
`:selected', and `:props' attached to the card's text).  Enforces the
4-box `romacs-block' limit per character (at most 3 cards per row when
any card holds an inner tag or box; avoid rules and table rows inside
these cards).  WIDTH is the container width in columns (default
`window-body-width').  Stacked rows are separated by a blank line; the
caller leaves a blank line above and below the returned text."
  (when cards
    (let* ((norm (mapcar #'romacs-ui-cards--normalize cards))
           (inner (apply #'max 0
                         (mapcar (lambda (c)
                                   (apply #'max 0
                                          (mapcar #'romacs-ui-cards--block-depth
                                                  (plist-get c :lines))))
                                 norm)))
           (cap (max 1 (min romacs-ui-cards--max-depth
                            (or max-columns 3)
                            (- romacs-ui-cards--max-depth inner))))
           (scale (romacs-ui-cards--scale))
           (available (or width (if scale (/ (cdr scale) (car scale)) (window-body-width))))
           (layout (romacs-ui-cards-layout (length norm) available left gap
                                           min-width max-width cap))
           (cols (car layout))
           (col-w (cdr layout))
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

(cl-defun romacs-ui-row-box (id face &key edge rail spaced left inset-right bleed extent radius)
  "The `romacs-block' of the row ID of a list in FACE, outlined with EDGE.
It stands clear of the next row's.  RAIL draws a thin left accent bar in
that face.  A row SPACED starts with a blank line, which its box leaves out.
LEFT and INSET-RIGHT inset the box horizontally; BLEED, EXTENT and RADIUS
override the defaults."
  `(romacs-block :id ,id :face ,face :edge ,edge
                 ,@(and rail (list :rail rail))
                 :radius ,(or radius 8)
                 ,@(and extent (list :extent extent))
                 ,@(and left (list :left left))
                 ,@(and inset-right (list :inset-right inset-right))
                 :bleed ,(or bleed (cons 0 (if spaced (cons (- 1 (default-line-height)) 0) '(-2 . -2))))))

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
