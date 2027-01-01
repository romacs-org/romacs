;;; romacs-complete-rows.el --- Completion rows  -*- lexical-binding: t -*-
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

;; Selection and layout shared by completion displays.  Prepare only the
;; visible slice in the source buffer before arranging it in any buffer.

;;; Code:

(eval-when-compile
  (require 'cl-lib)
  (require 'subr-x))
(require 'romacs-faces)
(require 'romacs-icons)
(require 'romacs-complete-state)
(require 'romacs-truncate)
(require 'romacs-ui-card)

(defgroup romacs-complete-faces nil
  "Faces used by `romacs-complete-mode'."
  :group 'romacs-complete
  :group 'faces)

(defface romacs-complete-multiline '((t :inherit shadow))
  "Face used to highlight multiline replacement characters.")

(defface romacs-complete-group-separator '((t :inherit romacs-complete-group-title :strike-through t))
  "Face used for the separator lines of the candidate groups.")

;; Romacs: the look of a picker's rows, after Zed's file finder (crates/picker,
;; crates/file_finder, crates/ui ListItem and HighlightedLabel at 5a5fbe79;
;; Apache-2.0 or GPL-3.0; ideas and values only, no code): the selected row a
;; subtle tinted band, rounded and inset (the host draws it from the
;; `romacs-layer-selection' parameter), matched characters in the accent
;; colour, a file's directory muted beside its name.  The row, match and
;; prompt faces are romacs-faces.el's; a theme colours them.
(defface romacs-complete-directory '((t :inherit shadow))
  "Face of the directory part of a file candidate, shown after its name;
the name keeps the default face.")

(defun romacs-complete--row-faces (text)
  "Use the panel scale over TEXT, leaving user-set faces alone."
  (cons (or text '(default romacs-complete-name default))
        (cl-loop for entry in '((completions-annotations romacs-complete-note)
                                (completions-common-part romacs-complete-match)
                                (romacs-ui-muted romacs-complete-note)
                                (romacs-complete-directory romacs-complete-note)
                                (romacs-complete-multiline romacs-complete-note)
                                (romacs-complete-current romacs-complete-name romacs-complete-current))
                 unless (or (get (car entry) 'face-modified) (assq 'user (get (car entry) 'theme-face)))
                 collect entry)))

(defvar-local romacs-complete--scroll 0
  "Scroll position.")

(defun romacs-complete--goto (index)
  "Select INDEX within the available candidates and prompt."
  (romacs-complete--select
   (max (if (or romacs-complete--allow-prompt (= 0 romacs-complete--total)) -1 0)
        (min index (1- romacs-complete--total)))))

(defvar-local romacs-complete--note-column nil
  "Measured (WIDTH . COLUMN) for this set of candidates.")

(defun romacs-complete--cached-column (width)
  (and (eql width (car romacs-complete--note-column)) (cdr romacs-complete--note-column)))

(defun romacs-complete--reset-column (rows)
  "Clear the note column and return t if ROWS replace the current listing.
A refresh with the same names keeps the first page's measurements."
  (unless (or (eq rows romacs-complete--candidates)
              (and (= (length rows) (length romacs-complete--candidates))
                   (equal rows romacs-complete--candidates)))
    (setq romacs-complete--note-column nil)
    t))

(defun romacs-complete--capacity (titles count start step)
  "How many candidates fit in COUNT lines from START walking by STEP?
Each group occupies a heading line.  Untitled rows alone need none.
At the edge count unused space too, so the scroll margin stays put."
  (let ((n 0) (room count) title headed)
    (while (and (> room 0) (<= 0 start) (< start (length titles)))
      (let ((name (aref titles start)))
        (unless (eq name title)
          (setq room (- room (if (and (> n 0) (not headed)) 2 1))
                title name headed t))
        (when (> room 0)
          (incf n)
          (decf room)
          (incf start step))))
    (max (+ n (max room 0)) 1)))

(defun romacs-complete--last-start (count)
  "First candidate of the last screen of COUNT lines."
  (max 0 (- romacs-complete--total
            (if romacs-complete--titles
                (romacs-complete--capacity romacs-complete--titles count (1- romacs-complete--total) -1)
              count))))

(defun romacs-complete--fit-scroll (&optional count)
  "Keep COUNT rows in view without choosing, or reset for a new listing."
  (setq romacs-complete--scroll
        (if count (min romacs-complete--scroll (romacs-complete--last-start count)) 0)))

(defun romacs-complete--in-view (index top count last)
  "Clamp INDEX to the selectable rows when TOP starts COUNT lines.
Keep the scroll margin inside the visible candidates at either end,
except at the first and LAST screen."
  (when romacs-complete--titles
    (setq count (romacs-complete--capacity romacs-complete--titles count top 1)))
  (let ((margin (max 0 (min romacs-complete-scroll-margin (/ (1- count) 2)))))
    (when (< top last) (setq index (min index (- (+ top count) 1 margin))))
    (if (> top 0) (max index (+ top margin)) index)))

(defun romacs-complete--scroll-by (lines count &optional keep-offer)
  "Scroll COUNT visible rows by LINES, keeping the choice in view.
With KEEP-OFFER, lose a choice that scrolls away instead of choosing another."
  (let* ((last (romacs-complete--last-start count))
         (top (max 0 (min last (+ romacs-complete--scroll lines))))
         (index romacs-complete--index))
    (when (and (> count 0) (> last 0))
      (setq romacs-complete--scroll top)
      (let ((visible (romacs-complete--in-view index top count last)))
        (if keep-offer
            (when (and (>= index 0) (/= visible index))
              (romacs-complete--select -1 t))
          (romacs-complete--goto visible)))
      t)))

(defun romacs-complete--compute-scroll (count)
  "Find the nearest screen of COUNT lines that keeps the selection in view."
  (let* ((last (romacs-complete--last-start count))
         (index romacs-complete--index)
         (first (max romacs-complete--scroll (1+ (- index count))))
         (top (max 0 (min last index first)))
         (visible (romacs-complete--in-view index top count last)))
    ;; Only tops from INDEX - COUNT + 1 through INDEX can show the choice.
    ;; If adjacent margins both exclude it, keep the later top: the
    ;; choice is in its upper margin, but may be off the earlier screen.
    (when (and (> count 0) (/= index visible))
      (cond
       ((not romacs-complete--titles)
        (setq top (max 0 (min last (+ top (- index visible))))))
       ((< visible index)
        (while (< visible index)
          (setq visible (romacs-complete--in-view index (incf top) count last))))
       (t
        (while (> visible index)
          (setq visible (romacs-complete--in-view index (decf top) count last)))
        (when (< visible index) (incf top)))))
    (setq romacs-complete--scroll top)))

(defun romacs-complete--page (count direction)
  "Move one screen of COUNT lines in DIRECTION, counting headings."
  (let* ((top romacs-complete--scroll)
         (start (if (> direction 0) top (1- top)))
         (size (if romacs-complete--titles
                   (romacs-complete--capacity romacs-complete--titles count start direction)
                 count))
         (delta (* direction size)))
    (romacs-complete--goto (max 0 (+ romacs-complete--index delta)))
    (romacs-complete--scroll-by delta count)
    (if (> direction 0)
        (when (= romacs-complete--scroll (romacs-complete--last-start count))
          (romacs-complete--goto (1- romacs-complete--total)))
      (when (zerop romacs-complete--scroll) (romacs-complete--goto 0)))))

;; Romacs: icons, before the prefix the table's affixation gives.
(defun romacs-complete--icons (rows category)
  "ROWS, each (CANDIDATE PREFIX SUFFIX), with each candidate's icon before
its prefix, where its category has icons (`romacs-icons-for-completion').
While nerd-icons-completion's mode is on, that package's show instead."
  (if (or (not (romacs-icons-show-p 'completion)) (bound-and-true-p nerd-icons-completion-mode))
      rows
    (mapcar (lambda (row)
              (if-let* ((icon (romacs-icons-for-completion category (car row))))
                  (list (car row) (concat icon (nth 1 row)) (nth 2 row))
                row))
            rows)))

(defun romacs-complete--middle (name width)
  "Keep both ends of NAME and the face at its cut."
  (pcase (romacs-truncate-middle-part name width)
    (`(,from . ,to)
     (concat (romacs-truncate-mark name (if (= width 1) 0 from) "…") (substring name to)))
    (_ name)))

(defun romacs-complete--cut (text width &optional words)
  "Cut TEXT within WIDTH without leaving a partial size.
For WORDS leave a space before the mark only at a word boundary.
For a note, keep at most six columns empty to finish on a whole word."
  (if (not (romacs--string-cut text width)) text
    (let* ((end (romacs--string-cut text (max 0 (1- width))))
           (number (and (<= ?0 (aref text end) ?9)
                        (string-match-p "[0-9]+\\'" (substring text 0 end)))))
      (cond
       (number (romacs-truncate-mark text number "…"))
       ((and words (> width 2))
        (let* ((truncate-string-ellipsis " …")
               (cut (romacs-truncate-words text width))
               (at (- (length cut) 2))
               (whole (if (memq (aref text at) '(?\s ?\t ?, ?: ?\;)) cut
                        (when-let* ((space (string-match-p " +[^ ]*\\'" (substring text 0 at))))
                          (romacs-truncate-mark text space " …")))))
          (if (and whole (or (not (eq words 'note)) (<= (- width (string-width whole)) 6)))
              whole
            (romacs-truncate-mark text end "…"))))
       (t (romacs-truncate-mark text end "…"))))))

;; Romacs: a file candidate shown as a file finder shows it, its name
;; first and its directory muted after it.  Only the display changes: the
;; candidate itself is what RET and TAB take.
(defun romacs-complete--file-text (cand room)
  "CAND, a file name, shown as its last component (a trailing separator
kept) then its directory in `romacs-complete-directory'.  Names can differ
only at their ends, so one wider than ROOM columns is cut in its middle."
  (let ((slash (and (string-search "/" cand) (string-match-p "/[^/]+/?\\'" cand))))
    (if (not slash)
        (romacs-complete--middle cand room)
      (let ((dir (substring cand 0 (1+ slash))))
        (add-face-text-property 0 (length dir) 'romacs-complete-directory 'append dir)
        (concat (romacs-complete--middle (substring cand (1+ slash)) room) "  " dir)))))

(defun romacs-complete--display-string (str)
  "Expand STR as a single row cell, including display replacements."
  (when (or (text-property-not-all 0 (length str) 'display nil str)
            (text-property-not-all 0 (length str) 'invisible nil str))
    (setq str (romacs-complete--expand-display str)))
  (setq str (romacs-mask-url-passwords str))
  (if (or (string-search "\n" str) (string-search "\r" str) (string-search "\t" str))
      (replace-regexp-in-string "[\n\r\t]+" " " str)
    str))

(defun romacs-complete--expand-display (str)
  "Expand the display runs in STR and remove invisible text."
  (let ((end (length str)) (pos 0) chunks)
    (while (< pos end)
      (let ((nextd (next-single-property-change pos 'display str end))
            (disp (get-text-property pos 'display str)))
        (if (stringp disp)
            (let ((face (get-text-property pos 'face str)))
              (when face
                (add-face-text-property
                 0 (length disp) face t (setq disp (concat disp))))
              (setq pos nextd chunks (cons disp chunks)))
          (pcase disp (`(space :align-to . ,_) (push " " chunks)))
          (while (< pos nextd)
            (let ((nexti
                   (next-single-property-change pos 'invisible str nextd)))
              (unless (get-text-property pos 'invisible str)
                (push (substring str pos nexti) chunks))
              (setq pos nexti))))))
    (apply #'concat (nreverse chunks))))

(defun romacs-complete--truncate-multiline (str max)
  "Truncate multiline STR to MAX."
  (let ((pos 0) (size 0) parts)
    (while (and (< size (* 2 max)) (string-match "\\(\\S-+\\)\\|\\s-+" str pos))
      (let ((part (cond ((match-end 1) (match-string 0 str))
                        ((string-search "\n" (match-string 0 str)) (car romacs-complete-multiline))
                        (t " "))))
        (push part parts)
        (setq size (+ size (length part)) pos (match-end 0))))
    (let ((text (string-trim (apply #'concat (nreverse parts)))))
      (if (equal (cdr romacs-complete-multiline) "…")
          (romacs-complete--cut text max t)
        (truncate-string-to-width text max 0 nil (cdr romacs-complete-multiline))))))

(defun romacs-complete--format-group-title (title cand)
  "Format group TITLE given the current CAND."
  ;; Copy candidate highlighting if title is a prefix of the candidate.
  (when (string-prefix-p title cand)
    (setq title (substring cand 0 (length title)))
    (romacs-complete--remove-face 0 (length title) 'completions-first-difference title))
  (setq title (substring title))
  (add-face-text-property 0 (length title) 'romacs-complete-group-title t title)
  (format romacs-complete-group-format (romacs-mask-url-passwords title)))

(defun romacs-complete--key-mark (row width hint)
  "Right-align HINT after ROW if it fits within WIDTH."
  (let ((key (car hint)) (unit (cdr hint)))
    (if (or (string-empty-p key) (> (+ (string-width row) 3 (string-width key)) width)) ""
      (romacs-ui-at-right (propertize key 'face 'romacs-popup-key) unit (cons 1 unit)))))

(defun romacs-complete--column (rows &optional names limit)
  "Allow two spaces after the widest name, up to LIMIT columns.
Measure all NAMES but only the display text and prefixes in visible ROWS."
  (let ((width 0) (prefix 0))
    (dolist (row rows)
      (when (consp row)
        (setq width (max width (string-width (romacs-complete--display-string (nth 1 row))))
              prefix (max prefix (string-width (romacs-complete--display-string (or (nth 2 row) "")))))))
    (catch 'full
      (mapc (lambda (item)
              (setq width (max width (string-width (if (consp item) (car item) item))))
              (when (and limit (>= (+ width prefix 2) limit)) (throw 'full limit)))
            names)
      (+ width prefix 2))))

(defun romacs-complete--note (suffix column used room fixed)
  "Fit SUFFIX after USED within ROOM.  If FIXED, never shift COLUMN."
  (let* ((at (text-property-any 0 (length suffix) 'face 'romacs-popup-key suffix))
         (key (and at (string-trim-left (substring suffix at))))
         (cost (if (and key (<= (+ used 3 (string-width key)) room)) (+ 3 (string-width key)) 0))
         (note (cond (at (string-trim (substring suffix 0 at)))
                     ((string-match-p "\\`[ \t\n\r]\\|[ \t\n\r]\\'" suffix) (string-trim suffix))
                     (t suffix)))
         (column (if fixed column (max column (+ used 2))))
         (available (- room column cost)))
    (concat (when (and (>= column (+ used 2)) (not (string-empty-p note))
                       (>= available (min 8 (string-width note))))
              (concat (make-string (- column used) ?\s) (romacs-complete--cut note available 'note)))
            (when (> cost 0) (romacs-ui-at-right key 1 1)))))

(defun romacs-complete--fit-name (name prefix suffix room column kind)
  "Keep both ends of NAME and leave command documentation at COLUMN."
  (let* ((start (string-width prefix))
         (width (max 1 (- room start))))
    (cond
     ((eq kind 'file)
      (romacs-complete--file-text name (max 1 (/ width 2) (- width (string-width suffix)))))
     ;; Allow at least sixteen columns for a command.  A key alone needs no column.
     ((and (memq kind '(command library-item)) (>= (- column start 2) 16)
           (not (string-empty-p suffix)) (not (eq (get-text-property 0 'face suffix) 'romacs-popup-key)))
      (romacs-complete--middle name (- column start 2)))
     (t (romacs-complete--middle name width)))))

(defun romacs-complete--format-candidate (cand prefix suffix index width selected indent hint kind
                                              &optional column gutter)
  "Format CAND with PREFIX and SUFFIX at INDEX, fitting multiline text to WIDTH.
INDENT gives a boxed row its padding.  HINT is (KEY . UNIT)."
  (let ((truncate-string-ellipsis "…") (room (- width (or indent 0))))
    ;; A kill can have a display string on each newline.
    (when (string-search "\n" cand)
      (setq cand (romacs-complete--truncate-multiline (romacs-mask-url-passwords cand) width)))
    (setq cand (romacs-complete--display-string cand)
          prefix (romacs-complete--display-string (or prefix ""))
          suffix (romacs-complete--display-string (or suffix "")))
    (when (and column (> (string-width prefix) column))
      (setq prefix (if (< column 3) ""
                     (concat (romacs-complete--cut (string-trim-right prefix) (- column 2)) "  "))))
    (setq cand (concat prefix (romacs-complete--fit-name cand prefix suffix room column kind)))
    (when (and column (not (string-empty-p suffix))
               (or (> (length suffix) 1) (string-match-p "[[:alnum:]]" suffix)))
      ;; Let a note extend into free space, unless the name itself filled its row.
      (let ((used (string-width cand)))
        (when (and gutter (< used room)) (setq room (+ room gutter)))
        (setq suffix (romacs-complete--note suffix column used room (memq kind '(command library-item))))))
    (setq cand (concat cand suffix))
    (when (and (eq kind 'file) (or (not (string-empty-p suffix)) (string-search "/" cand)))
      (setq cand (romacs-complete--cut cand room)))
    (when indent (setq cand (concat (make-string indent ?\s) cand)))
    ;; In a field, where RET keeps what is typed, the row has the key that takes it.
    (when (and hint (= index (max 0 selected)))
      (setq cand (concat cand (romacs-complete--key-mark cand width hint))))
    (setq cand (concat cand "\n"))
    (when (or (eql index selected) (and (= index 0) hint (eql selected -1)))
      ;; On a box in a field: the ground of its text would reach over the room there.
      ;; Fields outline a choice.  Cards and panels fill the selected line.
      (if (and indent hint)
          (setq cand (romacs-ui-block cand :id 'current :face 'romacs-complete-current :radius 7 :edge (= index selected)))
        (add-face-text-property 0 (length cand) 'romacs-complete-current 'append cand)))
    ;; The row a click is on (`romacs-complete-mouse-press').
    (put-text-property 0 (length cand) 'romacs-complete-index index cand)
    cand))

(defun romacs-complete--prepare-rows (start count &optional titles)
  "Decorate the candidates fitting COUNT lines from START in the source.
TITLES gives the group of each candidate.  Repeat the top heading.
Return the row kind (file, command, library-item or nil) followed by the rows."
  (pcase-let* ((first start)
               (capacity (if titles (romacs-complete--capacity titles count start 1) count))
               (`(,category ,group ,affixes) (romacs-complete--visible-candidates start capacity))
               (title nil) (rows nil))
    (pcase-dolist (`(,str ,prefix ,suffix) (romacs-complete--icons affixes category))
      (when group
        (let ((name (if titles (aref titles start) (funcall group str nil))))
          (when (and (or (not titles) (> count 1)) (not (equal title name)))
            (push (if name (concat (romacs-complete--format-group-title name str) "\n") "\n") rows)
            (setq title name))
          (when name (setq str (funcall group str 'transform)))))
      (push (list start str prefix suffix) rows)
      (incf start))
    (when (and title titles (not (aref titles first)))
      (setq rows (nconc rows (list "\n"))))
    ;; A heading and its first candidate move together.
    (when (and titles (or (< start romacs-complete--total) (> first 0)))
      (dotimes (_ (- count (length rows))) (push "\n" rows)))
    (cons (pcase category ((or 'file 'project-file) 'file) ('command 'command) ('library-item 'library-item)) (nreverse rows))))

(defun romacs-complete--heading (line width indent)
  "Fit a heading LINE inside WIDTH with the candidates’ INDENT."
  (let ((truncate-string-ellipsis "…"))
    (concat (when indent (make-string indent ?\s))
            (romacs-complete--cut (string-remove-suffix "\n" line) (- width (or indent 0)) t)
            "\n")))

(defun romacs-complete--layout (prepared count selected width indent hint held-above &optional names gutter)
  "Keep notes in the same column while scrolling through NAMES."
  (let ((column (romacs-complete--cached-column width)))
    (when (and (not column) (not (eq (car prepared) 'file)) (seq-some #'consp (cdr prepared)))
      ;; Command names keep their half of the panel as the matches narrow.
      (setq column (if (or (eq (car prepared) 'library-item) (and names (eq (car prepared) 'command)))
                       (/ width 2)
                     (romacs-complete--column (cdr prepared) names (and names (/ (* width 36) 100))))
            romacs-complete--note-column (cons width column)))
    (romacs-complete--arrange-candidates prepared count selected width indent hint held-above column gutter)))

(defun romacs-complete--arrange-candidates (prepared count selected width indent hint
                                                     &optional held-above column gutter)
  "Fit PREPARED rows in COUNT lines of WIDTH, keeping SELECTED in sight.
SELECTED is a row number, -1 for an offer, or nil for neither.
INDENT and HINT are as in `romacs-complete--format-candidate'.
HELD-ABOVE freezes the top while a mouse button is down.
Above the last line, notes can use the GUTTER reserved for the count.
Return (CURRENT-LINE TITLES-ABOVE . LINES)."
  (let* ((rows (cdr prepared))
         (kind (car prepared))
         (column (pcase kind
                   ('file nil)
                   ('library-item (max (/ width 2) (- width 21)))
                   (_ (min (/ width 2) (or column (romacs-complete--column rows))))))
         (current (or (if (natnump selected)
                          (cl-position selected rows :key #'car-safe)
                        (cl-position-if #'consp rows)) 0))
         (extra (max 0 (- (length rows) count)))
         (above (min extra (or held-above (max 0 (- current (/ (1- count) 2)))))))
    (cons (and selected (>= selected 0) (- current above))
          (cons above
                (cl-loop for tail on (nthcdr above rows)
                         for line from 1 to count
                         collect
                         (pcase (car tail)
                           (`(,index ,cand ,prefix ,suffix)
                            (romacs-complete--format-candidate
                             cand prefix suffix index width selected indent hint kind column
                             (and gutter (cdr tail) (< line count) gutter)))
                           (heading (romacs-complete--heading heading width indent))))))))

(provide 'romacs-complete-rows)
;;; romacs-complete-rows.el ends here
