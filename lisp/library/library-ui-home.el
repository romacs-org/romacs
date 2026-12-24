;;; library-ui-home.el --- Home view and 2D grid for the Library  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Home screen and shared display helpers for `library-ui':
;; - Type chips, Continue cards (`romacs-ui-cards'), Subjects grid
;;   (`romacs-grid-pages'), Romacs's own manuals (`library-manuals-romacs'),
;;   quiet distinct sources line, and neutral empty-library card.
;; - 2D keyboard navigation across every Home stop with visible selection.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'library)
(require 'library-manuals)
(require 'romacs-grid)
(require 'romacs-icons-roles)
(require 'romacs-key-hint)
(require 'romacs-list)
(require 'romacs-truncate)
(require 'romacs-ui)
(require 'romacs-ui-card)

(defvar-keymap library-ui-home-mouse-map
  :doc "Shared click keymap for interactive Library elements, populated by `library-ui'.")

;;;; Customization, faces & shared constants

(defgroup library-ui nil
  "The Romacs Library screen."
  :group 'library
  :prefix "library-ui-")

(defcustom library-icons 'icons
  "How item type icons render: `icons' (`romacs-icon' roles) or `emoji'."
  :type '(choice (const :tag "Romacs icons" icons)
                 (const :tag "Emoji" emoji))
  :group 'library-ui)

(defcustom library-ui-continue-limit 3
  "Maximum recently opened items shown in Continue on Home."
  :type 'natnum
  :group 'library-ui)

(defcustom library-ui-filter-limit 1000
  "Maximum rows shown for a filtered query."
  :type 'natnum
  :group 'library-ui)

(defface library-ui-heading
  '((t :inherit romacs-ui-section-heading))
  "Face for Library section headings."
  :group 'library-ui)

(defface library-ui-muted
  '((t :inherit romacs-ui-muted))
  "Face for counts, years, places, and subtle labels."
  :group 'library-ui)

(defface library-ui-match
  '((t :inherit (bold romacs-ui-accent)))
  "Face for query word matches inside result titles."
  :group 'library-ui)

(defconst library-ui--emojis
  '((book . "📖") (library-book . "📖")
    (paper . "📄") (library-paper . "📄")
    (film . "🎬") (library-film . "🎬")
    (series . "📺") (library-series . "📺")
    (course . "🎓") (library-course . "🎓")
    (audiobook . "🎧") (library-audiobook . "🎧")
    (music . "🎵") (library-music . "🎵")
    (manual . "📘") (library-manual . "📘")
    (web . "🌐") (library-web . "🌐")
    (video . "▶") (library-video . "▶")
    (library . "📚") (tag . "🏷") (search . "🔍")
    (scratch . "📝") (study . "🗂"))
  "Emoji counterparts for Library item types and filter categories.")

;;;; Buffer-local Home state

(defvar-local library-ui-home--grid nil
  "2D vector of Home rows, each a vector of stop plists.")
(defvar-local library-ui-home--pos nil
  "Active Home `(ROW . COL)' stop, or nil.")
(defvar-local library-ui-home--col 0
  "Preferred column preserved across Home vertical motion.")
(defvar-local library-ui-home--sel-ov nil
  "Selection overlay on the active Home stop.")

;;;; Shared formatting helpers

(defun library-ui--body-width ()
  "Body width in columns of the narrowest window showing `*Library*'."
  (let* ((wins (romacs-list-windows (current-buffer)))
         (raw (if wins (apply #'min (mapcar #'window-body-width wins)) (frame-width)))
         (amt (bound-and-true-p text-scale-mode-amount))
         (scale (if (and (bound-and-true-p text-scale-mode) (numberp amt) (/= amt 0))
                    (expt (or (bound-and-true-p text-scale-mode-step) 1.2) amt)
                  1.0)))
    (max 16 (floor (/ raw scale)))))

(defun library-ui--count (n)
  "Format integer N with thousands commas."
  (replace-regexp-in-string "\\B\\(?:[0-9]\\{3\\}\\)+\\'" ",\\&"
                            (number-to-string (or n 0))))

(defun library-ui--count-label (count &optional capped)
  "Format known result COUNT for the search line, or nil.
When CAPPED is non-nil and COUNT exceeds `library-ui-filter-limit',
show the capped `N+ results' label."
  (when (integerp count)
    (propertize (if (and capped (> count library-ui-filter-limit))
                    (format "%s+ results" (library-ui--count library-ui-filter-limit))
                  (format "%s %s" (library-ui--count count) (if (= count 1) "result" "results")))
                'face 'library-ui-muted)))

(defun library-ui--unfinished-span-p (raw)
  "Non-nil when unknown token RAW is an unfinished filter still being typed."
  (or (string-match-p "\\`-?\\(?:type\\|tag\\|year\\|is\\|in\\):\\'" raw)
      (string-match-p "\\`-?year:[0-9]*\\(?:\\.\\.[0-9]*\\)?\\'" raw)
      (and (string-match-p "\\`-?\\(?:type\\|tag\\|is\\|in\\):" raw)
           (caddr (library-query-complete raw (length raw)))
           t)))

(defun library-ui--unknown-label (query parsed &optional prompting)
  "Return a compact warning label for truly unknown spans in QUERY/PARSED, or nil.
When PROMPTING is non-nil, unfinished tokens still being typed are excluded."
  (when-let* ((unk (cl-loop for sp in (plist-get parsed :unknown)
                            when (and (consp sp) (<= 0 (car sp) (cdr sp) (length query)))
                            for raw = (substring query (car sp) (cdr sp))
                            unless (and prompting (library-ui--unfinished-span-p raw))
                            collect raw)))
    (propertize (format "Unknown: %s" (string-join unk ", ")) 'face 'romacs-ui-warning)))

(defun library-ui--search-right (query parsed count &optional capped prompting)
  "Build right-aligned status text for the Results search bar."
  (let ((unk (library-ui--unknown-label query parsed prompting))
        (cnt (library-ui--count-label count capped)))
    (cond ((and unk cnt) (concat unk (propertize " · " 'face 'library-ui-muted) cnt))
          (unk)
          (cnt))))

(defun library-ui--ago (ts)
  "Short relative age for Unix timestamp TS, or nil."
  (when (numberp ts)
    (let ((dt (max 0 (- (float-time) ts))))
      (cond ((< dt 120) "just now")
            ((< dt 3600) (format "%dm ago" (floor dt 60)))
            ((< dt 86400) (format "%dh ago" (floor dt 3600)))
            ((< dt 172800) "yesterday")
            ((< dt 604800) (format-time-string "%A" (seconds-to-time ts)))
            (t (format "%dd ago" (floor dt 86400)))))))

(defun library-ui--icon (spec &optional face)
  "Render SPEC (string, item type, or `romacs-icon' role) in FACE."
  (let* ((sym (unless (stringp spec) spec))
         (resolved (and sym (library-type-get sym :icon))))
    (cond
     ((null spec) "")
     ((stringp spec) spec)
     ((stringp resolved) resolved)
     ((eq library-icons 'emoji)
      (or (alist-get sym library-ui--emojis)
          (alist-get resolved library-ui--emojis)
          (romacs-icon sym face)
          ""))
     (t
      (or (romacs-icon sym face)
          (and (symbolp resolved)
               (not (eq resolved sym))
               (romacs-icon resolved face))
          "")))))

(defun library-ui--progress-bar (progress width)
  "Draw a `━' progress bar WIDTH columns wide for PROGRESS in 0.0..1.0."
  (let* ((w (max 4 width))
         (filled (max 1 (min w (round (* progress w)))))
         (rest (- w filled)))
    (concat (propertize (make-string filled ?━) 'face 'romacs-ui-accent)
            (if (> rest 0)
                (propertize (make-string rest ?━) 'face 'romacs-ui-rule)
              ""))))

(defun library-ui--field-query (field name)
  "Format FIELD:NAME query string, quoting NAME when needed."
  (if (string-match-p "[[:space:]\"]" name)
      (format "%s:%S" field name)
    (format "%s:%s" field name)))

(defun library-ui--stop (text kind &rest props)
  "Mark TEXT as an interactive stop of KIND with PROPS."
  (propertize text
              'library-ui-stop (cons :kind (cons kind props))
              'keymap library-ui-home-mouse-map
              'mouse-face 'highlight
              'pointer 'hand
              'help-echo (plist-get props :help)))

(defun library-ui--format-query (query parsed &optional prompting)
  "Format QUERY using PARSED terms and `:unknown' spans for the search line.
When PROMPTING is non-nil, unfinished filter tokens render neutrally."
  (if (string-empty-p (string-trim (or query "")))
      (propertize "type:book tag:anatomy …" 'face 'library-ui-muted)
    (let ((len (length query))
          (items nil))
      (dolist (term (plist-get parsed :terms))
        (when-let* ((b (plist-get term :beg))
                    (e (plist-get term :end))
                    ((<= 0 b e len)))
          (let* ((raw (substring query b e))
                 (fld (plist-get term :field))
                 (look (if (plist-get term :not)
                           'warning
                         (pcase fld
                           ("type" 'accent)
                           ("tag" 'info)
                           ("is" 'success)
                           (_ 'muted)))))
            (push (cons b (if fld (romacs-ui-tag raw :look look) raw)) items))))
      (dolist (sp (plist-get parsed :unknown))
        (when (and (consp sp) (<= 0 (car sp) (cdr sp) len))
          (let* ((raw (substring query (car sp) (cdr sp)))
                 (unfinished (and prompting (library-ui--unfinished-span-p raw)))
                 (chip (if unfinished
                           (romacs-ui-tag raw :look 'muted)
                         (romacs-ui-tag (concat raw " ?") :look 'warning))))
            (push (cons (car sp) chip) items))))
      (if items
          (mapconcat #'cdr (sort items (lambda (a b) (< (car a) (car b)))) " ")
        query))))

(defun library-ui--search-line (query parsed width &optional right-text prompting)
  "Build the rounded search bar line for QUERY and PARSED within WIDTH.
RIGHT-TEXT, when non-nil, sits right-aligned at the bar's right end.
PROMPTING is forwarded to `library-ui--format-query'."
  (let* ((icon (let ((s (romacs-icon 'search 'romacs-ui-accent)))
                 (if (and s (not (string-empty-p s))) s "/")))
         (right (and (>= width 44) right-text))
         (left-part (concat "   " icon "  " (library-ui--format-query query parsed prompting)))
         (rw (if right (string-width right) 0))
         (room (max 10 (- width 6 (if (> rw 0) (+ rw 3) 0))))
         (fit (romacs-truncate left-part room))
         (gap (if (and right (> (- width 4 (string-width fit) rw) 2))
                  (concat (propertize " " 'display `(space :align-to ,(- width 4 rw)))
                          right)
                "")))
    (romacs-ui-block
     (library-ui--stop (concat fit gap) 'filter :help "Filter library")
     :id 'library-search :face 'romacs-ui-surface :edge t :radius 12
     :left 2 :inset-right 2 :bleed '(0 . 7))))

;;;; Home components

(defun library-ui-home--wrap-chips (chips limit)
  "Wrap CHIPS across lines inside LIMIT columns for narrow windows."
  (let ((lines nil)
        (cur nil)
        (w 2))
    (dolist (chip chips)
      (let ((cw (string-width chip)))
        (when (and cur (> (+ w 2 cw) limit))
          (push (concat "  " (string-join (nreverse cur) "  ")) lines)
          (setq cur nil
                w 2))
        (setq w (+ w (if cur 2 0) cw))
        (push chip cur)))
    (when cur
      (push (concat "  " (string-join (nreverse cur) "  ")) lines))
    (nreverse lines)))

(defun library-ui-home--chip-lines (counts total width)
  "Build type chip lines for COUNTS and TOTAL within WIDTH."
  (let* ((all-lbl (propertize (format "All %s" (library-ui--count total)) 'face 'bold))
         (all (library-ui--stop (romacs-ui-tag all-lbl :look 'accent)
                                'chip :query "" :active t :help "Show all items"))
         (rest (cl-loop for (type . cnt) in counts
                        when (> cnt 0)
                        for label = (string-trim
                                     (format "%s %s %s"
                                             (library-ui--icon type)
                                             (library-type-get type :plural)
                                             (library-ui--count cnt)))
                        for q = (format "type:%s" type)
                        collect (library-ui--stop (romacs-ui-tag label) 'chip
                                                  :query q :help (format "Filter by %s" q))))
         (chips (cons all rest))
         (limit (max 24 (- width 4)))
         (sum-w (apply #'+ (mapcar #'string-width chips)))
         (n (length chips)))
    (cond
     ((< width 80) (library-ui-home--wrap-chips chips limit))
     ((<= (+ 2 sum-w (* 2 (max 0 (1- n)))) limit)
      (list (concat "  " (string-join chips "  "))))
     ((<= (+ 2 sum-w (max 0 (1- n))) limit)
      (list (concat "  " (string-join chips " "))))
     (t
      (list (concat "  " (string-trim-right
                          (romacs-ui-fit-chips (mapcar (lambda (c) (concat c " ")) chips)
                                               (- limit 2)))))))))

(defun library-ui-home--continue-card (item card-width idx cols)
  "Build a `romacs-ui-cards' card plist for Continue ITEM at IDX (COLS per row)."
  (let* ((type (plist-get item :type))
         (icon (library-ui--icon type 'romacs-ui-accent))
         (title (or (plist-get item :title) (plist-get item :path) ""))
         (head (if (string-empty-p icon)
                   (propertize title 'face 'bold)
                 (concat icon " " (propertize title 'face 'bold))))
         (where (string-join (delq nil (list (library-place-text item)
                                             (library-ui--ago (plist-get item :opened))))
                             " · "))
         (prog (library-progress item))
         (bar (and (numberp prog)
                   (library-ui--progress-bar prog (max 8 (- card-width 4))))))
    (list :cover (plist-get item :cover)
          :lines (delq nil (list head
                                 (if (string-empty-p where)
                                     " "
                                   (propertize where 'face 'library-ui-muted))
                                 bar))
          :props (list 'library-ui-stop
                       (list :kind 'card :idx idx :card-row (/ idx cols)
                             :card-col (mod idx cols) :item item)
                       'keymap library-ui-home-mouse-map
                       'mouse-face 'highlight
                       'pointer 'hand
                       'help-echo (format "Resume %s" title)))))

(defun library-ui-home--grid-lines (cells width cols &optional gap)
  "Lay CELLS into COLS balanced columns inside WIDTH via `romacs-grid-pages'."
  (when cells
    (let* ((romacs-grid-gap (or gap 5))
           (usable (max 20 (- width 4)))
           (cols (max 1 (min cols (length cells))))
           (cell-w (/ (- usable (* (1- cols) romacs-grid-gap)) cols))
           (rows (max 1 (ceiling (length cells) cols)))
           (chunks (romacs-grid-chunks cells rows nil (lambda (_ _) cell-w)))
           (blocks (cl-loop for chunk in chunks for c from 0
                            collect (mapcar (lambda (item)
                                              (let ((cell (funcall (car item) (cdr item) cell-w)))
                                                (if (= c 0) (concat "  " cell) cell)))
                                            chunk))))
      (car (romacs-grid-pages blocks nil (+ usable 2) (list (length blocks)))))))

(defun library-ui-home--subject-cell (pair cell-w)
  "Format subject PAIR `(NAME . COUNT)' inside CELL-W columns."
  (let* ((name (car pair))
         (cnt-s (library-ui--count (cdr pair)))
         (max-name (max 6 (- cell-w (length cnt-s) 2)))
         (fit (romacs-grid-cut name max-name))
         (q (library-ui--field-query "tag" name))
         (text (concat (propertize fit 'face 'default)
                       "  "
                       (propertize cnt-s 'face 'library-ui-muted))))
    (library-ui--stop text 'subject :query q :help (format "Filter by %s" q))))

(defun library-ui-home--grid-gap (width)
  "Column gap for Home grids inside WIDTH."
  (if (< width 72) 3 5))

(defun library-ui-home--auto-cols (count width)
  "Number of Home grid columns for COUNT items inside WIDTH."
  (let ((gap (library-ui-home--grid-gap width))
        (usable (max 20 (- width 4))))
    (max 1 (min 4 count (/ (+ usable gap) (+ 19 gap))))))

(defun library-ui-home--subject-lines (tags width max-rows)
  "Return `(LINES . REMAINING)' for TAGS laid out inside WIDTH and MAX-ROWS."
  (when tags
    (let* ((cols (library-ui-home--auto-cols (length tags) width))
           (shown (seq-take tags (max cols (* cols (max 1 max-rows)))))
           (items (mapcar (lambda (pair) (cons #'library-ui-home--subject-cell pair)) shown)))
      (cons (library-ui-home--grid-lines items width cols (library-ui-home--grid-gap width))
            (max 0 (- (length tags) (length shown)))))))

(defun library-ui-home--manual-cell (pair cell-w)
  "Format Romacs manual PAIR `(TITLE . SECTION)' inside CELL-W columns."
  (library-ui--stop (propertize (romacs-grid-cut (car pair) (max 8 cell-w)) 'face 'library-ui-muted)
                    'manual :section (cdr pair)
                    :help (format "Read Romacs manual: %s" (car pair))))

(defun library-ui-home--romacs-lines (entries width)
  "Lay Romacs manual ENTRIES into quiet columns inside WIDTH."
  (when entries
    (let ((cols (library-ui-home--auto-cols (length entries) width))
          (items (mapcar (lambda (pair) (cons #'library-ui-home--manual-cell pair)) entries)))
      (library-ui-home--grid-lines items width cols (library-ui-home--grid-gap width)))))

(defun library-ui-home--sources-line (sources type-counts width)
  "Return one quiet sources line if SOURCES tell more than TYPE-COUNTS."
  (let ((names (cl-loop for (ty . _) in type-counts
                        nconc (list (downcase (library-type-get ty :label))
                                    (downcase (library-type-get ty :plural))))))
    (when (cl-some (lambda (pair) (not (member (downcase (car pair)) names))) sources)
      (let* ((parts (cl-loop for (name . cnt) in sources
                             for q = (library-ui--field-query "in" name)
                             for lbl = (format "%s %s" name (library-ui--count cnt))
                             collect (library-ui--stop
                                      (propertize lbl 'face 'library-ui-muted)
                                      'source :query q :help (format "Browse %s" name))))
             (sep (propertize " · " 'face 'library-ui-muted))
             (line (concat "  " (propertize "Sources: " 'face 'library-ui-muted)
                           (string-join parts sep))))
        (romacs-truncate line (- width 2))))))

(defun library-ui-home--empty-card ()
  "Build the neutral one-sentence empty-library guidance card."
  (let ((hint (romacs-key-hint
               (concat "Add a folder to "
                       (propertize "library-sources" 'face 'bold)
                       " and press \\[library-ui-refresh] to scan, "
                       "or press \\[library-ui-add] to add an item.")
               'library-ui-muted)))
    (romacs-ui-card hint :inset 2 :id 'library-empty)))

;;;; 2D stop grid, selection & navigation

(defun library-ui-home--index-flush (cur rows)
  "Finalize Home row CUR as a vector with `:row'/`:col' and push to ROWS."
  (if (null cur)
      rows
    (let ((vec (vconcat (nreverse cur)))
          (r (length rows)))
      (dotimes (c (length vec))
        (let ((st (aref vec c)))
          (plist-put st :row r)
          (plist-put st :col c)
          (unless (eq (plist-get st :kind) 'card)
            (put-text-property (plist-get st :beg) (plist-get st :end)
                               'library-ui-stop st))))
      (cons vec rows))))

(defun library-ui-home--index ()
  "Index Home `library-ui-stop' spans into a 2D vector and stamp `:row'/`:col'."
  (let ((rows nil)
        (cur-key nil)
        (cur nil)
        (cards (make-hash-table :test #'eql))
        (at (point-min))
        (inhibit-read-only t))
    (with-silent-modifications
      (while (setq at (text-property-not-all at (point-max) 'library-ui-stop nil))
        (let* ((next (next-single-property-change at 'library-ui-stop nil (point-max)))
               (prop (get-text-property at 'library-ui-stop))
               (kind (plist-get prop :kind))
               (card-p (eq kind 'card)))
          (unless (eq kind 'filter)
            (if-let* ((card-p)
                      (existing (gethash (plist-get prop :idx) cards)))
                (put-text-property at next 'library-ui-stop existing)
              (let ((key (if card-p
                             (cons 'card (plist-get prop :card-row))
                           (cons 'line (save-excursion (goto-char at) (pos-bol)))))
                    (st (append (list :beg at :end next :row 0 :col 0) prop)))
                (unless (equal key cur-key)
                  (setq rows (library-ui-home--index-flush cur rows)
                        cur nil
                        cur-key key))
                (when card-p
                  (puthash (plist-get prop :idx) st cards)
                  (plist-put st :row-beg
                             (or (previous-single-property-change (1+ at) 'romacs-block) at))
                  (plist-put st :row-end
                             (or (next-single-property-change at 'romacs-block) (point-max)))
                  (put-text-property at next 'library-ui-stop st))
                (push st cur))))
          (setq at next)))
      (setq rows (library-ui-home--index-flush cur rows)))
    (vconcat (nreverse rows))))

(defun library-ui-home-stop-at ()
  "Return the active Home stop plist, syncing to point."
  (when (and library-ui-home--grid (> (length library-ui-home--grid) 0))
    (let ((at-pt (get-text-property (point) 'library-ui-stop)))
      (if (and at-pt
               (not (eq (plist-get at-pt :kind) 'filter))
               (integerp (plist-get at-pt :row)))
          (progn
            (setq library-ui-home--pos (cons (plist-get at-pt :row) (plist-get at-pt :col)))
            at-pt)
        (when-let* ((pos library-ui-home--pos)
                    (r (min (max 0 (car pos)) (1- (length library-ui-home--grid))))
                    (row (aref library-ui-home--grid r))
                    (c (min (max 0 (cdr pos)) (1- (length row)))))
          (setq library-ui-home--pos (cons r c))
          (aref row c))))))

(defun library-ui-home-clear-selection ()
  "Delete the Home selection overlay."
  (when (overlayp library-ui-home--sel-ov)
    (delete-overlay library-ui-home--sel-ov))
  (setq library-ui-home--sel-ov nil))

(defun library-ui-home-reset ()
  "Clear Home grid state and selection overlay."
  (setq library-ui-home--grid nil
        library-ui-home--pos nil)
  (library-ui-home-clear-selection))

(defun library-ui-home-sync-selection ()
  "Highlight the active Home stop with a visible selection overlay."
  (if-let* ((stop (library-ui-home-stop-at)))
      (let (beg end prio blk)
        (pcase (plist-get stop :kind)
          ('card
           (setq beg (plist-get stop :row-beg)
                 end (plist-get stop :row-end)
                 prio -40
                 blk (romacs-ui-cards-highlight (get-text-property beg 'romacs-block)
                                                (plist-get stop :card-col))))
          ('chip
           ;; Quieter than the active accent filter chip: soft lifted fill, no bright outline.
           (setq beg (plist-get stop :beg)
                 end (plist-get stop :end)
                 prio -30
                 blk (romacs-ui-row-box 'library-sel
                                        (if (plist-get stop :active)
                                            'romacs-ui-surface-accent
                                          (romacs-ui-selected-face))
                                        :edge (plist-get stop :active)
                                        :extent 'inline :radius 9 :bleed '(0 . -3))))
          (_
           (setq beg (plist-get stop :beg)
                 end (plist-get stop :end)
                 prio -30
                 blk (romacs-ui-row-box 'library-sel (romacs-ui-selected-face)
                                        :edge t :extent 'inline :bleed '(5 . -1)))))
        (if (overlayp library-ui-home--sel-ov)
            (move-overlay library-ui-home--sel-ov beg end)
          (setq library-ui-home--sel-ov (make-overlay beg end)))
        (overlay-put library-ui-home--sel-ov 'priority prio)
        (overlay-put library-ui-home--sel-ov 'romacs-block blk))
    (library-ui-home-clear-selection)))

(defun library-ui-home--goto (row col &optional keep-pref)
  "Move Home selection to `(ROW . COL)', clamping cleanly."
  (when (and library-ui-home--grid (> (length library-ui-home--grid) 0))
    (let* ((r (min (max 0 row) (1- (length library-ui-home--grid))))
           (stops (aref library-ui-home--grid r))
           (c (min (max 0 col) (1- (length stops)))))
      (setq library-ui-home--pos (cons r c))
      (unless keep-pref
        (setq library-ui-home--col c))
      (goto-char (plist-get (aref stops c) :beg))
      (library-ui-home-sync-selection))))

(defun library-ui-home-move (dr dc)
  "Move Home selection by DR rows and DC columns."
  (when library-ui-home--pos
    (if (/= dr 0)
        (library-ui-home--goto (+ (car library-ui-home--pos) dr) library-ui-home--col t)
      (library-ui-home--goto (car library-ui-home--pos) (+ (cdr library-ui-home--pos) dc)))))

(defun library-ui-home-step (dir)
  "Step sequentially by DIR (1 or -1) through all Home stops."
  (when (and library-ui-home--grid (> (length library-ui-home--grid) 0) library-ui-home--pos)
    (let* ((r (car library-ui-home--pos))
           (c (+ (cdr library-ui-home--pos) dir))
           (rows (length library-ui-home--grid)))
      (cond
       ((>= c (length (aref library-ui-home--grid r)))
        (library-ui-home--goto (mod (1+ r) rows) 0))
       ((< c 0)
        (let ((nr (mod (1- r) rows)))
          (library-ui-home--goto nr (1- (length (aref library-ui-home--grid nr))))))
       (t
        (library-ui-home--goto r c))))))

;;;; Home renderer

(defun library-ui-home--subjects-budget (win-height romacs-rows)
  "How many Subject rows fit inside WIN-HEIGHT before Romacs takes space."
  (let ((used (count-lines (point-min) (point-max)))
        (romacs-reserve (min romacs-rows (if (> romacs-rows 0) 4 0))))
    (max 6 (- win-height used romacs-reserve 4))))

(defun library-ui-home--insert-sections (counts total continue width win-height)
  "Insert chips, CONTINUE cards, Subjects, Romacs manuals, and quiet sources."
  (let* ((types (plist-get counts :types))
         (tags (plist-get counts :tags))
         (sources (plist-get counts :sources))
         (romacs-lines (library-ui-home--romacs-lines (library-manuals-romacs) width)))
    (dolist (line (library-ui-home--chip-lines types total width))
      (insert line "\n"))
    (when continue
      (let* ((layout (romacs-ui-cards-layout (length continue) width 2 2 28 nil 3))
             (cards (cl-loop for item in continue for i from 0
                             collect (library-ui-home--continue-card
                                      item (cdr layout) i (car layout)))))
        (insert "\n  " (propertize "Continue" 'face 'library-ui-heading)
                (propertize (format "  %d\n\n" (length continue)) 'face 'library-ui-muted)
                (romacs-ui-cards cards :width width :gap 2 :left 2
                                 :min-width 28 :max-width nil :max-columns 3 :id 'continue)
                "\n")))
    (when tags
      (pcase-let* ((budget (library-ui-home--subjects-budget win-height (length romacs-lines)))
                   (`(,lines . ,rem) (library-ui-home--subject-lines tags width budget)))
        (insert "\n  " (propertize "Subjects" 'face 'library-ui-heading)
                (propertize (format "  %s" (library-ui--count (length tags)))
                            'face 'library-ui-muted)
                (if (> rem 0)
                    (propertize (format "  +%d more" rem) 'face 'library-ui-muted)
                  "")
                "\n\n")
        (dolist (line lines)
          (insert line "\n"))))
    (when romacs-lines
      (insert "\n  " (propertize "Romacs" 'face 'library-ui-muted) "\n\n")
      (dolist (line romacs-lines)
        (insert line "\n")))
    (when-let* ((src (library-ui-home--sources-line sources types width)))
      (insert "\n" src "\n"))))

(defun library-ui-home-render (counts total width win-height &optional hint keep-pos)
  "Render Home in the current `*Library*' buffer for COUNTS and TOTAL.
HINT is shown at the right end of the search line."
  (let* ((prev-pos (and keep-pos library-ui-home--pos))
         (continue (and (> total 0) (library-continue library-ui-continue-limit)))
         (inhibit-read-only t))
    (library-ui-home-reset)
    (with-silent-modifications
      (erase-buffer)
      (insert "\n" (library-ui--search-line "" nil width hint) "\n\n")
      (if (= total 0)
          (insert "\n" (library-ui-home--empty-card) "\n")
        (library-ui-home--insert-sections counts total continue width win-height)))
    (setq library-ui-home--grid (library-ui-home--index))
    (if (zerop (length library-ui-home--grid))
        (goto-char (point-min))
      (let ((card-r (cl-loop for r below (length library-ui-home--grid)
                             when (eq (plist-get (aref (aref library-ui-home--grid r) 0) :kind)
                                      'card)
                             return r)))
        (if prev-pos
            (library-ui-home--goto (car prev-pos) (cdr prev-pos))
          (library-ui-home--goto (or card-r 0) 0))))))

(provide 'library-ui-home)
;;; library-ui-home.el ends here
