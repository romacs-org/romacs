;;; library-ui-home.el --- The first view of the Library screen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Home: the types there are, what was read last, the most used tags, Romacs's
;; own manuals and the sources.  `library-ui-home-read' asks the Library for
;; what it shows, and `library-ui-home-text' lays that out.
;;
;; What can be acted on is a stop, text with the property `library-ui-stop',
;; what names it: (search), (type . TYPE), nil for all, (card . ID),
;; (tag . NAME), (manual . TITLE) or (source . NAME).  Point is always on one,
;; and a window goes back to the one of that name when Home is drawn anew.

;;; Code:

(require 'library)
(require 'library-ui-look)
(require 'library-ui-search)
(require 'romacs-grid)
(require 'romacs-key-hint)
(require 'romacs-manual)
(require 'romacs-truncate)

(defcustom library-ui-continue-limit 3
  "How many items opened last Home shows."
  :type 'natnum
  :group 'library-ui)

(defconst library-ui-home--tags 400 "The most tags Home reads: more than a window shows.")
(defvar library-ui-home--manuals nil "Romacs's own manual, `romacs-manual-contents'', once read.")

;;;; What it shows

(defun library-ui-home-read ()
  "What Home shows of the Library now, a plist."
  (cl-flet ((named (counts) (seq-filter #'car counts)))
    (let ((types (library-count-by 'type)))
      (list :total (apply #'+ (mapcar #'cdr types)) :types (named types)
            :sources (named (library-count-by 'source))
            :tags (named (library-count-by 'tag nil library-ui-home--tags))
            :tag-count (library-count-values 'tag)
            :items (library-continue library-ui-continue-limit)
            :manuals (with-memoization library-ui-home--manuals (romacs-manual-contents))))))

;;;; The types

(defun library-ui-home--chip (text id help &optional all)
  "TEXT in a box as the stop ID; ALL is the one that says all there is."
  (let ((bleed '(0 . -3)))
    (library-ui--stop
     (propertize (romacs-ui-tag text :bleed bleed
                                :face (if all (romacs-ui-surface-face 'accent)
                                        'library-ui-tag-surface))
                 'library-ui-selected
                 (romacs-ui-box :id 'library-sel :edge t :radius 9 :extent 'inline :bleed bleed
                                :face (romacs-ui-selected-face)))
     id help)))

(defun library-ui-home--type (type count)
  "The chip of TYPE, which COUNT items have."
  (let* ((icon (library-ui--icon type))
         (emoji (or (eq library-icons 'emoji) (stringp (library-type-get type :icon))))
         (name (library-type-get type :plural)))
    (library-ui-home--chip
     (concat (cond ((string-empty-p icon) "")
                   ;; An emoji is as tall as its line, and would touch the box.
                   (emoji (concat (propertize icon 'face '(:height 0.85)) " "))
                   (t (concat icon " ")))
             name " " (library-ui--muted (romacs-grouped count)))
     (cons 'type type) (format "Show the %s" (downcase name)))))

(defun library-ui-home--wrapped (chips room)
  "CHIPS on as many lines of ROOM columns as they take."
  (let ((lines nil) (line nil) (width 0))
    (dolist (chip chips)
      (when (and line (> (+ width 2 (string-width chip)) room))
        (push (nreverse line) lines)
        (setq line nil width 0))
      (push chip line)
      (cl-incf width (+ 2 (string-width chip))))
    (mapcar (lambda (line) (concat "  " (string-join line "  ")))
            (nreverse (cons (nreverse line) lines)))))

(defun library-ui-home--types (facts width)
  "The lines of the types in FACTS, one where WIDTH has room for them."
  (let* ((total (library-ui--muted (romacs-grouped (plist-get facts :total))))
         (all (concat (propertize "All" 'face '(bold romacs-ui-accent)) " " total))
         (chips (cons (library-ui-home--chip all '(type) "Show all items" t)
                      (cl-loop for (type . count) in (plist-get facts :types)
                               collect (library-ui-home--type type count))))
         (room (max 24 (- width 4))) (used (+ 2 (apply #'+ (mapcar #'string-width chips))))
         (gaps (1- (length chips))))
    (cond ((<= (+ used (* 2 gaps)) room) (list (concat "  " (string-join chips "  "))))
          ((and (>= width 80) (<= (+ used gaps) room)) (list (concat "  " (string-join chips " "))))
          (t (library-ui-home--wrapped chips room)))))

;;;; What was read last

(defun library-ui-home--card (item width bar)
  "ITEM as a card of `romacs-ui-cards', WIDTH columns wide.
BAR says that it has a line for how far it was read."
  (let ((icon (library-ui--icon (plist-get item :type) 'romacs-ui-accent))
        (title (plist-get item :title))
        (left (delq nil
                    (list (library-place-text item) (library-ui--ago (plist-get item :opened)))))
        (progress (library-progress item)))
    (list :lines `(,(concat icon (if (string-empty-p icon) "" " ") (propertize title 'face 'bold))
                   ,(library-ui--muted (if left (string-join left " · ") " "))
                   ,@(and bar (list (if progress (romacs-ui-progress progress (library-ui-drawn-width (max 8 (- width 4)))) ""))))
          :props (library-ui-home--props (cons 'card (plist-get item :id))
                                         (format "Open %s" title)))))

(defun library-ui-home--props (id help)
  "The text properties of the stop ID (`library-ui--stop')."
  (text-properties-at 0 (library-ui--stop "x" id help)))

(defun library-ui-home--cards (items width uneven)
  "ITEMS on cards, side by side where WIDTH has room.
Not in UNEVEN windows: a card's right edge is as far from the window's in
each, and in a wider one the cards would run into each other."
  (let ((card (cdr (romacs-ui-cards-layout (length items) width nil nil nil nil (and uneven 1))))
        (bar (seq-some #'library-progress items)))
    (library-ui--roomy
     (romacs-ui-cards (mapcar (lambda (item) (library-ui-home--card item card bar)) items)
                      :width width :max-columns (if uneven 1 3) :id 'continue))))

;;;; Columns

(defun library-ui-home--columns-for (count width)
  "How many columns COUNT short texts take in WIDTH."
  (max 1 (min 5 count (/ width 30))))

(defun library-ui-home--column-width (columns width)
  "What each of COLUMNS equal columns of WIDTH holds, 2 being the margin."
  (- (/ (- width 2) columns) romacs-grid-gap))

(defun library-ui-home--in-columns (cells columns width)
  "The lines of CELLS down COLUMNS equal columns of WIDTH, then across.
Each is (TEXT ID HELP), the stop ID."
  (let* ((room (library-ui-home--column-width columns width))
         (cells (mapcar (pcase-lambda (`(,text ,id ,help))
                          (let ((text (romacs-truncate text room)))
                            ;; The box is round the words: the last column has no room after its own.
                            (concat (library-ui-home--entry text id help)
                                    (make-string (- room (string-width text)) ?\s))))
                        cells))
         (blocks (seq-partition cells (max 1 (ceiling (length cells) columns))))
         ;; The margin is the first column's: the others are aligned to theirs.
         (blocks (cons (mapcar (lambda (line) (concat "  " line)) (car blocks)) (cdr blocks))))
    (car (romacs-grid-pages blocks nil width (list (length blocks))))))

(defun library-ui-home--entry (text id help)
  "TEXT, plain, as the stop ID."
  (library-ui--stop (propertize text 'library-ui-selected
                                (romacs-ui-box :id 'library-sel :face (romacs-ui-selected-face)
                                               :edge t :radius 6 :extent 'inline :bleed '(10 . 0)))
                    id help))

(defun library-ui-home--counted (names field room help)
  "NAMES, (NAME . COUNT), as cells of ROOM columns, each count after its name.
Each is the stop (FIELD . NAME), and HELP what `format' makes of NAME."
  (mapcar (pcase-lambda (`(,name . ,count))
            (let ((count (romacs-grouped count)))
              (list (concat (romacs-truncate name (max 8 (- room (length count) 2))) "  "
                            (library-ui--muted count))
                    (cons field name) (format help name))))
          names))

;;;; All of it

(defun library-ui-home--section (title note &rest lines)
  "LINES under TITLE, which NOTE follows, or \"\" when there are none."
  (if (null lines) ""
    (concat (romacs-ui-block (concat "  " (propertize title 'face 'library-ui-heading) "  "
                                     note "\n")
                             :id (list 'library-section title) :pad '(0 24 0 8))
            (mapconcat (lambda (line) (concat line "\n")) lines ""))))

(defun library-ui-home--more (count shown id help)
  "COUNT, as a section's note, and the stop ID to the ones past SHOWN of it."
  (concat (library-ui--muted (romacs-grouped count))
          (if (<= count shown) ""
            (concat "  " (library-ui-home--entry
                          (propertize (format "+%s more" (romacs-grouped (- count shown)))
                                      'face 'romacs-ui-accent)
                          id help)))))

(defun library-ui-home--listed (title note cells columns width)
  "CELLS in COLUMNS of WIDTH under TITLE and NOTE."
  (if (null cells) ""
    (apply #'library-ui-home--section title note (library-ui-home--in-columns cells columns width))))

(defun library-ui-home--manual-lines (manuals columns width)
  "The lines of MANUALS, (TITLE . ABOUT) each, in COLUMNS of WIDTH."
  (library-ui-home--listed
   "Romacs manuals" (library-ui--muted (number-to-string (length manuals)))
   (mapcar (pcase-lambda (`(,title . ,_)) (list title (cons 'manual title) (format "Read %s" title)))
           manuals)
   columns width))

(defconst library-ui-home--source-rows 4 "The most rows of sources Home shows.")

(defun library-ui-home--sources (facts columns width)
  "The first sources in FACTS in COLUMNS of WIDTH, none when called as the
types are."
  (let ((sources (plist-get facts :sources))
        (names (cl-loop for (type . _) in (plist-get facts :types)
                        nconc (list (library-type-get type :label)
                                    (library-type-get type :plural))))
        (shown (take (* columns library-ui-home--source-rows) (plist-get facts :sources))))
    (if (seq-every-p (pcase-lambda (`(,name . ,_)) (member-ignore-case name names)) sources) ""
      (library-ui-home--listed
       "Sources" (library-ui-home--more (length sources) (length shown) '(sources) "Search all sources")
       (library-ui-home--counted shown 'source (library-ui-home--column-width columns width)
                                 "Show what is in %s")
       columns width))))

(defun library-ui-home--empty ()
  "What the screen says of a Library with nothing in it, or nothing yet."
  (pcase-let ((`(,head . ,text)
               (if (library-refreshing-p)
                   '("Looking at your folders" . "Items appear here once your folders are read.")
                 (cons "Your library is empty"
                       (concat "Add a folder to " (propertize "library-sources" 'face 'bold)
                               " and press \\[library-ui-refresh] to scan,"
                               " or press \\[library-ui-add] to add an item.")))))
    (library-ui--roomy
     (romacs-ui-card (romacs-key-hint text 'library-ui-muted)
                     :head (romacs-ui-card-head head :icon 'library) :inset 2
                     :id 'library-empty))))

(defun library-ui-home--example (facts)
  "A search to type, of a type and a short tag that FACTS has."
  (let ((type (caar (plist-get facts :types)))
        (tag (seq-find (lambda (tag) (<= (string-width tag) library-ui--short-tag)) (mapcar #'car (plist-get facts :tags)))))
    (mapconcat #'library-ui-search-field
               (delq nil (list (and type (library-query-term "type" (symbol-name type)))
                               (and tag (library-query-term "tag" tag)) "…"))
               " ")))

(defun library-ui-home--top (facts width uneven)
  "The search line of Home, the types in FACTS and what was read last.
UNEVEN is `library-ui-home-text''s."
  (let ((items (plist-get facts :items)))
    (concat (library-ui-search-line width (library-ui-home--example facts) nil
                                    (and (library-refreshing-p) "looking at your folders…") uneven)
            (string-join (library-ui-home--types facts width) "\n") "\n"
            (if items
                (library-ui-home--section
                 "Continue" (library-ui--muted (number-to-string (length items)))
                 (string-trim-right (library-ui-home--cards items width uneven) "\n"))
              ""))))

(defconst library-ui-home--subject-rows 8
  "The most rows of subjects Home shows: the first few, the rest are searched.")

(defun library-ui-home--subjects (facts columns rows width)
  "As many tags of FACTS as ROWS lines of COLUMNS in WIDTH hold."
  (let* ((count (plist-get facts :tag-count))
         (shown (take (* columns rows) (plist-get facts :tags))))
    (library-ui-home--listed
     "Subjects" (library-ui-home--more count (length shown) '(tags) "Search all subjects")
     (library-ui-home--counted shown 'tag (library-ui-home--column-width columns width)
                               "Show what is tagged %s")
     columns width)))

(defun library-ui-home-text (facts width height &optional uneven)
  "Home, of FACTS, `library-ui-home-read''s, for a window WIDTH by HEIGHT.
UNEVEN says that wider ones show it as well (`library-ui-uneven-p')."
  (pcase-let* (((map :total :tags :manuals) facts)
               (columns (library-ui-home--columns-for (max (length tags) (length manuals)) width))
               (sources (library-ui-home--sources facts columns width))
               (top (if (= total 0) (concat "\n" (library-ui-home--empty))
                      (library-ui-home--top facts width uneven)))
               (grid (library-ui-home--manual-lines manuals columns width))
               ;; What the rest leaves, but some at least: the search line and
               ;; each of the four headings have about a line of room.
               (rows (- height 7 (cl-count ?\n (concat top grid sources))))
               (subjects (library-ui-home--subjects
                          facts columns (max 5 (min library-ui-home--subject-rows rows)) width)))
    (concat top subjects sources grid)))

;;;; Its stops

(defvar-local library-ui-home--grid nil
  "The stops there are, a list of lines of them, each (ID . POSITION).")
(defvar-local library-ui-home--column nil
  "The place in its line that motion up and down keeps to, and the stop it led
to: (PLACE . ID).")
(defvar-local library-ui-home--shown nil
  "The box around the stop of each window: ((WINDOW . OVERLAY)...).")

(defun library-ui-home-index ()
  "Note where the stops are, once Home is drawn: a card where it starts."
  (let ((at (point-min)) (seen (make-hash-table :test #'equal)) (lines nil) (last nil))
    (while (setq at (text-property-not-all at (point-max) 'library-ui-stop nil))
      (let ((id (get-text-property at 'library-ui-stop))
            (line (save-excursion (goto-char at) (pos-bol))))
        (unless (or (equal id '(search)) (gethash id seen))
          (puthash id t seen)
          (if (eql line last) (push (cons id at) (car lines)) (push (list (cons id at)) lines))
          (setq last line)))
      (setq at (next-single-property-change at 'library-ui-stop nil (point-max))))
    (setq library-ui-home--grid (nreverse (mapcar #'nreverse lines)))))

(defun library-ui-home-stop (&optional position)
  "What names the stop at POSITION, point by default, or nil."
  (let ((id (get-text-property (or position (point)) 'library-ui-stop)))
    (unless (equal id '(search)) id)))

(defun library-ui-home--cell (id)
  "Where the stop ID is among them: (LINE . PLACE), or nil."
  (cl-loop for line in library-ui-home--grid for n from 0
           thereis (and-let* ((place (cl-position id line :key #'car :test #'equal)))
                     (cons n place))))

(defun library-ui-home--at (line place)
  "The position of the stop at PLACE in LINE, or of the nearest there is."
  (let ((stops (nth (max 0 (min line (1- (length library-ui-home--grid)))) library-ui-home--grid)))
    (cdr (nth (max 0 (min place (1- (length stops)))) stops))))

(defun library-ui-home-settle ()
  "Move point to the stop it is at, or the next, or the last.
A click may leave it between two."
  (when library-ui-home--grid
    (let ((stops (apply #'append library-ui-home--grid)) (id (library-ui-home-stop)))
      (goto-char (cdr (or (assoc id stops)
                          (seq-find (lambda (stop) (>= (cdr stop) (point))) stops)
                          (car (last stops))))))))

(defun library-ui-home-move (lines places)
  "Move LINES down and PLACES to the right, no further than there are stops."
  (when-let* ((id (library-ui-home-stop)) (cell (library-ui-home--cell id)))
    (let ((place (if (and (= places 0) (equal id (cdr library-ui-home--column)))
                     (car library-ui-home--column)
                   (+ (cdr cell) places))))
      (goto-char (library-ui-home--at (+ (car cell) lines) place))
      (setq library-ui-home--column (and (= places 0) (cons place (library-ui-home-stop)))))))

(defun library-ui-home-step (n)
  "Move N stops on, from the last to the first."
  (let ((stops (apply #'append library-ui-home--grid)))
    (when-let* ((at (cl-position (library-ui-home-stop) stops :key #'car :test #'equal)))
      (goto-char (cdr (nth (mod (+ at n) (length stops)) stops))))))

(defun library-ui-home-goto (line)
  "Move to the first stop of LINE, or to the last there is when nil."
  (when library-ui-home--grid
    (goto-char (if line (library-ui-home--at line 0)
                 (cdar (last (car (last library-ui-home--grid))))))))

(defun library-ui-home-first-card ()
  "Move to the first card, or without one to the first stop."
  (library-ui-home-goto (or (cl-position-if (lambda (line) (eq (caaar line) 'card))
                                            library-ui-home--grid)
                            0)))

;;;; Where each window is

(defun library-ui-home-places ()
  "Where each window showing Home is: ((WINDOW ID CELL LINES)...).
ID is its stop's, at CELL, LINES from the window's first line, or nil for one
that shows Home from its start.  CELL is nil at the first of an empty Library's
manuals: point was put there, and goes elsewhere once there are items."
  (mapcar (lambda (window)
            (let* ((id (library-ui-home-stop (window-point window)))
                   (cell (library-ui-home--cell id)))
              (list window id
                    (unless (and (eq (car-safe id) 'manual) (equal cell '(0 . 0))) cell)
                    (unless (= (window-start window) (point-min))
                      (count-lines (window-start window)
                                   (save-excursion (goto-char (window-point window)) (pos-bol)))))))
          (get-buffer-window-list nil nil t)))

(defun library-ui-home-go-back (places)
  "Put the windows of PLACES, `library-ui-home-places'', back.
A stop that is no more is taken for the one where it was."
  (pcase-dolist (`(,window ,id ,cell ,lines) places)
    (when (and (window-live-p window) (eq (window-buffer window) (current-buffer))
               library-ui-home--grid cell)
      (pcase-let* ((`(,line . ,place) (or (library-ui-home--cell id) cell))
                   (at (library-ui-home--at line place)))
        (set-window-start window
                          (if lines (save-excursion (goto-char at) (forward-line (- lines)) (point))
                            (point-min))
                          t)
        (set-window-point window at)
        (when (eq window (selected-window)) (goto-char at))))))

(defun library-ui-home-select (id)
  "Select the card of the item ID in each window, if Home has one."
  (let ((stop (cons 'card id)))
    (when-let* ((cell (library-ui-home--cell stop)))
      (library-ui-home-go-back (mapcar (lambda (window) (list window stop cell nil)) (get-buffer-window-list nil nil t))))))

(defun library-ui-home--box (at)
  "The span of the stop AT and its boxes when selected: (BEG END BOXES)."
  (let ((box (get-text-property at 'library-ui-selected))
        (id (get-text-property at 'library-ui-stop)))
    (if box (list at (next-single-property-change at 'library-ui-stop nil (point-max))
                  box)
      ;; A card's lines are the other cards' too: their boxes are drawn anew.
      (let ((boxes (library-ui--boxes at)))
        (list (or (previous-single-property-change (1+ at) 'romacs-block) (point-min))
              (next-single-property-change at 'romacs-block nil (point-max))
              (romacs-ui-cards-highlight boxes (cdr (library-ui-home--cell id))))))))

(defun library-ui-home--show (window at overlay)
  "Show in WINDOW alone that the stop AT is selected, with OVERLAY or a new one."
  (pcase-let ((`(,beg ,end ,look) (library-ui-home--box at))
              (overlay (or overlay (make-overlay at at))))
    (move-overlay overlay beg end)
    (overlay-put overlay 'romacs-block look)
    (overlay-put overlay 'window window)
    overlay))

(defun library-ui-home-highlight ()
  "Show in each window on Home the stop it is at, and nothing in any other,
nor in one a search is typed over."
  (let ((before library-ui-home--shown))
    (setq library-ui-home--shown
          (cl-loop for window in (and library-ui-home--grid (get-buffer-window-list nil nil t))
                   for at = (if (eq window (selected-window)) (point) (window-point window))
                   when (and (library-ui-home-stop at) (not (eq window (car library-ui-search-reading))))
                   collect (cons window (library-ui-home--show window at (alist-get window before)))))
    (pcase-dolist (`(,window . ,overlay) before)
      (unless (assq window library-ui-home--shown) (delete-overlay overlay)))))

(defun library-ui-home-leave ()
  "Forget the stops: Home is not shown."
  (setq library-ui-home--grid nil)
  (library-ui-home-highlight))

(provide 'library-ui-home)
;;; library-ui-home.el ends here
