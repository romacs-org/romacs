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
             name " " (library-ui--muted (library-ui--count count)))
     (cons 'type type) (format "Show the %s" (downcase name)))))

(defun library-ui-home--aired (line)
  "LINE, of chips, with air under it: each box drawn at the line's top."
  (let ((bleed '(0 . (-4 . -12))) (at 0) (line (copy-sequence line)))
    (while (< at (length line))
      (let ((end (next-single-property-change at 'library-ui-stop line (length line))))
        (dolist (name '(romacs-block library-ui-selected))
          (when-let* ((box (get-text-property at name line)))
            (put-text-property at end name
                               (cons (car box) (plist-put (copy-sequence (cdr box)) :bleed bleed))
                               line)))
        (setq at end)))
    (concat line (propertize " " 'display '(space :width (1) :height 1.4 :ascent 58)))))

(defun library-ui-home--wrapped (chips room)
  "CHIPS on as many lines of ROOM columns as they take."
  (let ((lines nil) (line nil) (width 0))
    (dolist (chip chips)
      (when (and line (> (+ width 2 (string-width chip)) room))
        (push (nreverse line) lines)
        (setq line nil width 0))
      (push chip line)
      (cl-incf width (+ 2 (string-width chip))))
    (setq lines (mapcar (lambda (line) (concat "  " (string-join line "  ")))
                        (nreverse (cons (nreverse line) lines))))
    (if (display-graphic-p)
        (nconc (mapcar #'library-ui-home--aired (butlast lines)) (last lines))
      lines)))

(defun library-ui-home--types (facts width)
  "The lines of the types in FACTS, one where WIDTH has room for them."
  (let* ((total (library-ui--muted (library-ui--count (plist-get facts :total))))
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

(defun library-ui-home--card (item width)
  "ITEM as a card of `romacs-ui-cards', WIDTH columns wide."
  (let ((icon (library-ui--icon (plist-get item :type) 'romacs-ui-accent))
        (title (plist-get item :title))
        (left (delq nil
                    (list (library-place-text item) (library-ui--ago (plist-get item :opened)))))
        (progress (library-progress item)))
    (list :lines (list (concat icon (if (string-empty-p icon) "" " ")
                               (propertize title 'face 'bold))
                       (library-ui--muted (if left (string-join left " · ") " "))
                       (if progress (romacs-ui-progress progress (max 8 (- width 4))) ""))
          :props (library-ui-home--props (cons 'card (plist-get item :id))
                                         (format "Open %s" title)))))

(defun library-ui-home--props (id help)
  "The text properties of the stop ID (`library-ui--stop')."
  (text-properties-at 0 (library-ui--stop "x" id help)))

(defun library-ui-home--cards (items width)
  "ITEMS on cards, side by side where WIDTH has room."
  (let ((layout (romacs-ui-cards-layout (length items) width)))
    (romacs-ui-cards (mapcar (lambda (item) (library-ui-home--card item (cdr layout))) items)
                     :width width :id 'continue)))

;;;; Columns

(defun library-ui-home--columns-for (count width)
  "How many columns COUNT short texts take in WIDTH."
  (max 1 (min 4 count (/ width 23))))

(defun library-ui-home--column-width (columns width)
  "What each of COLUMNS equal columns of WIDTH holds, 2 being the margin."
  (- (/ (- width 2) columns) romacs-grid-gap))

(defun library-ui-home--in-columns (cells columns width)
  "The lines of CELLS, texts, down COLUMNS equal columns of WIDTH, then across."
  (let* ((cell (library-ui-home--column-width columns width))
         (cells (mapcar (lambda (text)
                          (let ((text (romacs-truncate text cell)))
                            (concat text (make-string (- cell (string-width text)) ?\s))))
                        cells))
         (blocks (seq-partition cells (max 1 (ceiling (length cells) columns))))
         ;; The margin is the first column's: the others are aligned to theirs.
         (blocks (cons (mapcar (lambda (line) (concat "  " line)) (car blocks)) (cdr blocks))))
    (car (romacs-grid-pages blocks nil width (list (length blocks))))))

(defun library-ui-home--entry (text id help)
  "TEXT, plain, as the stop ID."
  (library-ui--stop (propertize text 'library-ui-selected
                                (romacs-ui-box :id 'library-sel :face (romacs-ui-selected-face)
                                               :edge t :radius 8 :extent 'inline :bleed '(5 . -1)))
                    id help))

(defun library-ui-home--tag-cells (tags room)
  "TAGS, (NAME . COUNT), as cells of ROOM columns, each count after its name."
  (mapcar (pcase-lambda (`(,tag . ,count))
            (let ((count (library-ui--count count)))
              (library-ui-home--entry
               (concat (romacs-truncate tag (max 8 (- room (length count) 2))) "  "
                       (library-ui--muted count))
               (cons 'tag tag) (format "Show what is tagged %s" tag))))
          tags))

;;;; All of it

(defun library-ui-home--section (title note &rest lines)
  "LINES under TITLE, which NOTE follows, or \"\" when there are none."
  (if (null lines) ""
    (concat "\n  " (propertize title 'face 'library-ui-heading) "  " (library-ui--muted note) "\n\n"
            (mapconcat (lambda (line) (concat line "\n")) lines ""))))

(defun library-ui-home--manual-lines (manuals columns width)
  "The lines of MANUALS, (TITLE . ABOUT) each, in COLUMNS of WIDTH."
  (apply #'library-ui-home--section "Romacs manuals" (number-to-string (length manuals))
         (library-ui-home--in-columns
          (mapcar (pcase-lambda (`(,title . ,_))
                    (library-ui-home--entry title (cons 'manual title) (format "Read %s" title)))
                  manuals)
          columns width)))

(defun library-ui-home--sources (facts width)
  "A line of the sources in FACTS, nil when they are called as the types are."
  (let ((names (cl-loop for (type . _) in (plist-get facts :types)
                        nconc (list (library-type-get type :label)
                                    (library-type-get type :plural)))))
    (unless (seq-every-p (pcase-lambda (`(,name . ,_)) (member-ignore-case name names))
                         (plist-get facts :sources))
      (romacs-truncate
       (concat "  " (library-ui--muted "Sources: ")
               (mapconcat (pcase-lambda (`(,name . ,count))
                            (library-ui-home--entry
                             (library-ui--muted (concat name " " (library-ui--count count)))
                             (cons 'source name) (format "Show what is in %s" name)))
                          (plist-get facts :sources) (library-ui--muted " · ")))
       (- width 2)))))

(defun library-ui-home--empty ()
  "What the screen says of a Library with nothing in it, or nothing yet."
  (pcase-let ((`(,head . ,text)
               (if (library-refreshing-p)
                   '("Looking at your folders" . "Items appear here once your folders are read.")
                 (cons "Your library is empty"
                       (concat "Add a folder to " (propertize "library-sources" 'face 'bold)
                               " and press \\[library-ui-refresh] to scan,"
                               " or press \\[library-ui-add] to add an item.")))))
    (romacs-ui-card (romacs-key-hint (concat "\n" text "\n") 'library-ui-muted)
                    :head (romacs-ui-card-head head :icon 'library) :inset 2
                    :id 'library-empty)))

(defun library-ui-home--example (facts)
  "A search to type, of a type and a short tag that FACTS has."
  (let ((type (caar (plist-get facts :types)))
        (tag (seq-find (lambda (tag) (<= (string-width tag) library-ui--short-tag)) (mapcar #'car (plist-get facts :tags)))))
    (string-join (delq nil (list (and type (library-query-term "type" (symbol-name type)))
                                 (and tag (library-query-term "tag" tag)) "…"))
                 " ")))

(defun library-ui-home--top (facts width)
  "The search line of Home, the types in FACTS and what was read last."
  (let ((items (plist-get facts :items)))
    (concat (library-ui-search-line width (library-ui--muted (library-ui-home--example facts)))
            (string-join (library-ui-home--types facts width) "\n") "\n"
            (if items
                (library-ui-home--section
                 "Continue" (number-to-string (length items))
                 (string-trim-right (library-ui-home--cards items width) "\n"))
              ""))))

(defun library-ui-home--subjects (facts columns rows width)
  "As many tags of FACTS as ROWS lines of COLUMNS in WIDTH hold."
  (let* ((count (plist-get facts :tag-count))
         (shown (take (* columns rows) (plist-get facts :tags))) (more (- count (length shown))))
    (if (null shown) ""
      (apply #'library-ui-home--section "Subjects"
             (concat (library-ui--count count)
                     (if (> more 0) (format "  +%s more" (library-ui--count more)) ""))
             (library-ui-home--in-columns
              (library-ui-home--tag-cells shown (library-ui-home--column-width columns width))
              columns width)))))

(defun library-ui-home-text (facts width height)
  "Home, of FACTS, `library-ui-home-read''s, for a window WIDTH by HEIGHT."
  (pcase-let* (((map :total :tags :manuals) facts)
               (columns (library-ui-home--columns-for (max (length tags) (length manuals)) width))
               (sources (library-ui-home--sources facts width))
               (top (if (= total 0) (concat "\n" (library-ui-home--empty))
                      (library-ui-home--top facts width)))
               (grid (library-ui-home--manual-lines manuals columns width))
               (sources (if sources (concat "\n" sources "\n") ""))
               ;; A line kept empty for what the manual selected is about.
               (about (concat "\n  " (propertize " " 'library-ui-about t) "\n"))
               ;; What the rest and a heading leave, six lines at least.
               (rows (- height 3 (cl-count ?\n (concat top grid about sources))))
               (subjects (library-ui-home--subjects facts columns (max 6 rows) width)))
    (concat top subjects grid
            (if (<= (cl-count ?\n (concat top subjects grid about sources)) height) about "")
            sources)))

;;;; Its stops

(defvar-local library-ui-home--grid nil
  "The stops there are, a list of lines of them, each (ID . POSITION).")
(defvar-local library-ui-home--column nil
  "The place in its line that motion up and down keeps to, and the stop it led
to: (PLACE . ID).")
(defvar-local library-ui-home--shown nil
  "What each window shows of its stop: ((WINDOW BOX ABOUT)...), overlays.")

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

(defun library-ui-home--box (at)
  "The span of the stop AT and its box when selected: (BEG END BOX)."
  (let ((box (get-text-property at 'library-ui-selected))
        (id (get-text-property at 'library-ui-stop)))
    (if box (list at (next-single-property-change at 'library-ui-stop nil (point-max)) box)
      ;; A card's lines are the other cards' too: their boxes are drawn anew.
      (let ((boxes (get-text-property at 'romacs-block)))
        (list (or (previous-single-property-change (1+ at) 'romacs-block) (point-min))
              (next-single-property-change at 'romacs-block nil (point-max))
              (romacs-ui-cards-highlight boxes (cdr (library-ui-home--cell id))))))))

(defun library-ui-home--about (id window)
  "What the manual that the stop ID names is about, to show in WINDOW on the
line kept for it: (POSITION . TEXT), or nil for another stop or no line."
  (when-let* (((eq (car-safe id) 'manual))
              (about (cdr (assoc (cdr id) library-ui-home--manuals)))
              (at (text-property-any (point-min) (point-max) 'library-ui-about t)))
    (cons at (library-ui--muted (romacs-truncate (format "%s: %s" (cdr id) about)
                                                 (- (window-body-width window) 6))))))

(defun library-ui-home--show (window at overlays)
  "Show in WINDOW alone that the stop AT is selected, with OVERLAYS, (BOX
ABOUT), those it has or nil; return them."
  (pcase-let* ((`(,beg ,end ,look) (library-ui-home--box at))
               (`(,box ,about) (or overlays (list (make-overlay at at) (make-overlay at at))))
               (`(,place . ,text) (or (library-ui-home--about (library-ui-home-stop at) window)
                                      (list at))))
    (move-overlay box beg end)
    (overlay-put box 'romacs-block look)
    (move-overlay about place place)
    (overlay-put about 'after-string text)
    (dolist (overlay (list box about)) (overlay-put overlay 'window window))
    (list box about)))

(defun library-ui-home-highlight ()
  "Show in each window on Home the stop it is at; none once it is not drawn."
  (let ((windows (and library-ui-home--grid (get-buffer-window-list nil nil t))))
    (pcase-dolist (`(,window . ,overlays) library-ui-home--shown)
      (unless (memq window windows) (mapc #'delete-overlay overlays)))
    (setq library-ui-home--shown
          (cl-loop for window in windows
                   for at = (if (eq window (selected-window)) (point) (window-point window))
                   when (library-ui-home-stop at)
                   collect (cons window (library-ui-home--show
                                         window at (alist-get window library-ui-home--shown)))))))

(defun library-ui-home-leave ()
  "Forget the stops: Home is not shown."
  (setq library-ui-home--grid nil)
  (library-ui-home-highlight))

(provide 'library-ui-home)
;;; library-ui-home.el ends here
