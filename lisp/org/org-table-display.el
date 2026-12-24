;;; org-table-display.el --- Org tables fitted to each window  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Fit Org tables to every window showing them, align numeric columns and
;; stand the table on a card with a line between its columns, without
;; changing the text.
;; Each window gets its own row overlays (the `window' overlay property),
;; so views of one buffer at different widths each fit.  Editing a table
;; reveals its Org source in every window until point leaves it.
;;
;; Org's document lifecycle drives it: `org-table-display--setup' once
;; `org-display--active' is on, `org-table-display--teardown' when off,
;; and `org-table-display--fontify' over fontified ranges to quiet raw
;; table pipes.

;;; Code:

(require 'cl-lib)
(require 'face-remap)
(require 'romacs-org-viewport)
(declare-function romacs-org--heading-nav "org.rs" (op pos))
(defvar org-fold-core-change-hook)
(require 'org-table-display-render)
(require 'org-presentation-blocks)
(require 'romacs-ui-motion)

(defcustom romacs-org-table-transition-motion t
  "When non-nil, play a subtle GPU flash as a table enters or leaves edit mode."
  :type 'boolean :group 'romacs-org-table)

;;;; Buffer scanning

(defvar org-display--active)

(defvar romacs-org-table--buffers nil
  "Live buffers whose tables follow the windows showing them.")

(defvar romacs-org-table--indirects nil
  "Those of `romacs-org-table--buffers' that are indirect.")

(defvar-local romacs-org-table--owner nil
  "The buffer that set up this table state; an indirect clone copies its base's.")

(defvar-local romacs-org-table--ranges nil
  "Alist of rendered line ranges by window, with markers that follow edits.")

(defvar-local romacs-org-table--layouts nil
  "Prepared layouts intersecting at least one rendered window.")

(defvar-local romacs-org-table--layout-tick nil
  "Character modification tick of the cached layouts.")

(defvar-local romacs-org-table--views nil
  "Alist (WINDOW . FIT) of the windows this buffer's tables are fitted to.
FIT is `romacs-org-table--fit's.")

(defvar-local romacs-org-table--editing nil
  "Cons (BEG-MARKER . END-MARKER) of the table currently open raw for editing.")

(defvar-local romacs-org-table--active-row nil
  "Overlay of the table row currently highlighted at point, or nil.")

(defvar-local romacs-org-table--refresh-timer nil
  "Idle timer coalescing table refreshes after edits.")

(defvar-local romacs-org-table--settle-timers nil
  "One-shot timers running the table crystallize settle cascade.")

(defvar-local romacs-org-table--raw-remap nil
  "Face-remap cookie keeping raw Org table cell text at primary contrast.")

(defun romacs-org-table--windows ()
  "Live windows showing the current buffer, on every frame."
  (get-buffer-window-list nil nil t))

(defun romacs-org-table--window ()
  "The window whose rows point acts on: the selected one when it shows
the current buffer, else any window that does."
  (if (eq (window-buffer) (current-buffer)) (selected-window) (get-buffer-window nil t)))

(defun romacs-org-table--fit (window)
  "What tables in WINDOW fit to: (COLUMNS . PIXELS), how many columns of the
buffer's own text it shows, and how wide one is: 1 where text is cells."
  (cons (window-max-chars-per-line window) (window-font-width window)))

(defun romacs-org-table--line-p ()
  "Non-nil when point's line is an Org table line: `|' after its indentation.
Narrowing never hides that `|'."
  (save-excursion
    (save-restriction
      (widen)
      (beginning-of-line)
      (skip-chars-forward " \t")
      (eq (char-after) ?|))))

(defun romacs-org-table--overlays-in (beg end &optional window)
  "The table overlays over BEG..END, only WINDOW's when non-nil."
  (cl-remove-if-not (lambda (ov) (and (overlay-get ov 'romacs-org-table)
                                      (or (null window) (eq (overlay-get ov 'window) window))))
                    (overlays-in beg end)))

(defun romacs-org-table--in-block-p (pos)
  "Non-nil when POS lies inside a `#+begin_' block, where tables stay raw."
  (save-excursion
    (let ((start (if (and enable-multibyte-characters (fboundp 'romacs-org--heading-nav))
                     (romacs-org--heading-nav 'block-start pos)
                   'fallback))
          (case-fold-search t))
      (cond
       ((null start) nil)
       ((and (integerp start) (progn (goto-char start) (looking-at-p "^[ \t]*#\\+begin_"))) t)
       ;; Incomplete syntax and nested fences inside drawers need lexical context.
       (t (goto-char pos)
          (and (re-search-backward "^[ \t]*#\\+\\(begin\\|end\\)_" nil t)
               (equal (downcase (match-string 1)) "begin")))))))

(defun romacs-org-table--collect-block (start)
  "Collect contiguous table lines starting at START.
Return plist (:beg BEG :end END :indent STR :lines ((BOL EOL PARSED) ...))."
  (save-excursion
    (goto-char start)
    (let ((indent (progn (looking-at "^\\([ \t]*\\)|") (match-string-no-properties 1)))
          (lines nil)
          (end start))
      (while (and (not (eobp)) (looking-at "^[ \t]*|"))
        (let ((bol (line-beginning-position))
              (eol (line-end-position)))
          (push (list bol eol (romacs-org-table--parse-line
                               (buffer-substring-no-properties bol eol)))
                lines)
          (setq end eol)
          (forward-line 1)))
      (list :beg start :end end :indent indent :lines (nreverse lines)))))

(defun romacs-org-table--header-cutoff (lines)
  "Index of the first interior hline in LINES (after header rows), or nil."
  (let ((data (lambda (l) (not (eq (nth 2 l) 'hline)))) (seen nil))
    (cl-loop for (line . rest) on lines for idx from 0
             when (funcall data line) do (setq seen t)
             when (and seen (not (funcall data line)) (cl-some data rest)) return idx)))

(defun romacs-org-table--editing-contains-p (beg end)
  "Return non-nil if raw-editing range covers [BEG, END]."
  (and romacs-org-table--editing
       (marker-buffer (car romacs-org-table--editing))
       (marker-buffer (cdr romacs-org-table--editing))
       (<= (car romacs-org-table--editing) end)
       (>= (cdr romacs-org-table--editing) beg)))

(defun romacs-org-table--row-kind (row idx header-idx body-num)
  "Classify ROW at IDX against HEADER-IDX and BODY-NUM."
  (cond ((eq row 'hline) 'hline)
        ((and header-idx (< idx header-idx)) 'header)
        ((cl-oddp body-num) 'alt)
        (t nil)))

;;;; Per-window placement

(defun romacs-org-table--overlay (window beg end)
  "A new overlay of the table display over BEG..END, for WINDOW alone."
  (let ((ov (make-overlay beg end nil t nil)))
    (overlay-put ov 'romacs-org-table t)
    (overlay-put ov 'window window)
    (overlay-put ov 'evaporate t)
    ov))

(defun romacs-org-table--make-overlay (window line prep widths look)
  "Create WINDOW's overlay for LINE, (BOL EOL ROW KIND BOTTOM), of table PREP.
The table's columns are WIDTHS wide and LOOK is `romacs-org-table-look's.
A rule takes no line: the row above it shows it."
  (pcase-let* ((`(,bol ,eol ,row ,kind ,bottom) line) (rule (eq kind 'hline))
               (ov (romacs-org-table--overlay window bol (if rule (min (point-max) (1+ eol)) eol))))
    (overlay-put ov 'priority 10)
    (overlay-put ov 'romacs-org-table-meta (list :kind kind :ruled bottom :look look))
    (if rule (overlay-put ov 'invisible t)
      (overlay-put ov 'romacs-block (romacs-org-table-row-block look kind bottom))
      (overlay-put ov 'display (romacs-org-table-render-row
                                row widths kind (plist-get prep :indent) (plist-get prep :right) (cdr look))))))

(defun romacs-org-table--format-rows (lines)
  "Format and column-pad parsed rows in LINES."
  (let ((ncols (cl-loop for (_ _ row) in lines maximize (if (eq row 'hline) 1 (max 1 (length row))))))
    (cons ncols
          (cl-loop for (_ _ row) in lines
                   collect (if (eq row 'hline) row
                             (append (mapcar #'romacs-org-table-format-cell row)
                                     (make-list (- ncols (length row)) "")))))))

(defun romacs-org-table--index-rows (lines rows header-idx)
  "Index formatted ROWS by line number with LINES positions and HEADER-IDX styling."
  (let ((index (make-vector (length lines) nil)) (body-num 0))
    (cl-loop for (bol eol) in lines for (row . rest) on rows for idx from 0
             for kind = (romacs-org-table--row-kind row idx header-idx body-num)
             ;; Its box parts a header from the rows below it.
             for bottom = (and (eq (car rest) 'hline) (cl-some #'consp rest))
             do (when (memq kind '(nil alt)) (cl-incf body-num))
             (aset index idx (list bol eol row kind bottom)))
    index))

(defun romacs-org-table--prepare (block)
  "Compute the width-independent layout of BLOCK once for all showing windows."
  (pcase-let* ((lines (plist-get block :lines))
               (`(,ncols . ,rows) (romacs-org-table--format-rows lines))
               (header-idx (romacs-org-table--header-cutoff lines)))
    (list :beg (plist-get block :beg) :end (plist-get block :end)
          :indent (plist-get block :indent)
          :rows (romacs-org-table--index-rows lines rows header-idx)
          :stats (romacs-org-table--column-stats rows ncols)
          :right (romacs-org-table--numeric-columns
                  (if header-idx (nthcdr (1+ header-idx) rows) rows) ncols))))

(defun romacs-org-table--layout-at (pos)
  "Reuse the table containing POS, or measure it if outside a source block."
  (unless (eql romacs-org-table--layout-tick (buffer-chars-modified-tick))
    (setq romacs-org-table--layouts nil romacs-org-table--layout-tick (buffer-chars-modified-tick)))
  (or (cl-find-if (lambda (item) (<= (plist-get item :beg) pos (plist-get item :end)))
                  romacs-org-table--layouts)
      (unless (romacs-org-table--in-block-p pos)
        (save-excursion
          (goto-char pos)
          (while (and (not (bobp)) (save-excursion (forward-line -1) (romacs-org-table--line-p)))
            (forward-line -1))
          (let ((layout (romacs-org-table--prepare (romacs-org-table--collect-block (point)))))
            (push layout romacs-org-table--layouts)
            layout)))))

(defun romacs-org-table--keep-visible-layouts ()
  "Release prepared rows when their last window scrolls away."
  (setq romacs-org-table--layouts
        (cl-remove-if-not
         (lambda (layout)
           (cl-loop for (_ . ranges) in romacs-org-table--ranges
                    thereis (cl-loop for (beg . end) in ranges
                                     thereis (and (< (plist-get layout :beg) end)
                                                  (>= (plist-get layout :end) beg)))))
         romacs-org-table--layouts)))

(defun romacs-org-table--left (prep)
  "The column table PREP is shown from: its prefix's width and its indent's."
  (let ((prefix (org-presentation-blocks-prefix (plist-get prep :beg))))
    (+ (if (stringp prefix) (string-width prefix) 0) (string-width (plist-get prep :indent)))))

(defun romacs-org-table--place (prep window)
  "Create WINDOW's visible row overlays for prepared table PREP, on a card."
  (pcase-let* ((left (romacs-org-table--left prep)) (stats (plist-get prep :stats))
         (`(,columns . ,unit) (alist-get window romacs-org-table--views))
         (widths (romacs-org-table-solve-widths (car stats) (cdr stats) (- columns left)))
         (look (romacs-org-table-look widths left unit))
         (start (plist-get prep :beg)) (rows (plist-get prep :rows)))
    (overlay-put (romacs-org-table--overlay window start (plist-get prep :end)) 'romacs-block (romacs-org-table-row-block look))
    (pcase-dolist (`(,beg . ,end) (alist-get window romacs-org-table--ranges))
      (when (and (< start end) (<= beg (plist-get prep :end)))
        (let ((idx (- (line-number-at-pos (max beg start)) (line-number-at-pos start))))
          (while (and (< idx (length rows)) (< (car (aref rows idx)) end))
            (romacs-org-table--make-overlay window (aref rows idx) prep widths look)
            (cl-incf idx)))))))

(defun romacs-org-table--render-block (layout windows)
  "Fit LAYOUT to WINDOWS unless the table is currently open raw."
  (unless (romacs-org-table--editing-contains-p (plist-get layout :beg) (plist-get layout :end))
    ;; A table of rules alone has no row to show them.
    (when (cl-some (lambda (row) (consp (nth 2 row))) (plist-get layout :rows))
      (dolist (window windows) (romacs-org-table--place layout window)))))

(defun romacs-org-table--clear (&optional beg end windows)
  "Remove the table overlays over BEG..END, by default all, narrowed or not.
When WINDOWS is non-nil, remove only theirs."
  (save-restriction
    (widen)
    (dolist (ov (romacs-org-table--overlays-in (or beg (point-min)) (or end (point-max))))
      (when (or (null windows) (memq (overlay-get ov 'window) windows))
        (delete-overlay ov))))
  (unless (and romacs-org-table--active-row (overlay-buffer romacs-org-table--active-row))
    (setq romacs-org-table--active-row nil)))

(defun romacs-org-table--render (windows)
  "Fit the tables intersecting each of WINDOWS to its body width."
  (save-excursion
    (save-restriction
      (widen)
      (dolist (window windows)
        (let ((ranges (romacs-org-viewport-ranges window)) last)
          (setf (alist-get window romacs-org-table--ranges)
                (cl-loop for (beg . end) in ranges collect (cons (copy-marker beg) (copy-marker end)))
                (alist-get window romacs-org-table--views) (romacs-org-table--fit window))
          (pcase-dolist (`(,beg . ,end) ranges)
            (goto-char beg)
            (while (and (< (point) end) (re-search-forward "^[ \t]*|" end t))
              (when-let* ((layout (romacs-org-table--layout-at (match-beginning 0))))
                (unless (eq layout last)
                  (romacs-org-table--render-block layout (list window))
                  (setq last layout))
                (goto-char (plist-get layout :end)))))))
      (romacs-org-table--keep-visible-layouts))))

(defun romacs-org-table-refresh ()
  "Rebuild the fitted Org table overlays of every window showing this buffer."
  (interactive)
  (when (bound-and-true-p org-display--active)
    (romacs-org-table--clear)
    (setq romacs-org-table--ranges nil romacs-org-table--views nil)
    (romacs-org-table--render (romacs-org-table--windows))
    (romacs-org-table--update-active-row)))

(defun romacs-org-table--same-view-p (view)
  "Non-nil if VIEW still covers the rendered text at the same width."
  (let* ((window (car view))
         (old (alist-get window romacs-org-table--ranges))
         (new (romacs-org-viewport-ranges window)))
    (and (equal (cdr view) (romacs-org-table--fit window))
         (= (length old) (length new))
         (cl-every (lambda (a b) (and (= (car a) (car b)) (= (cdr a) (cdr b)))) old new))))

(defun romacs-org-table--sync (&optional edited)
  "Fit changed views and discard views no longer showing this buffer.
In unchanged views only refit tables intersecting EDITED, a (BEG . END) range."
  (when (bound-and-true-p org-display--active)
    (let* ((live (romacs-org-table--windows))
           (kept (cl-remove-if-not
                  (lambda (view) (and (memq (car view) live) (romacs-org-table--same-view-p view)))
                  romacs-org-table--views))
           (fresh (cl-remove-if (lambda (w) (assq w kept)) live))
           (gone (cl-loop for (w . _) in romacs-org-table--views
                          unless (assq w kept) collect w)))
      (when (and kept edited)
        (romacs-org-table--refresh-range (car edited) (cdr edited) (mapcar #'car kept)))
      (when (or fresh gone)
        (romacs-org-table--clear nil nil (append gone fresh))
        (dolist (w gone) (setq romacs-org-table--ranges (assq-delete-all w romacs-org-table--ranges)))
        (setq romacs-org-table--views kept)
        (romacs-org-table--render fresh)
        (romacs-org-table--update-active-row)
        (run-hooks 'romacs-org-viewport-change-hook)
        t))))

(defun romacs-org-table--scroll (window _start)
  "Refresh newly exposed presentation ranges before painting."
  (let ((window (or window (selected-window))))
    (when (and (window-live-p window) (eq (window-buffer window) (current-buffer)))
      (save-match-data (romacs-org-table--sync)))))

(defun romacs-org-table--fold-changed ()
  "Coalesce silent folding changes until the next paint."
  (add-hook 'pre-redisplay-functions #'romacs-org-table--after-fold nil t))

(defun romacs-org-table--after-fold (_window)
  "Refresh folds even when no window moved and no cycle hook ran."
  (remove-hook 'pre-redisplay-functions #'romacs-org-table--after-fold t)
  (save-match-data
    (unless (romacs-org-table--sync)
      (run-hooks 'romacs-org-viewport-change-hook))))

(defun romacs-org-table--scroll-cycle (_state)
  "Recheck the exposed table ranges after folding."
  (remove-hook 'pre-redisplay-functions #'romacs-org-table--after-fold t)
  (romacs-org-table--sync))

(defun romacs-org-table--windows-changed (_frame)
  "Fit every registered buffer's tables to the windows now showing it."
  (setq romacs-org-table--buffers (cl-delete-if-not #'buffer-live-p romacs-org-table--buffers)
        romacs-org-table--indirects (cl-delete-if-not #'buffer-live-p romacs-org-table--indirects))
  (dolist (buf romacs-org-table--buffers)
    (with-current-buffer buf (romacs-org-table--sync)))
  (unless romacs-org-table--buffers
    (remove-hook 'window-state-change-functions #'romacs-org-table--windows-changed)))

(defun romacs-org-table--refresh-range (beg end windows)
  "Re-render the tables with a line in BEG..END in unchanged WINDOWS.
A table the edit merged into a neighbour is re-rendered whole."
  (save-restriction
    (widen)
    (unless (romacs-org-table--in-block-p beg)
      (save-excursion
        (goto-char beg)
        (beginning-of-line)
        (while (and (<= (point) end) (not (eobp)))
          (when-let* ((bounds (romacs-org-table--block-bounds-at (point))))
            (romacs-org-table--clear (car bounds) (cdr bounds) windows)
            (when-let* ((layout (romacs-org-table--layout-at (car bounds))))
              (romacs-org-table--render-block layout windows))
            (goto-char (cdr bounds)))
          (forward-line 1))))))

;;;; Raw table text

(defun org-table-display--fontify (beg end)
  "Quiet raw Org table pipes and rules on the lines of BEG..END.
Sets their `face' to `romacs-ui-rule-label', so cell text stays crisp,
without touching the modified flag or undo."
  (with-silent-modifications
    (save-excursion
      (goto-char beg)
      (forward-line 0)
      (while (and (< (point) end) (not (eobp)))
        (let ((eol (line-end-position)))
          (cond ((looking-at "[ \t]*|[-+]+|[ \t]*$")
                 (put-text-property (point) eol 'face 'romacs-ui-rule-label))
                ((looking-at "[ \t]*|")
                 (save-excursion
                   (while (search-forward "|" eol t)
                     (put-text-property (1- (point)) (point) 'face 'romacs-ui-rule-label))))))
        (forward-line 1)))))

;;;; Seamless active-row highlight and raw editing

(defconst romacs-org-table--nav-commands
  '(next-line previous-line forward-char backward-char move-beginning-of-line
    move-end-of-line beginning-of-visual-line end-of-visual-line
    forward-word backward-word scroll-up-command scroll-down-command
    recenter-top-bottom mwheel-scroll pixel-scroll-precision mouse-set-point
    other-window handle-switch-frame ignore romacs-org-table-toggle-raw
    org-next-visible-heading org-previous-visible-heading
    org-forward-heading-same-level org-backward-heading-same-level
    outline-up-heading isearch-forward isearch-backward
    beginning-of-buffer end-of-buffer romacs-mode-menu)
  "Commands that navigate a rendered table without opening it raw.")

(defun romacs-org-table--overlay-at (pos &optional window)
  "Return WINDOW's table overlay at POS, or at a row's end the row's.
WINDOW defaults to `romacs-org-table--window'.  O(1) off tables: a line
not starting with `|' is never looked up."
  (when-let* ((window (or window (romacs-org-table--window))))
    (save-excursion
      (goto-char pos)
      (cl-flet ((at (p) (cl-find-if (lambda (ov) (and (overlay-get ov 'romacs-org-table-meta)
                                                      (eq (overlay-get ov 'window) window)))
                                    (overlays-at p))))
        (and (romacs-org-table--line-p)
             (or (at pos) (and (eolp) (not (bolp)) (at (1- pos)))))))))

(defun romacs-org-table--set-row-active (ov active)
  "Stand OV's row on the box of the row at point when ACTIVE, else on its own."
  (when (and ov (overlay-buffer ov))
    (pcase-let (((map :kind :ruled :look) (overlay-get ov 'romacs-org-table-meta)))
      (unless (memq kind '(hline header))
        (overlay-put ov 'romacs-block (romacs-org-table-row-block look (if active 'active kind) ruled))))))

(defun romacs-org-table--update-active-row ()
  "Highlight the selected window's rendered table row at point, clearing the
previous one."
  (let ((cur (and (eq (window-buffer) (current-buffer))
                  (romacs-org-table--overlay-at (point) (selected-window)))))
    (unless (eq cur romacs-org-table--active-row)
      (romacs-org-table--set-row-active romacs-org-table--active-row nil)
      (setq romacs-org-table--active-row cur)
      (romacs-org-table--set-row-active cur t))))

(defun romacs-org-table--widen-bounds (beg end)
  "Return the lines of BEG..END, with the table lines that run on from either
end when that end is a table line itself.  Narrowing never cuts it short."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char beg)
      (beginning-of-line)
      (setq beg (point))
      (while (and (looking-at-p "[ \t]*|") (setq beg (point)) (zerop (forward-line -1))))
      (goto-char end)
      (setq end (line-end-position))
      (beginning-of-line)
      (while (and (looking-at-p "[ \t]*|") (setq end (line-end-position)) (zerop (forward-line 1))))
      (cons beg end))))

(defun romacs-org-table--block-bounds-at (pos)
  "Return (BEG . END) of the contiguous Org table block at POS, or nil."
  (save-excursion
    (goto-char pos)
    (when (romacs-org-table--line-p) (romacs-org-table--widen-bounds pos pos))))

(defun romacs-org-table--transition-flash (beg end &optional duration-ms)
  "Wash BEG..END with a subtle one-shot GPU flash when motion is active."
  (when (and romacs-org-table-transition-motion (display-graphic-p)
             (fboundp 'romacs-animate-motion-p) (romacs-animate-motion-p) (< beg end))
    (let ((flash-end (save-excursion (goto-char beg) (min end (line-end-position)))))
      (when (> flash-end beg)
        (romacs-ui-flash beg flash-end :face 'romacs-ui-flash :duration-ms (or duration-ms 260))))))

(defun romacs-org-table--clear-editing ()
  "Detach and clear raw-editing markers."
  (when romacs-org-table--editing
    (set-marker (car romacs-org-table--editing) nil)
    (set-marker (cdr romacs-org-table--editing) nil)
    (setq romacs-org-table--editing nil)))

(defun romacs-org-table--grow-editing ()
  "Grow the raw-editing range over the rows that now run on from it.
Its own rows hold no overlay and are not read again, however many.  It
never shrinks, so every fragment of a table split while raw renders when
point leaves.  A table merged into it goes raw too."
  (pcase-let* ((`(,beg . ,end) romacs-org-table--editing)
               (`(,from . ,to) (romacs-org-table--widen-bounds beg end)))
    ;; Point is on a row beside an end that is no row now.
    (unless (<= from (point) to)
      (pcase-let ((`(,first . ,last) (romacs-org-table--block-bounds-at (point))))
        (setq from (min from first) to (max to last))))
    (when (< from beg) (romacs-org-table--clear from beg))
    (when (> to end) (romacs-org-table--clear end to))
    (set-marker beg from)
    (set-marker end to)))

(defun romacs-org-table--enter-editing (beg end &optional flash)
  "Mark table BEG..END as raw-editing and clear its overlays in every window."
  (romacs-org-table--clear-editing)
  (setq romacs-org-table--editing (cons (copy-marker beg nil) (copy-marker end t)))
  (romacs-org-table--clear beg end)
  (when flash (romacs-org-table--transition-flash beg end 180)))

(defun romacs-org-table--open-raw (ov)
  "Clear overlays for OV's table block so the user edits raw Org text."
  (pcase-let ((`(,beg . ,end) (romacs-org-table--block-bounds-at (overlay-start ov))))
    (romacs-org-table--enter-editing beg end t)))

(defun romacs-org-table--pre-command ()
  "Open the table at point raw before an editing or table command runs."
  (when-let* ((ov (romacs-org-table--overlay-at (point))))
    (unless (or (memq this-command romacs-org-table--nav-commands)
                (and (symbolp this-command)
                     (string-prefix-p "scroll-" (symbol-name this-command))))
      (romacs-org-table--open-raw ov))))

(defun romacs-org-table--point-in-editing-p ()
  "Return non-nil if point is still on a table line of the raw-editing table."
  (and (romacs-org-table--line-p)
       (romacs-org-table--editing-contains-p (1- (line-beginning-position)) (1+ (line-end-position)))))

(defun romacs-org-table--cancel-settle-timers ()
  "Cancel any pending table crystallize cascade timers."
  (dolist (tm romacs-org-table--settle-timers)
    (when (timerp tm) (cancel-timer tm)))
  (setq romacs-org-table--settle-timers nil))

(defun romacs-org-table--cascade-row (buf ov delay)
  "Briefly highlight OV in BUF starting at DELAY seconds, then settle."
  (push (run-at-time delay nil (lambda ()
                                 (when (and (buffer-live-p buf) (overlay-buffer ov))
                                   (with-current-buffer buf (romacs-org-table--settle-row buf ov)))))
        romacs-org-table--settle-timers))

(defun romacs-org-table--settle-row (buf ov)
  "Highlight OV now and schedule its settle in BUF."
  (romacs-org-table--set-row-active ov t)
  (push (run-at-time 0.14 nil (lambda ()
                                (when (and (buffer-live-p buf) (overlay-buffer ov))
                                  (with-current-buffer buf
                                    (unless (eq ov romacs-org-table--active-row)
                                      (romacs-org-table--set-row-active ov nil))))))
        romacs-org-table--settle-timers))

(defun romacs-org-table--crystallize-pulse (beg end)
  "Ripple a smooth top-to-bottom settle cascade over the selected window's
rows in BEG..END."
  (when (and romacs-org-table-transition-motion (display-graphic-p)
             (fboundp 'romacs-animate-motion-p) (romacs-animate-motion-p))
    (romacs-org-table--cancel-settle-timers)
    (let ((ovs nil) (buf (current-buffer)) (idx 0))
      (dolist (ov (romacs-org-table--overlays-in beg (1+ end) (selected-window)))
        (when-let* ((meta (overlay-get ov 'romacs-org-table-meta))
                    ((not (memq (plist-get meta :kind) '(hline header)))))
          (push ov ovs)))
      (dolist (ov (sort ovs (lambda (a b) (< (overlay-start a) (overlay-start b)))))
        (when (< idx 6)
          (romacs-org-table--cascade-row buf ov (* idx 0.032))
          (setq idx (1+ idx)))))))

(defun romacs-org-table--post-command ()
  "Re-fit a raw-edited table once point leaves it, with a subtle transition."
  (when romacs-org-table--editing
    (let ((beg (car romacs-org-table--editing))
          (end (cdr romacs-org-table--editing)))
      (if (romacs-org-table--point-in-editing-p)
          ;; Keep editing range covering rows the user inserts.
          (romacs-org-table--grow-editing)
        (let ((flash-beg (and (marker-buffer beg) (marker-position beg)))
              (flash-end (and (marker-buffer end) (marker-position end))))
          (romacs-org-table--clear-editing)
          (if (not (and flash-beg flash-end))
              (romacs-org-table-refresh)
            (romacs-org-table--sync (cons flash-beg flash-end))
            (romacs-org-table--crystallize-pulse flash-beg flash-end))))))
  (romacs-org-table--update-active-row))

(defun romacs-org-table--may-change-tables-p (beg end old-len)
  "Non-nil when an edit of BEG..END replacing OLD-LEN chars may change a table:
its lines hold `|', a `#+' keyword or what is left of a block fence, or it
deleted more than one character."
  (or (> old-len 1)
      (save-excursion
        (goto-char beg)
        (beginning-of-line)
        (let ((case-fold-search t))
          (re-search-forward "|\\|#\\+\\|^[ \t]*[#+]\\(?:begin\\|end\\)_"
                             (save-excursion (goto-char end) (line-end-position)) t)))))

(defun romacs-org-table--arm-refresh (buf)
  "Coalesce a refresh of BUF's tables into one idle moment."
  (with-current-buffer buf
    (when (timerp romacs-org-table--refresh-timer) (cancel-timer romacs-org-table--refresh-timer))
    (setq romacs-org-table--refresh-timer
          (run-with-idle-timer
           0.12 nil (lambda () (when (buffer-live-p buf)
                                 (with-current-buffer buf
                                   (setq romacs-org-table--refresh-timer nil)
                                   (romacs-org-table-refresh))))))))

(defun romacs-org-table--siblings ()
  "Other registered buffers sharing the current buffer's text."
  (when romacs-org-table--indirects
    (let ((base (or (buffer-base-buffer) (current-buffer))))
      (cl-loop for b in (cons base romacs-org-table--indirects)
               when (and (not (eq b (current-buffer))) (buffer-live-p b)
                         (eq base (or (buffer-base-buffer b) b))
                         (buffer-local-value 'romacs-org-table--owner b))
               collect b))))

(defun romacs-org-table--schedule-refresh (beg end old-len)
  "Enter smooth raw editing when typing inside a table; else coalesce refresh.
Prose typing arms nothing: only an edit that may change a table does.
Buffers sharing this one's text also re-fit after any deletion, which
may have taken a table's only `|'."
  (when (bound-and-true-p org-display--active)
    (let ((here (and (eq (window-buffer) (current-buffer))
                     (<= (line-beginning-position) beg (1+ (line-end-position)))
                     (romacs-org-table--line-p)))
          (may (romacs-org-table--may-change-tables-p beg end old-len)))
      (when (or may (> old-len 0))
        (mapc #'romacs-org-table--arm-refresh (romacs-org-table--siblings)))
      (cond
       ;; Typing a new or existing table: keep it raw until point leaves
       ;; so overlays never jump under the cursor.
       ((and here (romacs-org-table--point-in-editing-p)) (romacs-org-table--grow-editing))
       (here
        ;; The table left raw elsewhere renders again.
        (when romacs-org-table--editing (romacs-org-table--arm-refresh (current-buffer)))
        (pcase-let ((`(,first . ,last) (romacs-org-table--block-bounds-at (point))))
          (romacs-org-table--enter-editing first last nil)))
       (may (romacs-org-table--arm-refresh (current-buffer)))))))

;;;###autoload
(defun romacs-org-table-toggle-raw ()
  "Toggle raw editing for the Org table at point."
  (interactive nil org-mode)
  (cond
   (romacs-org-table--editing
    (romacs-org-table--clear-editing)
    (romacs-org-table-refresh))
   ((when-let* ((ov (romacs-org-table--overlay-at (point))))
      (romacs-org-table--open-raw ov) t))
   (t (user-error "Point is not on a rendered Org table"))))

;;;; Document lifecycle

(defun romacs-org-table--forget ()
  "Drop this buffer's table state and overlays.  State an indirect clone
copied from its base is only forgotten: the base still owns its timers
and markers."
  (if (not (eq romacs-org-table--owner (current-buffer)))
      (setq romacs-org-table--editing nil romacs-org-table--refresh-timer nil
            romacs-org-table--settle-timers nil)
    (when (timerp romacs-org-table--refresh-timer) (cancel-timer romacs-org-table--refresh-timer))
    (setq romacs-org-table--refresh-timer nil)
    (romacs-org-table--cancel-settle-timers)
    (romacs-org-table--clear-editing))
  (setq romacs-org-table--layouts nil romacs-org-table--layout-tick nil
        romacs-org-table--ranges nil romacs-org-table--views nil romacs-org-table--active-row nil)
  (romacs-org-table--clear))

(defun org-table-display--setup ()
  "Fit the current Org buffer's tables to each window showing it.
Call with `org-display--active' non-nil.  Calling again starts over;
an indirect clone sets itself up through `clone-indirect-buffer-hook'."
  (romacs-org-table--forget)
  (setq romacs-org-table--owner (current-buffer))
  (unless romacs-org-table--raw-remap
    (setq romacs-org-table--raw-remap (face-remap-add-relative 'org-table 'romacs-org-table-cell)))
  (add-hook 'window-scroll-functions #'romacs-org-table--scroll nil t)
  (add-hook 'org-fold-core-change-hook #'romacs-org-table--fold-changed nil t)
  (add-hook 'org-cycle-hook #'romacs-org-table--scroll-cycle nil t)
  (add-hook 'pre-command-hook #'romacs-org-table--pre-command nil t)
  (add-hook 'post-command-hook #'romacs-org-table--post-command nil t)
  (add-hook 'after-change-functions #'romacs-org-table--schedule-refresh nil t)
  (add-hook 'clone-indirect-buffer-hook #'org-table-display--setup nil t)
  (cl-pushnew (current-buffer) romacs-org-table--buffers)
  (when (buffer-base-buffer) (cl-pushnew (current-buffer) romacs-org-table--indirects))
  (add-hook 'window-state-change-functions #'romacs-org-table--windows-changed)
  (romacs-org-table-refresh))

(defun org-table-display--teardown ()
  "Remove every table overlay, hook, timer and remap of the current buffer.
The buffer's text and undo list are untouched."
  (remove-hook 'window-scroll-functions #'romacs-org-table--scroll t)
  (remove-hook 'org-fold-core-change-hook #'romacs-org-table--fold-changed t)
  (remove-hook 'pre-redisplay-functions #'romacs-org-table--after-fold t)
  (remove-hook 'org-cycle-hook #'romacs-org-table--scroll-cycle t)
  (remove-hook 'pre-command-hook #'romacs-org-table--pre-command t)
  (remove-hook 'post-command-hook #'romacs-org-table--post-command t)
  (remove-hook 'after-change-functions #'romacs-org-table--schedule-refresh t)
  (remove-hook 'clone-indirect-buffer-hook #'org-table-display--setup t)
  (setq romacs-org-table--buffers (delq (current-buffer) romacs-org-table--buffers)
        romacs-org-table--indirects (delq (current-buffer) romacs-org-table--indirects))
  (unless romacs-org-table--buffers
    (remove-hook 'window-state-change-functions #'romacs-org-table--windows-changed))
  (when romacs-org-table--raw-remap
    (face-remap-remove-relative romacs-org-table--raw-remap)
    (setq romacs-org-table--raw-remap nil))
  (romacs-org-table--forget)
  (setq romacs-org-table--owner nil))

(provide 'org-table-display)
;;; org-table-display.el ends here
