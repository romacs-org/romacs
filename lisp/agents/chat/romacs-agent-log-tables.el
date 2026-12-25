;;; romacs-agent-log-tables.el --- A chat reply's pipe tables as grids -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; A reply's top-level pipe tables are drawn as grids as soon as they are
;; final while it streams (romacs-agent-log-faces.el), the rest once it ends.
;; Each has a hairline between its rows and no box, its source, width state, length and what it shows of
;; its source in `romacs-agent-log-table'.
;; On a width change the windows' spans refit first, then the rest at idle.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-log-core)
(require 'romacs-markdown)
(require 'romacs-markdown-links)
(require 'romacs-ui-card)

(defvar-local romacs-agent-log-tables--target nil
  "The chat's last width requested for refitting.")
(defvar-local romacs-agent-log-tables--next nil
  "Where the idle table pass resumes, nil when it has finished.")
(defvar-local romacs-agent-log-tables--timer nil
  "The idle timer for the next slice.")

(defun romacs-agent-log-tables--window-width ()
  "The narrowest window body width, or the last layout width when hidden."
  (if-let* ((windows (get-buffer-window-list nil nil t)))
      (apply #'min (mapcar #'window-body-width windows))
    (or romacs-agent-log-tables--target romacs-measure 80)))

(defun romacs-agent-log-tables--width ()
  "The columns a table may take: the narrowest window showing the chat."
  (max 20 (romacs-agent-log-tables--window-width)))

(defun romacs-agent-log-tables--grid (source width &optional labels links)
  "Draw SOURCE at WIDTH with external reference LABELS and resolved LINKS.
Keeps source, (NATURAL . SQUEEZED), length, descriptive-link mode,
LABELS, LINKS and the pieces of SOURCE on `romacs-agent-log-table'."
  (pcase-let ((`(,grid ,natural ,pieces ,rules) (romacs-markdown-table-grid source width labels links)))
    (when grid
      (let ((grid (propertize grid 'romacs-agent-log-table
                              (list source (cons natural (and (< width natural) width))
                                    (length grid) romacs-markdown-link-descriptive labels links pieces))))
        (pcase-dolist (`(,beg . ,end) rules grid)
          (put-text-property beg end 'romacs-block (romacs-ui-ruled-row) grid))))))

(defconst romacs-agent-log-tables--drawn
  '(face invisible display fontified composition romacs-block romacs-agent-log-table romacs-markdown-link-target)
  "What a table's text carries of its drawing, not of the transcript.")

(defun romacs-agent-log-tables--held-p (beg end)
  "Whether point, a marker or an overlay's edge lies between BEG and END."
  (or (romacs--position-held-p beg end) (< (next-overlay-change beg) end)))

(defun romacs-agent-log-tables--across (offset pieces from to)
  "Where the text at OFFSET is on the other side of PIECES, a grid's.
FROM and TO are 0 for the grid and 1 for its source.  An OFFSET at none of
the text shown is taken for the next one's; nil after them all."
  (cl-loop with ended and next and before
           for i below (length pieces) by 3
           for start = (aref pieces (+ i from))
           for there = (aref pieces (+ i to))
           for past = (- offset start)
           for length = (aref pieces (+ i 2))
           if (< -1 past length) return (+ there past)
           else if (= past length) do (setq ended (+ there past))
           else if (and (< past 0) (or (null before) (< start before))) do (setq before start next there)
           finally return (or ended next)))

(defun romacs-agent-log-tables--cell-p (offset pieces side)
  "Whether a cell's text is at OFFSET on SIDE of PIECES: 0 a grid, 1 its source."
  (cl-loop for i below (length pieces) by 3
           thereis (< -1 (- offset (aref pieces (+ i side))) (aref pieces (+ i 2)))))

(defun romacs-agent-log-tables--place (offset old new)
  "The offset in NEW, a table's grid or source, of the text OFFSET is at in OLD.
A line's start with no text at it goes to its text's line's start."
  (let* ((from (nth 6 (get-text-property 0 'romacs-agent-log-table old)))
         (to (nth 6 (get-text-property 0 'romacs-agent-log-table new)))
         (source (if from (romacs-agent-log-tables--across offset from 0 1) offset))
         (at (or (and source (if to (romacs-agent-log-tables--across source to 1 0) source))
                 (length new))))
    (when (and (eq (aref old (1- offset)) ?\n)
               (not (romacs-agent-log-tables--cell-p offset (or from to) (if from 0 1))))
      (while (and (> at 0) (/= (aref new (1- at)) ?\n)) (cl-decf at)))
    at))

(defun romacs-agent-log-tables--delete (beg end)
  "Delete BEG..END and return the markers that moved, each (MARKER . WAS-AT)."
  (let ((buffer-undo-list nil))
    (delete-region beg end)
    ;; Undo's records of the markers are how far each was from where it went.
    (cl-loop for (marker . moved) in (cl-remove-if-not #'consp buffer-undo-list)
             when (markerp marker)
             collect (cons marker (- (if (marker-insertion-type marker) end beg) moved)))))

(defun romacs-agent-log-tables--replace (beg end grid)
  "Replace the table BEG..END with GRID, another drawing of it.
Point, the markers and the overlays within stay at the words they are at."
  (if (not (romacs-agent-log-tables--held-p beg end))
      (replace-region-contents beg end grid 0)
    (let* ((old (buffer-substring beg end))
           (place (lambda (at)
                    (cond ((<= at beg) at)
                          ((>= at end) (+ at (- (length grid) (length old))))
                          (t (+ beg (romacs-agent-log-tables--place (- at beg) old grid))))))
           (point (funcall place (point)))
           (windows (cl-remove-if-not (lambda (window) (< beg (window-start window) end)) (get-buffer-window-list nil nil t)))
           (overlays (mapcar (lambda (overlay)
                               (list overlay (funcall place (overlay-start overlay)) (funcall place (overlay-end overlay))))
                             (overlays-in beg end)))
           (markers (romacs-agent-log-tables--delete beg end)))
      (goto-char beg)
      (insert grid)
      (pcase-dolist (`(,marker . ,at) markers) (set-marker marker (funcall place at)))
      (pcase-dolist (`(,overlay ,start ,stop) overlays) (move-overlay overlay start stop))
      ;; A window begins with a line, not at a word within it.
      (dolist (window windows)
        (goto-char (window-start window))
        (set-window-start window (pos-bol) t))
      (goto-char point))))

(defun romacs-agent-log-tables--put (beg end grid)
  "Put GRID, or the source it is drawn from, in place of BEG..END, with
what the transcript marks there:
its entry and round on the first character, the rest throughout."
  (let* ((marks (cl-loop for (key value) on (text-properties-at beg) by #'cddr
                         unless (memq key romacs-agent-log-tables--drawn) append (list key value)))
         (firsts (cl-loop for key in '(romacs-agent-log-entry romacs-agent-log-round)
                          when (plist-member marks key) append (list key (plist-get marks key))))
         (grid (copy-sequence grid)))
    (dolist (key '(romacs-agent-log-entry romacs-agent-log-round)) (cl-remf marks key))
    (add-text-properties 0 (length grid) marks grid)
    (when firsts (add-text-properties 0 1 firsts grid))
    (when (plist-get marks 'romacs-agent-log-dimmed)
      (add-face-text-property 0 (length grid) 'romacs-agent-log-note nil grid))
    (when (memq 'romacs-agent-log-other (ensure-list (get-text-property beg 'face)))
      (add-face-text-property 0 (length grid) 'romacs-agent-log-other nil grid))
    (setq grid (romacs-agent-log--sealed grid))
    (romacs-agent-log--writing
      (let ((inhibit-quit t))
        (romacs-agent-log-tables--replace beg end grid)))
    (length grid)))

(defun romacs-agent-log-tables--ended-p (stop end)
  "Whether a table that stops at STOP, a line's start, has ended in the
text up to END: a whole line follows, blank or no row, and then text.
A line still coming may yet become a row."
  (save-excursion
    (goto-char stop)
    (and (search-forward "\n" end t)
         (progn (goto-char stop) (re-search-forward "[^ \t\n]" end t)))))

(defun romacs-agent-log-tables--links-p (table)
  "Whether TABLE, a block, may hold a link: what one opens with is in it."
  (save-excursion
    (goto-char (nth 1 table))
    (re-search-forward "[[<]" (nth 2 table) t)))

(defun romacs-agent-log-tables--entry-links (start end)
  "Return Markdown links in START..END with already-drawn tables masked out."
  (let ((at start) (parts nil))
    (while (< at end)
      (if (get-text-property at 'romacs-agent-log-table)
          (let ((next (next-single-property-change at 'romacs-agent-log-table nil end)))
            (push (make-string (- next at) ?\s) parts)
            (setq at next))
        (let ((next (or (text-property-not-all at end 'romacs-agent-log-table nil) end)))
          (push (buffer-substring-no-properties at next) parts)
          (setq at next))))
    (romacs-markdown-links-in-string (apply #'concat (nreverse parts)))))

(defun romacs-agent-log-tables--with-links (tables links start)
  "TABLES, blocks in order, as (BEG STOP LINKS) each, the last first.
Its links are those of LINKS, in order with offsets from START, that lie
in it, with offsets from BEG."
  (let ((out nil))
    (pcase-dolist (`(,_ ,beg ,stop . ,_) tables out)
      (let ((lo (- beg start)) (hi (- stop start)) (own nil))
        (while (and links (< (caar links) lo)) (pop links))
        (while (and links (< (caar links) hi))
          (pcase-let ((`(,lbeg ,lend . ,target) (pop links)))
            (when (<= lend hi) (push `(,(- lbeg lo) ,(- lend lo) . ,target) own))))
        (push (list beg stop (nreverse own)) out)))))

(defun romacs-agent-log-tables-draw (start end &optional closed)
  "Draw each top-level pipe table of the reply START..END as a grid at
the chat's width, but for one drawn already; with CLOSED, only those
that have ended, as a reply streams.  Return where the last one
drawn ends, if any."
  (when-let* (((save-excursion (goto-char start) (search-forward "|" end t)))
              (tables (cl-remove-if-not (lambda (block)
                                          (and (eq (car block) 'table) (eql (plist-get (nthcdr 3 block) :depth) 0)
                                               (or (not closed) (romacs-agent-log-tables--ended-p (nth 2 block) end))))
                                        (romacs-markdown-blocks start end))))
    (let ((width (romacs-agent-log-tables--width))
          (labels (and (save-excursion (goto-char start) (search-forward "]:" end t))
                       (romacs-markdown-labels start end)))
          (entry-links (and (cl-some #'romacs-agent-log-tables--links-p tables)
                            (romacs-agent-log-tables--entry-links start end)))
          last)
      ;; From the last, so the places of those before stay.
      (pcase-dolist (`(,beg ,stop ,links) (romacs-agent-log-tables--with-links tables entry-links start))
        (when-let* (((not (get-text-property beg 'romacs-agent-log-table)))
                    (grid (romacs-agent-log-tables--grid
                           (buffer-substring-no-properties beg stop) width labels links)))
          (let ((length (romacs-agent-log-tables--put beg stop grid)))
            (setq last (or last (+ beg length))))))
      last)))

(defun romacs-agent-log-tables--refit-next (from to width)
  "Check the first table in FROM..TO at WIDTH and return its new end."
  (when-let* (((< from to))
              (at (text-property-not-all from to 'romacs-agent-log-table nil))
              (table (get-text-property at 'romacs-agent-log-table)))
    (let* ((beg (if (and (> at (point-min))
                         (eq table (get-text-property (1- at) 'romacs-agent-log-table)))
                    (previous-single-property-change at 'romacs-agent-log-table nil (point-min))
                  at))
           (end (next-single-property-change at 'romacs-agent-log-table nil romacs-agent-log--end))
           (state (nth 1 table))
           (needs (or (not (eq (nth 3 table) romacs-markdown-link-descriptive))
                      (if (consp state)
                          (if (cdr state) (/= width (cdr state)) (< width (car state)))
                        (/= width state)))))
      (if-let* ((needs) (grid (romacs-agent-log-tables--grid (car table) width (nth 4 table) (nth 5 table))))
          (+ beg (romacs-agent-log-tables--put beg end grid))
        end))))

(defun romacs-agent-log-tables--refit-range (span width)
  "Refit every table intersecting SPAN at WIDTH, following its moving end."
  (let ((at (car span)) (end (copy-marker (min (cdr span) romacs-agent-log--end) t)))
    (unwind-protect
        (while (setq at (romacs-agent-log-tables--refit-next at end width)))
      (set-marker end nil))))

(defun romacs-agent-log-tables--span (from above below)
  "The logical lines from ABOVE before FROM through BELOW after it."
  (save-excursion
    (goto-char from)
    (forward-line (- above))
    (cons (point) (progn (goto-char from) (forward-line below) (point)))))

(defun romacs-agent-log-tables--shown (window width)
  "Refit the lines WINDOW could show at WIDTH, also around its point."
  (save-restriction
    (widen)
    (let* ((height (window-body-height window))
           (start (romacs-agent-log-tables--span (window-start window) height (* 2 height)))
           (point (romacs-agent-log-tables--span (window-point window) height height)))
      (if (and (<= (car start) (cdr point)) (<= (car point) (cdr start)))
          (romacs-agent-log-tables--refit-range
           (cons (min (car start) (car point)) (max (cdr start) (cdr point))) width)
        ;; A replacement later in the buffer leaves the earlier span's positions.
        (when (< (car start) (car point))
          (cl-rotatef start point))
        (romacs-agent-log-tables--refit-range start width)
        (romacs-agent-log-tables--refit-range point width)))))

(defun romacs-agent-log-tables--before-redisplay (window)
  "Refit tables reached while the pass at the current width is pending."
  ;; A start moved beyond the span or a deferred tree-sitter frame can draw an old grid until redisplay or idle.
  (when (and romacs-agent-log-tables--next
             (= romacs-agent-log-tables--target (romacs-agent-log-tables--width)))
    (romacs-agent-log-tables--shown window romacs-agent-log-tables--target)))

(defun romacs-agent-log-tables--cancel ()
  "Stop this chat's pending pass and remove its redisplay hook."
  (when romacs-agent-log-tables--timer (cancel-timer romacs-agent-log-tables--timer))
  (when romacs-agent-log-tables--next (set-marker romacs-agent-log-tables--next nil))
  (setq romacs-agent-log-tables--timer nil romacs-agent-log-tables--next nil)
  (remove-hook 'pre-redisplay-functions #'romacs-agent-log-tables--before-redisplay t))

(defun romacs-agent-log-tables--schedule ()
  (setq romacs-agent-log-tables--timer
        (run-with-idle-timer (time-add (or (current-idle-time) 0) 0.01) nil
                             #'romacs-agent-log-tables--slice (current-buffer))))

(defun romacs-agent-log-tables--slice (buffer)
  "Refit another short slice in BUFFER, stopping for pending input."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq romacs-agent-log-tables--timer nil)
      (if (not (get-buffer-window buffer 'visible))
          (progn
            (setq romacs-agent-log-tables--target nil)
            (romacs-agent-log-tables--cancel))
        (save-restriction
          (widen)
          (let ((deadline (+ (float-time) 0.002)))
            (while (and romacs-agent-log-tables--next (not (input-pending-p))
                        (< (float-time) deadline))
              (if-let* ((next (romacs-agent-log-tables--refit-next
                               romacs-agent-log-tables--next romacs-agent-log--end
                               romacs-agent-log-tables--target)))
                  (set-marker romacs-agent-log-tables--next next)
                (romacs-agent-log-tables--cancel)))))
        (when romacs-agent-log-tables--next (romacs-agent-log-tables--schedule))))))

(defun romacs-agent-log-tables-refit (&rest _)
  "At a new width refit the shown spans, then schedule a pass at idle."
  (when romacs-agent-log--end
    (let ((width (romacs-agent-log-tables--width)))
      (unless (eql width romacs-agent-log-tables--target)
        (romacs-agent-log-tables--cancel)
        (setq romacs-agent-log-tables--target nil)
        (dolist (window (get-buffer-window-list nil nil 'visible))
          (romacs-agent-log-tables--shown window width))
        (let ((inhibit-quit t))
          (save-restriction
            (widen)
            (setq romacs-agent-log-tables--next (copy-marker (point-min) t)))
          (add-hook 'pre-redisplay-functions #'romacs-agent-log-tables--before-redisplay nil t)
          (romacs-agent-log-tables--schedule)
          (setq romacs-agent-log-tables--target width))))))

(defun romacs-agent-log-tables-refresh ()
  "Redraw rendered tables in the current chat after link display changes."
  (when romacs-agent-log--end
    (romacs-agent-log-tables--cancel)
    (setq romacs-agent-log-tables--target nil)
    (if (get-buffer-window-list nil nil 'visible)
        (romacs-agent-log-tables-refit)
      (save-restriction
        (widen)
        (romacs-agent-log-tables--refit-range
         (cons (point-min) romacs-agent-log--end)
         (romacs-agent-log-tables--width))))))

(defun romacs-agent-log-tables-source (text)
  "Restore complete grids in TEXT to their original Markdown.
A selection covering only part of a grid keeps the selected characters."
  (let ((at 0) (start 0) pieces)
    (while (setq at (text-property-not-all start (length text) 'romacs-agent-log-table nil text))
      (let ((end (next-single-property-change at 'romacs-agent-log-table text (length text))))
        (pcase-let ((`(,source ,_ ,length . ,_) (get-text-property at 'romacs-agent-log-table text)))
          (push (substring text start at) pieces)
          (push (if (= (- end at) length) source (substring text at end)) pieces))
        (setq start end)))
    (if pieces (apply #'concat (nreverse (cons (substring text start) pieces))) text)))

(defun romacs-agent-log--undecorated (text)
  "Restore whole grids in TEXT to Markdown and strip `romacs-agent-decor' runs."
  (if (not (stringp text)) text
    (let ((at 0) (parts nil) (text (romacs-agent-log-tables-source text)))
      (while (< at (length text))
        (let ((next (next-single-property-change at 'romacs-agent-decor text (length text))))
          (unless (get-text-property at 'romacs-agent-decor text)
            (push (substring text at next) parts))
          (setq at next)))
      (apply #'concat (nreverse parts)))))

(defun romacs-agent-log-tables-restore (start end)
  "Put back each whole grid drawn in START..END as the Markdown it was
drawn from, with what the transcript marks there, and return where END
has moved to.  A reply about to be read whole is read as Markdown only."
  (let ((end (copy-marker end t)) (at start))
    (unwind-protect
        (while (and (< at end) (setq at (text-property-not-all at end 'romacs-agent-log-table nil)))
          (pcase-let* ((`(,source ,_ ,length . ,_) (get-text-property at 'romacs-agent-log-table))
                       (stop (next-single-property-change at 'romacs-agent-log-table nil end)))
            (setq at (if (= (- stop at) length) (+ at (romacs-agent-log-tables--put at stop source)) stop))))
      (setq at (marker-position end))
      (set-marker end nil))
    at))

(provide 'romacs-agent-log-tables)
;;; romacs-agent-log-tables.el ends here
