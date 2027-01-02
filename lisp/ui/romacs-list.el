;;; romacs-list.el --- Lists of rows, a line each  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A list: rows drawn as lines in a buffer of `romacs-list-mode' (or a mode
;; derived from it), under a banner (a rule, after a working mark while work
;; runs, romacs-working.el) and over a line of key hints.  What a row is
;; belongs to the mode: a plist with at least :id, which names it across
;; redraws, and :kind.  The list owns drawing, point kept on its row across
;; redraws in every window showing it, row motion past rules, columns fitted
;; to the width, cells asked again every second while their row is live,
;; drill-down into a level, and the banner.
;;
;; A mode derived from `romacs-list-mode' sets, buffer-locally:
;;
;;   `romacs-list-redraw-function'  draws the buffer anew, with
;;                                  `romacs-list-render' of its rows
;;   `romacs-list-line-function'    a row as a line WIDTH wide; columns
;;                                  through `romacs-list-cells'
;;   `romacs-list-group-kind'       the :kind of a group's row: a rule
;;                                  before each group but the first
;;   `romacs-list-stop-function'    whether point stops on a row: not on a
;;                                  heading among a source's rows
;;   `romacs-list-empty-function'   the text shown with no rows
;;   `romacs-list-empty-mark'       whether the Romacs mark goes before it
;;   `romacs-list-hint-function'    the last line, WIDTH wide
;;   `romacs-list-banner'           whether it has a banner
;;   `romacs-list-live-function'    whether ROWS have something live: the
;;                                  banner moves only then
;;   `romacs-list-fresh-function'   a live row as it is now, for its cells
;;   `romacs-list-level-variable'   where its level is kept (drill-down)
;;
;; It draws once per batch: a mode calls its redraw after a batch of
;; changes, never per row.
;;
;; loadup.el loads it before tabulated-list.el, whose mode derives from
;; it, while this directory is not yet on `load-path': what it uses from
;; here loads later, truncation as a list's mode starts, the banner and
;; hl-line as they are first used.  The row at point is shown by
;; romacs-list-select.el, which it loads first.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-ui)
(require 'romacs-list-select)

(declare-function romacs-truncate "romacs-truncate" (string width &optional padding))
(declare-function romacs-working-mark "romacs-working" (cols &optional face silent))
(defvar hl-line-face)
(defvar hl-line-sticky-flag)

(defgroup romacs-list nil
  "Lists of rows, a line each."
  :group 'romacs)

(defface romacs-list-pending '((t :inherit shadow))
  "Rows shown until those asked for come (`romacs-list-pending')." :group 'romacs-list)

(defface romacs-list-rule '((t :inherit romacs-ui-rule))
  "The rule before a list's group.")

;;; What a mode sets

(defvar-local romacs-list-redraw-function #'ignore
  "Draw the current buffer's list anew: compute its rows and call
`romacs-list-render'.  Called with no argument; with one non-nil, the
data under the rows changed.")

(defvar-local romacs-list-fit-function #'romacs-list-fit
  "Called in a list whose windows may give it other columns now, or as many
of another size: see to it that the rows are cut to them.")
(defvar-local romacs-list-shown-function nil
  "Bring the current buffer's list up to date when a window shows it again,
called with no argument; nil: `romacs-list-redraw-function'.")

(defvar-local romacs-list-line-function (lambda (row _width) (format "%S" (plist-get row :id)))
  "A row as a line: called with the row and the width in columns.")

(defvar-local romacs-list-group-kind nil
  "The :kind of a group's row: a rule goes before each such row but the
first.  Nil: no groups.")

(defvar-local romacs-list-stop-function #'always
  "Whether row motion stops on a row, a function of it: for a source's
row, of the row itself.")

(defvar-local romacs-list-reach-function #'ignore
  "Has a row come that the list has no text of yet: the next one STEP's way,
its argument, 1 or -1, past those there are, or, STEP 0, the one the selected
window waits for.  Returns non-nil once it is there.")

(defvar-local romacs-list-rule-face 'romacs-list-rule "The face of the rule before a group.")

(defvar-local romacs-list-empty-function (lambda () "")
  "The text shown when there is no row; lines after its first are
indented to it.")

(defvar-local romacs-list-empty-mark nil
  "Whether the Romacs mark goes before the text shown when there is no row.")

(defvar-local romacs-list-hint-function nil
  "The list's last line, a function of its width giving it, or nil for none.")

(defvar-local romacs-list-banner nil
  "Whether the list's first line is a banner.
It is a rule, after a working mark while the list has something live.
With `live', omit the rule while idle.")

(defvar-local romacs-list-live-function #'ignore
  "Whether the list's rows, its argument, have something live: its banner
moves only while they do.")

(defvar-local romacs-list-fresh-function #'identity
  "A row as it is now, from the row drawn: what its live cells are asked
again of, once a second.")

(defvar-local romacs-list-level-variable 'romacs-list-level
  "The buffer-local variable holding the list's level, what
`romacs-list-enter' goes into: nil, the top.")

(defvar-local romacs-list-level nil "The list's level, unless its mode keeps it elsewhere.")

;;; Rows in the buffer

(defun romacs-list--find (id)
  "Where the line of the row named ID starts, or nil."
  (when id
    (or (text-property-any (point-min) (point-max) 'romacs-list-id id)
        (save-excursion
          (goto-char (point-min))
          ;; The first line may be a heading, which names no row.
          (when-let* ((at (if (text-property-not-all (point-min) (point-max) 'romacs-list-id nil)
                              (text-property-search-forward 'romacs-list-id id #'equal)
                            (text-property-search-forward 'romacs-list-row id
                                                          (lambda (id row) (equal id (plist-get row :id)))))))
            (goto-char (prop-match-beginning at))
            (goto-char (pos-bol))
            (romacs-list--to-text)
            (point))))))

(defun romacs-list--to-text ()
  "Move past the blank lines that open a multi-line row and part it from
the one before: point and the window's start are on what the row says."
  (when romacs-list-multiline (skip-chars-forward "\n")))

(defun romacs-list-goto (id)
  "Move to the row named ID, when it shows; return where it starts."
  (when-let* ((at (romacs-list--find id))) (goto-char at)))

(defun romacs-list-shown-rows ()
  "The rows the list shows, in order: each row once."
  (let ((rows nil) (prev nil))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (when-let* ((row (romacs-list-row)))
          (unless (eq row prev)
            (push row rows)
            (setq prev row)))
        (forward-line 1)))
    (nreverse rows)))

(defun romacs-list--spot (position)
  "What a redraw keeps of POSITION: the id of its line's row and the line."
  (save-excursion
    (goto-char position)
    (cons (plist-get (romacs-list-row) :id) (line-number-at-pos))))

(defun romacs-list--back (spot &optional snap-row)
  "Where SPOT (`romacs-list--spot') is in the list drawn anew: its row,
else the start of its line.  With SNAP-ROW, snap to a stop in a
multi-line list or when a lost row would leave point past the last row."
  (or (romacs-list--find (car spot))
      (save-excursion
        (goto-char (point-min))
        (forward-line (1- (cdr spot)))
        (if (not (and snap-row (or romacs-list-multiline (and (car spot) (eobp)))))
            (point)
          (if-let* ((bounds (romacs-list-row-bounds)))
              (progn (goto-char (car bounds)) (romacs-list--to-text) (romacs-list--to-stop) (point))
            (romacs-list-next 1)
            (unless (romacs-list-row) (romacs-list-previous 1))
            (point))))))

;;; The selection

(declare-function evil-exit-visual-state "evil-states" (&optional later buffer))

(defvar romacs-list--kept nil
  "The selection that `romacs-list-keep-selection' puts back after this draw.")

(defun romacs-list--own-text ()
  "(START . END) of what point's row says, past the blank lines that open it:
a row has them or not by where it stands.  Nil off a row."
  (when-let* ((bounds (romacs-list-row-bounds)))
    (cons (save-excursion (goto-char (car bounds)) (romacs-list--to-text) (point)) (cdr bounds))))

(defun romacs-list--evil-visual-p ()
  "Whether Evil selects here, by bounds of its own and not only the region."
  (eq (bound-and-true-p evil-state) 'visual))

(defun romacs-list--selection ()
  "The selected window's region as (ID MARK POINT TEXT): the row it is in, its
ends from where that row's text starts, and its text.  Nil for any other."
  (when-let* (((and (region-active-p) (not (romacs-list--evil-visual-p)) (eq (window-buffer) (current-buffer))))
              (text (romacs-list--own-text))
              ((<= (car text) (region-beginning) (region-end) (1- (cdr text)))))
    (list (plist-get (romacs-list-row) :id) (- (mark) (car text)) (- (point) (car text))
          (buffer-substring-no-properties (mark) (point)))))

(defun romacs-list--reselect (selection)
  "Put the region back on SELECTION, or return nil where point's row lacks it."
  (when-let* (((and selection (region-active-p))) (text (romacs-list--own-text)) (at (point)))
    (goto-char (+ (car text) (nth 2 selection)))
    (set-marker (mark-marker) (+ (car text) (nth 1 selection)))
    (or (equal selection (romacs-list--selection)) (progn (goto-char at) nil))))

(defun romacs-list--settle (draw selection)
  "Call DRAW in the current list, then put SELECTION back or else, and if
DRAW fails, end what is selected.  Return DRAW's value."
  (let ((buffer (current-buffer)) (pending deactivate-mark) (kept nil))
    (unwind-protect
        (prog1 (let ((romacs-list--kept selection)) (funcall draw))
          ;; The edits of a draw ask for the region to end after this command.
          (when (setq kept (romacs-list--reselect selection)) (setq deactivate-mark pending)))
      (unless (or kept (not (buffer-live-p buffer)))
        (with-current-buffer buffer
          ;; What is between the ends by now was not selected: offer it to no
          ;; program.  M-w copies up to a mark that is not active as well.
          (let ((deactivate-mark 'dont-save))
            (when (romacs-list--evil-visual-p) (save-excursion (evil-exit-visual-state)))
            (if (region-active-p) (set-mark nil) (set-marker (mark-marker) nil))))))))

(defun romacs-list-keep-selection (draw)
  "Call DRAW, the current list's own update with all it moves point by.
Text selected in a row stays so if that row has it still and point is there
after.  Not for a draw that a command makes: it may go elsewhere after."
  (if-let* ((selection (romacs-list--selection))) (romacs-list--settle draw selection) (funcall draw)))

;;; Columns

(defun romacs-list-cell (text width)
  "TEXT in exactly WIDTH columns: padded when it fits, a mark of several
code points kept whole, else cut."
  (let* ((text (or text ""))
         (cut (if (<= (string-width text) width) text (romacs-truncate text width))))
    ;; Cut by its characters' widths, a composed mark can still run over.
    (while (> (string-width cut) width) (setq cut (substring cut 0 -1)))
    (concat cut (make-string (- width (string-width cut)) ?\s))))

(defun romacs-list--widths (columns width head)
  "COLUMNS' widths in a row WIDTH wide after HEAD columns: `fill' takes
what the others and the gaps between them leave."
  (let* ((fixed (mapcar (lambda (column)
                          (let ((w (cdr column))) (cond ((eq w 'fill) nil) ((functionp w) (funcall w)) (t w))))
                        columns))
         (rest (- width head (apply #'+ (delq nil (copy-sequence fixed))) (1- (length fixed)))))
    (mapcar (lambda (w) (or w (max 8 rest))) fixed)))

(defun romacs-list--cell-of (function width row live)
  "FUNCTION's cell for ROW, WIDTH wide; LIVE, a cell to ask again."
  (let ((cell (romacs-list-cell (funcall function row) width)))
    (if (and live (symbolp function) (get function 'romacs-list-live))
        (propertize cell 'romacs-list-live (list function width))
      cell)))

(defun romacs-list-cells (columns row width &optional head live)
  "ROW in a line WIDTH wide: HEAD, then COLUMNS, each (FUNCTION . WIDTH).
FUNCTION, called with ROW, gives its cell's text or nil.  WIDTH is a
number, `fill' for the column taking what the others leave, or a
function giving the number.  While LIVE, a cell whose FUNCTION has a
non-nil `romacs-list-live' property is asked again every second.  A line
too narrow for every column loses the last ones, and keeps still: a cut
cell could not keep its width."
  (let* ((head (or head ""))
         (widths (romacs-list--widths columns width (string-width head))))
    (cl-flet ((line (live)
                (concat head (mapconcat #'identity
                                        (cl-mapcar (lambda (column width) (romacs-list--cell-of (car column) width row live))
                                                   columns widths)
                                        " "))))
      (let ((line (line live)))
        (if (<= (string-width line) width) line (romacs-truncate (line nil) width))))))

;;; Rows printed natively

(defun romacs-list-insert-rows (rows columns properties fallback &optional start count ellipsis before)
  "Insert COUNT of ROWS from START at point as `romacs-insert-rows' does,
with COLUMNS, PROPERTIES, ELLIPSIS and BEFORE as it takes them.  A row it
stops on is FALLBACK's: called with the row, it inserts it.  The row
after is tried natively again, alone: a row that takes Lisp takes it
alone, and a buffer whose changes are seen in pieces costs a row's
native try a row, never all the rows' again."
  (let* ((at (or start 0))
         (end (if count (+ at count) (length rows)))
         (probe nil))
    (while (< at end)
      (let ((n (romacs-insert-rows rows columns properties at (if probe 1 (- end at)) ellipsis before)))
        (setq at (+ at n)
              probe (= n 0))
        (when (and probe (< at end))
          (funcall fallback (elt rows at))
          (setq at (1+ at)))))))

;;; The filter

(defun romacs-list-filter-lighter (filter)
  "How a list shows FILTER, its active filter, in `mode-line-process'."
  (and filter (list " /" (string-replace "%" "%%" filter))))

(autoload 'romacs-list-read-filter "romacs-list-filter")

;;; The banner

(defun romacs-list--banner-work (rows)
  "The banner's work for ROWS: running while they have something live."
  (cond ((funcall romacs-list-live-function rows) 'running)
        ((not (eq romacs-list-banner 'live)) 'idle)))

(defun romacs-list--banner (work width)
  "Return the banner's line for WORK, WIDTH columns of it.
It is a rule, and while work runs a working mark stands before it where
both fit."
  (require 'romacs-working)
  (let ((mark (if (or (eq work 'idle) (< width 5)) "" (concat (romacs-working-mark 4) " "))))
    (concat mark (romacs-ui-rule :width (- width (length mark)) :face romacs-list-rule-face) "\n")))

;;; Drawing

(defvar-local romacs-list-drawn-width nil
  "Width in columns of the last list draw in this buffer, or nil before drawing.")
(defvar-local romacs-list--ticker nil "The timer asking the list's live cells again.")

(defun romacs-list--level ()
  "The list's level."
  (symbol-value romacs-list-level-variable))

(defun romacs-list--insert-empty ()
  "Insert the text shown when there is no row, after a blank line and the
mark when it has one (`romacs-list-empty-mark'); its lines after
the first start where the first's text does."
  (when romacs-list-empty-mark
    (insert "\n " (romacs-ui-mark) " "))
  (let ((indent (concat "\n" (make-string (current-column) ?\s))))
    (insert (string-replace "\n" indent (funcall romacs-list-empty-function)) "\n")))

(defun romacs-list--insert-row (row width)
  "Insert ROW at WIDTH."
  (insert (propertize (funcall romacs-list-line-function row width) 'romacs-list-row row) "\n"))

(defun romacs-list--insert-rows (rows width)
  "Insert ROWS as lines WIDTH wide, a rule before each group but the first."
  (let ((first t))
    (dolist (row rows)
      (when (and romacs-list-group-kind (eq (plist-get row :kind) romacs-list-group-kind) (not first))
        (insert (romacs-ui-rule :width width :face romacs-list-rule-face) "\n"))
      (setq first nil)
      (romacs-list--insert-row row width))))

(defun romacs-list--update-rows (rows width)
  "Keep equal rows in order and splice in changed ROWS at WIDTH.
Each pending ID points to the tail starting there.  A kept row
consumes that tail's predecessors.  If the next old row is the one
wanted now, defer the current row instead of rewriting its followers."
  (let ((pending (make-hash-table :test #'equal)))
    (cl-loop for tail on rows do (puthash (plist-get (car tail) :id) tail pending))
    (while (not (eobp))
      (let* ((old (get-text-property (point) 'romacs-list-row))
             (tail (and old (gethash (plist-get old :id) pending)))
             (boundary (next-single-property-change (point) 'romacs-list-row nil (point-max)))
             (end (if old (min (point-max) (1+ boundary)) boundary)))
        (if (and tail (equal-including-properties old (car tail))
                 (or (eq rows tail)
                     (not (equal-including-properties (car rows) (get-text-property end 'romacs-list-row)))))
            (let ((size (- end (point))))
              (while (not (eq rows tail))
                (remhash (plist-get (car rows) :id) pending)
                (romacs-list--insert-row (pop rows) width))
              (remhash (plist-get (pop rows) :id) pending)
              (forward-char size))
          (delete-region (point) end))))
    (romacs-list--insert-rows rows width)))

(defvar-local romacs-list--drawn-work nil "Work shown by the last draw's banner, or nil without one.")

(defun romacs-list--draw-body (rows width reuse)
  "Draw ROWS at WIDTH, with REUSE keeping equal rows in a flat list."
  (let* ((work (and romacs-list-banner (romacs-list--banner-work rows)))
         (start (if (and reuse romacs-list--drawn-work)
                    (save-excursion (goto-char (point-min)) (line-beginning-position 2))
                  (point-min)))
         (update (and reuse rows (eql width romacs-list-drawn-width)
                      (not (or romacs-list-group-kind romacs-list-hint-function))
                      (get-text-property start 'romacs-list-row)))
         (keep-banner (and update (eq work romacs-list--drawn-work))))
    (setq romacs-list-drawn-width width)
    (if update (goto-char start) (erase-buffer))
    (unless keep-banner
      (when update (delete-region (point-min) start))
      (when work (insert (romacs-list--banner work width))))
    (cond (update (romacs-list--update-rows rows width))
          (rows (romacs-list--insert-rows rows width))
          (t (romacs-list--insert-empty)))
    (when romacs-list-hint-function (insert (funcall romacs-list-hint-function width)))
    (setq romacs-list--drawn-work work)))

(defun romacs-list-draw (rows width &optional reuse)
  "Draw ROWS, WIDTH columns wide, in the current buffer: the row point was
on stays under point, else its line.  Shown anew, point is on the first
row, in a level past its heading.  REUSE is as in `romacs-list-render'."
  (let ((id (plist-get (romacs-list-row) :id))
        (line (line-number-at-pos))
        (inhibit-read-only t))
    (romacs-list--draw-body rows width reuse)
    (goto-char (point-min))
    (cond ((romacs-list-goto id))
          ((null id) (unless (romacs-list-row) (romacs-list-next 1))
           (when (and (romacs-list--level) (cadr rows)) (romacs-list-next 1)))
          (t (forward-line (max 1 (1- line)))
             (if-let* ((bounds (romacs-list-row-bounds)))
                 (progn (goto-char (car bounds)) (romacs-list--to-text) (romacs-list--to-stop))
               (romacs-list-next 1)
               (unless (romacs-list-row) (romacs-list-previous 1)))))))

(defun romacs-list-windows (buffer)
  "The windows showing BUFFER on a visible frame: a hidden layer's kept
frame shows nothing."
  (seq-filter (lambda (window) (frame-visible-p (window-frame window)))
              (get-buffer-window-list buffer nil t)))

(defun romacs-list-window-capacity (window)
  "Number of whole default rows that fit in WINDOW, at least one.
Count the window's text scale and line spacing."
  (max 1 (/ (window-body-height window t) (window-default-line-height window))))

(defun romacs-list-fill-window (window &optional more)
  "After sorting, show earlier lines if WINDOW would end with blank space.
Keep point and a full window where they are.  With MORE, wait for the
following rows first.  Return non-nil if more rows could still fit."
  (save-excursion
    (goto-char (point-max))
    (let ((short (/= 0 (forward-line (- (romacs-list-window-capacity window))))))
      (when (and (not more) (> (window-start window) (point)))
        (set-window-start window (point) t))
      (or short (and more (> (window-start window) (point)))))))

(defun romacs-list-keep-places (at back draw)
  "Call DRAW, which draws the current buffer's list anew, and return its value.
Each window showing the list stays at its place: AT, called with the window
and point at its own, says what that is, and BACK, called with the window
and what AT said once the list is drawn, moves point to where it is now.
A window that shows the list no more by then is left alone."
  (let* ((buffer (current-buffer))
         (places (mapcar (lambda (window)
                           (cons window (save-excursion (goto-char (window-point window)) (funcall at window))))
                         (romacs-list-windows buffer))))
    (prog1 (funcall draw)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (pcase-dolist (`(,window . ,place) places)
            (when (and (window-live-p window) (eq (window-buffer window) buffer))
              (set-window-point window (save-excursion (funcall back window place) (point))))))))))

(defun romacs-list-keep-narrowing (draw)
  "Call DRAW, which draws every row of the list, and return its value.
A list narrowed to some rows is then narrowed to them again, wherever they are."
  (if (not (buffer-narrowed-p)) (funcall draw)
    (let* ((first (point-min)) (last (save-excursion (goto-char (point-max)) (pos-bol (if (bolp) 0 1))))
           (spots (save-restriction (widen) (mapcar #'romacs-list--spot (list first last)))))
      (widen)
      (prog1 (funcall draw)
        (pcase-let ((`(,start ,end) (mapcar #'romacs-list--back spots)))
          (narrow-to-region start (save-excursion (goto-char end) (pos-bol 2))))))))

(defun romacs-list--window-columns (window)
  "The columns of WINDOW's text, in the font it shows its buffer in."
  (/ (window-body-width window t) (window-font-width window)))

(defun romacs-list-columns (buffer)
  "The columns BUFFER's list has: its narrowest window's, else the
selected frame's.  A zoomed list's are as wide as its font.  Multi-line
lists reserve only the truncation column; single-line lists keep emoji
slack."
  (let* ((windows (romacs-list-windows buffer))
         (raw (if windows (apply #'min (mapcar #'romacs-list--window-columns windows)) (frame-width)))
         (multi (buffer-local-value 'romacs-list-multiline buffer)))
    (max 1 (- raw (if multi 1 3)))))

(defun romacs-list-render (buffer rows &optional width reuse)
  "Draw ROWS in BUFFER's list, WIDTH columns wide, by default as wide as
its windows: each window showing it keeps the row at its point and at
its start, or once drawn first, the row the draw put point on.
With REUSE, keep rows matching by `equal-including-properties' in a
flat list with unique IDs, no hints and unchanged formatting.  Supply
fresh rows instead of mutating them.  What is selected in BUFFER is no more,
unless `romacs-list-keep-selection' calls this."
  (with-current-buffer buffer
    (let ((draw (lambda () (romacs-list--render buffer rows width reuse))))
      (if (or (not (or (region-active-p) (romacs-list--evil-visual-p)))
              ;; Another turn may have selected anew since the caller looked.
              (and romacs-list--kept (equal romacs-list--kept (romacs-list--selection))))
          (funcall draw)
        (romacs-list--settle draw nil)))))

(defun romacs-list--render (buffer rows width reuse)
  "Draw ROWS in BUFFER's list and place its windows (`romacs-list-render')."
  (with-current-buffer buffer
    ;; A draw is of every row, those a narrowing leaves out too.
    (widen)
    (let* ((windows (romacs-list-windows buffer))
           (spots (mapcar (lambda (window)
                            (list window (romacs-list--spot (window-point window))
                                  (romacs-list--spot (window-start window))))
                          windows))
           (drawn romacs-list-drawn-width))
      (romacs-list-draw rows (or width (romacs-list-columns buffer)) reuse)
      (pcase-dolist (`(,window ,at ,start) spots)
        (if (not drawn)
            ;; Drawn first: where the draw put point, starting at the top.
            (progn
              (set-window-point window (point))
              (set-window-start window (point-min) t))
          (set-window-point window (romacs-list--back at t))
          (set-window-start window (save-excursion (goto-char (romacs-list--back start)) (line-beginning-position))
                            t)))
      ;; A multi-line list's selection goes on the row at point of the first
      ;; window showing it, when the selected window does not.
      (when (and romacs-list-multiline windows (not (memq (selected-window) windows)))
        (goto-char (window-point (car windows))))
      (romacs-list-highlight)
      (when (and windows (not romacs-list--ticker)
                 (text-property-not-all (point-min) (point-max) 'romacs-list-live nil))
        (setq romacs-list--ticker (run-at-time 1 1 #'romacs-list--tick buffer))))))

;;; Cells at work, once a second

(defun romacs-list--tick (buffer)
  "Ask again each live cell of BUFFER's list (`romacs-list-cells'), the
same width, of its row as it is now (`romacs-list-fresh-function'),
while the list shows one; else stop."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((live nil) (now (make-hash-table :test #'eq)))
        (when (romacs-list-windows buffer)
          (save-excursion
            (let ((inhibit-read-only t) (at (point-min)))
              (while (setq at (text-property-not-all at (point-max) 'romacs-list-live nil))
                (let* ((end (next-single-property-change at 'romacs-list-live nil (point-max)))
                       (spec (get-text-property at 'romacs-list-live))
                       (row (get-text-property at 'romacs-list-row))
                       (block (get-text-property at 'romacs-block))
                       (fresh (with-memoization (gethash row now) (funcall romacs-list-fresh-function row)))
                       (cell (romacs-list-cell (funcall (car spec) fresh) (cadr spec))))
                  (setq live t)
                  (unless (equal (buffer-substring-no-properties at end) (substring-no-properties cell))
                    (goto-char at)
                    (delete-region at end)
                    (insert (propertize cell 'romacs-list-live spec 'romacs-list-row row 'romacs-block block)))
                  (setq at (+ at (length cell))))))))
        (unless live (romacs-list--stop-ticker))))))

(defun romacs-list--stop-ticker ()
  "Stop asking the list's live cells again."
  (when romacs-list--ticker
    (cancel-timer romacs-list--ticker)
    (setq romacs-list--ticker nil)))

;;; Windows

(defun romacs-list--in (window)
  "WINDOW's buffer when it is a list, else nil: a window that shows
another buffer now runs the list's window hooks too."
  (let ((buffer (window-buffer window)))
    (and (provided-mode-derived-p (buffer-local-value 'major-mode buffer) 'romacs-list-mode) buffer)))

(defun romacs-list--shown-in (window)
  "Bring the list up to date as WINDOW shows it: it was not followed hidden."
  (when-let* ((buffer (romacs-list--in window))
              ;; The buffer it showed runs the hook too.
              ((eq buffer (current-buffer))))
    (funcall (or romacs-list-shown-function romacs-list-redraw-function))))

(defun romacs-list-fit ()
  "Draw the list again unless it was drawn for the columns it has."
  (unless (eql (romacs-list-columns (current-buffer)) romacs-list-drawn-width)
    (funcall romacs-list-redraw-function)))

(defun romacs-list--resized (window)
  "Fit the list in WINDOW, whose size changed."
  (when-let* ((buffer (romacs-list--in window)))
    (with-current-buffer buffer (funcall romacs-list-fit-function))))

(defun romacs-list--rearranged ()
  "Fit the list once its text is zoomed or a window shows it no more, which
change the size of no window that does."
  (when (and romacs-list-drawn-width (romacs-list-windows (current-buffer)))
    (funcall romacs-list-fit-function)))

;;; Commands

(defun romacs-list--stop-p ()
  "Whether point is on a row that row motion stops on."
  (when-let* ((row (romacs-list-row)))
    (funcall romacs-list-stop-function (or (plist-get row :cells) row))))

(defun romacs-list--step (step)
  "Move one row forward (STEP > 0) or backward (STEP < 0), skipping what
is no stop (`romacs-list-stop-function').  Non-nil unless there is none."
  (let ((start (point)) (current (romacs-list-row)))
    (forward-line step)
    (while (and (or (not (romacs-list--stop-p)) (and current (eq (romacs-list-row) current)))
                (not (if (> step 0) (eobp) (bobp))))
      (forward-line step))
    (if-let* (((romacs-list--stop-p)) (bounds (romacs-list-row-bounds)))
        (progn (goto-char (car bounds)) (romacs-list--to-text)
               ;; At the first row it is that one still.
               (not (and (<= (car bounds) start) (< start (cdr bounds)))))
      (goto-char start)
      nil)))

(defun romacs-list--to-stop ()
  "Move off a row that is no stop, to the next one that is, else the last."
  (when (and (romacs-list-row) (not (romacs-list--stop-p)))
    (romacs-list--step 1)
    (unless (romacs-list--stop-p) (romacs-list--step -1))))

(defun romacs-list-next (&optional n)
  "Move to the Nth next row (previous, N negative), which need not be text yet."
  (interactive "p" romacs-list-mode)
  (cond ((eq romacs-list-pending t) (message "Still looking for the rows"))
        ((and (romacs-list-pending-p) (not (funcall romacs-list-reach-function 0)))
         (message "Still looking for this window's row"))
        ((let ((step (if (< (or n 1) 0) -1 1)))
           (cl-loop repeat (abs (or n 1))
                    always (cl-loop until (romacs-list--step step) always (funcall romacs-list-reach-function step)))))))

(defun romacs-list-previous (&optional n)
  "Move to the Nth previous row."
  (interactive "p" romacs-list-mode)
  (romacs-list-next (- (or n 1))))

(defun romacs-list-enter (level)
  "Show LEVEL of the list, nil its top; point on its first row, or back
up, on the row of the level it came from."
  (let ((from (romacs-list--level)))
    (set romacs-list-level-variable level)
    (funcall romacs-list-redraw-function)
    (goto-char (point-min))
    (if level (unless (romacs-list-row) (romacs-list-next 1)) (romacs-list-goto from))))

(defun romacs-list-up ()
  "Show the list's top level again."
  (interactive nil romacs-list-mode)
  (unless (romacs-list--level) (user-error "At the top already"))
  (romacs-list-enter nil))

(defun romacs-list--revert (&rest _)
  "Draw the list again, its data read anew: its `revert-buffer-function'."
  (funcall romacs-list-redraw-function t))

(defvar-keymap romacs-list-mode-map
  :doc "Keys of a list, besides `special-mode''s."
  :suppress t
  :parent special-mode-map
  "n" #'romacs-list-next
  "p" #'romacs-list-previous
  ;; Line motion moves by row: the rules between groups are no stop.
  "<remap> <next-line>" #'romacs-list-next
  "<remap> <previous-line>" #'romacs-list-previous)

(defun romacs-list-print-entry (printer id cols)
  "Insert the entry ID with COLS by PRINTER, a `tabulated-list-printer'.
What it inserts is a row of the list, unless PRINTER said which are."
  (let ((start (point)) (inhibit-read-only t))
    (funcall printer id cols)
    (unless (text-property-not-all start (point) 'romacs-list-row nil)
      (put-text-property start (point) 'romacs-list-row `(:id ,id :kind entry)))))

(autoload 'romacs-layer-make-display-table "romacs-truncate")

(defun romacs-list--plain-window-p (window)
  "Whether WINDOW has no margins or fringes but those of its buffer and frame."
  (pcase-let ((`(,left . ,right) (window-margins window)) (`(,start ,end ,outside ,persistent) (window-fringes window))
              (frame (window-frame window)))
    (and (eql (or left 0) left-margin-width) (eql (or right 0) right-margin-width) (not persistent) (eq outside fringes-outside-margins)
         (or (not (display-graphic-p frame))
             (and (eql start (or left-fringe-width (frame-parameter frame 'left-fringe)))
                  (eql end (or right-fringe-width (frame-parameter frame 'right-fringe))))))))

(defun romacs-list-cut-margin (show)
  "Reserve one column for cut marks if SHOW, otherwise restore the usual widths."
  ;; A window takes the widths as it gets the buffer.  One can have it already.
  (let ((windows (seq-filter #'romacs-list--plain-window-p (get-buffer-window-list nil t t))))
    (setq-local right-fringe-width (if show 0 (default-value 'right-fringe-width))
                right-margin-width (if show 1 (default-value 'right-margin-width)))
    (dolist (window windows)
      (set-window-fringes window left-fringe-width right-fringe-width fringes-outside-margins)
      (set-window-margins window left-margin-width right-margin-width))))

(defun romacs-list-mark-cuts ()
  "End each row that a window cuts in an ellipsis, as the display draws it.
For a list that does not fit its rows itself.  The text stays whole: a wider
window, or one scrolled sideways, shows more of it.  The display has this mark
only where there is no right fringe, whose place a margin takes.  A window with
margins or fringes set for it keeps them, without the mark."
  (let* ((table (or buffer-display-table standard-display-table))
         (table (if table (copy-sequence table) (romacs-layer-make-display-table))))
    (set-char-table-extra-slot table 0 (string-to-char (truncate-string-ellipsis)))
    ;; Without the fringe a wrapped paragraph would end in a backslash.
    (unless (char-table-extra-slot table 1)
      (set-char-table-extra-slot table 1 ?\s))
    (setq-local buffer-display-table table)
    (romacs-list-cut-margin t)))

(define-derived-mode romacs-list-mode special-mode "List"
  "A list of rows, a line each, under a banner.
\\{romacs-list-mode-map}"
  :interactive nil
  ;; Loaded now, its directory on `load-path': its cells cut through it.
  (require 'romacs-truncate)
  ;; The row at point is highlighted in the selected window alone; each
  ;; other window showing the list gets its own (`romacs-list--selected-row').
  ;; Hide the text cursor so row focus reads cleanly without slicing
  ;; through column-0 gutter marks (`romacs-cursor-shape-mode' respects nil).
  (setq-local truncate-lines t
              cursor-type nil
              revert-buffer-function #'romacs-list--revert
              hl-line-face 'romacs-list-row
              hl-line-sticky-flag nil)
  ;; After every mode's body, before the mode hooks: a derived mode's
  ;; `hl-line-face' is the overlay's, and a hook may still turn it off.
  (add-hook 'change-major-mode-after-body-hook #'romacs-list--highlight nil t)
  (add-hook 'window-buffer-change-functions #'romacs-list--shown-in nil t)
  (add-hook 'window-size-change-functions #'romacs-list--resized nil t)
  (add-hook 'romacs-window-left-hook #'romacs-list--rearranged nil t)
  (add-hook 'text-scale-mode-hook #'romacs-list--rearranged nil t)
  (add-hook 'kill-buffer-hook #'romacs-list--stop-ticker nil t)
  (add-hook 'change-major-mode-hook #'romacs-list--stop-ticker nil t))

(provide 'romacs-list)
;;; romacs-list.el ends here
