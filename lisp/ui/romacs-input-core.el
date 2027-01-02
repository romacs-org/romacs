;;; romacs-input-core.el --- Pure layout, faces, and helpers for floating inputs  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Foundation layer for window-anchored floating glass inputs (doc/ui.org):
;; options, theme-derived faces with contrast floors, pure geometry,
;; bounded line-wrapping, live key hints, header alignment, focus-return
;; policy, and child-frame parameter builders.  Input frames hide, hand
;; focus back and announce their shows through `romacs-floater'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-chrome)
(require 'romacs-theme)
(require 'romacs-layer)
(require 'romacs-popup)
(require 'romacs-floater)
(require 'romacs-key-hint)
(require 'romacs-truncate)

(defgroup romacs-input nil
  "Window-anchored floating glass inputs."
  :group 'romacs-layer)

(defcustom romacs-input-floating t
  "Whether Romacs uses floating glass inputs on graphic displays."
  :type 'boolean
  :group 'romacs-input)

(defconst romacs-input--pill-padding 8
  "Glass padding in pixels around a collapsed 1-line pill.")

(defun romacs-input--look (property)
  "Return the input floater's PROPERTY in pixels."
  (plist-get (alist-get 'input romacs-floater-kinds) property))

;;; Faces

(defface romacs-input-surface '((t :inherit romacs-layer-glass))
  "Elevated glass surface of a floating input card."
  :group 'romacs-input)

(defface romacs-input-header '((t :inherit (romacs-popup-title romacs-input-surface)))
  "Seamless 1-line header band inside a floating input."
  :group 'romacs-input)

(defface romacs-input-under '((t :inherit romacs-input-surface))
  "Surface of a card tucked behind a floating input: between it and the page."
  :group 'romacs-input)

(defface romacs-input-foot '((t :inherit romacs-input-hint))
  "The quiet last line of a floating input."
  :group 'romacs-input)

(defface romacs-input-mark '((t :inherit romacs-input-key))
  "What stands in a draft for something else, an image's link: a chip in the
accent's tint."
  :group 'romacs-input)

(defface romacs-input-mark-text '((t :inherit romacs-input-key))
  "Text on the tinted box of a `romacs-input-mark'."
  :group 'romacs-input)

(defface romacs-input-mark-lit '((t :inherit romacs-input-mark))
  "The box of the `romacs-input-mark' that is selected, or at point."
  :group 'romacs-input)

(defface romacs-input-mark-ink '((t :weight semibold))
  "The text of a `romacs-input-mark-lit', on the accent itself."
  :group 'romacs-input)

(defface romacs-input-chosen '((t :inherit romacs-attach-selected))
  "The box of what is chosen on an input's card: a tint, edged in the accent."
  :group 'romacs-input)

(defface romacs-input-rim '((t :inherit romacs-input-hint))
  "Edge of a floating input at rest: a hairline in its foreground."
  :group 'romacs-input)

(defface romacs-input-key '((t :inherit romacs-popup-key))
  "Key-hint face floored to >= 4.5:1 against `romacs-input-surface'."
  :group 'romacs-input)

(defface romacs-input-badge '((t :inherit romacs-input-key))
  "Active input-method or mode badge in a floating input header."
  :group 'romacs-input)

(defface romacs-input-hint '((t :inherit romacs-popup-also))
  "Dimmed hint labels and separators floored to >= 3.0:1 on `romacs-input-surface'."
  :group 'romacs-input)

(defface romacs-input-placeholder '((t :inherit (shadow italic)))
  "Dimmed placeholder shown when a floating input buffer is empty."
  :group 'romacs-input)

(defface romacs-input-pill '((t :inherit (romacs-popup-title italic)))
  "Primary text of a collapsed 1-line floating pill."
  :group 'romacs-input)

(defun romacs-input--legible-surface (surface)
  "Adjust SURFACE hex so either black or white reaches at least 7.0:1 contrast."
  (let ((s surface)
        (target (if (> (romacs-color-luminance surface) 0.25) "#ffffff" "#000000")))
    (while (and (< (max (romacs-color-contrast "#ffffff" s)
                        (romacs-color-contrast "#000000" s))
                   7.0)
                (not (equal s target)))
      (let ((next (romacs-color-mix s target 0.2)))
        (setq s (if (equal next s) target next))))
    s))

(defun romacs-input--apply-card-faces (page surface fg badge key hint ph)
  "Apply derived SURFACE, over a PAGE's color, and foreground colors to the
`romacs-input-*' faces."
  (romacs-faces-derive 'romacs-input-surface (list :background surface :foreground fg))
  (romacs-faces-derive 'romacs-input-header
                       (list :inherit 'romacs-input-surface :weight 'bold :foreground fg))
  (romacs-faces-derive 'romacs-input-badge
                       (list :inherit 'romacs-input-surface :weight 'bold :foreground badge))
  (romacs-faces-derive 'romacs-input-key
                       ;; As in a menu.  The marks below have the accent, KEY.
                       (list :inherit 'romacs-popup-key
                             :foreground (or (romacs-color-legible (face-foreground 'romacs-popup-key nil t) surface 4.8) key)))
  (romacs-faces-derive 'romacs-input-hint (list :foreground hint))
  (romacs-faces-derive 'romacs-input-foot (list :inherit 'romacs-input-surface :foreground hint))
  (romacs-faces-derive 'romacs-input-under
                       (list :background (romacs-color-mix page surface 0.66) :foreground fg))
  (let* ((tint (romacs-color-mix surface key 0.14))
         (ink (romacs-color-legible key tint 4.6)))
    (romacs-faces-derive 'romacs-input-mark (list :background tint :foreground ink))
    (romacs-faces-derive 'romacs-input-mark-text (list :weight 'semibold :foreground ink)))
  (romacs-faces-derive 'romacs-input-mark-lit
                       (list :background key :foreground key))
  (romacs-faces-derive 'romacs-input-mark-ink (list :weight 'semibold :foreground surface))
  (romacs-faces-derive 'romacs-input-chosen
                       (list :background (romacs-color-mix surface key 0.22) :foreground key))
  (romacs-faces-derive 'romacs-input-rim (list :foreground (romacs-color-mix surface fg 0.24)))
  (romacs-faces-derive 'romacs-input-placeholder
                       (list :inherit '(italic romacs-input-surface) :foreground ph)))

(defun romacs-input--derive-faces (&rest _)
  "Derive lifted `romacs-input-surface' and contrast-floored card faces."
  (when-let* ((bg (face-background 'default nil t))
              (hex (romacs-color-hex bg))
              (raw-surface (if (> (romacs-color-luminance hex) 0.5)
                               (romacs-color-mix hex "#ffffff" 0.72)
                             (romacs-chrome-mix 0.16)))
              (surface (romacs-input--legible-surface raw-surface)))
    (let* ((raw-fg (face-foreground 'default nil t))
           (fg (and raw-fg (romacs-color-legible raw-fg surface 7.0)))
           (accent-src (or (face-foreground 'romacs-layer-glow nil t)
                           (face-foreground 'romacs-popup-key nil t)
                           fg))
           (accent-hex (and accent-src (romacs-color-hex accent-src)))
           (badge (and accent-hex (romacs-color-legible accent-hex surface 4.5)))
           (hint-src (or (face-foreground 'romacs-popup-dim nil t)
                         (face-foreground 'shadow nil t)
                         fg))
           (hint-raw (and hint-src (romacs-color-hex hint-src)))
           (hint-hex (and hint-raw (romacs-color-chroma hint-raw 0.35)))
           (hint (and hint-hex (romacs-color-legible hint-hex surface 4.3)))
           (key (and accent-hex (romacs-color-legible accent-hex surface 4.8)))
           (ph-src (or (face-foreground 'shadow nil t) hint-src))
           (ph-raw (and ph-src (romacs-color-hex ph-src)))
           (ph-hex (and ph-raw (romacs-color-chroma ph-raw 0.35)))
           (ph (and ph-hex (romacs-color-legible ph-hex surface 4.5))))
      (romacs-input--apply-card-faces hex surface fg badge key hint ph))))

(add-hook 'romacs-chrome-faces-functions #'romacs-input--derive-faces 10) ; after `romacs-popup-key'
(romacs-input--derive-faces)

;;; Pure core: layout, wrapping, formatting, focus policy

(defun romacs-input-active-p (&optional require-glass)
  "Non-nil when floating inputs are active on the current display.
When REQUIRE-GLASS is non-nil, also requires `romacs-layer-glass'."
  (and romacs-input-floating
       (not noninteractive)
       (display-graphic-p)
       (or (not require-glass) romacs-layer-glass)
       t))

(defun romacs-input--measuring-window (frame over)
  "The window to measure an input in: that of FRAME, its own, once it has
one, else OVER, the window it is over."
  (if (frame-live-p frame) (frame-root-window frame) over))

(defun romacs-input--unscrolled-window (window)
  "WINDOW, or when it is scrolled sideways one of its frame that is not:
a scrolled window measures its lines unwrapped."
  (if (zerop (window-hscroll window)) window
    (or (seq-find (lambda (other) (zerop (window-hscroll other))) (window-list (window-frame window) 'nomini))
        window)))

(defun romacs-input--row-height (frame)
  "The pixels a row of the current buffer takes on FRAME, its spacing and all."
  (+ (frame-char-height frame) (romacs--line-height nil 'spacing)))

(defun romacs-input--measure-rows (columns limit window)
  "The rows the current buffer takes in WINDOW wrapped to COLUMNS, at most LIMIT,
as the layout that draws it lays it out: overlays, images and all."
  (let* ((window (romacs-input--unscrolled-window window))
         (frame (window-frame window))
         (line (romacs-input--row-height frame))
         ;; The input wraps, however narrow the window it is over.
         (truncate-partial-width-windows nil)
         ;; It only marks where rows end, and plain text is read in place.
         (buffer-display-table (unless (eq buffer-display-table (romacs-layer-display-table)) buffer-display-table))
         (rows (lambda (end)
                 ;; The layout reads on to the end of a line it can see.
                 (save-restriction
                   (narrow-to-region (point-min) end)
                   (ceiling (cdr (buffer-text-pixel-size nil window (* columns (frame-char-width frame)) (* limit line)))
                            (float line)))))
         ;; What fills the rows asked for, unless overlays shorten it.
         (enough (+ (point-min) (* 2 limit (1+ columns)))))
    (cond ((and (< enough (point-max)) (>= (funcall rows enough) limit)) limit)
          ;; It does not count the empty line after a last newline.
          (t (+ (funcall rows (point-max)) (if (eq (char-before (point-max)) ?\n) 1 0))))))

(defun romacs-input--text-rows (text columns limit &optional window)
  "The rows TEXT, a buffer or a string, takes in WINDOW wrapped at words to
COLUMNS, from 1 to LIMIT."
  (if (stringp text)
      (with-temp-buffer
        (insert text)
        (setq truncate-lines nil word-wrap t)
        (romacs-input--text-rows (current-buffer) columns limit window))
    (with-current-buffer text
      (save-excursion
        (save-restriction
          (widen)
          (max 1 (min limit (romacs-input--measure-rows columns limit (or window (selected-window))))))))))

(cl-defun romacs-input-geometry
    (window-width window-height char-width char-height border text min-lines max-lines
                  &key min-columns max-columns (side-inset 16) (bottom-inset 22)
                  (top-inset 12) (header-lines 0) window)
  "Compute window-clamped floating input geometry for TEXT over WINDOW.
Returns a plist (:columns COLS :width WIDTH :lines TOTAL :body BODY
:header HEADER :fits FITS :too-small SMALL).  WIDTH is in pixels: all the
room there is, or that of MAX-COLUMNS.  HEADER-LINES need not be whole: a
header is as high as its text, a row of CHAR-HEIGHT may be more.  Fits both
width and height inside WINDOW-WIDTH x WINDOW-HEIGHT minus insets and BORDER
before counting rows."
  (let* ((cw (max 1 char-width))
         (ch (max 1 char-height))
         (avail-w (- window-width (* 2 side-inset) (* 2 border)))
         (avail-h (- window-height top-inset bottom-inset (* 2 border)))
         (win-cols (/ avail-w cw))
         ;; In pixels: a header is not whole rows.
         (header-h (round (* header-lines ch)))
         (hdr (if (>= avail-h (+ header-h ch)) header-lines 0))
         (room-body (max 0 (/ (- avail-h (if (eql hdr 0) 0 header-h)) ch)))
         (too-small (or (< room-body 1) (< avail-w (* 8 cw))))
         (cols (let ((base (if max-columns (min max-columns win-cols) win-cols)))
                 (max 1 (if min-columns (min (max 1 win-cols) (max min-columns base)) base))))
         (width (if (= cols win-cols) avail-w (* cols cw))))
    (if too-small
        (list :columns cols :width width :lines 1 :body 1 :header 0 :fits nil :too-small t)
      (let* ((eff-max (max 1 (min max-lines room-body)))
             (eff-min (min (max 1 min-lines) eff-max))
             (wrap-cols (max 1 (- cols 3)))
             (limit (1+ eff-max))
             (wrapped (romacs-input--text-rows (or text "") wrap-cols limit window))
             (body (max eff-min (min eff-max wrapped))))
        (list :columns cols :width width :lines (+ hdr body) :body body :header hdr
              :fits (<= wrapped eff-max) :too-small nil)))))

(defun romacs-input--accent-keys (hint)
  "Rewrite HINT so key spans use `romacs-input-key' and `<escape>' reads `ESC'."
  (let* ((s (copy-sequence hint))
         (esc (key-description [?\e]))
         (pos 0))
    (while (setq pos (string-search "<escape>" s pos))
      (let ((face (get-text-property pos 'face s)))
        (setq s (concat (substring s 0 pos)
                        (propertize esc 'face face)
                        (substring s (+ pos (length "<escape>"))))
              pos (+ pos (length esc)))))
    (let ((i 0) (len (length s)))
      (while (< i len)
        (let ((next (next-single-property-change i 'face s len))
              (face (get-text-property i 'face s)))
          (when (or (eq face 'help-key-binding)
                    (and (listp face) (memq 'help-key-binding face)))
            (put-text-property i next 'face 'romacs-input-key s))
          (setq i next))))
    s))

(defun romacs-input-format-hints (commands &optional max-cols separator)
  "Build a live key-hint string for COMMANDS styled for `romacs-input-surface'.
COMMANDS is a list of commands or (COMMAND . LABEL) pairs.  Keys render in
`romacs-input-key', labels in `romacs-input-hint', and `<escape>' as `ESC'."
  (romacs-input--accent-keys
   (romacs-key-hints commands 'romacs-input-hint max-cols (or separator "  "))))

(defun romacs-input-format-hint (template)
  "Format a single `romacs-key-hint' TEMPLATE with keys in `romacs-input-key'."
  (romacs-input--accent-keys (romacs-key-hint template 'romacs-input-hint)))

(defun romacs-input-format-header (left right width)
  "Format a 1-line header band of WIDTH columns with LEFT and right-aligned RIGHT."
  (let* ((inner (max 1 (- width 2)))
         (left (or left ""))
         (right (or right "")))
    (if (or (string-empty-p right) (< inner (+ (string-width right) 4)))
        (concat " " (romacs-key-hint-escape-percent (romacs-truncate left inner)) " ")
      (let ((room (max 1 (- inner (string-width right) 2))))
        (concat " " (romacs-key-hint-escape-percent (romacs-truncate left room))
                (propertize " " 'display `(space :align-to (- right ,(string-width right))))
                (romacs-key-hint-escape-percent right))))))

(defun romacs-input-should-return-focus-p (return-focus selected-frame input-frame)
  "Return non-nil when hiding should return focus to the owning window.
Returns non-nil when RETURN-FOCUS is set or SELECTED-FRAME is INPUT-FRAME."
  (and (or return-focus (and input-frame (eq selected-frame input-frame))) t))

(defun romacs-input-sync-placeholder (buffer overlay text)
  "Show TEXT in OVERLAY when BUFFER is empty, else hide it."
  (when (and (buffer-live-p buffer) (overlayp overlay))
    (with-current-buffer buffer
      (overlay-put overlay 'after-string
                   (when (and text (zerop (buffer-size)))
                     (propertize text 'face 'romacs-input-placeholder 'cursor t))))))

;;; Frame parameters & helpers

(defun romacs-input--cursor-color ()
  "Return a legible cursor hex color against `romacs-input-surface', or nil."
  (when-let* ((surface (face-background 'romacs-input-surface nil t))
              (shex (romacs-color-hex surface)))
    (let* ((raw (face-background 'cursor nil t))
           (chex (and raw (romacs-color-hex raw))))
      (if (and chex (>= (romacs-color-contrast chex shex) 4.5))
          chex
        (or (romacs-color-hex (face-foreground 'romacs-input-badge nil t))
            (romacs-color-hex (face-foreground 'romacs-input-surface nil t)))))))

(defun romacs-input--frame-parameters (&optional rim below)
  "Child-frame parameters for an open focusable floating input with RIM.
The page under it ends at its top edge: none shows in the BELOW pixels under it."
  (let ((edge (or rim 'romacs-layer-glow))
        (cursor (romacs-input--cursor-color)))
    `(,@(romacs-layer-glass-parameters romacs-layer-glass 'romacs-input-surface
                                       (romacs-input--look :padding) (romacs-input--look :radius))
      ,@(when romacs-layer-glass
          (romacs-layer-rim-parameters edge))
      ,@(when cursor `((cursor-color . ,cursor)))
      (romacs-layer-ground . ,below)
      (romacs-popup-kind . input)
      (romacs-layer-interaction . focusable)
      (no-accept-focus . nil)
      (no-focus-on-map . nil)
      (cursor-type . (bar . 2)))))

(defun romacs-input--pill-parameters (&optional rim)
  "Child-frame parameters for a collapsed 1-line non-focusing pill with RIM."
  (let ((edge (or rim 'romacs-layer-glow)))
    `(,@(romacs-layer-glass-parameters romacs-layer-glass 'romacs-input-surface
                                       romacs-input--pill-padding (romacs-input--look :radius))
      ,@(when romacs-layer-glass
          (romacs-layer-rim-parameters edge))
      (romacs-popup-kind . input)
      (romacs-layer-interaction . passive)
      (no-accept-focus . t)
      (no-focus-on-map . t)
      (cursor-type . nil))))

(defun romacs-input--hide-frame (frame)
  "Hide FRAME through `romacs-floater-hide-frame', which runs
`romacs-floater-hide-functions' when it was visible; the caller hands
focus back (`romacs-floater-return-focus')."
  (romacs-floater-hide-frame frame :keep-focus t))

(defun romacs-input--announce (frame)
  "Run `romacs-floater-show-functions' with FRAME and `input' when FRAME,
a layer shown anew (`romacs-layer-show-functions'), is an input's or pill's."
  (when (eq (frame-parameter frame 'romacs-popup-kind) 'input)
    (run-hook-with-args 'romacs-floater-show-functions frame 'input)))

(add-hook 'romacs-layer-show-functions #'romacs-input--announce)

(defun romacs-input--show-top (window)
  "Start WINDOW at `point-min'.
A draft that fits stays there; redisplay scrolls a longer one to point."
  (with-current-buffer (window-buffer window)
    (unless (= (window-start window) (point-min))
      (set-window-start window (point-min) t))
    (unless (zerop (window-vscroll window)) (set-window-vscroll window 0))
    (unless (zerop (window-hscroll window)) (set-window-hscroll window 0))))

(provide 'romacs-input-core)
;;; romacs-input-core.el ends here
