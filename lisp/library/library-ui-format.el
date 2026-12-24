;;; library-ui-format.el --- Pure formatters for the Romacs Library screen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Pure string and card builders for `library-ui': type icons and emoji
;; fallback, `━' progress bars (no fractional `:height' spaces), search
;; line with query chips, wrapped type chips, Continue cards, plain
;; result rows with folded match highlights, preview cards with Gnosis
;; backlinks, and empty-library guidance.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-icons-roles)
(require 'romacs-key-hint)
(require 'romacs-truncate)
(require 'romacs-ui)
(require 'romacs-ui-card)

(declare-function library-query-fold "library-query" (text))
(declare-function library-query-complete "library" (text pos))
(declare-function library-progress "library" (item))
(declare-function library-place-text "library" (item))
(declare-function library-type-get "library-query" (type prop))
(declare-function library-open "library" (id-or-path &optional fields then))

(defgroup library-ui nil
  "The Romacs Library screen."
  :group 'library
  :prefix "library-ui-")

(defcustom library-icons 'icons
  "How item type icons are rendered: `icons' (`romacs-icon' roles, still
respecting string overrides in `library-types') or `emoji'."
  :type '(choice (const :tag "Romacs icons" icons)
                 (const :tag "Emoji" emoji))
  :group 'library-ui)

(defvar library-backlinks-functions nil
  "Hook queried with `(run-hook-with-args-until-success ... ID)'.
A function returns a plist `(:nodes IDS :themata IDS :titles TITLES)'
for library item ID, or nil when it has no backlinks.")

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
    (library . "📚") (tag . "🏷") (search . "🔍"))
  "Emoji counterparts for Library item types and filter categories.")

(defconst library-ui--default-types
  '((book "Book" "Books" library-book)
    (paper "Paper" "Papers" library-paper)
    (film "Film" "Films" library-film)
    (series "Series" "Series" library-series)
    (course "Course" "Courses" library-course)
    (audiobook "Audiobook" "Audiobooks" library-audiobook)
    (music "Music" "Music" library-music)
    (manual "Manual" "Manuals" library-manual)
    (web "Web" "Web" library-web)
    (video "Video" "Videos" library-video))
  "Fallback display metadata when `library-type-get' has no entry.")

;;;; Pure formatting & icon helpers

(defun library-ui--count (n)
  "Format integer N with thousands commas."
  (replace-regexp-in-string "\\B\\(?:[0-9]\\{3\\}\\)+\\'" ",\\&" (number-to-string (or n 0))))

(defun library-ui--ago (timestamp)
  "Short relative age string for Unix TIMESTAMP, or nil."
  (when (numberp timestamp)
    (let ((dt (max 0 (- (float-time) timestamp))))
      (cond ((< dt 120) "just now")
            ((< dt 3600) (format "%dm ago" (floor dt 60)))
            ((< dt 86400) (format "%dh ago" (floor dt 3600)))
            ((< dt 172800) "yesterday")
            ((< dt 604800) (format-time-string "%A" (seconds-to-time timestamp)))
            (t (format "%dd ago" (floor dt 86400)))))))

(defun library-ui--type-info (type key)
  "Return KEY (`:label', `:plural', or `:icon') for item TYPE."
  (let* ((sym (if (stringp type) (intern type) type))
         (from-core (and (fboundp 'library-type-get) (library-type-get sym key)))
         (fallback (assq sym library-ui--default-types)))
    (or from-core
        (pcase key
          (:label (or (nth 1 fallback) (if sym (capitalize (symbol-name sym)) "Item")))
          (:plural (or (nth 2 fallback)
                       (concat (library-ui--type-info sym :label) "s")))
          (:icon (or (nth 3 fallback) 'document))))))

(defun library-ui--icon (icon &optional face)
  "Render ICON (a string, `romacs-icon' role, or item type) in FACE."
  (cond
   ((null icon) "")
   ((stringp icon) icon)
   ((eq library-icons 'emoji)
    (or (alist-get icon library-ui--emojis)
        (let ((spec (library-ui--type-info icon :icon)))
          (if (stringp spec) spec (alist-get spec library-ui--emojis)))
        (romacs-icon icon face) ""))
   ((symbolp icon)
    (or (romacs-icon icon face)
        (let ((spec (library-ui--type-info icon :icon)))
          (cond ((stringp spec) spec)
                ((and (symbolp spec) (not (eq spec icon))) (romacs-icon spec face))
                (t "")))))
   (t "")))

(defun library-ui--type-icon (type &optional face)
  "Render the icon of item TYPE in FACE."
  (let ((spec (library-ui--type-info type :icon)))
    (if (eq library-icons 'emoji)
        (or (and (stringp spec) spec)
            (alist-get type library-ui--emojis)
            (alist-get spec library-ui--emojis)
            (library-ui--icon spec face))
      (library-ui--icon spec face))))

(defun library-ui--progress-bar (progress width)
  "Draw a `━' progress bar WIDTH columns wide for PROGRESS in 0.0..1.0.
Never uses fractional `:height' display spaces."
  (let* ((width (max 4 width))
         (filled (max 1 (min width (round (* progress width)))))
         (rest (- width filled)))
    (concat (propertize (make-string filled ?━) 'face 'romacs-ui-accent)
            (if (> rest 0) (propertize (make-string rest ?━) 'face 'romacs-ui-rule) ""))))

(defun library-ui--fold (text)
  "Fold TEXT for match highlighting via `library-query-fold' when available."
  (if (fboundp 'library-query-fold) (library-query-fold text) (downcase text)))

(defun library-ui--words-regexp (words)
  "Compile a single case-insensitive regexp for query WORDS, or nil."
  (let ((nonempty (cl-remove-if (lambda (w) (or (not (stringp w)) (string-empty-p w))) words)))
    (when nonempty (regexp-opt (mapcar #'downcase nonempty)))))

(defun library-ui--highlight-matches (title words &optional regexp)
  "Return TITLE with each word in WORDS (or precompiled REGEXP) marked."
  (let ((out (copy-sequence (or title "")))
        (pat (or regexp (library-ui--words-regexp words))))
    (when (and pat (> (length out) 0))
      (let* ((folded (library-ui--fold out))
             (hay (if (= (length folded) (length out)) folded (downcase out)))
             (start 0))
        (while (string-match pat hay start)
          (add-face-text-property (match-beginning 0) (match-end 0) 'library-ui-match nil out)
          (setq start (match-end 0)))))
    out))

(defun library-ui--term-look (term)
  "Tone symbol for query TERM chip."
  (if (plist-get term :not)
      'warning
    (pcase (plist-get term :field)
      ((or "type" 'type) 'accent)
      ((or "tag" 'tag) 'info)
      ((or "is" 'is) 'success)
      (_ 'muted))))

(defun library-ui--format-query (query parsed)
  "Format QUERY using PARSED terms and `:unknown' spans for the search line."
  (if (string-empty-p (string-trim (or query "")))
      (propertize "type:book tag:anatomy …" 'face 'library-ui-muted)
    (let ((items nil) (len (length query)))
      (dolist (term (plist-get parsed :terms))
        (let ((beg (plist-get term :beg)) (end (plist-get term :end)))
          (when (and beg end (<= 0 beg end len))
            (let ((raw (substring query beg end)))
              (push (cons beg (if (plist-get term :field)
                                  (romacs-ui-tag raw :look (library-ui--term-look term))
                                raw))
                    items)))))
      (dolist (span (plist-get parsed :unknown))
        (when (and (consp span) (<= 0 (car span) (cdr span) len))
          (push (cons (car span)
                      (romacs-ui-tag (concat (substring query (car span) (cdr span)) " ?") :look 'warning))
                items)))
      (if items
          (mapconcat #'cdr (sort items (lambda (a b) (< (car a) (car b)))) " ")
        query))))

(defun library-ui--unknown-texts (query parsed)
  "Return list of unknown token strings from QUERY and PARSED."
  (cl-loop for span in (plist-get parsed :unknown)
           when (and (consp span) (<= 0 (car span) (cdr span) (length query)))
           collect (substring query (car span) (cdr span))))

;;;; Click helpers

(defun library-ui--click-map (fn)
  "Return a keymap invoking FN on `mouse-1' and `mouse-2'."
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-1] fn)
    (define-key map [mouse-2] fn)
    map))

(defun library-ui--clickable (text fn &optional help)
  "Make TEXT clickable with FN and optional HELP echo."
  (propertize text 'keymap (library-ui--click-map fn)
              'mouse-face 'highlight 'pointer 'hand 'help-echo help))

;;;; Component builders

(defun library-ui--search-line (query parsed width &optional on-click hint)
  "Build the rounded search bar line for QUERY and PARSED within WIDTH.
ON-CLICK is invoked on mouse click; HINT is right-aligned key hint text."
  (let* ((icon (let ((s (romacs-icon 'search 'romacs-ui-accent)))
                 (if (and s (not (string-empty-p s))) s "/")))
         (body (library-ui--format-query query parsed))
         (hint (and (>= width 58) hint))
         (left-part (concat "   " icon "  " body))
         (hint-w (if hint (string-width hint) 0))
         (room (max 10 (- width 6 (if (> hint-w 0) (+ hint-w 3) 0))))
         (fit-left (if (> (string-width left-part) room)
                       (romacs-truncate left-part room)
                     left-part))
         (gap (if (and hint (> (- width 4 (string-width fit-left) hint-w) 2))
                  (concat (propertize " " 'display `(space :align-to ,(- width 3 hint-w))) hint)
                ""))
         (text (concat fit-left gap))
         (line (if on-click
                   (library-ui--clickable text (lambda (_e) (interactive "e") (funcall on-click))
                                          "Filter library")
                 text)))
    (romacs-ui-block line :id 'library-search :face 'romacs-ui-surface
                     :edge t :radius 12 :left 2 :inset-right 2 :bleed '(0 . 7))))

(defun library-ui--fit-chip-row (chips limit sep)
  "Join CHIPS with SEP inside LIMIT columns, dropping trailing chips as `+N'."
  (let ((kept nil) (used 2) (sep-w (length sep)) (left chips))
    (while (and left (let* ((w (string-width (car left)))
                            (need (+ used (if kept sep-w 0) w))
                            (cap (if (cdr left) (- limit 4) limit)))
                       (when (<= need cap)
                         (setq used need)
                         (push (pop left) kept)
                         t))))
    (concat "  " (string-join (nreverse kept) sep)
            (if left (concat sep (propertize (format "+%d" (length left)) 'face 'library-ui-muted)) ""))))

(defun library-ui--wrap-chip-rows (chips limit)
  "Wrap CHIPS across multiple lines within LIMIT columns for narrow windows."
  (let ((lines nil) (cur nil) (cur-w 2))
    (dolist (chip chips)
      (let ((w (string-width chip)))
        (when (and cur (> (+ cur-w 2 w) limit))
          (push (concat "  " (string-join (nreverse cur) "  ")) lines)
          (setq cur nil cur-w 2))
        (setq cur-w (+ cur-w (if cur 2 0) w))
        (push chip cur)))
    (when cur (push (concat "  " (string-join (nreverse cur) "  ")) lines))
    (nreverse lines)))

(defun library-ui--type-chip-lines (counts total active width &optional on-select)
  "Build clickable type chip lines for COUNTS and TOTAL within WIDTH.
At desktop widths (>= 80 cols) keeps chips on one clean row by tightening
padding or dropping trailing chips rather than stranding one chip on line 2."
  (cl-flet ((wrap (label type help)
              (if on-select
                  (library-ui--clickable label (lambda (_e) (interactive "e") (funcall on-select type)) help)
                label)))
    (let* ((all-chip (wrap (romacs-ui-tag (format "All %s" (library-ui--count total))
                                          :look (unless active 'accent))
                           nil "Show all items"))
           (chips (cons all-chip
                        (cl-loop for (type . cnt) in counts
                                 when (> cnt 0)
                                 collect (let* ((icon (library-ui--type-icon type))
                                                (plural (library-ui--type-info type :plural))
                                                (label (string-trim (format "%s %s %s" icon plural (library-ui--count cnt)))))
                                           (wrap (romacs-ui-tag label :look (and (eq active type) 'accent))
                                                 type (format "Filter by type:%s" type))))))
           (limit (max 24 (- width 4)))
           (sum-w (apply #'+ (mapcar #'string-width chips)))
           (n (length chips)))
      (cond
       ((< width 80) (library-ui--wrap-chip-rows chips limit))
       ((<= (+ 2 sum-w (* 2 (max 0 (1- n)))) limit)
        (list (concat "  " (string-join chips "  "))))
       ((<= (+ 2 sum-w (max 0 (1- n))) limit)
        (list (concat "  " (string-join chips " "))))
       (t (list (library-ui--fit-chip-row chips limit " ")))))))

(defun library-ui--continue-card (item card-width selected)
  "Build a `romacs-ui-cards' card plist for Continue ITEM."
  (let* ((type (plist-get item :type))
         (icon (library-ui--type-icon type 'library-ui-muted))
         (kind (upcase (library-ui--type-info type :label)))
         (title (or (plist-get item :title) (plist-get item :path) ""))
         (place (and (fboundp 'library-place-text) (library-place-text item)))
         (ago (library-ui--ago (plist-get item :opened)))
         (where (string-join (delq nil (list place ago)) " · "))
         (prog (and (fboundp 'library-progress) (library-progress item)))
         (path (plist-get item :path))
         (lines (delq nil (list (propertize (string-trim (concat icon " " kind)) 'face 'library-ui-muted)
                                (propertize title 'face 'bold)
                                (if (string-empty-p where) " " (propertize where 'face 'library-ui-muted))
                                (and (numberp prog)
                                     (library-ui--progress-bar prog (max 8 (- card-width 4))))))))
    (list :cover (plist-get item :cover)
          :lines lines
          :selected selected
          :props (list 'library-ui-card-path path
                       'keymap (library-ui--click-map
                                (lambda (_e) (interactive "e") (library-open path)))
                       'mouse-face 'highlight
                       'pointer 'hand
                       'help-echo (format "Resume %s" title)))))

(defun library-ui--row-ctx (words width)
  "Precompute per-page formatting context for result rows of WIDTH."
  (let* ((show-tags (>= width 66))
         (show-year (>= width 44))
         (tag-room (if show-tags (max 12 (min 34 (/ width 3))) 0))
         (year-col (cond (show-tags (- width tag-room 8))
                         (show-year (- width 8))
                         (t (- width 3)))))
    (list :re (library-ui--words-regexp words)
          :words words
          :width width
          :show-tags show-tags
          :show-year show-year
          :tag-room tag-room
          :year-col year-col
          :title-room (max 10 (- year-col 7))
          :year-sp (propertize " " 'display `(space :align-to ,year-col))
          :tag-sp (propertize " " 'display `(space :align-to ,(+ year-col 7)))
          :icons (make-hash-table :test #'eq)
          :tags (make-hash-table :test #'equal))))

(defun library-ui--cached-tag-chips (tags ctx)
  "Fit TAGS within CTX's `:tag-room', caching each rendered tag chip."
  (let ((cache (plist-get ctx :tags))
        (room (plist-get ctx :tag-room))
        (kept nil) (used 0) (left tags))
    (while (and left (let* ((tg (car left))
                            (entry (or (gethash tg cache)
                                       (let ((s (concat (romacs-ui-tag tg :on nil) " ")))
                                         (puthash tg (cons s (string-width s)) cache)))))
                       (when (<= (+ used (cdr entry)) (if (cdr left) (- room 4) room))
                         (setq used (+ used (cdr entry)))
                         (push (car entry) kept)
                         t)))
      (setq left (cdr left)))
    (when (or kept left)
      (apply #'concat (nreverse (if left
                                    (cons (propertize (format "+%d " (length left)) 'face 'romacs-ui-rule-label) kept)
                                  kept))))))

(defun library-ui--result-row (item words width &optional ctx _cover)
  "Format a single plain result line for ITEM matching WORDS in WIDTH.
Optional CTX is a `library-ui--row-ctx' shared across a page.
_COVER is accepted for the next version's optional thumbnails."
  (let* ((ctx (or ctx (library-ui--row-ctx words width)))
         (type (plist-get item :type))
         (icons (plist-get ctx :icons))
         (icon (or (gethash type icons)
                   (puthash type (let ((s (library-ui--type-icon type 'romacs-ui-accent)))
                                   (if (string-empty-p s) " " s))
                            icons)))
         (raw-title (or (plist-get item :title) (plist-get item :path) ""))
         (title (library-ui--highlight-matches raw-title words (plist-get ctx :re)))
         (t-room (plist-get ctx :title-room))
         (fit-title (if (and (= (length title) (string-bytes title)) (<= (length title) t-room))
                        title
                      (if (> (string-width title) t-room) (romacs-truncate title t-room) title)))
         (year (plist-get item :year))
         (show-year (and (integerp year) (plist-get ctx :show-year)))
         (tags (and (plist-get ctx :show-tags) (plist-get item :tags)))
         (chips (and tags (library-ui--cached-tag-chips tags ctx))))
    (concat "   " icon "  " fit-title
            (if show-year (concat (plist-get ctx :year-sp) (propertize (number-to-string year) 'face 'library-ui-muted)) "")
            (if (and chips (not (string-empty-p chips))) (concat (plist-get ctx :tag-sp) chips) ""))))

(defun library-ui--backlinks-line (item width)
  "Build the Gnosis backlinks line for ITEM within WIDTH, or nil."
  (when-let* ((id (plist-get item :id))
              (data (run-hook-with-args-until-success 'library-backlinks-functions id)))
    (let* ((nodes (plist-get data :nodes))
           (themata (plist-get data :themata))
           (titles (plist-get data :titles))
           (chips (delq nil
                        (list (and nodes (romacs-ui-tag (format "%d %s" (length nodes)
                                                                (if (= (length nodes) 1) "note" "notes"))
                                                        :look 'success))
                              (and themata (romacs-ui-tag (format "%d %s" (length themata)
                                                                  (if (= (length themata) 1) "card" "cards"))
                                                          :look 'warning))))))
      (when chips
        (let* ((prefix (string-join chips " "))
               (names (and titles (string-join titles ", ")))
               (room (max 8 (- width 10 (string-width prefix)))))
          (if (and names (not (string-empty-p names)))
              (concat prefix "  " (romacs-truncate names room))
            prefix))))))

(defun library-ui--preview-card (item width &optional footer)
  "Build a `romacs-ui-card' string previewing ITEM within WIDTH.
Optional FOOTER supplies the card's bottom hint line."
  (let* ((type (plist-get item :type))
         (icon-spec (if (eq library-icons 'emoji)
                        (library-ui--type-icon type)
                      (library-ui--type-info type :icon)))
         (title (or (plist-get item :title) (plist-get item :path) ""))
         (year (plist-get item :year))
         (source (plist-get item :source))
         (tags (plist-get item :tags))
         (meta (string-join (delq nil (list (and (integerp year) (number-to-string year))
                                            source
                                            (and tags (string-join tags ", "))))
                            " · "))
         (place (and (fboundp 'library-place-text) (library-place-text item)))
         (prog (and (fboundp 'library-progress) (library-progress item)))
         (backlinks (library-ui--backlinks-line item width))
         (done (plist-get item :done))
         (body-lines (delq nil
                           (list (plist-get item :cover)
                                 (and (not (string-empty-p meta))
                                      (propertize meta 'face 'library-ui-muted))
                                 (cond (done (propertize "Finished" 'face 'romacs-ui-success))
                                       (place (concat "Left at " place)))
                                 (and (numberp prog)
                                      (library-ui--progress-bar prog (min 36 (max 10 (- width 12)))))
                                 (and backlinks (concat "\n" backlinks))))))
    (romacs-ui-card (if body-lines (string-join body-lines "\n") " ")
                    :head (romacs-ui-card-head title :look 'accent :icon icon-spec)
                    :footer footer :look 'accent :id 'library-preview)))

(defun library-ui--empty-card (&optional hint)
  "Return the empty-library guidance card with optional HINT line."
  (let ((example "(add-to-list 'library-sources '(\"Books\" :type book :folder \"~/Books\"))"))
    (romacs-ui-card
     (concat "No items in your library yet.\n\n"
             "Add a folder to " (propertize "library-sources" 'face 'bold) ":\n"
             "  " (propertize example 'face 'romacs-ui-accent)
             (if hint (concat "\n\n" hint) ""))
     :head (romacs-ui-card-head "Your library is empty" :look 'info :icon 'library)
     :look 'info :id 'library-empty)))

(defun library-ui--status-line (query parsed count more)
  "Build the status / unknown-field line for Results view."
  (let* ((unknown (library-ui--unknown-texts query parsed))
         (warn (and unknown
                    (propertize (format "Unknown: %s (ignored — try type:, tag:, year:, is:, in:)"
                                        (string-join unknown ", "))
                                'face 'romacs-ui-warning)))
         (cnt (cond ((and count (= count 0) (not more)) "No matching items")
                    ((and count (not more)) (format "%s %s" (library-ui--count count) (if (= count 1) "result" "results")))
                    (more (format "%s+ results" (library-ui--count (or count 0))))
                    (t ""))))
    (concat "  "
            (if (string-empty-p cnt) "" (propertize cnt 'face 'library-ui-muted))
            (if (and warn (not (string-empty-p cnt))) "  ·  " "")
            (or warn ""))))

(defun library-ui--subject-query (name)
  "Return query string filtering by tag NAME."
  (if (string-match-p "[[:space:]\"]" name) (format "tag:%S" name) (format "tag:%s" name)))

(defun library-ui--subject-cell (name cnt cell-w on-select)
  "Format one subject cell for tag NAME and count CNT inside CELL-W columns."
  (let* ((cnt-s (library-ui--count cnt))
         (max-name (max 6 (- cell-w (length cnt-s) 3)))
         (fit (if (> (string-width name) max-name) (romacs-truncate name max-name) name))
         (pad (make-string (max 1 (- cell-w (string-width fit) (length cnt-s) 2)) ?\s))
         (query (library-ui--subject-query name))
         (text (concat (propertize fit 'face 'default) pad (propertize cnt-s 'face 'library-ui-muted)))
         (cell (if on-select
                   (library-ui--clickable text (lambda (_e) (interactive "e") (funcall on-select query))
                                          (format "Filter by %s" query))
                 text)))
    (propertize cell 'library-ui-query query)))

(defun library-ui--subject-lines (tags width limit &optional on-select)
  "Lay up to LIMIT of TAGS (`((NAME . COUNT) ...)') into columns fitting WIDTH."
  (when tags
    (let* ((shown (seq-take tags limit))
           (usable (max 20 (- width 4)))
           (cols (max 1 (min 4 (/ usable 24))))
           (gap 3)
           (cell-w (/ (- usable (* (1- cols) gap)) cols))
           (rows (ceiling (length shown) cols))
           (vec (vconcat shown))
           (n (length vec))
           (lines nil))
      (dotimes (r rows)
        (let (parts first-q)
          (dotimes (c cols)
            (let ((idx (+ (* c rows) r)))
              (when (< idx n)
                (pcase-let ((`(,name . ,cnt) (aref vec idx)))
                  (unless first-q (setq first-q (library-ui--subject-query name)))
                  (push (library-ui--subject-cell name cnt cell-w on-select) parts)))))
          (push (cons first-q (concat "  " (string-join (nreverse parts) (make-string gap ?\s)))) lines)))
      (nreverse lines))))

(defun library-ui--distinct-sources (sources type-counts)
  "Return SOURCES if any source name conveys information beyond TYPE-COUNTS."
  (when sources
    (let ((type-names nil))
      (dolist (pair type-counts)
        (let ((ty (car pair)))
          (push (downcase (library-ui--type-info ty :label)) type-names)
          (push (downcase (library-ui--type-info ty :plural)) type-names)))
      (when (cl-some (lambda (pair) (not (member (downcase (car pair)) type-names))) sources)
        sources))))

(defun library-ui--quiet-sources-line (sources width &optional on-select)
  "Format distinct SOURCES as one quiet muted line fitting WIDTH."
  (when sources
    (let* ((parts (mapcar (lambda (pair)
                            (let* ((name (car pair))
                                   (query (if (string-match-p "[[:space:]\"]" name)
                                              (format "in:%S" name) (format "in:%s" name)))
                                   (txt (propertize (format "%s %s" name (library-ui--count (cdr pair)))
                                                    'face 'library-ui-muted)))
                              (if on-select
                                  (library-ui--clickable txt (lambda (_e) (interactive "e") (funcall on-select query))
                                                         (format "Browse %s" name))
                                txt)))
                          sources))
           (line (concat "  " (propertize "Sources: " 'face 'library-ui-muted)
                         (string-join parts (propertize " · " 'face 'library-ui-muted)))))
      (if (> (string-width line) (- width 2)) (romacs-truncate line (- width 2)) line))))

(defun library-ui--complete-rows (cands meta)
  "Format completion CANDS using META hash table `(COUNT . ICON)'."
  (let ((max-w (apply #'max 0 (mapcar #'string-width cands))))
    (mapcar (lambda (cand)
              (pcase-let* ((`(,count . ,icon) (gethash cand meta))
                           (glyph (library-ui--icon icon 'romacs-ui-accent))
                           (prefix (if (string-empty-p glyph) "  " (concat glyph " ")))
                           (pad (make-string (+ 2 (- max-w (string-width cand))) ?\s))
                           (suffix (if (integerp count)
                                       (concat pad (propertize (library-ui--count count) 'face 'completions-annotations))
                                     "")))
                (list cand prefix suffix)))
            cands)))

(defun library-ui--complete-table ()
  "Return a completion table backed by `library-query-complete'."
  (let ((meta (make-hash-table :test #'equal)))
    (lambda (string pred action)
      (pcase-let* ((`(,beg ,end ,cands) (library-query-complete string (length string)))
                   (beg (or beg (length string)))
                   (end (or end (length string)))
                   (values (mapcar #'car cands)))
        (pcase action
          ('metadata
           `(metadata (category . library-query)
                      (display-sort-function . identity)
                      (affixation-function . ,(lambda (cs) (library-ui--complete-rows cs meta)))))
          (`(boundaries . ,suffix)
           (let ((s-end (or (string-match-p "[[:space:]]" suffix) (length suffix))))
             `(boundaries ,beg . ,s-end)))
          (_
           (clrhash meta)
           (dolist (entry cands)
             (puthash (car entry) (cons (cadr entry) (caddr entry)) meta))
           (let ((token (substring string beg (min end (length string)))))
             (pcase action
               ('nil (if (member token values) t token))
               ('t (if pred (seq-filter pred values) values))
               ('lambda (and (member token values) t))))))))))

(defun library-ui--complete-style-try (string _table _pred point)
  "Keep STRING as typed with point at POINT."
  (cons string point))

(defun library-ui--complete-style-all (string table pred point)
  "Return every candidate TABLE computes for STRING's token at POINT."
  (let* ((before (substring string 0 point))
         (bounds (completion-boundaries before table pred ""))
         (all (all-completions before table pred)))
    (when all (nconc all (car bounds)))))

(add-to-list 'completion-styles-alist
             '(library-ui--complete-style library-ui--complete-style-try library-ui--complete-style-all
                                          "Library query tokens as `library-query-complete' returns them."))
(add-to-list 'completion-category-defaults '(library-query (styles library-ui--complete-style)))

(provide 'library-ui-format)
;;; library-ui-format.el ends here
