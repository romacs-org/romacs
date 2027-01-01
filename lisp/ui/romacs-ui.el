;;; romacs-ui.el --- Shared in-buffer UI kit: rules, pills, chips  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Pure formatters every Romacs view shares, each returning a propertized
;; string in the kit's theme-derived faces (lisp/ui/romacs-ui-faces.el):
;;
;;   `romacs-ui-rule'             crisp GPU midline rules, labelled or not
;;   `romacs-ui-pill'             a lifted glass pill
;;   `romacs-ui-chip'             a compact chip in a 1px inset box
;;   `romacs-ui-fit-chips'        chips fitted to a width, overflow as +N
;;   `romacs-ui-hue-face'         a stable hue of the Oklch wheel for a key
;;   `romacs-ui-hue-assign'       hues for keys shown together, apart while they last
;;   `romacs-ui-kv-block'         aligned key-value header lines
;;   `romacs-ui-section-heading'  chevron, icon, title, count, trailing rule
;;   `romacs-ui-state-slots'      fixed two-column state glyphs
;;   `romacs-ui-mark'             the Romacs mark, breathing
;;
;; A rule is a `(space ... :rule STYLE)' stretch the GPU draws as a
;; pixel-snapped 1px line in its face's foreground (STYLE `hairline',
;; `accent', `double' or `dashed').  Under a rule of a fixed width are as
;; many box-drawing characters, what copying the buffer shows; under one
;; reaching an edge, one space.
;; Cards and bubbles are lisp/ui/romacs-ui-card.el's.
;; Flashes and beacons are lisp/ui/romacs-glow.el's.
;;
;; The kit is a mechanism: it never requires a domain package.

;;; Code:

(require 'cl-lib)
(require 'romacs-ui-faces)
(require 'romacs-icons-roles)
;; It requires this file: loaded at the first tag, not with a view of none.
(autoload 'romacs-ui-tag "romacs-ui-card")

;;;; Rules

(defconst romacs-ui-rule-styles
  '((hairline . ?─) (accent . ?━) (double . ?═) (dashed . ?╌))
  "Rule styles the GPU draws, each with the character its text shows.")

(defun romacs-ui--rule-run (style face extent &optional cols)
  "Text in FACE displayed as a stretch of EXTENT (`:width N' or
`:align-to X', a plist) carrying a STYLE rule: COLS rule characters of
STYLE for a rule of a fixed width, else one space, as a rule to an edge
covers whatever width it reaches."
  (propertize (if cols (make-string cols (alist-get style romacs-ui-rule-styles ?─)) " ")
              'face face 'display `(space ,@extent :rule ,style)))

(defun romacs-ui--muted (text face)
  "TEXT with FACE under its own faces."
  (let ((text (copy-sequence text)))
    (add-face-text-property 0 (length text) face t text)
    text))

(defun romacs-ui--rule-tail (style face align-to width meta unit)
  "End the rule at ALIGN-TO, WIDTH or the right edge, allowing META and
its leading space one UNIT per column."
  (let* ((edge (or align-to width 'right))
         (room (and meta (1+ (string-width meta))))
         (target (cond ((null room) edge)
                       ((not (equal unit 1)) `(- ,edge (,room . ,unit)))
                       ((and width (null align-to)) (- width room))
                       (t `(- ,edge ,room)))))
    (romacs-ui--rule-run style face (list :align-to target))))

(cl-defun romacs-ui-rule (&key label meta (style 'hairline) face align-to width (unit 1))
  "A rule as a propertized string the GPU draws as a crisp 1px midline.
STYLE is `hairline' (the default), `accent', `double' or `dashed'; FACE,
by default `romacs-ui-rule' (`romacs-ui-rule-accent' for `accent'), gives
its colour.  Plain, it spans the text area: WIDTH columns when given,
else to the right edge.  ALIGN-TO, a `:align-to' position such as `right'
or a column, makes it a trailing rule after text already on the line.
LABEL makes it `── LABEL ─────', and META, right-aligned text, ends it.
UNIT is one column of META and its gap, as for `:align-to', by default
one frame column.  WIDTH and numeric ALIGN-TO stay in frame columns."
  (let ((face (or face (if (eq style 'accent) 'romacs-ui-rule-accent 'romacs-ui-rule)))
        (meta (and meta (romacs-ui--muted meta 'romacs-ui-rule-label))))
    (concat
     (cond (label (concat (romacs-ui--rule-run style face '(:width 2) 2) " "
                          (romacs-ui--muted label 'romacs-ui-rule-label) " "
                          (romacs-ui--rule-tail style face align-to width meta unit)))
           ((or align-to meta) (romacs-ui--rule-tail style face align-to width meta unit))
           (width (romacs-ui--rule-run style face (list :width width) width))
           (t (romacs-ui--rule-run style face '(:width text))))
     (if meta (concat " " meta) ""))))

;;;; Pills and chips

(defun romacs-ui--icon (icon &optional face)
  "ICON and a space: a string as it is, a role symbol through `romacs-icon'
in FACE; the empty string for nil or a role with no icon here."
  (let ((glyph (cond ((stringp icon) icon)
                     ((and icon (symbolp icon)) (romacs-icon icon face)))))
    (if (and glyph (not (string-empty-p glyph))) (concat glyph " ") "")))

(defun romacs-ui--badge (text icon face)
  "TEXT padded by a space each side after ICON, FACE under its own faces."
  (romacs-ui--muted (concat " " (romacs-ui--icon icon) text " ") face))

(cl-defun romacs-ui-pill (text &key tone icon face)
  "TEXT as a lifted glass pill, with ICON (a string or a `romacs-icon'
role) before it.  TONE, one of `romacs-ui-tones', colours its text;
FACE, when given, replaces the tone's face.  TEXT's own faces win."
  (romacs-ui--badge text icon (or face (if tone (romacs-ui-faces--tone-face 'pill tone) 'romacs-ui-pill))))

(cl-defun romacs-ui-chip (text &key tone icon face)
  "TEXT as a compact chip in a 1px inset hairline box, with ICON (a string
or a `romacs-icon' role) before it.  TONE, one of `romacs-ui-tones',
colours text and box; FACE, when given, replaces the tone's face."
  (romacs-ui--badge text icon (or face (if tone (romacs-ui-faces--tone-face 'chip tone) 'romacs-ui-chip))))

(defun romacs-ui-fit-chips (chips room)
  "Join CHIPS, strings, within ROOM columns, collapsing the overflow into
a `+N ' count; all of them when ROOM is nil or they fit."
  (if (or (null chips) (null room) (<= (apply #'+ (mapcar #'string-width chips)) room))
      (apply #'concat chips)
    (let ((kept nil) (used 0) (limit (- room 4)))
      (while (and chips (<= (+ used (string-width (car chips))) limit))
        (setq used (+ used (string-width (car chips))))
        (push (pop chips) kept))
      (concat (apply #'concat (nreverse kept))
              (if chips (propertize (format "+%d " (length chips)) 'face 'romacs-ui-rule-label) "")))))

(defun romacs-ui-hue-face (key)
  "The face of `romacs-ui-hue-faces' KEY always gets: by its hash."
  (aref romacs-ui-hue-faces (mod (sxhash-equal key) (length romacs-ui-hue-faces))))

(defun romacs-ui--hue-assign-new (new keys assigned faces)
  "Give each key of NEW, among KEYS shown, a face of FACES in ASSIGNED."
  (let* ((size (length faces)) (uses (make-vector size 0)))
    ;; A key shown outweighs every one only remembered.
    (cl-flet ((use (face weight)
                (when-let* ((i (seq-position faces face #'eq))) (cl-incf (aref uses i) weight))))
      (maphash (lambda (_ face) (use face 1)) assigned)
      (dolist (key keys) (use (gethash key assigned) 10000))
      (dolist (key new)
        (let ((least (seq-min uses)) (i (mod (sxhash-equal key) size)))
          (while (> (aref uses i) least) (setq i (mod (1+ i) size)))
          (use (puthash key (aref faces i) assigned) 10001))))))

;; Hashes alone put two of a few keys in one hue more often than not.
(defun romacs-ui-hue-assign (keys &optional assigned faces)
  "Give each of KEYS, shown together, a face of FACES in table ASSIGNED.
A key ASSIGNED holds keeps its face.  A new one takes the face its hash
picks, or the next one that fewest of KEYS have, then fewest of ASSIGNED.
Return ASSIGNED, made when nil.  FACES is `romacs-ui-hue-faces' by default."
  (let* ((assigned (or assigned (make-hash-table :test #'equal)))
         (new (seq-remove (lambda (key) (gethash key assigned)) keys)))
    (when new (romacs-ui--hue-assign-new new keys assigned (or faces romacs-ui-hue-faces)))
    assigned))

;;;; Structure

(cl-defun romacs-ui-kv-block (rows &key label-width)
  "ROWS, ((LABEL . VALUE) ...), as aligned header lines: each LABEL in
`romacs-ui-kv-label' padded to LABEL-WIDTH columns (by default the widest
label's and two), then VALUE.  A row whose VALUE is nil or empty is left out."
  (let* ((rows (cl-remove-if (lambda (row) (or (null (cdr row)) (equal (cdr row) ""))) rows))
         (width (or label-width (+ 2 (apply #'max 0 (mapcar (lambda (row) (string-width (car row))) rows))))))
    (mapconcat (lambda (row)
                 (concat (propertize (truncate-string-to-width (car row) width nil ?\s) 'face 'romacs-ui-kv-label)
                         (cdr row) "\n"))
               rows "")))

(defun romacs-ui--heading-icon (icon)
  "ICON (`romacs-ui--icon') before a heading's bold title, which starts closer
to it than other text does: its space is half a column wider."
  (let ((lead (romacs-ui--icon icon 'romacs-ui-section-heading)))
    (if (or (string-empty-p lead) (not (romacs-icons-p))) lead
      (concat (substring lead 0 -1) (propertize " " 'display '(space :width 1.5))))))

(cl-defun romacs-ui-section-heading (title &key icon count open meta rule)
  "A section heading line: a `▾' chevron when OPEN, else `▸', ICON (a
string or a `romacs-icon' role), TITLE in `romacs-ui-section-heading', COUNT
in a muted tag, META muted after it, and with RULE a trailing hairline to
the right edge (RULE t) or to RULE, an `:align-to' position.  Its line has
no newline: `romacs-sections-insert' takes it as a heading."
  (concat (propertize (if open "▾" "▸") 'face 'romacs-ui-rule-label) " "
          (romacs-ui--heading-icon icon)
          (propertize title 'face 'romacs-ui-section-heading)
          (if count (concat " " (romacs-ui-tag (format "%s" count) :look 'muted)) "")
          (if meta (concat "  " (romacs-ui--muted meta 'romacs-ui-rule-label)) "")
          (if rule (concat " " (romacs-ui-rule :align-to (if (eq rule t) 'right rule))) "")))

(defun romacs-ui-rail (face)
  "A line's rail in FACE: `▌', which a graphic display draws as a
crisp 3px bar the row's full height (`(space :width 1 :rule rail)'), so
rails on lines one under another meet with no notch."
  (if (display-graphic-p)
      (propertize "▌" 'face face 'display '(space :width 1 :rule rail))
    (propertize "▌" 'face face)))

(defun romacs-ui--progress-run (text face)
  "TEXT, a stretch of a progress bar, as a thin line in FACE."
  (if (display-graphic-p)
      (propertize text 'face `(:inherit ,face :inverse-video t)
                  'display `(space :width ,(length text) :height 0.16 :ascent 100))
    (propertize text 'face face)))

(defun romacs-ui--progress-end (bar height)
  "BAR, on a graphic display, on a line HEIGHT high: the thin runs give it none.
Its last character does, a pixel wide, which the run before it leaves."
  (when (display-graphic-p)
    (let* ((last (1- (length bar))) (run (or (previous-single-property-change last 'face bar) 0)))
      (put-text-property run last 'display `(space :width ,(- last run -0.8) :height 0.16 :ascent 100) bar)
      (set-text-properties last (1+ last) `(display (space :width (1) :height ,height :ascent 100)) bar)))
  bar)

(defun romacs-ui-progress (progress width &optional fill-face track-face align)
  "A progress bar WIDTH columns wide, 4 at least, for PROGRESS in 0.0..1.0.
Its text says the same: `━' for what is done, `─' for what is not.  None is
filled at 0 alone, and all of it at 1 alone.  ALIGN `top' has it sit close
under the line above, else it is in the middle of its line."
  (let* ((width (max 4 width)) (progress (max 0.0 (min 1.0 (float progress))))
         (filled (cond ((= progress 0.0) 0) ((= progress 1.0) width)
                       (t (max 1 (min (- width 2) (round (* progress width))))))))
    (romacs-ui--progress-end
     (concat (romacs-ui--progress-run (make-string filled ?━) (or fill-face 'romacs-ui-accent))
             (romacs-ui--progress-run (make-string (- width filled) ?─) (or track-face 'romacs-ui-rule)))
     (if (eq align 'top) 0.28 0.58))))

(defun romacs-ui-state-slots (glyphs)
  "Lay GLYPHS (strings or nil) in fixed two-column slots from column 1.
An empty slot uses two plain spaces so unmarked rows stay on the native
fast path."
  (let ((col 1) (out (list " ")))
    (dolist (glyph glyphs)
      (setq col (+ col 2))
      (push (if glyph
                (concat glyph (propertize " " 'display `(space :align-to ,col)))
              "  ")
            out))
    (apply #'concat (nreverse out))))

;;;; The mark

(defconst romacs-ui--mark-strokes
  '(((0.64 -0.59 0.43) (0.62 -0.25 0.40) (0.55 0.09 0.39) (0.50 0.41 0.41) (0.47 0.60 0.41))
    ((0.10 0.79 0.11) (0.26 0.69 0.22) (0.47 0.65 0.37) (0.68 0.70 0.22) (0.82 0.79 0.11))
    ((0.20 -0.67 0.07) (0.42 -0.69 0.15) (0.73 -0.77 0.16) (1.09 -0.80 0.20) (1.36 -0.74 0.24) (1.56 -0.61 0.29)
     (1.61 -0.41 0.32) (1.51 -0.21 0.29) (1.28 -0.05 0.21) (1.01 0.04 0.18) (0.82 0.08 0.10))
    ((0.84 0.14 0.08) (0.99 0.19 0.16) (1.12 0.31 0.27) (1.26 0.53 0.30) (1.38 0.68 0.30) (1.59 0.79 0.22)
     (1.85 0.76 0.14) (1.94 0.72 0.06)))
  "The logo's R in two columns: its stem, its foot, its bowl and its leg.
Each is a line of (X Y BREADTH), as in `define-film'.")

(defun romacs-ui--mark-frame (step)
  "The mark at STEP of the 16 of a breath, faintest halfway."
  (let ((ink (- 1 (* 0.225 (- 1 (cos (* float-pi 0.125 step)))))))
    (cons 150 (mapcar (lambda (stroke) (cons 0 (mapcar (lambda (point) (append point (list ink))) stroke)))
                      romacs-ui--mark-strokes))))

(defun romacs-ui-mark ()
  "The Romacs mark, two columns wide, breathing: an `R' as text."
  (unless (get 'romacs-ui-mark 'romacs-film)
    (define-film 'romacs-ui-mark :columns 2 :frames (mapcar #'romacs-ui--mark-frame (number-sequence 0 15))))
  ;; A blank braille cell, a character with a column of its own to draw over.
  (propertize "R⠀" 'face 'romacs-ui-mark 'romacs-film 'romacs-ui-mark))

(provide 'romacs-ui)
;;; romacs-ui.el ends here
