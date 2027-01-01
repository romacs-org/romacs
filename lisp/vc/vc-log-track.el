;;; vc-log-track.el --- Visible ancestry in the commit list  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'vc-log-lanes)
(require 'romacs-list-rows)
(require 'romacs-theme)
(require 'romacs-chrome)
(require 'romacs-ui-faces)
(require 'romacs-icons-roles)

(defface vc-log-graph-commit '((t :inherit bold))
  "A commit's ASCII mark.  Geometric nodes have a fixed stroke.")

(defface vc-log-graph-lane-1 '((t :inherit romacs-icons-cyan)) "First log lane.")
(defface vc-log-graph-lane-2 '((t :inherit romacs-icons-magenta)) "Second log lane.")
(defface vc-log-graph-lane-3 '((t :inherit romacs-icons-green)) "Third log lane.")
(defface vc-log-graph-lane-4 '((t :inherit romacs-icons-yellow)) "Fourth log lane.")
(defface vc-log-graph-lane-5 '((t :inherit romacs-icons-blue)) "Fifth log lane.")
(defface vc-log-graph-lane-6 '((t :inherit romacs-icons-orange)) "Sixth log lane.")

(defconst vc-log-graph--lanes
  [vc-log-graph-lane-1 vc-log-graph-lane-2 vc-log-graph-lane-3
   vc-log-graph-lane-4 vc-log-graph-lane-5 vc-log-graph-lane-6])

(defconst vc-log-track--palette
  [romacs-icons-cyan romacs-icons-magenta romacs-icons-green
   romacs-icons-yellow romacs-icons-blue romacs-icons-orange])

(defconst vc-log-track--fallback
  [romacs-ui-hue-4 romacs-ui-hue-6 romacs-ui-hue-1 romacs-ui-hue-3 romacs-ui-hue-0 romacs-ui-hue-5])

(defvar vc-log-track--bright vc-log-track--palette)

(defconst vc-log-track--strikes
  (mapcar (lambda (face)
            (cons face (make-face (intern (format "vc-log-cross-%s" face)))))
          (append vc-log-graph--lanes vc-log-track--palette vc-log-track--fallback nil))
  "One horizontal ink per lane face, shared by all crossings across theme changes.")

(defun vc-log-track--order (tones)
  "Indices into TONES, skipping neighbours that look alike, including at the wrap."
  (let* ((n (length tones)) (order (make-vector n 0)))
    (cl-loop for i from 1 below n
             for last = (aref order (1- i))
             do (aset order i
                      (or (cl-loop for step from 1 to n
                                   for j = (% (+ last step) n)
                                   for tone = (aref tones j)
                                   unless (or (romacs-color-alike-p tone (aref tones last))
                                              (and (= i (1- n)) (romacs-color-alike-p tone (aref tones 0))))
                                   return j)
                          i)))
    order))

(defun vc-log-track--choose-palette (inks)
  "Use the hue wheel for repeated greys in INKS unless all are grey."
  (if (< 1 (cl-count-if #'romacs-color-grey-p inks) (length inks))
      vc-log-track--fallback vc-log-track--palette))

(defun vc-log-track--colours ()
  "Keep inactive lines quieter than the selected path across theme changes."
  (when-let* ((bg (romacs-color-hex (face-background 'default nil t))))
    (let* ((ink (lambda (face) (or (romacs-color-hex (face-foreground face nil t)) bg)))
           (palette (vc-log-track--choose-palette (mapcar ink vc-log-track--palette)))
           (tones (cl-map 'vector
                          (lambda (face)
                            (romacs-color-floor (romacs-color-mix (funcall ink face) bg 0.3) bg 3.0))
                          palette))
           (order (vc-log-track--order tones)))
      (setq vc-log-track--bright (cl-map 'vector (lambda (i) (aref palette i)) order))
      (dotimes (i (length order))
        (set-face-foreground (aref vc-log-graph--lanes i) (aref tones (aref order i))))
      (pcase-dolist (`(,lane . ,edge) vc-log-track--strikes)
        (set-face-attribute edge nil :strike-through (face-foreground lane nil t))))))

;; The crossing inks depend on the wheel set by `romacs-ui-faces-refresh'.
(add-hook 'romacs-chrome-faces-functions #'vc-log-track--colours 20)
(vc-log-track--colours)

(defun vc-log-graph--lane (index)
  "The hue of the lane at INDEX."
  (aref vc-log-graph--lanes (% index (length vc-log-graph--lanes))))

(defun vc-log-graph--node (graph)
  "The lane that owns the commit in GRAPH."
  (if (= (length graph) 1) 0
    (cl-position-if (lambda (mask) (/= 0 (logand mask 48))) graph)))

(defconst vc-log-graph--strokes
  [" " "╵" "╷" "│" "╴" "╯" "╮" "┤" "╶" "╰" "╭" "├" "─" "┴" "┬" "┼"]
  "Box drawing strokes indexed by the four edges of a lane.")

(defconst vc-log-track--pairs
  [0 5 4 6 2 10 8 12 1 9 7 11 3 14 13 15]
  "Kitty branch node pairs indexed by up, down, left and right bits.")

(defun vc-log-graph--glyph (mask)
  "One cell of the graph for MASK from `vc-log-lanes-step'."
  (let ((edges (logand mask 15))
        (merge (/= 0 (logand mask 32)))
        (node (/= 0 (logand mask 48))))
    (cond ((= mask 64) (vc-log-track--gap))
          (romacs-icons-ascii
           (cond (merge "o") (node "*") ((= edges 0) " ") ((<= edges 3) "|")
                 ((zerop (logand edges 3)) "-") (t "+")))
          ((= mask 140) "\uF60E")
          ((memq mask '(80 81 96 97))
           (string (+ #xf60f (if merge 1 0) (* 2 edges))))
          (node (string (+ #xf5ee (* 2 (aref vc-log-track--pairs edges)) (if merge 1 0))))
          (t (aref vc-log-graph--strokes edges)))))

(defun vc-log-track--gap ()
  "The sign for hidden lanes or a skipped parent."
  (if romacs-icons-ascii "." "┊"))

(defun vc-log-track--copy (text)
  "Leave ordinary nodes and ref names in copied TEXT."
  (replace-regexp-in-string
   "[\uE000-\uF8FF\U000F0000-\U0010FFFD]"
   (lambda (glyph)
     (let ((ch (aref glyph 0)))
       (cond ((<= #xf5ee ch #xf60d) (if (zerop (% ch 2)) "*" "o"))
             ((= ch #xf60e) "─")
             ((<= #xf60f ch #xf612) (if (zerop (% ch 2)) "o" "*"))
             (t " "))))
   (substring-no-properties text) t t))

(defun vc-log-track--connector (cells i slots node right lane first)
  "Follow one horizontal run from I out to its parent's lane in CELLS.
RIGHT says the node is on the left.  SLOTS maps back to original lanes."
  (let ((step (if right 1 -1)))
    (while (memq (aref cells i) '(12 140))
      (setq i (+ i step)))
    ;; A gap has no visible destination.  Keep the node's colour up to it.
    (let ((target (if slots (aref slots i) i)))
      (if (and lane first target (<= (min lane first) target (max lane first)))
          (aref vc-log-track--bright (% target (length vc-log-track--bright)))
        (vc-log-graph--lane (or target node))))))

(defun vc-log-track--ink (mask slot node lane first edge)
  "Keep each vertical in its own hue.  A bridge carries EDGE independently."
  (cond
   ((= mask 64) 'vc-log-graph-hint)
   ((or (= mask 12) (and edge romacs-icons-ascii)) edge)
   (t
    (let* ((commit (/= 0 (logand mask 48)))
           (owner (if commit node slot))
           (face (if (and lane (or (eq owner lane) (eq owner first)))
                     (aref vc-log-track--bright (% owner (length vc-log-track--bright)))
                   (vc-log-graph--lane owner))))
      (cond (edge (list face (alist-get edge vc-log-track--strikes)))
            ((and commit romacs-icons-ascii (not (eq owner lane))) (list face 'vc-log-graph-commit))
            (t face))))))

(defun vc-log-graph--graph (graph width &optional columns lane first)
  "Draw GRAPH in WIDTH columns.  COLUMNS projects lanes for one window."
  (let* ((node (vc-log-graph--node graph))
         (slots (or columns (and (> (length graph) width) (number-sequence 0 (- width 2)))))
         (cells (if slots (vc-log-lanes-project graph slots) graph))
         (gap (/= 0 (logand 64 (aref graph node))))
         (end (length cells)) right edge pieces)
    ;; A new row can require overflow where all slots used to fit.
    (when (> end width)
      (setq slots (butlast slots) cells (vc-log-lanes-project graph slots) end (length cells)))
    (when slots (setq slots (vconcat slots [nil])))
    (dotimes (i end)
      (let ((mask (aref cells i)))
        (unless (zerop (logand mask 48)) (setq right t))
        (setq edge (and (memq mask '(12 140))
                        (or edge (vc-log-track--connector cells i slots node right lane first))))
        (push (propertize (vc-log-graph--glyph mask) 'face
                          (vc-log-track--ink mask (if slots (aref slots i) i) node lane first edge))
              pieces)))
    (when (and gap (< end width))
      (push (propertize (vc-log-track--gap) 'face 'vc-log-graph-hint) pieces)
      (cl-incf end))
    (concat (apply #'concat (nreverse pieces)) (make-string (- width end) ?\s))))

(defvar-local vc-log-track-caps nil "Lanes and last child indices for excluded parents.")
(defvar-local vc-log-track-sparse nil "Whether the backend omits commits.")
(defvar-local vc-log-track--moving nil "Window holding its lane choices during motion.")
(defvar-local vc-log-track--paged nil "Window already fitted to one new page in this burst.")
(defvar-local vc-log-track--shown nil "One (WINDOW VIEW . STRIPS) per window displaying the log.")

(cl-defstruct (vc-log-track--view (:constructor vc-log-track--view) (:copier nil))
  "The projection of a window's rows from START to END."
  start end tick first style chosen slots)

(defun vc-log-track-width (width)
  "Lane columns in a subject cell of WIDTH."
  (if width (max 2 (min 12 (/ width 9))) 12))

(defun vc-log-track--sparse (previous record next)
  "Draw only proven edges among consecutive visible records."
  (let ((parents (plist-get record :parents)))
    (+ (if (cdr parents) 32 16)
       (if (member (plist-get record :id) (plist-get previous :parents)) 1 0)
       (cond ((null parents) 0) ((member (plist-get next :id) parents) 2) (t 64)))))

(defun vc-log-track--sparse-cell (mask)
  "One node with its parent edge in two columns, including the gutter."
  (concat (vc-log-graph--glyph mask) (if (and romacs-icons-ascii (>= mask 64)) "." " ")))

(defun vc-log-track--record ()
  "The log record on the present line."
  (when-let* ((row (get-text-property (pos-bol) 'romacs-list-row)))
    (aref row 6)))

(defun vc-log-track--strip (entry at end property value)
  "Show PROPERTY VALUE from AT to END only in ENTRY's window."
  (let ((strip (make-overlay at end)))
    (overlay-put strip 'window (car entry))
    (overlay-put strip property value)
    (push strip (cddr entry))))

(defun vc-log-track--show (entry rows slots chosen sparse)
  "Draw ROWS for ENTRY.  Only the lit spans need overlays on native rows."
  (let ((natural (not (or sparse slots vc-log-track-caps))))
    (vc-log-track--draw
     rows slots chosen
     (lambda (at text)
       (if natural
           (let ((i 0))
             (while (< i (length text))
               (let ((face (get-text-property i 'face text))
                     (end (next-single-property-change i 'face text (length text))))
                 (unless (equal face (get-text-property (+ at i) 'face))
                   (vc-log-track--strip entry (+ at i) (+ at end) 'face face))
                 (setq i end))))
         (vc-log-track--strip entry at (+ at (length text)) 'display text))))))

(defun vc-log-track--rows (start count)
  "Collect COUNT rows at START.  Leave point at the next row for sparse links."
  (goto-char start)
  (let (rows)
    (dotimes (_ count)
      (when-let* ((row (get-text-property (point) 'romacs-list-row))
                  (graph (plist-get (aref row 6) :graph)))
        (push (list (point) row (vc-log-lanes-cap graph vc-log-track-caps (aref row 5))) rows))
      (forward-line 1))
    (nreverse rows)))

(defun vc-log-track--columns (rows chosen width previous)
  "Keep PREVIOUS until the chosen branch needs a hidden lane in WIDTH."
  (let ((slots (and previous (vc-log-track--view-slots previous))))
    (when (or slots (seq-some (lambda (item) (> (length (nth 2 item)) width)) rows))
      (let* ((item (assq chosen rows))
             (node (and item (vc-log-graph--node (nth 2 item))))
             (first (and item (plist-get (aref (cadr item) 6) :first-lane))))
        ;; Without a projection the last column collects overflow.
        (unless (and previous (null slots) (< (max (or node 0) (or first 0)) (1- width)))
          (vc-log-lanes-columns (mapcar #'caddr rows) width node first slots))))))

(defun vc-log-track--draw (rows slots chosen emit)
  "Send the projected graph cells in ROWS to EMIT, lighting CHOSEN."
  (let* ((offset (1+ (nth 2 (assoc "Commit" romacs-list-rows-columns))))
         (after (vc-log-track--record))
         (previous (save-excursion
                     (goto-char (caar rows))
                     (when (zerop (forward-line -1)) (vc-log-track--record))))
         lane)
    (while rows
      (pcase-let* ((`(,at ,row ,graph) (pop rows))
                   (record (aref row 6))
                   (node (vc-log-graph--node graph))
                   (first (plist-get record :first-lane)))
        (when (eq at chosen) (setq lane node))
        (when-let* ((last (alist-get lane vc-log-track-caps)))
          (when (> (aref row 5) last) (setq lane nil)))
        (cond
         ((aref row 10)
          (let* ((next (if rows (aref (cadar rows) 6) after))
                 (mask (vc-log-track--sparse previous record next))
                 (glyph (vc-log-track--sparse-cell mask)))
            (funcall emit (+ at offset) (propertize glyph 'face 'vc-log-graph-lane-1))))
         ((or lane slots (not (eq graph (plist-get record :graph))))
          (funcall emit (+ at offset)
                   (vc-log-graph--graph graph (vc-log-track-width (aref row 7))
                                        slots lane (and (eq lane node) first)))))
        (when (eq lane node) (setq lane first))
        (setq previous record)))))

(defun vc-log-track--near-p (view start height)
  "Whether START moved less than half of HEIGHT from VIEW's first row."
  (or (= start (vc-log-track--view-start view))
      (when-let* ((old (vc-log-track--view-first view))
                  (new (get-text-property start 'romacs-list-row)))
        (< (* 2 (abs (- (aref new 5) (aref old 5)))) height))))

(defun vc-log-track--continuation-p (view style tick)
  "Whether STYLE still fits VIEW, including rows added at either end at TICK."
  (and view (equal style (vc-log-track--view-style view))
       (or (eq tick (vc-log-track--view-tick view))
           (let ((at (vc-log-track--view-start view)))
             (and (< at (point-max))
                  (eq (vc-log-track--view-first view) (get-text-property at 'romacs-list-row)))))))

(defun vc-log-track--extend (entry start height tick)
  "Keep ENTRY's projection, drawing only rows entering at START or below."
  (pcase-let* ((`(,_ ,view . ,strips) entry)
               (from (vc-log-track--view-start view))
               (end (marker-position (vc-log-track--view-end view)))
               (slots (vc-log-track--view-slots view)))
    (unless (and (= start from) (eq tick (vc-log-track--view-tick view)))
      (save-excursion
        (let* ((rows (vc-log-track--rows start (1+ height)))
               (next (point)))
          (setf (cddr entry)
                (cl-delete-if (lambda (strip)
                                (unless (<= start (overlay-start strip) (1- next))
                                  (delete-overlay strip) t))
                              strips))
          (when (or slots vc-log-track-caps)
            (let ((new (cl-remove-if (lambda (row) (<= from (car row) (1- end))) rows)))
              (when new
                (vc-log-track--show entry new slots nil nil))))
          (set-marker from start)
          (set-marker (vc-log-track--view-end view) next)
          (setf (vc-log-track--view-first view) (cadar rows)
                (vc-log-track--view-tick view) tick
                (vc-log-track--view-chosen view) nil))))))

(defun vc-log-track--paint (window start sparse)
  "Keep WINDOW's projection while moving and fit the chosen branch on idle."
  (let* ((height (window-body-height window))
         (style (list height sparse vc-log-track-caps vc-log-track--bright))
         (tick (buffer-chars-modified-tick))
         (chosen (save-excursion (goto-char (window-point window)) (pos-bol)))
         (entry (assq window vc-log-track--shown))
         (old (cadr entry))
         (moving (and (not sparse) (eq window vc-log-track--moving)))
         (near (and old (vc-log-track--near-p old start height)))
         (reuse (and near (vc-log-track--continuation-p old style tick))))
    (cond
     ((and reuse (eq chosen (vc-log-track--view-chosen old))
           (= start (vc-log-track--view-start old)) (eq tick (vc-log-track--view-tick old))) nil)
     ((and reuse moving)
      (vc-log-track--extend entry start height tick))
     (t
      (when entry
        (mapc #'delete-overlay (cddr entry))
        (setq vc-log-track--shown (delq entry vc-log-track--shown)))
      ;; Fit the first page immediately.  On auto-repeat use the underlying
      ;; rows until idle, except where that would expose excluded ancestry.
      (unless (and moving (not near) (not vc-log-track-caps) (eq window vc-log-track--paged))
        (when (and moving old (not near)) (setq vc-log-track--paged window))
        (save-excursion
          (let* ((rows (vc-log-track--rows start (1+ height)))
                 (width (and rows (vc-log-track-width (aref (cadar rows) 7))))
                 (slots (and rows (not sparse) (vc-log-track--columns rows chosen width (and reuse old))))
                 (view (vc-log-track--view :start (copy-marker start t) :end (point-marker)
                                           :tick tick :first (cadar rows)
                                           :style style :chosen chosen :slots slots)))
            (setq entry (list window view))
            (push entry vc-log-track--shown)
            (when rows (vc-log-track--show entry rows slots chosen sparse)))))))))

(defun vc-log-track--update (&optional window start)
  "Refresh each window independently.  WINDOW may be scrolling to START."
  (let ((windows (get-buffer-window-list (current-buffer) nil t))
        (sparse (or vc-log-track-sparse (romacs-list-rows-filter-text))))
    (dolist (entry vc-log-track--shown)
      (unless (memq (car entry) windows)
        (mapc #'delete-overlay (cddr entry))
        (setq vc-log-track--shown (delq entry vc-log-track--shown))))
    (dolist (w windows)
      (vc-log-track--paint w (or (and (eq w window) start) (window-start w)) sparse))))

(defun vc-log-track-motion (window)
  "Hold the projection in WINDOW until called with nil on idle."
  (setq vc-log-track--moving window)
  (unless window
    (setq vc-log-track--paged nil)
    (vc-log-track--update)))

(defun vc-log-track--copy-cells (text from at glyph)
  "Copy the part of GLYPH at AT included in TEXT starting at FROM."
  (cl-loop for i from (max at from) below (min (+ from (length text)) (+ at (length glyph)))
           do (aset text (- i from) (aref glyph (- i at)))))

(defun vc-log-track--copy-columns (rows key)
  "Keep KEY's slots unless ROWS need room for an additional overflow lane."
  (let ((slots (and key (vc-log-track--view-slots key))) (width (vc-log-track-width (aref (cadar rows) 7))))
    (cond
     ((aref (cadar rows) 10) nil)
     ((and slots (or (< (length slots) width)
                     (cl-loop for (_ _ graph) in rows
                              always (cl-loop for mask across graph for i from 0
                                              always (or (memq mask '(0 12)) (memq i slots))))))
      slots)
     (t (vc-log-track--columns rows (and key (vc-log-track--view-chosen key)) width nil)))))

(defun vc-log-track--copy-region (original beg end &optional delete)
  "Use one lane set from BEG to END, even across a window edge."
  (let* ((from (min beg end)) (to (max beg end))
         (text (funcall original beg end delete))
         (window (get-buffer-window (current-buffer)))
         (key (cadr (assq window vc-log-track--shown))))
    (when (and (not delete) (= (length text) (- to from)))
      (save-excursion
        (goto-char from)
        (let* ((start (pos-bol))
               (rows (vc-log-track--rows start (count-lines start to))))
          (when rows
            (vc-log-track--draw rows (vc-log-track--copy-columns rows key) nil
                                (lambda (at glyph) (vc-log-track--copy-cells text from at glyph)))))))
    (vc-log-track--copy text)))

(defun vc-log-track-setup ()
  "Follow point and scrolling within this log."
  (add-function :around (local 'filter-buffer-substring-function) #'vc-log-track--copy-region)
  (add-hook 'window-buffer-change-functions #'vc-log-track--update nil t)
  (add-hook 'romacs-list-highlight-hook #'vc-log-track--update nil t)
  (add-hook 'window-scroll-functions #'vc-log-track--update nil t))

(provide 'vc-log-track)
;;; vc-log-track.el ends here
