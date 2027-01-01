;;; romacs-complete-panel.el --- Minibuffer panel  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Portions Copyright (C) 2021-2026 Free Software Foundation, Inc.,
;; from vertico.el by Daniel Mendler, kept as the GPL requires.

;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Keywords: convenience, files, matching, completion

;; Romacs: derived from vertico.el by Daniel Mendler
;; (https://github.com/minad/vertico), vertico commit c60d802 ("README:
;; Remove old section about Tramp"), version 2.15.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Turn the visible candidates into rows and fit the panel to the frame.  A
;; prompt without candidates measures its own text.

;;; Code:

(eval-when-compile
  (require 'cl-lib)
  (require 'subr-x))
(require 'romacs-faces)
(require 'romacs-layer)
(require 'romacs-popup)
(require 'romacs-input-core)
(require 'romacs-complete-rows)
(require 'romacs-complete-mouse)
(require 'romacs-complete-preview)
(require 'romacs-key-hint)
(require 'romacs-ui-card)

;; Romacs: one panel, as Zed's file finder shows one (its proportions:
;; about 11% down, 42% wide); the position moves it and nothing else.
(defcustom romacs-complete-position 'top
  "Where the minibuffer's panel shows, vertically.
`top': near the frame's top.  `center': centred on the frame.
`bottom': near its bottom, above the mode line of the window the
minibuffer was entered from.  `window': over the header line (else the
top line) of that window, as wide as it, so a reader that filters the
window's rows covers none of them while it offers no candidates; bind
it around such a read.  A function: over the box it returns, (LEFT TOP
WIDTH HEIGHT RADIUS [SIDE]) in the frame's pixels, as `romacs-ui-box-place'
does, the input filling that box, its text SIDE pixels in or as many as are
over it, whichever is less, and the candidates below.  The window the
minibuffer was entered from, the panel's `romacs-layer-anchor', stays the
active one.  Nil from it is as `top'.  It is called without arguments as the
panel opens, and when the frame changes size.  Set it in the minibuffer,
from its setup hook: a box is one read's, not of those entered from it.  The
panel is otherwise the same in each: centred across the frame,
`romacs-complete-center-width' of it wide, glass
\(`romacs-layer-glass'), its input on top and its candidates below.
At `top' and `center' its input stays where the tallest panel would
start, so it grows downward as candidates come and go; at `bottom' it is
as tall as what it shows, its bottom edge a line above the mode line, so
a prompt alone is one line there and the panel grows upward."
  :group 'romacs-complete
  :type '(choice (const top) (const center) (const bottom) (const window) function))

(defcustom romacs-complete-center-width nil
  "Width of the centred panel, as a fraction of the frame's width.
Nil fits 100 columns with notes, otherwise 42 percent with at least 60 columns."
  :group 'romacs-complete
  :type '(choice (const :tag "Automatic" nil) number))

;;;; Candidate rows

(defvar-local romacs-complete-indent 0
  "In a minibuffer over a box it is given, a field, the columns its rows stand
in, for their text to start where what is typed does.")

;; Romacs: the rows shown, for the layer's size and for agents and tests.
(defvar-local romacs-complete--current-line nil
  "The row of the shown candidates the current one is on, or nil.")

(defvar-local romacs-complete--lines nil
  "The candidate rows last shown.")

(defvar-local romacs-complete--titles-above 0
  "How many lines above the first shown the group titles pushed out.")

;; Romacs: the rows are as wide as the layer's candidate window.
(defun romacs-complete--window-width ()
  "The width of the window showing the candidates, in columns of their text."
  ;; A batch reader still prepares the rows, including their affixes.
  (let ((window (if (display-graphic-p) (frame-first-window (romacs-complete--frame))
                  (minibuffer-window))))
    (if (romacs-complete--text) (/ (window-body-width window t) (default-font-width))
      (window-width window))))

(defun romacs-complete--icon-column-p ()
  "Whether the panel keeps a column for icons, even on rows without one."
  (let ((category (romacs-complete--metadata-get 'category)))
    (and (romacs-icons-show-p 'completion) (not (bound-and-true-p nerd-icons-completion-mode))
         (or (memq category '(library-item romacs-link))
             (romacs-icons-for-completion category (if (and (eq category 'multi-category) (> romacs-complete--total 0))
                                                       (aref romacs-complete--candidates 0) ""))))))

(defun romacs-complete-toggle-preview ()
  "Toggle previews for this and subsequent readers."
  (interactive nil minibuffer-mode)
  (let ((shown (window-live-p romacs-complete--preview-window)))
    (customize-set-variable 'romacs-complete-file-preview (not romacs-complete-file-preview))
    (romacs-complete--preview-resize)
    (unless (or shown (window-live-p romacs-complete--preview-window))
      (message (if romacs-complete--provider "No room for a preview" "No preview for this list")))))

(defun romacs-complete--toggle-hint ()
  "The preview key on input glass, only for readers with a provider."
  (when-let* ((label (if romacs-complete--preview-limit "hide preview" "preview"))
              (hint (romacs-key-hints (list (cons 'romacs-complete-toggle-preview label)) 'romacs-complete-note))
              ((not (string-empty-p hint))))
    (let ((line (copy-sequence hint)))
      (put-text-property 0 (next-single-property-change 0 'face line) 'face 'romacs-input-key line)
      line)))

(defun romacs-complete--display-count ()
  "Align the prompt with candidate names and the count with the right edge."
  (when (and romacs-complete--provider (not (romacs-layer-question-reads-p)))
    (setq romacs-complete-count-hint (romacs-complete--toggle-hint)))
  (romacs-complete--align-count
   (and (romacs-complete--icon-column-p) (if (romacs-complete--given) "  " "   "))))

(defun romacs-complete--prompt-selection ()
  "Highlight the prompt if selected, but for one in a box it was given: that
is a field, where such text would look marked."
  (let ((inhibit-modification-hooks t))
    (if (and (< romacs-complete--index 0) romacs-complete--allow-prompt (not (romacs-complete--given)))
        (add-face-text-property (minibuffer-prompt-end) (point-max) 'romacs-complete-current 'append)
      (romacs-complete--remove-face (minibuffer-prompt-end) (point-max) 'romacs-complete-current))))

(defun romacs-complete--offered-p ()
  "Whether a key takes the first candidate, none being selected: in a field."
  (and (< romacs-complete--index 0) (romacs-complete--given)))

(defun romacs-complete--marked-line ()
  "The row that has the bar: the current one, or the one that is offered."
  (or romacs-complete--current-line
      (and (romacs-complete--offered-p)
           (cl-position 0 romacs-complete--lines
                        :key (lambda (line) (get-text-property 0 'romacs-complete-index line))))))

(defun romacs-complete--has-notes-p ()
  "Does this table supply notes for the panel?"
  (or (romacs-complete--metadata-get 'annotation-function)
      (romacs-complete--metadata-get 'affixation-function)))

(defun romacs-complete--row-width ()
  (- (romacs-complete--window-width) (if (romacs-complete--given) 4 1)))

(defun romacs-complete--panel-layout (start held width inset)
  "Fit the rows from START, keeping the headings still while HELD."
  (let* ((rows (romacs-complete--prepare-rows start romacs-complete-count romacs-complete--titles))
         (indent (and (romacs-complete--given) romacs-complete-indent))
         (hint (and indent
                    ;; Without its key the row of a field still looks as one.
                    (cons (if (romacs-layer-question-reads-p) ""
                            (string-trim (substring-no-properties (romacs-key-hints '((romacs-complete-insert . ""))))))
                          (if (romacs-complete--text) (list (default-font-width)) 1)))))
    (romacs-complete--layout
     rows romacs-complete-count romacs-complete--index width (or indent inset) hint
     (and held romacs-complete--titles-above)
     (and (not romacs-complete--preview-limit) (not (romacs-complete--cached-column width))
          (romacs-complete--has-notes-p) romacs-complete--candidates))))

(cl-defun romacs-complete--panel-lines (&optional (width (romacs-complete--row-width)))
  "Prepare the visible rows at WIDTH, holding them still during a press."
  (let* ((held (romacs-gesture-shows-p (list romacs-complete--candidates)))
         (start (if held romacs-complete--scroll (romacs-complete--compute-scroll romacs-complete-count)))
         ;; An icon can paint beyond its cell.  A field supplies its own inset.
         (inset (and (not (romacs-complete--given)) (romacs-complete--icon-column-p) romacs-complete--list-inset))
         (layout (or (and romacs-complete--preview-limit
                          (romacs-complete--preview-page start romacs-complete-count width inset))
                     (romacs-complete--panel-layout start held width inset))))
    (setq romacs-complete--current-line (car layout)
          romacs-complete--titles-above (cadr layout))
    (cddr layout)))

;; Romacs: the rows go into the layer's candidate buffer; vertico puts
;; them in an overlay of the minibuffer and grows its window.
(defun romacs-complete--display-candidates (lines)
  "Show LINES in the minibuffer's layer."
  (setq romacs-complete--lines lines)
  (let ((buffer (romacs-complete--candidates-buffer)) (candidates romacs-complete--candidates)
        (over (if (romacs-complete--given) (romacs-complete--over-rows (romacs-complete--frame)) 0)))
    (with-current-buffer buffer
      (setq romacs-complete--shown candidates)
      (let ((inhibit-read-only t) (inhibit-modification-hooks t))
        (erase-buffer)
        (if (= over 0) (apply #'insert lines)
          (insert (romacs-ui-block (apply #'concat lines) :id 'rows :pad (list 0 over 0 0))))
        (when lines (delete-char -1))
        (goto-char (point-min))))
    (romacs-complete--show buffer (length lines) (romacs-complete--marked-line))))

(defvar-local romacs-complete--input-hints nil
  "The reader's commands for accepting free input, for `romacs-key-hints'.")

(defun romacs-complete--no-match ()
  "A note without a candidate index, with a way out for free input.
Under a question that has the next key it names none."
  (let* ((label (concat (make-string romacs-complete-indent ?\s) "No match"))
         (hint (and (memq minibuffer--require-match '(nil confirm confirm-after-completion))
                    (not (romacs-layer-question-reads-p))
                    (romacs-key-hints romacs-complete--input-hints 'romacs-ui-muted
                                      (- (romacs-complete--window-width) (string-width label) 4))))
         (line (concat (propertize label 'face 'romacs-ui-muted)
                       (when (and hint (not (string-empty-p hint))) (concat "  " hint)) "\n")))
    (when-let* ((key (text-property-any 0 (length line) 'face 'help-key-binding line)))
      (put-text-property key (next-single-property-change key 'face line) 'face 'romacs-popup-key line))
    line))

(defun romacs-complete--lay-out ()
  "Show as many candidates as the panel has room for, the current one of them."
  (setq romacs-complete--current-line nil)
  (when romacs-complete--preview-limit
    (romacs-complete--preview-open (romacs-complete--frame)))
  (romacs-complete--display-candidates
   (let ((romacs-complete-count (romacs-complete--rows)))
     (cond ((zerop romacs-complete-count) nil)
           (romacs-complete--candidates (romacs-complete--panel-lines))
           ((romacs-complete--unmatched-p) (list (romacs-complete--no-match)))))))

;;;; The minibuffer's layer (Romacs)

(defvar romacs-complete--layer nil "The child frame hosting the current prompt.")

(defun romacs-complete--candidates-name (depth)
  "Return the name of the candidate buffer for minibuffer DEPTH."
  (format " *romacs-complete-%d*" (max 1 depth)))

(defun romacs-complete--text ()
  "How the text of this input, in a box it is given, differs from the frame's,
as `face-remapping-alist' has it, or nil: its candidates' does so too."
  (and (romacs-complete--given) (assq 'default face-remapping-alist)))

(defun romacs-complete--row-height (root)
  "The pixels in ROOT of a row of this input's candidates."
  (if (romacs-complete--text) (default-line-height) (frame-char-height root)))

(defun romacs-complete--candidates-buffer ()
  "The buffer showing the candidates of the current minibuffer depth."
  (let ((buffer (get-buffer-create (romacs-complete--candidates-name (minibuffer-depth))))
        (text (romacs-complete--text)))
    (with-current-buffer buffer
      (let ((faces (romacs-complete--row-faces text)))
        (unless (equal face-remapping-alist faces)
          (setq-local face-remapping-alist faces)))
      (romacs-complete-mouse--install romacs-complete-mouse-map)
      (setq-local truncate-lines t mode-line-format nil header-line-format nil
                  cursor-type nil cursor-in-non-selected-windows nil
                  ;; A truncated candidate ends in the layer's one-cell `›', not `$'.
                  buffer-display-table (romacs-layer-display-table)))
    buffer))

(defun romacs-complete--host (root)
  "Give top-level ROOT its own minibuffer layer, even before its first prompt."
  (unless (or (frame-parent root) (romacs--minibuffer-host root))
    (let* ((after-make-frame-functions nil)
           (frame (make-frame `((parent-frame . ,root) (romacs-popup-kind . palette)
                                (minibuffer . ,(minibuffer-window root)) (romacs-complete-host . t)
                                (visibility . nil) (romacs-layer-interaction . focusable)
                                ,@romacs-layer-frame-parameters)))
           (window (frame-root-window frame)))
      (set-window-buffer window (romacs-complete--candidates-buffer))
      (set-window-parameter window 'no-other-window t)
      (set-window-parameter window 'no-delete-other-windows t)
      (romacs--host-minibuffer frame))))

(defun romacs-complete--frame ()
  "The selected root's minibuffer layer, styled for the current prompt."
  (setq romacs-complete--layer
        (or (romacs--minibuffer-host) (romacs-complete--host (romacs-chrome-root-frame))))
  (romacs-complete--look romacs-complete--layer)
  romacs-complete--layer)

(defvar-local romacs-complete--panel-columns nil
  "Preferred width decided by the opening metadata of this reader.")

(defun romacs-complete--choose-width ()
  "Size the layer before fitting its first rows, even after an interrupted opening."
  (unless romacs-complete--panel-columns
    (romacs-complete--preview-provider)
    (setq romacs-complete--panel-columns (if (romacs-complete--has-notes-p) 100 60))
    (when (and (minibufferp) (not (romacs-complete--given)) (romacs--minibuffer-host))
      (romacs-complete--refit-panel (romacs-complete--frame) 0))))

(defun romacs-complete--preview-width (room column)
  "Total width of a two-pane picker in ROOM pixels, or nil."
  (when (and romacs-complete-file-preview romacs-complete--provider
             (memq romacs-complete-position '(top center))
             (>= room (* 90 column)))
    (min (* 142 column) (- room (* 2 column)))))

(defun romacs-complete--panel-width (room column)
  "Panel width for COLUMN-pixel characters within ROOM pixels."
  (if (and (null romacs-complete-center-width) (eq romacs-complete--panel-columns 100)) (min room (* 100 column))
    (min room (max (* 60 column)
                   (min (- room (* 4 column))
                        (round (* (or romacs-complete-center-width 0.42) room)))))))

(defvar romacs-complete--prompt-width nil
  "The widest line of the shown prompt-only minibuffer, as painted, in
pixels; nil for a completion one (`romacs-complete--measure-prompt').")

(defvar romacs-complete--prompt-lines nil
  "Line count of the shown prompt-only minibuffer, or nil.")

(defvar romacs-complete--prompt-height nil
  "Minibuffer window pixel height last placed for a prompt-only layer, or nil.")

(defvar-local romacs-complete--given nil
  "What `romacs-complete-position', a function, returned in this minibuffer:
\(FUNCTION ROOM . PLACE), with ROOM pixels over the input in PLACE, and so
under it.")

(defun romacs-complete--given ()
  "The box `romacs-complete-position' gives the panel, or nil."
  (when (functionp romacs-complete-position)
    (unless (eq (car romacs-complete--given) romacs-complete-position)
      (let ((place (funcall romacs-complete-position)))
        ;; An input that needs a line less than it did gives it up, or it
        ;; would not fill the box.
        (when (and place resize-mini-windows) (setq-local resize-mini-windows t))
        (setq romacs-complete--given
              `(,romacs-complete-position
                ,(and place (max 0 (ceiling (- (nth 3 place) (default-font-height)) 2))) ,@place))))
    (cddr romacs-complete--given)))

(defun romacs-complete--border (frame)
  "The pixels of FRAME's border."
  (or (frame-parameter frame 'child-frame-border-width) 0))

(defun romacs-complete--air (frame rows)
  "The pixels free in FRAME, the panel, over its input and under it when it
shows ROWS: (OVER . UNDER).  They are what the border leaves of the room in a
box it is given, but all of it over rows, so that the line that parts the
input from them is where the box ends."
  (if (romacs-complete--given)
      (let* ((room (nth 1 romacs-complete--given)) (more (- room (romacs-complete--border frame))))
        (cons more (if (> rows 0) room more)))
    '(0 . 0)))

(defun romacs-complete--over-rows (frame)
  "The pixels free over the first candidate in FRAME, the panel, in a box it is
given: as many as its border has under the last."
  (if (romacs-complete--given) (romacs-complete--border frame) 0))

(defun romacs-complete--row-cut (edge &optional above)
  "Pixels from EDGE to the end of the line it cuts, or its start if ABOVE.
Return nil without a layout, so the next placement measures again."
  (let* ((source (minibuffer-selected-window))
         (bounds (and source (window-pixel-edges source)))
         ;; Keep the source column for side-by-side panes.  Across a split
         ;; measure the line under the centre of the panel instead.
         (crossed (and bounds (not (<= (nth 1 bounds) edge (nth 3 bounds)))))
         (window (if crossed
                     (and (< 0 edge (frame-native-height)) (window-at-x-y (/ (frame-native-width) 2) edge))
                   source))
         (y (and window (- edge (nth 1 (if crossed (window-pixel-edges window) bounds)))))
         ;; Lining up an edge never stops the panel from showing.
         (posn (and y (< 0 y (window-pixel-height window)) (ignore-errors (posn-at-x-y 0 y window)))))
    (when posn
      (let ((in (cdr (posn-object-x-y posn))) (height (cdr (posn-object-width-height posn))))
        (if (and in height (null (posn-area posn)) (< 0 in height))
            (if above in (- height in))
          0)))))

(defvar-local romacs-complete--snapped-top nil
  "Requested and actual top, held while previews change the text underneath.")

(defun romacs-complete--snap-top (top minimum)
  "Align TOP once.  Clear an ordinary line below the header, never chase a banner."
  (unless (eq top (car romacs-complete--snapped-top))
    (setq romacs-complete--snapped-top
          (when-let* ((cut (romacs-complete--row-cut top t))
                      (start (- top cut)))
            (cond ((>= start minimum) (cons top start))
                  ((< top minimum) (cons top top))
                  (t (when-let* ((rest (romacs-complete--row-cut top)))
                       (cons top (if (< rest (* 2 (frame-char-height))) (+ top rest) top))))))))
  (or (cdr romacs-complete--snapped-top) top))

(defvar-local romacs-complete--snapped-bottom nil
  "Bottom edge and the extra space to keep below the last candidate.")

(defun romacs-complete--bottom-space (edge ch root)
  "End below the line cut by EDGE if less than CH pixels will do.
Keep the same space while previews change the text in ROOT."
  (unless (eq edge (car romacs-complete--snapped-bottom))
    (setq romacs-complete--snapped-bottom
          (when-let* ((cut (romacs-complete--row-cut edge))) (cons edge cut))))
  (let ((space (or (cdr romacs-complete--snapped-bottom) 0)))
    (if (and (< space ch) (<= (+ edge space romacs-layer-margin) (frame-native-height root))) space 0)))

(defun romacs-complete--cut-air (frame rows height)
  "`romacs-complete--air' of FRAME with ROWS as FRAME is HEIGHT pixels, less
than it needs where its parent ends: the input is never what is cut."
  (pcase-let ((`(,over . ,under) (romacs-complete--air frame rows))
              (mini (window-pixel-height (minibuffer-window (frame-parent frame)))))
    (cons over (max 0 (min under (- height over mini))))))

(defun romacs-complete--input-height (frame rows)
  "The pixels the input takes in FRAME, the panel, when it shows ROWS."
  (pcase-let ((`(,over . ,under) (romacs-complete--air frame rows)))
    (+ over (window-pixel-height (minibuffer-window (frame-parent frame))) under)))

(defun romacs-complete--prompt-room (frame)
  "The widest FRAME's layer can be, in pixels: its root frame's text width
less the layer's borders."
  (- (frame-text-width (frame-parent frame)) (* 2 (or (frame-parameter frame 'child-frame-border-width) 0))))

(defun romacs-complete--prompt-box (widest room column)
  "The pixels, up to ROOM, of a layer with a prompt alone, WIDEST at most.
Two COLUMNs are spare: the continuation glyph's and the cursor's."
  (max (romacs-complete--panel-width room column) (min room (+ widest (* 2 column)))))

(defun romacs-complete--measure-prompt (buffer column room)
  "The widest line of BUFFER's text (its prompt and input) as painted, in
pixels, COLUMN-pixel characters, at most ROOM: each line with its own
faces and display properties through `string-pixel-width', in BUFFER,
so a glyph the font draws wider than a cell and a face's height count;
its columns times COLUMN where the display cannot measure.  Only what
can matter is read, so an edit of a long input costs no more: a line is
read no further than ROOM's columns of characters, its end searched
for no further, and one longer than that counts as filling ROOM (a
small face's characters might still fit it: the layer then takes the
room rather than wrap them); no line is read once one has filled ROOM."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (let ((widest 0) (most (1+ (/ room (max 1 column)))))
        (while (and (not (eobp)) (< widest room))
          (let* ((start (point))
                 (limit (min (point-max) (+ start most)))
                 ;; The line's end, searched no further than LIMIT (past the
                 ;; prompt's field: the input is on the line too).
                 (end (if (search-forward "\n" limit t) (1- (point)) limit))
                 (cut (and (= end limit) (< limit (point-max)) (/= (char-after limit) ?\n))))
            (if cut
                (setq widest room)
              ;; The line with its faces, without the prompt's read-only and
              ;; field properties, which refuse its copy into the measuring
              ;; buffer.
              (let ((line (buffer-substring start end)))
                (remove-text-properties 0 (length line) '(read-only nil field nil front-sticky nil rear-nonsticky nil
                                                           inhibit-read-only nil cursor-intangible nil)
                                        line)
                (setq widest (max widest (or (and (fboundp 'string-pixel-width)
                                                  (ignore-errors (string-pixel-width line buffer)))
                                             (* column (string-width line))))))
              (goto-char (min (point-max) (1+ end))))))
        (min widest room)))))

(defun romacs-complete--prompt-only-p (buffer)
  "Whether BUFFER is a minibuffer with no completion of Romacs's: a
read-from-minibuffer menu (notmuch-jump, read-multiple-choice, y-or-n-p)."
  (and (buffer-live-p buffer) (not (local-variable-p 'romacs-complete--input buffer))))

(defun romacs-complete--prompt-clear-metrics ()
  "Forget where the last prompt was given a place, and a prompt-only one's size."
  (setq romacs-complete--given nil
        romacs-complete--prompt-width nil
        romacs-complete--prompt-lines nil
        romacs-complete--prompt-height nil))

(defun romacs-complete--prompt-record (frame buffer &optional resize)
  "Record prompt metrics for BUFFER in FRAME and return whether they changed.
With RESIZE, let the visible minibuffer wrap before recording its height."
  (let* ((root (frame-parent frame))
         (width (and buffer
                     (romacs-complete--measure-prompt
                      buffer (frame-char-width root) (romacs-complete--prompt-room frame))))
         (lines (and buffer (with-current-buffer buffer (count-lines (point-min) (point-max)))))
         (resized (and resize (frame-visible-p frame) (romacs--resize-mini-window)))
         (height (and buffer (window-pixel-height (minibuffer-window root))))
         (changed (or resized
                      (not (equal width romacs-complete--prompt-width))
                      (not (equal lines romacs-complete--prompt-lines))
                      (not (equal height romacs-complete--prompt-height)))))
    (setq romacs-complete--prompt-width width
          romacs-complete--prompt-lines lines
          romacs-complete--prompt-height height)
    changed))

(defun romacs-complete--refit-panel (panel rows)
  "Place PANEL for ROWS candidates, refitting if the minibuffer height changes."
  (when (or romacs-complete--provider romacs-complete--preview-window)
    (let* ((root (frame-parent panel))
           (room (- (frame-text-width root) (* 2 (romacs-complete--border panel)))))
      (romacs-complete--preview-rows root (romacs-complete--preview-width room (frame-char-width root)))
      (if romacs-complete--preview-limit (setq rows (romacs-complete--rows))
        (romacs-complete--preview-clear))))
  (romacs-complete--place panel rows)
  (when (romacs--resize-mini-window)
    (romacs-complete--place panel (if romacs-complete--preview-limit (romacs-complete--rows) rows))))

(defun romacs-complete--mode-line-top (root)
  "The top of the mode line of the window the minibuffer was entered
from, or the ROOT window a layer it was in is anchored to, in ROOT's
native pixels, or where the native window clips that; or where a layer
anchored at ROOT's bottom ends without one (`romacs-chrome-bottom', the panel
itself excepted)."
  (let ((window (romacs-layer-anchored-window (minibuffer-selected-window) root)))
    (if window (nth 3 (romacs-chrome-window-edges window romacs-complete--layer))
      (romacs-chrome-bottom root romacs-complete--layer))))

(defun romacs-complete--panel-top (root ch borders text-height)
  "Outer top in ROOT with CH-pixel lines and BORDERS pixels around the text.
Only `bottom' follows TEXT-HEIGHT.  Centre the tallest panel with one
input line so wrapping takes room from below without moving the prompt."
  (let ((height (frame-text-height root)) (inset (frame-internal-border-width root)))
    (pcase romacs-complete-position
      ('center
       (let ((lines (min (1+ romacs-complete-count) (/ (- height borders) ch))))
         (+ inset (/ (- height borders (* lines ch)) 2))))
      ('bottom (- (romacs-complete--mode-line-top root) ch borders text-height))
      ;; Leave half a line below the headers on frames under 16 lines tall.
      (_
       ;; Reserve up to three input lines on very short frames.
       (let* ((native (frame-native-height root))
              (limit (cond ((not resize-mini-windows) ch)
                           ((integerp max-mini-window-height) (* ch max-mini-window-height))
                           (t (ceiling (* native (or max-mini-window-height 0.25)))))))
         (let* ((short (< native (* 16 ch)))
                (minimum (+ (romacs-chrome-top root) (if short (/ ch 2) ch)))
                (top (min (- native borders (min (* 3 ch) (max ch limit)))
                          (if short minimum
                            (max minimum (+ inset (max (* 2 ch) (round (* 0.11 height)))))))))
           (romacs-complete--snap-top top minimum)))))))

(defun romacs-complete--below (frame root)
  "The pixels in ROOT for the text of FRAME, the panel, under the top of the
box it is given: in the window that is in, whose last one is its outline."
  (- (min (romacs-chrome-bottom root frame) (1- (romacs-complete--mode-line-top root))) (nth 1 (romacs-complete--given)) (* 2 (romacs-complete--border frame))))

(defun romacs-complete--room (frame root ch)
  "Text height available to FRAME in ROOT with CH-pixel rows."
  (let ((borders (* 2 (romacs-complete--border frame))))
    (cond
     ((romacs-complete--given) (romacs-complete--below frame root))
     ((eq romacs-complete-position 'bottom) (romacs-complete--panel-top root ch borders 0))
     ;; Over a low window the panel can move up to keep the rows in sight.
     ((eq romacs-complete-position 'window) (- (frame-native-height root) borders))
     (t (- (frame-native-height root) borders (max 0 (romacs-complete--panel-top root ch borders 0)))))))

(defun romacs-complete--rows ()
  "Whole rows left below the input at the panel's intended position."
  (if-let* ((frame (or (romacs--minibuffer-host) romacs-complete--layer))
            ((frame-live-p frame)) (root (frame-parent frame)))
      (progn
        (romacs-complete--look frame)
        (let* ((ch (romacs-complete--row-height root))
               (room (- (romacs-complete--room frame root ch)
                        (romacs-complete--input-height frame 1) (romacs-complete--over-rows frame))))
          (when (and romacs-complete--snapped-top (eq romacs-complete-position 'top)
                     (> (cdr romacs-complete--snapped-top) (car romacs-complete--snapped-top))
                     (>= room (+ (* 3 ch) romacs-layer-margin)))
            (cl-decf room romacs-layer-margin))
          (max 0 (min (or romacs-complete--preview-limit romacs-complete-count) (/ room ch)))))
    romacs-complete-count))

(defun romacs-complete--window-placement (frame rows)
  "FRAME's (LEFT TOP WIDTH HEIGHT) for `window' with ROWS candidate rows, or
nil: its input over the header line of the root window the minibuffer was
entered from, or a layer it was in is anchored to: that of its pane where
one line has both, else its top line.  Its bottom is on that line's, and it
is as wide as the window; the candidates are below."
  (let* ((root (frame-parent frame)) (window (romacs-layer-anchored-window (minibuffer-selected-window) root)))
    (when window
      (pcase-let* ((border (or (frame-parameter frame 'child-frame-border-width) 0))
                   (`(,left ,top . ,_) (window-edges window nil nil t))
                   (tab (window-tab-line-height window)) (header (window-header-line-height window))
                   (line (if (= tab header 0) (frame-char-height root) (+ tab header)))
                   (mini (window-pixel-height (minibuffer-window root))))
        (list left
              (- (+ top line) mini (* 2 border))
              (max (frame-char-width root) (- (window-pixel-width window) (* 2 border)))
              (+ (* rows (frame-char-height root)) mini))))))

(defun romacs-complete--given-placement (frame rows)
  "FRAME's (LEFT TOP WIDTH HEIGHT) with ROWS candidate rows over the box
`romacs-complete--given', or nil without one: as high as that at least, ending
under a line of text it would cut, and cut where the frame ends, so its input
is always there."
  (pcase (romacs-complete--given)
    (`(,left ,top ,width ,height . ,_)
     (let* ((root (frame-parent frame)) (borders (* 2 (romacs-complete--border frame)))
            (tall (max (- height borders)
                       (+ (* rows (romacs-complete--row-height root)) (romacs-complete--input-height frame rows)
                          (if (> rows 0) (romacs-complete--over-rows frame) 0)))))
       (list left top (- width borders)
             (min (+ tall (or (and (> rows 0) (romacs-complete--row-cut (+ top tall borders))) 0))
                  (romacs-complete--below frame root)))))))

(defun romacs-complete--placement (frame rows)
  "Where FRAME goes with ROWS candidate rows below the minibuffer
window: (LEFT TOP WIDTH HEIGHT) in pixels, the outer position in the
root frame and the text size.  Centre the tallest panel that fits so
its input stays put.  At `bottom' grow upward from the mode line."
  (let* ((root (frame-parent frame))
         (border (or (frame-parameter frame 'child-frame-border-width) 0))
         (ch (frame-char-height root)) (cw (frame-char-width root))
         (mini (window-pixel-height (minibuffer-window root)))
         (room (- (frame-text-width root) (* 2 border)))
         (normal (or (romacs-complete--preview-width room cw) (romacs-complete--panel-width room cw)))
         ;; A prompt with no candidates (notmuch-jump, a long y-or-n-p) was
         ;; laid out for a minibuffer as wide as the frame, as GNU's is.
         (prompt (and (= rows 0) romacs-complete--prompt-width))
         (width (if prompt (romacs-complete--prompt-box prompt room cw) normal))
         (height (+ (* rows ch) mini))
         (top (max 0 (romacs-complete--panel-top root ch (* 2 border) height))))
    (when (and (> rows 0) (memq romacs-complete-position '(top center)))
      (cl-incf height (romacs-complete--bottom-space (+ top height (* 2 border)) ch root)))
    ;; Centred on the frame: child frames are placed from its native
    ;; origin, outside the internal border round the windows.
    (list (/ (- (frame-native-width root) width (* 2 border)) 2)
          top width height)))

(defvar romacs-complete--looks nil
  "The frame, glass setting and given box the layer's look was last made for.")

(defun romacs-complete--look (frame)
  "Make FRAME glass (`romacs-layer-glass'), else the plain square border,
when the setting changed.  Over a box it is given it has that one's look with
either, as round, with the same room around a line, and an edge in the accent:
glass is then its ground, a floating input's, which parts it from the cards
under it, and its shadow.  It is anchored to the window it was
entered from, which so stays the active one."
  (let* ((given (romacs-complete--given))
         (room (and given (nth 1 romacs-complete--given)))
         (room (and given (min room (or (nth 5 given) room))))
         (anchor (and given (minibuffer-selected-window)))
         (look (list frame romacs-layer-glass room (nth 4 given) anchor)))
    (unless (equal look romacs-complete--looks)
      (setq romacs-complete--looks look)
      (modify-frame-parameters
       frame `((romacs-layer-shadow . ,(and romacs-layer-glass t)) (romacs-layer-anchor . ,anchor)
               ,@(assq-delete-all 'romacs-layer-shadow
                                  (romacs-layer-glass-parameters (or given romacs-layer-glass)
                                                                 (cond ((not romacs-layer-glass) 'default) (given 'romacs-input-surface))
                                                                 room (nth 4 given)))
               ,@(romacs-layer-rim-parameters (and given 'romacs-layer-glow)))))))

(defun romacs-complete--fit (placement border frame-width frame-height)
  "PLACEMENT, (LEFT TOP WIDTH HEIGHT) with BORDER round it, moved and cut
to lie inside a FRAME-WIDTH by FRAME-HEIGHT parent: a child frame out
of its parent is not drawn."
  (pcase-let* ((`(,left ,top ,width ,height) placement)
               (width (max 1 (min width (- frame-width (* 2 border)))))
               (height (max 1 (min height (- frame-height (* 2 border))))))
    (list (max 0 (min left (- frame-width width (* 2 border))))
          (max 0 (min top (- frame-height height (* 2 border))))
          width height)))

(defun romacs-complete--ground (left width rows)
  "What the panel hides of the page round it as it shows ROWS, WIDTH pixels wide
from LEFT: a `romacs-layer-ground', or nil.  Beside a box it is given that is
nearly as wide as its window, only parts of what is in the lines there would
show, of a mark or a selected row."
  (when-let* (((romacs-complete--given)) ((> rows 0)) (window (minibuffer-selected-window)))
    (pcase-let* ((`(,start ,_ ,end ,_) (window-edges window t nil t)) (near (* 3 (window-font-width window)))
                 (sides (mapcar (lambda (room) (if (<= 0 room near) room 0)) (list (- left start) (- end left width)))))
      (unless (equal sides '(0 0)) (cons 0 sides)))))

(defun romacs-complete--place (frame rows)
  "Move and size FRAME for ROWS candidate rows (`romacs-complete--placement')."
  (pcase-let* ((root (frame-parent frame))
               (border (or (frame-parameter frame 'child-frame-border-width) 0))
               (`(,left ,top ,width ,height)
                (romacs-complete--fit
                 (or (romacs-complete--given-placement frame rows)
                     (and (eq romacs-complete-position 'window) (romacs-complete--window-placement frame rows))
                     (romacs-complete--placement frame rows))
                 border (frame-native-width root) (frame-native-height root)))
               (room (and (romacs-complete--given) (romacs-complete--cut-air frame rows height))))
    (unless (equal (frame-parameter frame 'romacs-input-room) room)
      (set-frame-parameter frame 'romacs-input-room room))
    (setq left (romacs-popup-clear-drawers root left (+ width (* 2 border))))
    (unless (equal (frame-position frame) (cons left top))
      (set-frame-position frame left top))
    (unless (and (= (frame-text-width frame) width) (= (frame-text-height frame) height))
      (set-frame-size frame width height t)
      (when romacs-complete--count-ov (romacs-complete--display-count)))
    (let ((ground (romacs-complete--ground left (+ width (* 2 border)) rows)))
      (unless (equal (frame-parameter frame 'romacs-layer-ground) ground)
        (set-frame-parameter frame 'romacs-layer-ground ground)))))

(defun romacs-complete--show (buffer rows &optional selection)
  "Show the minibuffer's layer with BUFFER's ROWS candidate rows, SELECTION
the current one's, running `romacs-floater-show-functions' when shown anew."
  (when-let* (((display-graphic-p))
              (frame (romacs-complete--frame))
              (window (frame-first-window frame)))
    (unless (eq (frame-parameter frame 'romacs-layer-selection) selection)
      (set-frame-parameter frame 'romacs-layer-selection selection))
    (unless (eq (window-buffer window) buffer) (set-window-buffer window buffer))
    (romacs-complete--refit-panel frame rows)
    (set-window-start window (with-current-buffer buffer (point-min)))
    (unless (frame-visible-p frame)
      (make-frame-visible frame)
      ;; There may be no room beside a drawer on a narrow frame.
      (raise-frame frame)
      (run-hook-with-args 'romacs-floater-show-functions frame 'palette))))

(defun romacs-complete--preview-resize (&optional frame)
  "Refit the active prompt panel and any file preview.
FRAME, by default the selected one, had a window change size or move."
  (when-let* ((panel romacs-complete--layer)
              ((frame-live-p panel))
              ((frame-visible-p panel))
              ((eq (or frame (selected-frame)) (frame-parent panel)))
              (mini (active-minibuffer-window)))
    (with-current-buffer (window-buffer mini)
      (when (functionp romacs-complete-position)
        (setq romacs-complete--given nil)
        (romacs-complete--look panel))
      (cond
       ((romacs-complete--prompt-only-p (current-buffer))
        (when (or (eq romacs-complete-position 'bottom)
                  romacs-complete--prompt-width)
          (romacs-complete--prompt-record panel (current-buffer))
          (romacs-complete--refit-panel panel 0)
          (setq romacs-complete--prompt-height
                (window-pixel-height (minibuffer-window frame)))))
       (t
        ;; The rows are cut to its width, and to what its input leaves them.
        (romacs-complete--refit-panel panel (min (length romacs-complete--lines) (romacs-complete--rows)))
        (romacs-complete--lay-out)
        (when romacs-complete-file-preview
          (romacs-complete--preview panel)))))))

(provide 'romacs-complete-panel)
;;; romacs-complete-panel.el ends here
