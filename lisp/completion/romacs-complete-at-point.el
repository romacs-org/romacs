;;; romacs-complete-at-point.el --- Completion beside the text  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; One completion-in-region session.  Its markers and table live in
;; completion-in-region--data.  Only the source asks the table anything.
;; The card keeps the resulting selection and scroll, even in a prompt.

;;; Code:

(require 'romacs-complete-state)
(require 'romacs-popup)
(require 'romacs-complete-mouse)
(require 'cl-lib)

(defvar romacs-fzf-source)
(defvar romacs-fzf--last)
(defvar romacs-capf--listing nil)
(defvar romacs-capf--window nil)
(defvar romacs-capf--source nil)
(defvar romacs-capf--card nil)
(defvar romacs-capf--properties nil)
(defvar romacs-capf--ignored nil)
(defvar romacs-capf--side nil)
(defvar romacs-capf--frame nil)
(defvar romacs-capf--position nil)
(defvar-local romacs-capf--titles 0)
(defvar-local romacs-capf--visible nil
  "Rows on the last page drawn, before truncation.")
(defvar-local romacs-capf--width nil
  "Width in columns for the current input, before clipping to the pane.")

(defun romacs-capf--row (&optional step)
  "Row to take or move to by STEP in the card.
Without a choice, TAB and the first forward step use the first visible row."
  (let ((n (or step 0)))
    (if (>= romacs-complete--index 0)
        (+ romacs-complete--index n)
      (+ romacs-complete--scroll (if (> n 0) (1- n) n)))))

(defun romacs-capf--candidate ()
  (with-current-buffer romacs-capf--card
    (aref romacs-complete--candidates (romacs-capf--row))))

(defun romacs-capf--bounds ()
  "The token's X and the vertical interval to keep clear, in root pixels."
  (let* ((win romacs-capf--window) (frame (window-frame win))
         (offset (and (frame-parent frame) (frame-position frame)))
         (body (window-edges win t nil t))
         (host (and (window-minibuffer-p win) (romacs--minibuffer-host))))
    (when-let* ((start (posn-at-point (car completion-in-region--data) win))
                (cursor (posn-at-point (point) win)))
      (let ((top (+ (or (cdr offset) 0) (nth 1 body))))
        (list (+ (or (car offset) 0) (car body) (car (posn-x-y start)))
              (if host (- (cdr (frame-position host)) romacs-floater-card-gap) (+ top (cdr (posn-x-y start))))
              (if host (+ (cdr (frame-position host)) (frame-pixel-height host) romacs-floater-card-gap)
                (+ top (cdr (posn-x-y cursor)) (max (window-default-line-height win)
                                                     (cdr (posn-object-width-height cursor))))))))))

(defun romacs-capf--left (root x width)
  "Keep WIDTH pixels inside ROOT and, when possible, under the prompt at X."
  (let* ((margin (max romacs-layer-margin (frame-internal-border-width root)))
         (right (- (frame-native-width root) margin))
         (host (and (window-minibuffer-p romacs-capf--window) (romacs--minibuffer-host root))))
    (when (and host (<= width (frame-pixel-width host)))
      (setq right (min right (+ (car (frame-position host)) (frame-pixel-width host)))))
    (max margin (min x (- right width)))))

(defun romacs-capf--tray-room (top)
  "Fit the card above TOP, as wide as the floating input."
  (let* ((root (romacs-chrome-root-frame))
         (line (frame-char-height root))
         (border (romacs-popup-padding 'card))
         (edge (- (funcall top) romacs-floater-card-gap))
         ;; The frame cells can lag a font change.  Fit the measured glyphs.
         (width (frame-char-width root))
         (pixels (- (frame-pixel-width) (* 2 border)))
         (columns (/ pixels (float width)))
         (body (/ pixels (max 1 (string-pixel-width "0"))))
         (row (max 1 (default-font-height)))
         (cells (/ (- edge (romacs-chrome-top root) (* 2 border)) line))
         (count (min 6 (/ (* cells line) row))))
    (when (and (> columns 12) (> count 0))
      (setq romacs-capf--side 'above)
      (list (car (frame-position)) edge columns count line border body row
            (- (car (window-edges nil t nil t)) border)))))

(defun romacs-capf--room ()
  (if-let* ((top (plist-get romacs-capf--properties :romacs-top)))
      (romacs-capf--tray-room top)
    (romacs-capf--point-room)))

(defun romacs-capf--point-room ()
  "Return (LEFT EDGE COLUMNS CAPACITY LINE BORDER) for the chosen side."
  (when-let* ((area (romacs-capf--bounds)))
    (pcase-let* ((`(,x ,top ,bottom) area)
                 (root (romacs-chrome-root-frame))
                 (line (frame-char-height root))
                 (border (romacs-popup-padding 'card))
                 (pane (and (eq (window-frame romacs-capf--window) root)
                            (not (window-minibuffer-p romacs-capf--window))
                            (romacs-chrome-window-edges romacs-capf--window)))
                 (above (- top (or (nth 1 pane) (romacs-chrome-top root))))
                 (below (- (or (nth 3 pane) (romacs-chrome-bottom root (romacs--minibuffer-host)))
                           romacs-floater-card-gap bottom))
                 (cell (frame-char-width root))
                 (left (- x border cell))
                 (columns (car (romacs-popup-room 'card))))
      (if (not pane) (setq columns (min columns 54))
        (let ((right (- (nth 2 pane) romacs-floater-card-gap (* 2 border))))
          ;; At the end of a line, slide left enough to read a name.
          (setq left (max (- (car pane) romacs-floater-card-gap) (min left (- right (* 24 cell))))
                columns (min columns (max 1 (/ (- right left) cell))))))
      (unless (and romacs-capf--side
                   (>= (if (eq romacs-capf--side 'below) below above) (+ (* 2 border) line)))
        (setq romacs-capf--side (if (or (>= below (+ (* 2 border) (* line romacs-complete-count)))
                                        (>= below above)) 'below 'above)))
      (let* ((down (eq romacs-capf--side 'below))
             (count (min romacs-complete-count (/ (- (if down below above) (* 2 border)) line))))
        (when (> count 0)
          (list (romacs-capf--left root left (+ (* 2 border) (* columns cell)))
                (if down bottom top) columns count line border))))))

(defun romacs-capf--waiting ()
  "Leave old rows visible but remove their selection and highlight."
  (when romacs-capf--frame
    (when (framep romacs-capf--frame) (set-frame-parameter romacs-capf--frame 'romacs-layer-selection nil))
    (with-current-buffer romacs-capf--card
      (set-text-properties (point-min) (point-max) '(face romacs-ui-muted)))))

(defun romacs-capf--searching ()
  (when-let* ((room (romacs-capf--room)))
    (setq romacs-capf--frame
          (with-current-buffer romacs-capf--card
            (romacs-capf--paint room (list nil (propertize "Searching…\n" 'face 'romacs-ui-muted)) nil)))))

(defun romacs-capf--reset-width (rows)
  "Forget the card's measurements only when ROWS replace the listing."
  (when (romacs-complete--reset-column rows)
    (setq romacs-capf--width nil romacs-capf--visible nil)))

(defun romacs-capf--row-changed-p (row)
  "Compare the displayed text of a candidate on both pages.
Scrolling a new row into view alone must not resize the card."
  (when-let* (((consp row)) (old (assq (car row) romacs-capf--visible)))
    (cl-loop for a in (cdr row) for b in (cdr old)
             thereis (and (not (eq a b))
                          (not (equal (romacs-complete--display-string (or a ""))
                                      (romacs-complete--display-string (or b ""))))))))

(defun romacs-capf--fit (rows available gutter)
  "Fit all names and GUTTER, sampling notes only from visible ROWS."
  ;; A refresh installs a fresh vector even if the names are unchanged.
  (when (if romacs-capf--width
            (and (not (eq romacs-complete--shown romacs-complete--candidates))
                 (seq-some #'romacs-capf--row-changed-p rows))
          (seq-some #'consp rows))
    (let ((name (- (romacs-complete--column rows romacs-complete--candidates) 2))
          (note 0))
      (dolist (row rows)
        (when-let* (((consp row)) (suffix (nth 3 row)))
          (setq note (max note (string-width (string-trim (romacs-complete--display-string suffix)))))))
      (let ((body (+ name (if (zerop note) 0 (+ 2 (min 80 note))))))
        (setq romacs-capf--width (+ gutter (max 12 (+ 3 body)))))))
  (setq romacs-capf--visible rows)
  (min available (or romacs-capf--width 14)))

(defun romacs-capf--range (rows)
  "Show which candidates are in view when some fall outside ROWS."
  (let ((visible (cl-count-if #'consp rows)))
    (when (< 0 visible romacs-complete--total)
      (format "%d–%d/%d" (1+ romacs-complete--scroll)
              (+ romacs-complete--scroll visible) romacs-complete--total))))

(defun romacs-capf--paint (room rows held)
  (pcase-let* ((`(,left ,edge ,columns ,count ,line ,border . ,metrics) room)
               (range (romacs-capf--range (cdr rows)))
               (gutter (if range (+ 3 (* 3 (length (number-to-string romacs-complete--total)))) 0))
               (columns (if metrics columns (romacs-capf--fit (cdr rows) columns gutter)))
               (body (or (car metrics) columns))
               ;; Keep the full gutter even when a key takes the counter's place.
               (gap (if (>= (- body gutter) 10) gutter 0))
               (last (and (> gap 0) (car (last rows))))
               (suffix (and (consp last) (nth 3 last)))
               (selection (and (natnump romacs-complete--index) romacs-complete--index))
               (layout (romacs-complete--layout rows count selection (- body 2 gap) 1 nil
                                                 (and held romacs-capf--titles) nil gap))
               (lines (cddr layout))
               (height (if metrics (ceiling (* (length lines) (cadr metrics)) line) (length lines)))
               (top (if (eq romacs-capf--side 'below) edge (- edge (* 2 border) (* height line)))))
    (when lines
      (setq romacs-capf--titles (cadr layout))
      (romacs-complete-mouse--show)
      (erase-buffer)
      ;; In a tray the input inset can be a fraction of a cell.
      (when (and metrics (> (nth 2 metrics) 0))
        (dolist (text lines)
          (put-text-property 0 1 'display (list 'space :width (list (nth 2 metrics))) text)))
      (insert (apply #'concat lines))
      (when (and last (not (and suffix (text-property-any 0 (length suffix) 'face 'romacs-popup-key suffix))))
        (backward-char)
        (insert-and-inherit (romacs-ui-at-right (propertize range 'face 'romacs-complete-note) 1 1)))
      (goto-char (point-min))
      (let ((frame (romacs-popup-show 'card (current-buffer) :columns columns :lines height :anchor (cons left top))))
        (when (and (framep frame) (not (eq (frame-parameter frame 'romacs-layer-selection) (car layout))))
          (set-frame-parameter frame 'romacs-layer-selection (car layout)))
        frame))))

(defun romacs-capf--actions (start count)
  "Prepare visible ranked rows, with their notes in the annotation column."
  (cons nil
        (cl-loop for i from start below (min (+ start count) romacs-complete--total)
                 for row = (aref romacs-complete--candidates i)
                 collect (list i (romacs-complete--display-string (car row)) ""
                               (propertize (or (cadr row) "") 'face 'romacs-ui-muted)))))

(defun romacs-capf--draw (current-p)
  "Prepare visible rows in the source, then draw them in the card."
  (when-let* ((room (romacs-capf--room)))
    (let* ((data completion-in-region--data) (card romacs-capf--card)
           (count (nth 3 room))
           (held (with-current-buffer card (romacs-gesture-shows-p (list romacs-complete--candidates))))
           (start (with-current-buffer card
                    (cond (held romacs-complete--scroll)
                          ((< romacs-complete--index 0) (romacs-complete--fit-scroll count))
                          (t (romacs-complete--compute-scroll count)))))
           (romacs-complete--metadata (buffer-local-value 'romacs-complete--metadata card))
           (romacs-complete--candidates (buffer-local-value 'romacs-complete--candidates card))
           (romacs-complete--hilit (buffer-local-value 'romacs-complete--hilit card))
           (romacs-complete--total (length romacs-complete--candidates))
           (rows (if (plist-get romacs-capf--properties :romacs-choose)
                     (romacs-capf--actions start count)
                   (romacs-complete--prepare-rows start count (buffer-local-value 'romacs-complete--titles card)))))
      (when (funcall current-p)
        (let ((frame (with-current-buffer card (romacs-capf--paint room rows held))))
          (when (funcall current-p)
            (setq romacs-capf--position (marker-position (car data)) romacs-capf--frame frame)))))))

(defun romacs-capf--compute (field)
  "Compute matches and file memo for FIELD without installing them."
  (let* ((romacs-fzf-source romacs-capf--listing) (romacs-fzf--last nil)
         (romacs-complete--ignored romacs-capf--ignored)
         (romacs-complete--lock-candidate nil) (romacs-complete--lock-groups nil)
         (romacs-complete-preselect 'prompt)
         (data completion-in-region--data)
         (state (romacs-complete--compute field (nth 2 data) (nth 3 data) nil nil)))
    (cons romacs-complete--ignored state)))

(defun romacs-capf--install (answer choice)
  (setq romacs-capf--ignored (car answer))
  (with-current-buffer romacs-capf--card
    (let ((rows (alist-get 'romacs-complete--candidates (cdr answer))))
      (romacs-capf--reset-width rows)
      ;; Retain the choice by name only.  The new candidate owns its properties.
      (when-let* (((stringp choice)) (index (seq-position rows choice #'equal)))
        (setf (alist-get 'romacs-complete--index (cdr answer)) index)))
    (romacs-complete--fit-scroll)
    (dolist (pair (cdr answer)) (set (car pair) (cdr pair)))))

(provide 'romacs-complete-at-point)
;;; romacs-complete-at-point.el ends here
