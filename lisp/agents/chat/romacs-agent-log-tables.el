;;; romacs-agent-log-tables.el --- A chat reply's pipe tables as grids -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; A reply's top-level pipe tables are drawn as grids as soon as they are
;; final while it streams (romacs-agent-log-faces.el), the rest once it ends.
;; Each has a hairline between its rows and no box, and its source, width
;; state, length and what it shows of its source in
;; `romacs-agent-log-table'.  romacs-agent-log-fit.el says when a new width
;; draws it again.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-fit)
(require 'romacs-agent-log-foot)
(require 'romacs-markdown)
(require 'romacs-markdown-links)
(require 'romacs-ui-card)

(defun romacs-agent-log-tables--grid (source width &optional labels links)
  "Draw SOURCE at WIDTH with external reference LABELS and resolved LINKS.
Keeps source, (NATURAL . SQUEEZED), length, descriptive-link mode,
LABELS, LINKS and the pieces of SOURCE on `romacs-agent-log-table'."
  (pcase-let ((`(,grid ,natural ,pieces ,rules) (romacs-markdown-table-grid source width labels links)))
    (when grid
      (let ((grid (propertize grid 'romacs-agent-log-fit #'romacs-agent-log-tables--fit 'romacs-agent-log-table
                              (list source (cons natural (and (< width natural) width))
                                    (length grid) romacs-markdown-link-descriptive labels links pieces))))
        ;; Its stretches count columns of the default font, which is not the
        ;; table's where prose has one of its own: plain blanks do there.
        (when (memq 'romacs-agent-log-prose (ensure-list (cdr (assq 'default face-remapping-alist))))
          (remove-text-properties 0 (length grid) '(display nil) grid))
        (pcase-dolist (`(,beg . ,end) rules grid)
          (put-text-property beg end 'romacs-block (romacs-ui-ruled-row) grid))))))

(defconst romacs-agent-log-tables--drawn
  '(face invisible display fontified composition romacs-block romacs-agent-log-table romacs-agent-log-fit romacs-markdown-link-target)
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
        (romacs-agent-log-foot-start window (pos-bol) t))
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
    (let ((width (romacs-agent-log-fit-width))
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

(defun romacs-agent-log-tables--fit (at width)
  "Draw the table around AT again if WIDTH asks for it and return its end."
  (let* ((table (get-text-property at 'romacs-agent-log-table))
         (beg (if (and (> at (point-min))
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
      end)))

(defun romacs-agent-log-tables-source (text)
  "Restore complete grids in TEXT to their original Markdown.
A selection covering only part of a grid keeps the selected characters,
its blanks as they are: a stretch to a column is for the grid's own line."
  (let ((at 0) (start 0) pieces)
    (while (setq at (text-property-not-all start (length text) 'romacs-agent-log-table nil text))
      (let ((end (next-single-property-change at 'romacs-agent-log-table text (length text))))
        (pcase-let ((`(,source ,_ ,length . ,_) (get-text-property at 'romacs-agent-log-table text)))
          (push (substring text start at) pieces)
          (push (if (= (- end at) length) source
                  (let ((part (substring text at end)))
                    (remove-text-properties 0 (length part) '(display nil) part)
                    part))
                pieces))
        (setq start end)))
    (if pieces (apply #'concat (nreverse (cons (substring text start) pieces))) text)))

(defun romacs-agent-log--undecorated (text)
  "TEXT as it was sent: whole grids as Markdown again, no `romacs-agent-decor'
runs, and nothing of where its lines start on the page."
  (if (not (stringp text)) text
    (let ((at 0) (parts nil) (text (romacs-agent-log-tables-source text)))
      (while (< at (length text))
        (let ((next (next-single-property-change at 'romacs-agent-decor text (length text))))
          (unless (get-text-property at 'romacs-agent-decor text)
            (push (substring text at next) parts))
          (setq at next)))
      (let ((text (apply #'concat (nreverse parts))))
        (remove-list-of-text-properties 0 (length text) '(line-prefix wrap-prefix) text)
        text))))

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
