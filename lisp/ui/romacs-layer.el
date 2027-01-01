;;; romacs-layer.el --- Buffers shown in a layer over the frame  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A layer is a child frame (GNU's `parent-frame') showing one buffer over
;; the root frame.  Showing, moving or hiding it changes no window of the
;; frame below and no terminal's size (ledger/divergences VM2-CHILD-FRAME).
;; Where a layer goes is policy, here: a full-width strip directly above
;; the minibuffer line (or the frame's bottom while the minibuffer is in
;; its own layer) by default, a centred box, or below point.  A
;; layer's frame is kept for its buffer's next show and deleted once the
;; buffer is killed.
;; `romacs-layers' lists what is shown, for agents and tests.  Romacs's
;; menus over layers are romacs-popup.el's.

;;; Code:

(eval-when-compile (require 'cl-lib))
;; The chrome faces, and where a layer ends (`romacs-chrome-bottom').
(require 'romacs-chrome)
(require 'romacs-layer-text)

(defgroup romacs-layer nil
  "Buffers shown in a layer over the frame."
  :group 'frames)

(defcustom romacs-layer-position 'bottom
  "Where `romacs-layer-show' puts a layer unless told otherwise.
`bottom': the frame's full width, directly above the minibuffer line.
`center': a box centred on the frame.
`point': below point in the selected window.
A caller may also give `romacs-layer-show' (at WINDOW POS): after POS on
its row in WINDOW; or (window-bottom WINDOW): at the bottom left of its text."
  :type '(choice (const bottom) (const center) (const point)))

(defcustom romacs-layer-max-lines 12
  "Most lines a layer shows; its buffer scrolls past them."
  :type 'natnum)

(defcustom romacs-layer-frame-parameters
  '((no-accept-focus . t) (no-focus-on-map . t) (min-width . t) (min-height . t)
    (child-frame-border-width . 1) (undecorated . t) (unsplittable . t)
    (no-other-frame . t) (cursor-type . nil) (desktop-dont-save . t)
    (menu-bar-lines . 0) (tool-bar-lines . 0) (tab-bar-lines . 0)
    (left-fringe . 0) (right-fringe . 0) (vertical-scroll-bars . nil)
    (alpha-background . 100))
  "Frame parameters of a layer's child frame."
  :type '(alist :key-type symbol :value-type sexp))

(defcustom romacs-layer-glass t
  "Whether raised layers (the completion panel, message toasts) are glass:
rounded, padded, on `romacs-layer-glass's background,
casting a soft shadow and glowing in `romacs-layer-glow'.  nil gives
them a square child-frame border."
  :type 'boolean)

(defun romacs-layer-glass-parameters (glass &optional face padding radius)
  "Frame parameters that make a layer glass when GLASS is non-nil, else a plain
square child frame: corners rounded (`romacs-layer-radius', RADIUS pixels,
default t: the style's `:radius-layer'), lit (`romacs-layer-shadow'), its
border PADDING pixels (default 10) unpainted, painted in FACE (default
`romacs-layer-glass') and glowing in `romacs-layer-glow''s foreground."
  (if glass
      `((romacs-layer-radius . ,(or radius t))
        (romacs-layer-shadow . t)
        (romacs-layer-face . ,(or face 'romacs-layer-glass))
        (child-frame-border-width . ,(or padding 10)))
    `((romacs-layer-radius) (romacs-layer-shadow) (romacs-layer-face)
      (child-frame-border-width . ,(alist-get 'child-frame-border-width romacs-layer-frame-parameters)))))

(defun romacs-layer-rim-parameters (face)
  "Frame parameters that draw a glass layer's edge and glow in FACE."
  `((romacs-layer-outline-face . ,face) (romacs-layer-glow-face . ,face)))

(defvar romacs-layer--frames (make-hash-table :test 'eq)
  "BUFFER -> FRAME: the child frame showing each layer's buffer.  A
buffer's `kill-buffer-hook' deletes its layer and its entry.")

(defun romacs-layer-anchored-window (window root)
  "WINDOW if a live non-minibuffer window of ROOT, else the one its frame's
chain of `romacs-layer-anchor's leads to, or nil."
  (let (seen)
    (while (and (window-live-p window) (not (memq window seen))
                (or (window-minibuffer-p window) (not (eq (window-frame window) root))))
      (setq window (frame-parameter (window-frame (car (push window seen))) 'romacs-layer-anchor)))
    (and (window-live-p window) (not (memq window seen)) window)))

(defun romacs-layer-workspace-window (&optional frame)
  "The live, non-minibuffer window of FRAME's root frame (default the selected
frame's) the user works in: the selected one, else the one a minibuffer or a
layer (by `romacs-layer-anchor', layer by layer) came from, else the root's."
  (let ((root (romacs-chrome-root-frame frame)) (selected (selected-window)))
    (or (romacs-layer-anchored-window selected root)
        (and (window-minibuffer-p selected) (romacs-layer-anchored-window (minibuffer-selected-window) root))
        (romacs-layer-anchored-window (frame-selected-window root) root)
        (romacs-layer-anchored-window (get-mru-window root nil t) root) (frame-first-window root))))
(defalias 'romacs-layer--toast-window #'romacs-layer-workspace-window)

(defun romacs-layer--forget ()
  "Delete the current buffer's layer, as the buffer is killed."
  (let ((frame (gethash (current-buffer) romacs-layer--frames)))
    (remhash (current-buffer) romacs-layer--frames)
    (when (frame-live-p frame) (delete-frame frame))))

;; A major mode change keeps it: the layer is the buffer's until it dies.
(put 'romacs-layer--forget 'permanent-local-hook t)

(defun romacs-layer--position-window (position)
  "The window a window-bearing POSITION is in, or nil."
  (pcase position ((or `(at ,w . ,_) `(window-bottom ,w . ,_) `(window-bottom-center ,w . ,_)) w)))

(defun romacs-layer--position-root (position &optional root)
  "Top-level root frame for POSITION: explicit ROOT, else a window-bearing
POSITION's frame, else `romacs-chrome-root-frame'."
  (romacs-chrome-root-frame (if (frame-live-p root) root (romacs-layer--position-window position))))

(defun romacs-layer--frame-of (buffer &optional root)
  "The live child frame showing BUFFER's layer over ROOT (default the
selected frame's top-level frame), if it has one there."
  (let ((frame (gethash buffer romacs-layer--frames))
        (root (or root (romacs-chrome-root-frame))))
    (and (frame-live-p frame) (eq (romacs-chrome-root-frame frame) root) frame)))

(defvar romacs-layer--display-table nil
  "`romacs-layer-display-table', once made.")

(defun romacs-layer-display-table ()
  "The display table Romacs's own text surfaces show: a truncated line
ends in `›' and a continued row in a blank, where a window without
fringes, as every layer is, shows `$' and `\\'.  The window
keeps one column for that glyph, so it must be one cell in the frame's
font: Iosevka's own `…' is two."
  (or romacs-layer--display-table
      ;; The marks of a truncated and of a continued line.
      (setq romacs-layer--display-table (romacs-layer-make-display-table 0 ?› 1 ?\s))))

(defun romacs-layer-wrap-words (&optional buffer)
  "Make BUFFER (the current buffer) wrap its lines at words, as prose,
its continued rows unmarked (`romacs-layer-display-table')."
  (with-current-buffer (or buffer (current-buffer))
    (setq-local truncate-lines nil word-wrap t
                buffer-display-table (romacs-layer-display-table))))

(defun romacs-layer--frame (buffer &optional root)
  "A live child frame for BUFFER over ROOT (default the selected frame's
top-level frame), made once there and kept for reuse.  A buffer shows in
one layer: the one it had over another top-level frame goes."
  (let ((root (or root (romacs-chrome-root-frame))))
    (or (romacs-layer--frame-of buffer root)
        (let ((old (gethash buffer romacs-layer--frames)))
          (when (frame-live-p old) (delete-frame old))
          nil)
        (let ((frame (let ((after-make-frame-functions nil))
                       (make-frame `((parent-frame . ,root)
                                     (minibuffer . ,(minibuffer-window root))
                                     (visibility . nil)
                                     ,@romacs-layer-frame-parameters)))))
          (puthash buffer frame romacs-layer--frames)
          (with-current-buffer buffer
            (add-hook 'kill-buffer-hook #'romacs-layer--forget nil t)
            ;; A layer has no fringes: its line ends show Romacs's glyphs.
            (unless buffer-display-table
              (setq-local buffer-display-table (romacs-layer-display-table))))
          (let ((window (frame-root-window frame)))
            (set-window-buffer window buffer)
            (set-window-dedicated-p window t)
            (set-window-parameter window 'split-window (lambda (&rest _) (user-error "Cannot split a floating layer")))
            (set-window-parameter window 'no-other-window t)
            (set-window-parameter window 'no-delete-other-windows t))
          frame))))

(defun romacs-layer-text-size (buffer columns lines &optional root)
  "The (COLUMNS . LINES), at most, BUFFER's text is painted in over ROOT.
One column is the wrap mark's: text wraps one short of COLUMNS.  No more is
read than LINES rows show.  BUFFER's layer shown over another root stays in use."
  (let* ((columns (max 2 columns)) (lines (max 1 lines)) (buffer (window-normalize-buffer buffer)) (old (gethash buffer romacs-layer--frames))
         (frame (if (and (frame-live-p old) (frame-visible-p old)) old (romacs-layer--frame buffer root))) (cw (frame-char-width frame))
         (row (+ (frame-char-height frame) (romacs-layer--own-spacing frame)))
         ;; Text wrapped there wraps the same in its widest row's width.
         (size (buffer-text-pixel-size buffer (frame-root-window frame) (* (1- columns) cw) (ceiling (* lines row)))))
    (cons (min columns (1+ (ceiling (car size) cw))) (max 1 (min lines (ceiling (cdr size) row))))))

(defalias 'romacs-layer--bottom #'romacs-chrome-bottom
  "Where a `bottom' layer of ROOT ends: above the minibuffer line, or the
layer hosting the minibuffer window.")

(defconst romacs-layer-margin 12
  "Pixels a floating layer keeps from the frame's edges and chrome.")

(defun romacs-layer-float-gap (root)
  "Pixels a `float' layer of ROOT keeps above where it ends: a line, and
at least `romacs-layer-margin', so its glow clears the minibuffer line."
  (max romacs-layer-margin (frame-char-height root)))

(defun romacs-layer--clamp (left top width height border &optional root)
  "LEFT TOP WIDTH HEIGHT, a layer's outer position and text size with
BORDER pixels round it, moved and cut to lie inside ROOT's native rect."
  (let* ((root (or root (romacs-chrome-root-frame)))
         (frame-width (frame-native-width root)) (frame-height (frame-native-height root))
         (width (max 1 (min width (- frame-width (* 2 border)))))
         (height (max 1 (min height (- frame-height (* 2 border))))))
    (list (max 0 (min left (- frame-width width (* 2 border))))
          (max 0 (min top (- frame-height height (* 2 border))))
          width height)))

(defun romacs-layer--page-part-p (position parameters)
  "Whether a layer at POSITION with PARAMETERS is a part of a window's page:
one put at pixels that names the window it is anchored to."
  (and (eq (car-safe position) 'pixel) (alist-get 'romacs-layer-anchor parameters)))

(defun romacs-layer--drawer (side width border &optional root)
  "Where a SIDE (`left' or `right') drawer WIDTH text pixels wide with
BORDER pixels goes on ROOT: full height between the chrome bands, flush
with the docked side so no underlying text slivers show."
  (let* ((root (or root (romacs-chrome-root-frame)))
         (inset (frame-internal-border-width root))
         (top (max inset (romacs-chrome-top root)))
         (bottom (romacs-layer--bottom root))
         (height (max (frame-char-height root) (- bottom top (* 2 border))))
         (room (max (frame-char-width root) (- (frame-native-width root) (* 2 (+ inset border)))))
         (width (min width room))
         (left (if (eq side 'right)
                   (- (frame-native-width root) inset width (* 2 border))
                 inset)))
    (list left top width height)))

(defun romacs-layer--window-bottom (window width height border insets center cw ch)
  "Place a WIDTH by HEIGHT text-pixel layer with BORDER inside WINDOW's bottom.
INSETS is (SIDE [BOTTOM [TOP]]).  When CENTER is non-nil, centre horizontally
and clamp height inside WINDOW's text rectangle too."
  (pcase-let* ((`(,left ,top ,right ,bottom) (window-edges window t nil t))
               (side (or (car insets) 12))
               (gap (or (cadr insets) (car insets) 12))
               (top-gap (or (nth 2 insets) 0))
               (width (max cw (min width (- right left (* 2 side) (* 2 border)))))
               (height (if center
                           (max ch (min height (- bottom top top-gap gap (* 2 border))))
                         height))
               (outer-height (+ height (* 2 border)))
               (x (if center
                      (+ left (/ (- (- right left) (+ width (* 2 border))) 2))
                    (+ left side)))
               (y (if center
                      (max (+ top top-gap) (- bottom gap outer-height))
                    (- bottom gap outer-height))))
    (list x y width height)))

(defun romacs-layer--point (width height outer-height frame-width ch)
  "Where a `point' layer goes below (or above) point in the selected window."
  (let* ((edges (window-edges nil t nil t))
         (posn (posn-x-y (posn-at-point)))
         (x (+ (nth 0 edges) (or (car posn) 0)))
         (y (+ (nth 1 edges) (or (cdr posn) 0) ch)))
    (list (min x (max 0 (- frame-width width)))
          (if (> (+ y outer-height) (frame-text-height (romacs-chrome-root-frame)))
              (max 0 (- y ch outer-height))
            y)
          width height)))

(defun romacs-layer--own-spacing (frame)
  "The pixels a row of layer FRAME is taller than the frame's line.
Only a `line-spacing' its buffer sets for itself counts: menus and cards
divide the room there is into the frame's lines, so the default and the
frame's value, meant for text one reads, would push their last rows out."
  (let ((window (frame-root-window frame)))
    (with-current-buffer (window-buffer window)
      (unless (and line-spacing (local-variable-p 'line-spacing))
        (setq-local line-spacing 0)))
    (romacs--line-height window 'spacing)))

(defun romacs-layer--placement (position columns lines border &optional root spacing part)
  "Where POSITION puts a layer of COLUMNS by LINES with BORDER pixels on ROOT:
\(LEFT TOP WIDTH HEIGHT), outer position and text size in pixels.  Each of
LINES, whole or not, is SPACING pixels taller than the frame's.  PART, a
part of a window's page, is as wide as COLUMNS, others at most as ROOT."
  (let* ((root (romacs-layer--position-root position root))
         (cw (frame-char-width root)) (ch (frame-char-height root))
         (inset (frame-internal-border-width root))
         (frame-width (- (frame-text-width root) (* 2 border)))
         (asked (and columns (round (* columns cw))))
         (width (if (and asked (not part)) (min asked frame-width) asked))
         (height (and lines (round (* lines (+ ch (or spacing 0))))))
         (outer-height (and height (+ height (* 2 border)))))
    (pcase position
      ('bottom
       (let ((top (- (romacs-layer--bottom root) outer-height)))
         (list inset (max inset top) frame-width height)))
      ('float
       (let* ((width (min width (- frame-width (* 2 romacs-layer-margin))))
              (bottom (- (romacs-layer--bottom root) (romacs-layer-float-gap root)))
              (height (max ch (min height (- bottom (romacs-chrome-top root) (* 2 border))))))
         (list (+ inset (/ (- (frame-text-width root) width (* 2 border)) 2))
               (max (romacs-chrome-top root) (- bottom height (* 2 border)))
               width height)))
      ('center
       (let ((width (min width (- frame-width (* 4 cw)))))
         (list (+ inset (/ (- frame-width width) 2)) (+ inset (/ (- (frame-text-height root) outer-height) 2)) width height)))
      (`(drawer ,side) (romacs-layer--drawer side width border root))
      (`(at ,window ,pos) (romacs-layer--after window pos width height border))
      (`(pixel ,left ,top) (list left top width height))
      (`(window-bottom ,window . ,insets)
       (romacs-layer--window-bottom window width height border insets nil cw ch))
      (`(window-bottom-center ,window . ,insets)
       (romacs-layer--window-bottom window width height border insets t cw ch))
      ('point (romacs-layer--point width height outer-height frame-width ch))
      (_ (error "Unknown layer position %S" position)))))

(defun romacs-layer--after (window pos width height border)
  "Where a layer of WIDTH by HEIGHT text pixels inside BORDER goes after
POS in WINDOW: one column after POS's glyph, its text on POS's row; on
the row below, flush with the window's right edge, when it would cross
that edge; on the row above when the row below is past the window's
bottom.  As (LEFT TOP WIDTH HEIGHT), or nil when POS is not shown."
  (when-let* ((posn (posn-at-point pos window))
              (xy (posn-x-y posn)))
    (let* ((edges (window-edges window t nil t))
           (left (nth 0 edges)) (top (nth 1 edges)) (right (nth 2 edges)) (bottom (nth 3 edges))
           (ch (frame-char-height (window-frame window)))
           (outer (+ width (* 2 border)))
           (x (+ left (car xy) (frame-char-width (window-frame window))))
           (y (+ top (cdr xy))))
      (cond
       ((<= (+ x outer) right))
       ((<= (+ y ch height) bottom) (setq x (max left (- right outer)) y (+ y ch)))
       (t (setq x (max left (- right outer)) y (max top (- y height)))))
      (list x (- y border) width height))))

(defvar romacs-layer-show-functions nil
  "Functions called with a layer's frame as it is shown anew.")

(cl-defun romacs-layer-show (buffer &key position columns lines max-lines root parameters)
  "Show BUFFER in a layer over the frame and return the layer's frame.
POSITION is `bottom', `float' (centred, a margin above the bottom),
`center', `point', (drawer left|right), (at WINDOW POS),
\(window-bottom WINDOW ...) or (window-bottom-center WINDOW ...),
`romacs-layer-position' by default; nil, showing nothing, when POS is
not shown in WINDOW.  COLUMNS and LINES, whole or not, size it, by default to
BUFFER's text in the room there, at most MAX-LINES (`romacs-layer-max-lines').
ROOT overrides the parent top-level frame; window-bearing positions derive
it from their window automatically.  PARAMETERS are applied before border
measurement, placement, sizing, and visibility; unless they set it, the
window of a window-bearing POSITION is the frame's `romacs-layer-anchor'.
A layer is kept inside the native window, but one at pixels whose PARAMETERS
set that anchor is a part of the window's page: it keeps its place and width
and is cut off with the window."
  (let* ((buffer (window-normalize-buffer buffer))
         (pos (or position romacs-layer-position))
         (root (romacs-layer--position-root pos root))
         (frame (romacs-layer--frame buffer root)) (part (romacs-layer--page-part-p pos parameters)))
    (modify-frame-parameters frame `(,@parameters (romacs-layer-anchor . ,(romacs-layer--position-window pos))))
    (let* ((border (or (frame-parameter frame 'child-frame-border-width) 0)) (most (or max-lines romacs-layer-max-lines))
           (rows (and lines (min lines most))) (spacing (romacs-layer--own-spacing frame))
           (room (when (pcase pos ('bottom (null lines)) (`(drawer ,_) (null columns)) (_ (not (and columns lines))))
                   (romacs-layer--placement pos (or columns (frame-width root)) (or rows most) border root spacing part)))
           (text (pcase room
                   (`(,_ ,_ ,w ,h) (romacs-layer-text-size buffer (/ w (frame-char-width root)) (/ h (+ (frame-char-height root) spacing)) root)))))
      (pcase (romacs-layer--placement pos (or columns (car text)) (or rows (cdr text)) border root spacing part)
        ((and `(,_ ,_ ,_ ,_) placed)
         (pcase-let ((`(,left ,top ,width ,height)
                      (if part placed
                        (apply #'romacs-layer--clamp (append placed (list border root))))))
           (set-frame-size frame width height t)
           (set-frame-position frame left top))
         (let ((anew (not (frame-visible-p frame))))
           (when anew (set-window-start (frame-root-window frame) (with-current-buffer buffer (point-min))
                                        (eq (frame-parameter frame 'romacs-layer-interaction) 'focusable)))
           (make-frame-visible frame)
           (when anew (run-hook-with-args 'romacs-layer-show-functions frame)))
         frame)
        (_ (romacs-layer-hide buffer) nil)))))

(defun romacs-layer-hide (buffer)
  "Hide the layer showing BUFFER, keeping its frame for the next show."
  (let* ((buf (get-buffer buffer))
         (frame (and buf (gethash buf romacs-layer--frames))))
    (when (and (frame-live-p frame) (frame-visible-p frame))
      (make-frame-invisible frame))))

(defun romacs-layers ()
  "The child frames shown over the frame, oldest first: for each, a plist
of its buffer, kind, interaction (`passive' by default), anchor window,
outer position in its parent, and text size in columns and lines."
  (cl-loop for frame in (visible-frame-list)
           when (frame-parent frame)
           collect (list :frame frame
                         :buffer (window-buffer (frame-root-window frame))
                         :kind (frame-parameter frame 'romacs-popup-kind) :anchor (frame-parameter frame 'romacs-layer-anchor)
                         :interaction (or (frame-parameter frame 'romacs-layer-interaction) 'passive)
                         :position (frame-position frame)
                         :size (cons (frame-text-cols frame) (frame-text-lines frame))
                         :minibuffer (eq frame (romacs--minibuffer-host frame)))))

;; Messages as toasts: a stack from the top-right corner of the selected
;; window's text (or the frame's, `romacs-layer-toast-position'), which
;; covers no pane header and no minibuffer.  The echo area's semantics are
;; GNU's (`message', `current-message', *Messages*); only where a message
;; shows is ours (ledger/divergences VM2-ECHO-LAYER).

(defcustom romacs-layer-toast-timeout 2.5
  "Seconds a message toast shows before it hides, unless the next command
clears the echo area first.  A command that leaves the same message
again keeps it up this long from then.  A question stays until answered."
  :type 'number)

(defcustom romacs-layer-toast-max 1
  "Most message toasts shown at once; the oldest goes first.  At 1, a new
message replaces the shown one in place."
  :type 'natnum)

(defcustom romacs-layer-toast-ignore '("\\`Quit\\'")
  "Regexps of messages never shown as toasts; *Messages* still logs them."
  :type '(repeat regexp))

(defcustom romacs-layer-toast-width 420
  "Widest a toast is, in pixels; never wider than its pane less 24."
  :type 'natnum)

(defcustom romacs-layer-toast-position 'window
  "Where message toasts stack.
`window': from the top-right corner of the selected window's text, inside
its pane, following the selection and the window's size.
`frame': from the frame's top-right corner, below `romacs-chrome-top'."
  :type '(choice (const window) (const frame)))

(defvar romacs-layer-echo-claim-functions nil
  "Functions offered the echo area's new message before it shows as a
toast, each called with the text; one returning non-nil has shown it
otherwise (an eval chip, romacs-eval-chip.el), and no toast shows.")

(defvar romacs-layer--toast-lasting nil
  "The buffers of toasts the echo area's clearing leaves (`romacs-layer-notify').")

(defvar romacs-layer--toasts nil
  "The toasts shown, newest first: each (BUFFER SHOWN TIMER TEXT COLUMNS KIND),
SHOWN the text as it fits (`romacs-layer--toast-text'), TEXT the
message, COLUMNS SHOWN's widest line as painted, measured once, KIND
as `romacs-layer-toast' took it.")

(defun romacs-layer--toast-buffer ()
  "A toast buffer no shown toast uses."
  (let ((used (mapcar #'car romacs-layer--toasts)) (n 0) buffer)
    (while (memq (setq buffer (get-buffer-create (format " *romacs-toast-%d*" n))) used)
      (setq n (1+ n)))
    (with-current-buffer buffer
      (setq-local mode-line-format nil header-line-format nil cursor-type nil nobreak-char-display nil
                  line-spacing 0 tab-width romacs-layer--toast-tab-width)
      (romacs-layer-wrap-words))
    buffer))

(defcustom romacs-layer-toast-min-columns 30
  "Fewest text columns a toast in the selected window has; a narrower
window's toasts stack in the frame's corner."
  :type 'natnum)

(defvar romacs-layer--toast-placed nil
  "What the toasts were last stacked for: the root, the areas and the toasts.")

(defun romacs-layer--toast-area ()
  "Where toasts stack, in the root frame's native pixels: (LEFT TOP RIGHT
BOTTOM COLUMNS), COLUMNS the most a toast's text is wide.  For `window'
\(`romacs-layer-toast-position') the selected window's text and the room right
of its page, else the frame's area between its chrome, as for a window that
shows too little of itself for `romacs-layer-toast-min-columns' or
`romacs-layer-toast-lines' with their padding and margin."
  (let* ((root (romacs-chrome-root-frame))
         (cw (frame-char-width root))
         (window (and (eq romacs-layer-toast-position 'window) (romacs-layer--toast-window)))
         (edge (- (frame-native-width root) (frame-internal-border-width root)))
         (floor (romacs-chrome-bottom root))
         (needed (+ 12 (* 2 romacs-layer--toast-padding) (* (max 1 romacs-layer-toast-lines) (frame-char-height root))))
         ;; The columns a toast PIXELS wide holds for its text: less the
         ;; glass padding either side and the column a window's last keeps
         ;; for its continuation glyph.
         (columns (lambda (pixels) (1- (/ (- pixels (* 2 romacs-layer--toast-padding)) cw))))
         (widest (funcall columns romacs-layer-toast-width)))
    (or (and (window-live-p window)
             (pcase-let* ((`(,left ,top ,end ,bottom) (romacs-chrome-window-edges window))
                          (right (min edge (+ end (nth 2 (window-measure-room window t)))))
                          (room (funcall columns (- right left 24))))
               (and (>= room romacs-layer-toast-min-columns) (>= (- bottom top) needed)
                    (list left top right bottom (min widest room)))))
        (list 0 (romacs-chrome-top root) edge floor
              (min widest (funcall columns (- (frame-native-width root) 24)))))))

(defun romacs-layer--toast-areas ()
  "Where toasts stack and where messages without room there do, the frame."
  (list (romacs-layer--toast-area) (let ((romacs-layer-toast-position 'frame)) (romacs-layer--toast-area))))

(defun romacs-layer--toast-follow (frame)
  "Restack the toasts after a change to FRAME's windows (the selection, a
size, a place), when FRAME is the root frame and where they go moved."
  (when (and romacs-layer--toasts (eq frame (romacs-chrome-root-frame))
             (not (equal romacs-layer--toast-placed (list frame (romacs-layer--toast-areas) romacs-layer--toasts))))
    (romacs-layer--toast-stack)))

(defun romacs-layer--toast-hooks (on)
  "Follow window changes while toasts show (ON), else not."
  (dolist (hook '(window-selection-change-functions window-state-change-functions))
    (if on (add-hook hook #'romacs-layer--toast-follow) (remove-hook hook #'romacs-layer--toast-follow))))

(defun romacs-layer--toast-stack ()
  "Stack toasts from the top right, question first, then newest.
If the pane would hide the newest message, the messages use the whole frame."
  (pcase-let* ((root (romacs-chrome-root-frame)) (areas (romacs-layer--toast-areas)) (`(,pane ,whole) areas)
               (messages (seq-remove #'romacs-layer--question-p romacs-layer--toasts)))
    (romacs-layer--toast-hooks romacs-layer--toasts)
    (setq romacs-layer--toast-placed (list root areas romacs-layer--toasts))
    (romacs-layer--toast-place root pane (seq-filter #'romacs-layer--question-p romacs-layer--toasts))
    (when (romacs-layer--toast-place root pane messages (not (equal pane whole)))
      (romacs-layer--toast-place root whole messages))))

(defun romacs-layer--question-start (root top margin)
  "Keep a question clear of a visible prompt and its count on ROOT."
  (let ((host (romacs--minibuffer-host root)))
    (+ margin (if (and host (frame-visible-p host))
                  (max top (+ (cdr (frame-position host)) (window-pixel-height (minibuffer-window root))))
                top))))

(cl-defun romacs-layer--toast-place (root area toasts &optional elsewhere)
  "Place TOASTS in AREA of ROOT, from its top right.
With ELSEWHERE, return t at once if a message, the first, has no room there."
  (pcase-let* ((`(,_ ,area-top ,right ,bottom ,most) area)
               (cw (frame-char-width root))
               (asked (seq-find #'romacs-layer--question-p romacs-layer--toasts))
               (asked (and asked (romacs-layer--frame-of (car asked) root)))
               (margin 12) (gap 8) (top (+ area-top margin)))
    (dolist (toast toasts)
      (let* ((frame (romacs-layer--frame (car toast) root))
             (face (and (eq (nth 5 toast) 'error) 'romacs-layer-toast-error))
             (columns (max 1 (min most (nth 4 toast))))
             ;; One column more: a window's last holds its continuation glyph.
             (width (* (1+ columns) cw)) border height)
        (modify-frame-parameters frame `(,@(romacs-layer-glass-parameters romacs-layer-glass 'romacs-layer-toast)
                                         (romacs-layer-glow-face . ,face) (romacs-layer-outline-face . ,face)))
        (set-window-start (frame-root-window frame) 1)
        (setq border (or (frame-parameter frame 'child-frame-border-width) 0))
        ;; Its rows as its width wraps them at words.
        (set-frame-size frame width (frame-text-height frame) t)
        (setq height (romacs-layer--toast-height frame (nth 1 toast) columns))
        (set-frame-size frame width height t)
        ;; Only the first toast can borrow from the top margin.
        (when (and (= top (+ area-top margin)) (> (+ top height (* 2 border)) bottom)
                   (not (romacs-layer--question-p toast)))
          (setq top (+ area-top (max 0 (/ (- bottom area-top height (* 2 border)) 2)))))
        (setq top (romacs-layer--clear-top (list (- right width (* 2 border) margin) top
                                                 (- right margin) (+ top height (* 2 border)))
                                           (romacs-layer--toast-obstacles toast root asked) gap))
        ;; With no room under a prompt the question goes over it, at the top,
        ;; if its help has two rows there.  Else that shows above it.
        (when (romacs-layer--question-p toast)
          (let ((lowest (- (romacs-chrome-bottom root (romacs--minibuffer-host root)) margin height (* 2 border))) (start (romacs-layer--question-start root area-top margin)))
            (when (> top lowest)
              (setq top (if (>= (- lowest start) (* 2 (+ margin (frame-char-height root)))) start
                          (nth 1 (romacs-layer--clamp 0 top width height border root)))))))
        (set-frame-position frame (- right width (* 2 border) margin) top)
        (if (and (> (+ top height (* 2 border)) bottom) (not (romacs-layer--question-p toast)))
            (if (and elsewhere (eq toast (car toasts)))
                (cl-return-from romacs-layer--toast-place t)
              (when (frame-visible-p frame) (make-frame-invisible frame)))
          ;; A new toast shows above every other layer, the panel too.
          (unless (frame-visible-p frame) (make-frame-visible frame) (raise-frame frame)))
        (setq top (+ top height (* 2 border) gap))))))

(defun romacs-layer--toast-expire (buffer)
  "Hide the toast showing BUFFER and close up the stack."
  (setq romacs-layer--toast-lasting (delq buffer romacs-layer--toast-lasting))
  (setq romacs-layer--toasts (seq-remove (lambda (toast) (eq (car toast) buffer)) romacs-layer--toasts))
  (romacs-layer-hide buffer)
  (romacs-layer--toast-stack))

(defun romacs-layer-question (text)
  "Keep TEXT's toast up as the question the next key answers.
With TEXT nil it is answered, and its toast goes."
  (when-let* ((old (romacs-layer--ask text)))
    (romacs-layer-toast-hide-text old)))

(defun romacs-layer--toast-time-up (buffer)
  "Hide the toast showing BUFFER, whose time is up, but not the question's."
  (unless (romacs-layer--question-p (assq buffer romacs-layer--toasts))
    (romacs-layer--toast-expire buffer)))

(defun romacs-layer--toast-make-room ()
  "Take down the toasts a new one leaves no room for, the question aside.
Return the buffer of the newest taken, its layer still up for reuse, or nil."
  (let ((gone (nthcdr (1- (max 1 romacs-layer-toast-max))
                      (seq-remove #'romacs-layer--question-p romacs-layer--toasts))))
    (mapc (lambda (toast) (cancel-timer (nth 2 toast))) gone)
    (mapc (lambda (toast) (romacs-layer-hide (car toast))) (cdr gone))
    (setq romacs-layer--toasts (seq-difference romacs-layer--toasts gone #'eq)
          romacs-layer--toast-lasting (seq-difference romacs-layer--toast-lasting (mapcar #'car gone) #'eq))
    (caar gone)))

(defun romacs-layer-toast-clear ()
  "Hide every toast but the lasting ones (`romacs-layer-notify') and the
question's as the echo area clears.  Nothing to do when none shows: the
echo area clears after every command that leaves no message."
  (when romacs-layer--toasts
    (let ((toasts (seq-remove (lambda (toast) (or (memq (car toast) romacs-layer--toast-lasting) (romacs-layer--question-p toast)))
                              romacs-layer--toasts)))
      (setq romacs-layer--toasts (seq-difference romacs-layer--toasts toasts #'eq)
            romacs-layer--toast-placed nil)
      (romacs-layer--toast-hooks romacs-layer--toasts)
      (dolist (toast toasts)
        (cancel-timer (nth 2 toast))
        (romacs-layer-hide (car toast))))))

(defun romacs-layer-toast-hide-text (text)
  "Hide the toasts but the lasting ones that show TEXT: another layer
shows it now (`romacs-layer-echo-claim-functions')."
  (dolist (toast romacs-layer--toasts)
    (when (and (not (memq (car toast) romacs-layer--toast-lasting)) (equal-including-properties text (nth 3 toast)))
      (cancel-timer (nth 2 toast))
      (romacs-layer--toast-expire (car toast)))))

(defun romacs-layer-notify (text &optional kind)
  "Show TEXT as a toast that lasts its time whatever the next command is:
news from elsewhere, which the echo area's clearing says nothing about.
KIND is as for `romacs-layer-toast'."
  (romacs-layer-toast text kind)
  (cl-pushnew (caar romacs-layer--toasts) romacs-layer--toast-lasting))

(defun romacs-layer-toast (text &optional kind)
  "Show TEXT as a toast for `romacs-layer-toast-timeout' seconds.
KIND `error' draws it with `romacs-layer-toast-error''s glow, any other is
a role whose icon leads it (`romacs-icons-lead').  The same TEXT as the
newest toast, faces and KIND too, shows that one longer, untouched.  With
the most toasts shown, the oldest's layer shows TEXT in its place.  The
question the next key answers takes no other's place, and shows once."
  (let* ((question (equal text romacs-layer--question))
         (up (if question (seq-find #'romacs-layer--question-p romacs-layer--toasts) (car romacs-layer--toasts))))
    (if (and up (or question (and (equal-including-properties text (nth 3 up)) (eq kind (nth 5 up)))))
        (timer-set-time (nth 2 up) (timer-relative-time nil romacs-layer-toast-timeout))
      (let* ((buffer (or (and (not question) (romacs-layer--toast-make-room)) (romacs-layer--toast-buffer)))
             (glyph (and kind (fboundp 'romacs-icon)
                         (if (eq kind 'error) (and (romacs-icons-show-p 'toast) (romacs-icon 'error 'romacs-layer-toast-error)) (romacs-icons-lead kind "" 'toast))))
             (glyph (and glyph (not (string-empty-p glyph)) (concat (string-trim-right glyph) " ")))
             (columns (nth 4 (romacs-layer--toast-area)))
             ;; The icon is shaped with the text in one budget; the text keeps the toast's
             ;; foreground.  A question was cut for its room, which can be more, by what asks it.
             (shown (romacs-layer--toast-text (if glyph (concat glyph text) text) columns (and question (1+ (length text))))))
        (with-current-buffer buffer
          (let ((inhibit-read-only t)) (erase-buffer) (insert shown))
          ;; The keys alone have the accent.
          (kill-local-variable 'face-remapping-alist)
          (when question (romacs-faces-remap '(minibuffer-prompt) 'bold)))
        (push (list buffer shown (run-at-time romacs-layer-toast-timeout nil #'romacs-layer--toast-time-up buffer) text
                    (romacs-layer--toast-columns shown columns) kind)
              romacs-layer--toasts)
        (romacs-layer--toast-stack)))))

;; A command's error, reported by the command loop, and an undefined key's
;; message show as error toasts (`romacs-complete--message').

(defvar romacs-layer--command-error nil
  "Non-nil from the command loop's report of an error (not a quit) until
the echo area's next message or clearing.")

(defun romacs-layer--note-command-error (data &rest _)
  "Before the command loop reports DATA: its message is an error's."
  (unless (memq 'quit (get (car data) 'error-conditions))
    (setq romacs-layer--command-error t)))

(defun romacs-layer--note-undefined (&rest _)
  "Before `undefined' reports a key bound to nothing: an error's message."
  (setq romacs-layer--command-error t))

(defun romacs-layer-toast-kind ()
  "The kind of toast the echo area's new message takes, and forget it:
`error' after a command error or an undefined key, else nil."
  (prog1 (and romacs-layer--command-error 'error)
    (setq romacs-layer--command-error nil)))

;; The minibuffer and the echo area wrap at words too: minibuffers as each
;; is entered, the echo area at its first message (ledger/divergences
;; VM2-WRAP-WORDS).

(defun romacs-layer--wrap-echo-area (&optional _text)
  "Make the echo area's buffer wrap at words, once."
  (let ((echo (get-buffer " *Minibuf-0*")))
    (when (and echo (not (buffer-local-value 'word-wrap echo)))
      (romacs-layer-wrap-words echo))))

(add-hook 'minibuffer-setup-hook #'romacs-layer-wrap-words)
(add-hook 'romacs-echo-area-functions #'romacs-layer--wrap-echo-area)

(provide 'romacs-layer)
;;; romacs-layer.el ends here
