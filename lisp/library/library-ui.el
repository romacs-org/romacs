;;; library-ui.el --- The Romacs Library screen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `*Library*' screen over `romacs-list-rows', `romacs-grid', `romacs-ui-card',
;; `romacs-icons-roles', `romacs-key-hint', and `romacs-complete'.
;; Home shows the search bar, type chips, Continue cards (`romacs-ui-cards'),
;; Subjects (`romacs-grid-pages'), and a quiet sources line when distinct;
;; every stop is reachable by 2D keyboard navigation and visibly selected.
;; Results stay plain single-line rows over `library-rows' with a preview card.

;;; Code:

(require 'cl-lib)
(require 'library)
(require 'keymap-popup)
(require 'romacs-grid)
(require 'romacs-key-hint)
(require 'romacs-layer)
(require 'romacs-list-rows)
(require 'romacs-mode-menu)
(require 'romacs-ui-card)

(declare-function romacs-manuals "romacs-manuals" ())
(declare-function info "info" (&optional file-or-node buffer))
(defvar romacs-complete-position)
(defvar romacs-complete-preselect)
(defvar romacs-complete-count-format)

;;;; Customization, faces & state

(defgroup library-ui nil "The Romacs Library screen." :group 'library :prefix "library-ui-")

;;;###autoload
(defcustom library-info-command 'library-ui
  "What `library-info-dispatch' (`C-h i') opens."
  :type '(choice (const :tag "Romacs Library" library-ui)
                 (const :tag "Romacs Manuals" romacs-manuals)
                 (const :tag "Classic GNU Info" info))
  :group 'library-ui)

(defcustom library-icons 'icons
  "How item type icons render: `icons' (`romacs-icon' roles) or `emoji'."
  :type '(choice (const :tag "Romacs icons" icons) (const :tag "Emoji" emoji))
  :group 'library-ui)

(defcustom library-ui-continue-limit 3 "Max recently opened items in Continue." :type 'natnum :group 'library-ui)
(defcustom library-ui-subjects-limit 24 "Max top tags in Subjects on Home." :type 'natnum :group 'library-ui)
(defcustom library-ui-filter-limit 1000 "Max rows shown for a filtered query." :type 'natnum :group 'library-ui)
(defcustom library-ui-inline-preview-max 12 "Max results showing inline preview." :type 'natnum :group 'library-ui)
(defcustom library-ui-preview t "When non-nil, show the selected item preview." :type 'boolean :group 'library-ui)

(defvar library-backlinks-functions nil
  "Hook called with item ID; returns `(:nodes :themata :titles)' or nil.")

(defface library-ui-heading '((t :inherit romacs-ui-section-heading)) "Section headings." :group 'library-ui)
(defface library-ui-muted '((t :inherit romacs-ui-muted)) "Counts, years, places." :group 'library-ui)
(defface library-ui-match '((t :inherit (bold romacs-ui-accent))) "Query matches in titles." :group 'library-ui)

(defconst library-ui--emojis
  '((book . "📖") (library-book . "📖") (paper . "📄") (library-paper . "📄")
    (film . "🎬") (library-film . "🎬") (series . "📺") (library-series . "📺")
    (course . "🎓") (library-course . "🎓") (audiobook . "🎧") (library-audiobook . "🎧")
    (music . "🎵") (library-music . "🎵") (manual . "📘") (library-manual . "📘")
    (web . "🌐") (library-web . "🌐") (video . "▶") (library-video . "▶")
    (library . "📚") (tag . "🏷") (search . "🔍"))
  "Emoji counterparts for Library types and filter categories.")

(defvar-keymap library-ui--mouse-map
  :doc "Shared click keymap for interactive Library elements."
  "<mouse-1>" #'library-ui-open "<mouse-2>" #'library-ui-open)

(defvar-local library-ui--query "" "Active query text; empty shows Home.")
(defvar-local library-ui--total 0 "Total items in the library.")
(defvar-local library-ui--counts nil "Plist `(:types ... :tags ... :sources ...)' of unfiltered counts.")
(defvar-local library-ui--sel-ov nil "Selection overlay on active Home stop or Result row.")
(defvar-local library-ui--sel-inner-ovs nil "Nested overlays preserving tag boxes on selected rows.")
(defvar-local library-ui--inline-preview nil "Cons `(MARKER . PATH)' of inline preview card, or nil.")
(defvar-local library-ui--preview-popup nil "Cons `(OPEN-P . BUFFER)' for floating preview card.")
(defvar-local library-ui--home-grid nil "2D vector of Home rows, each a vector of stop plists.")
(defvar-local library-ui--home-pos nil "Active Home `(ROW . COL)' stop, or nil.")
(defvar-local library-ui--home-col 0 "Preferred column preserved across Home vertical motion.")
(defvar-local library-ui--result-meta nil "Cons `(COUNT . MORE)' for Results page one.")

;;;; Pure formatting & icon helpers

(defun library-ui--count (n)
  "Format integer N with thousands commas."
  (replace-regexp-in-string "\\B\\(?:[0-9]\\{3\\}\\)+\\'" ",\\&" (number-to-string (or n 0))))

(defun library-ui--ago (ts)
  "Short relative age for Unix timestamp TS, or nil."
  (when (numberp ts)
    (let ((dt (max 0 (- (float-time) ts))))
      (cond ((< dt 120) "just now") ((< dt 3600) (format "%dm ago" (floor dt 60)))
            ((< dt 86400) (format "%dh ago" (floor dt 3600))) ((< dt 172800) "yesterday")
            ((< dt 604800) (format-time-string "%A" (seconds-to-time ts)))
            (t (format "%dd ago" (floor dt 86400)))))))

(defun library-ui--icon (spec &optional face)
  "Render SPEC (string, item type, or `romacs-icon' role) in FACE."
  (let* ((sym (unless (stringp spec) spec)) (resolved (and sym (library-type-get sym :icon))))
    (cond ((null spec) "") ((stringp spec) spec) ((stringp resolved) resolved)
          ((eq library-icons 'emoji)
           (or (alist-get sym library-ui--emojis) (alist-get resolved library-ui--emojis) (romacs-icon sym face) ""))
          (t (or (romacs-icon sym face)
                 (and (symbolp resolved) (not (eq resolved sym)) (romacs-icon resolved face)) "")))))

(defun library-ui--progress-bar (progress width)
  "Draw a `━' progress bar WIDTH columns wide for PROGRESS in 0.0..1.0."
  (let* ((w (max 4 width)) (filled (max 1 (min w (round (* progress w))))) (rest (- w filled)))
    (concat (propertize (make-string filled ?━) 'face 'romacs-ui-accent)
            (if (> rest 0) (propertize (make-string rest ?━) 'face 'romacs-ui-rule) ""))))

(defun library-ui--stop (text kind &rest props)
  "Mark TEXT as an interactive stop of KIND with PROPS."
  (propertize text 'library-ui-stop (cons :kind (cons kind props))
              'keymap library-ui--mouse-map 'mouse-face 'highlight
              'pointer 'hand 'help-echo (plist-get props :help)))

(defun library-ui--field-query (field name)
  "Format FIELD:NAME query string, quoting NAME when needed."
  (if (string-match-p "[[:space:]\"]" name) (format "%s:%S" field name) (format "%s:%s" field name)))

(defun library-ui--highlight-matches (title words &optional regexp)
  "Return TITLE with query WORDS (or precompiled REGEXP) marked."
  (let* ((out (copy-sequence (or title "")))
         (pat (or regexp (when-let* ((ws (cl-remove-if (lambda (w) (or (not (stringp w)) (string-empty-p w))) words)))
                           (regexp-opt (mapcar #'downcase ws))))))
    (when (and pat (> (length out) 0))
      (let* ((folded (library-query-fold out))
             (hay (if (= (length folded) (length out)) folded (downcase out))) (start 0))
        (while (string-match pat hay start)
          (add-face-text-property (match-beginning 0) (match-end 0) 'library-ui-match nil out)
          (setq start (match-end 0)))))
    out))

(defun library-ui--format-query (query parsed)
  "Format QUERY using PARSED terms and `:unknown' spans for the search line."
  (if (string-empty-p (string-trim (or query "")))
      (propertize "type:book tag:anatomy …" 'face 'library-ui-muted)
    (let ((len (length query)) (items nil))
      (dolist (term (plist-get parsed :terms))
        (when-let* ((b (plist-get term :beg)) (e (plist-get term :end)) ((<= 0 b e len)))
          (let ((raw (substring query b e)) (fld (plist-get term :field)))
            (push (cons b (if fld (romacs-ui-tag raw :look (if (plist-get term :not) 'warning
                                                             (pcase fld ("type" 'accent) ("tag" 'info) ("is" 'success) (_ 'muted))))
                            raw)) items))))
      (dolist (sp (plist-get parsed :unknown))
        (when (and (consp sp) (<= 0 (car sp) (cdr sp) len))
          (push (cons (car sp) (romacs-ui-tag (concat (substring query (car sp) (cdr sp)) " ?") :look 'warning)) items)))
      (if items (mapconcat #'cdr (sort items (lambda (a b) (< (car a) (car b)))) " ") query))))

;;;; Component builders

(defun library-ui--search-line (query parsed width)
  "Build the rounded search bar line for QUERY and PARSED within WIDTH."
  (let* ((icon (let ((s (romacs-icon 'search 'romacs-ui-accent))) (if (and s (not (string-empty-p s))) s "/")))
         (hint (and (>= width 58) (romacs-key-hints '((library-ui-filter . "filter")) 'library-ui-muted)))
         (left-part (concat "   " icon "  " (library-ui--format-query query parsed)))
         (hw (if hint (string-width hint) 0)) (room (max 10 (- width 6 (if (> hw 0) (+ hw 3) 0))))
         (fit (if (> (string-width left-part) room) (romacs-truncate left-part room) left-part))
         (gap (if (and hint (> (- width 4 (string-width fit) hw) 2))
                  (concat (propertize " " 'display `(space :align-to ,(- width 3 hw))) hint) "")))
    (romacs-ui-block (library-ui--stop (concat fit gap) 'filter :help "Filter library")
                     :id 'library-search :face 'romacs-ui-surface :edge t :radius 12
                     :left 2 :inset-right 2 :bleed '(0 . 7))))

(defun library-ui--type-chip-lines (counts total width)
  "Build type chip lines for COUNTS and TOTAL within WIDTH."
  (let* ((chips (cons (library-ui--stop (romacs-ui-tag (format "All %s" (library-ui--count total)) :look 'accent)
                                        'chip :query "" :help "Show all items")
                      (cl-loop for (type . cnt) in counts when (> cnt 0)
                               for label = (string-trim (format "%s %s %s" (library-ui--icon type)
                                                                (library-type-get type :plural) (library-ui--count cnt)))
                               for q = (format "type:%s" type)
                               collect (library-ui--stop (romacs-ui-tag label) 'chip :query q :help (format "Filter by %s" q)))))
         (limit (max 24 (- width 4))) (sum-w (apply #'+ (mapcar #'string-width chips))) (n (length chips)))
    (cond
     ((< width 80)
      (let (lines cur (w 2))
        (dolist (c chips (nreverse (if cur (cons (concat "  " (string-join (nreverse cur) "  ")) lines) lines)))
          (when (and cur (> (+ w 2 (string-width c)) limit)) (push (concat "  " (string-join (nreverse cur) "  ")) lines) (setq cur nil w 2))
          (setq w (+ w (if cur 2 0) (string-width c))) (push c cur))))
     ((<= (+ 2 sum-w (* 2 (max 0 (1- n)))) limit) (list (concat "  " (string-join chips "  "))))
     ((<= (+ 2 sum-w (max 0 (1- n))) limit) (list (concat "  " (string-join chips " "))))
     (t (list (concat "  " (string-trim-right (romacs-ui-fit-chips (mapcar (lambda (c) (concat c " ")) chips) (- limit 2)))))))))

(defun library-ui--continue-card (item card-width idx cols)
  "Build a `romacs-ui-cards' card plist for Continue ITEM at IDX (COLS per row)."
  (let* ((type (plist-get item :type)) (title (or (plist-get item :title) (plist-get item :path) ""))
         (where (string-join (delq nil (list (library-place-text item) (library-ui--ago (plist-get item :opened)))) " · "))
         (prog (library-progress item)))
    (list :cover (plist-get item :cover)
          :lines (delq nil (list (propertize (string-trim (concat (library-ui--icon type 'library-ui-muted) " "
                                                                  (upcase (library-type-get type :label)))) 'face 'library-ui-muted)
                                 (propertize title 'face 'bold)
                                 (if (string-empty-p where) " " (propertize where 'face 'library-ui-muted))
                                 (and (numberp prog) (library-ui--progress-bar prog (max 8 (- card-width 4))))))
          :props (list 'library-ui-stop (list :kind 'card :idx idx :card-row (/ idx cols) :card-col (mod idx cols) :item item)
                       'keymap library-ui--mouse-map 'mouse-face 'highlight 'pointer 'hand 'help-echo (format "Resume %s" title)))))

(defun library-ui--subject-lines (tags width)
  "Lay top TAGS (`((NAME . COUNT) ...)') into columns via `romacs-grid-pages'."
  (when tags
    (let* ((shown (seq-take tags library-ui-subjects-limit)) (usable (max 20 (- width 4)))
           (cols (max 1 (min 4 (length shown) (/ usable 24))))
           (cell-w (/ (- usable (* (1- cols) romacs-grid-gap)) cols))
           (chunks (romacs-grid-chunks shown (max 1 (ceiling (length shown) cols)) nil (lambda (_ _) cell-w)))
           (blocks (cl-loop for chunk in chunks for c from 0 collect
                            (cl-loop for (name . cnt) in chunk
                                     for cs = (library-ui--count cnt)
                                     for fit = (romacs-grid-cut name (max 6 (- cell-w (length cs) 2)))
                                     for q = (library-ui--field-query "tag" name)
                                     for sp = (propertize (make-string (max 1 (- cell-w (string-width fit) (length cs))) ?\s)
                                                          'romacs-grid-align (- cell-w (length cs))
                                                          'romacs-grid-align-offset (if (= c 0) 2 0))
                                     for cell = (library-ui--stop (concat (propertize fit 'face 'default) sp
                                                                          (propertize cs 'face 'library-ui-muted))
                                                                  'subject :query q :help (format "Filter by %s" q))
                                     collect (if (= c 0) (concat "  " cell) cell)))))
      (car (romacs-grid-pages blocks nil (+ usable 2) (list (length blocks)))))))

(defun library-ui--quiet-sources-line (sources type-counts width)
  "Return one quiet sources line if SOURCES tell more than TYPE-COUNTS, else nil."
  (let ((names (cl-loop for (ty . _) in type-counts
                        nconc (list (downcase (library-type-get ty :label)) (downcase (library-type-get ty :plural))))))
    (when (cl-some (lambda (pair) (not (member (downcase (car pair)) names))) sources)
      (let* ((parts (cl-loop for (name . cnt) in sources for q = (library-ui--field-query "in" name)
                             collect (library-ui--stop (propertize (format "%s %s" name (library-ui--count cnt)) 'face 'library-ui-muted)
                                                       'source :query q :help (format "Browse %s" name))))
             (line (concat "  " (propertize "Sources: " 'face 'library-ui-muted)
                           (string-join parts (propertize " · " 'face 'library-ui-muted)))))
        (if (> (string-width line) (- width 2)) (romacs-truncate line (- width 2)) line)))))

;;;; Result rows & preview card

(defun library-ui--row-ctx (words width)
  "Precompute per-page formatting context for result rows of WIDTH."
  (let* ((show-tags (>= width 66)) (show-year (>= width 44))
         (tag-room (if show-tags (max 12 (min 34 (/ width 3))) 0))
         (year-col (cond (show-tags (- width tag-room 8)) (show-year (- width 8)) (t (- width 3))))
         (ws (cl-remove-if (lambda (w) (or (not (stringp w)) (string-empty-p w))) words)))
    (list :re (and ws (regexp-opt (mapcar #'downcase ws))) :words words :width width
          :show-tags show-tags :show-year show-year :tag-room tag-room :title-room (max 10 (- year-col 7))
          :year-sp (propertize " " 'display `(space :align-to ,year-col))
          :tag-sp (propertize " " 'display `(space :align-to ,(+ year-col 7)))
          :icons (make-hash-table :test #'eq) :tags (make-hash-table :test #'equal))))

(defun library-ui--result-row (item words width &optional ctx)
  "Format a single plain result line for ITEM matching WORDS in WIDTH."
  (let* ((ctx (or ctx (library-ui--row-ctx words width))) (type (plist-get item :type)) (icons (plist-get ctx :icons))
         (icon (or (gethash type icons)
                   (puthash type (let ((s (library-ui--icon type 'romacs-ui-accent))) (if (string-empty-p s) " " s)) icons)))
         (title (library-ui--highlight-matches (or (plist-get item :title) (plist-get item :path) "") words (plist-get ctx :re)))
         (tr (plist-get ctx :title-room))
         (fit (if (and (= (length title) (string-bytes title)) (<= (length title) tr)) title
                (if (> (string-width title) tr) (romacs-truncate title tr) title)))
         (year (plist-get item :year)) (tags (and (plist-get ctx :show-tags) (plist-get item :tags)))
         (cache (plist-get ctx :tags))
         (chips (and tags (romacs-ui-fit-chips
                           (mapcar (lambda (tg) (or (gethash tg cache) (puthash tg (concat (romacs-ui-tag tg :on nil) " ") cache))) tags)
                           (plist-get ctx :tag-room)))))
    (concat "   " icon "  " fit
            (if (and (integerp year) (plist-get ctx :show-year))
                (concat (plist-get ctx :year-sp) (propertize (number-to-string year) 'face 'library-ui-muted)) "")
            (if (and chips (not (string-empty-p chips))) (concat (plist-get ctx :tag-sp) chips) ""))))

(defun library-ui--backlinks-line (item width)
  "Build the Gnosis backlinks line for ITEM within WIDTH, or nil."
  (when-let* ((id (plist-get item :id)) (data (run-hook-with-args-until-success 'library-backlinks-functions id)))
    (let* ((nodes (plist-get data :nodes)) (themata (plist-get data :themata)) (titles (plist-get data :titles))
           (chips (delq nil (list (and nodes (romacs-ui-tag (format "%d %s" (length nodes) (if (= (length nodes) 1) "note" "notes")) :look 'success))
                                  (and themata (romacs-ui-tag (format "%d %s" (length themata) (if (= (length themata) 1) "card" "cards")) :look 'warning))))))
      (when chips
        (let* ((prefix (string-join chips " ")) (names (and titles (string-join titles ", ")))
               (room (max 8 (- width 10 (string-width prefix)))))
          (if (and names (not (string-empty-p names))) (concat prefix "  " (romacs-truncate names room)) prefix))))))

(defun library-ui--preview-card (item width)
  "Build a `romacs-ui-card' string previewing ITEM within WIDTH."
  (let* ((type (plist-get item :type))
         (icon-spec (if (eq library-icons 'emoji) (library-ui--icon type) (library-type-get type :icon)))
         (year (plist-get item :year)) (tags (plist-get item :tags))
         (meta (string-join (delq nil (list (and (integerp year) (number-to-string year))
                                            (plist-get item :source) (and tags (string-join tags ", ")))) " · "))
         (place (library-place-text item)) (prog (library-progress item))
         (backlinks (library-ui--backlinks-line item width))
         (body (delq nil (list (plist-get item :cover)
                               (and (not (string-empty-p meta)) (propertize meta 'face 'library-ui-muted))
                               (cond ((plist-get item :done) (propertize "Finished" 'face 'romacs-ui-success))
                                     (place (concat "Left at " place)))
                               (and (numberp prog) (library-ui--progress-bar prog (min 36 (max 10 (- width 12)))))
                               (and backlinks (concat "\n" backlinks))))))
    (romacs-ui-card (if body (string-join body "\n") " ")
                    :head (romacs-ui-card-head (or (plist-get item :title) (plist-get item :path) "") :look 'accent :icon icon-spec)
                    :footer (romacs-key-hints '((library-ui-open . "open") (library-ui-cite . "cite")
                                                (library-ui-done . "done") (library-ui-tag . "tag"))
                                              'romacs-ui-card-note (max 20 (- width 8)))
                    :look 'accent :id 'library-preview)))

(defun library-ui--status-line (query parsed count more)
  "Build the status and unknown-field line for Results view."
  (let* ((unk (cl-loop for sp in (plist-get parsed :unknown)
                       when (and (consp sp) (<= 0 (car sp) (cdr sp) (length query)))
                       collect (substring query (car sp) (cdr sp))))
         (warn (and unk (propertize (format "Unknown: %s (ignored — try type:, tag:, year:, is:, in:)" (string-join unk ", "))
                                    'face 'romacs-ui-warning)))
         (cnt (cond ((and count (= count 0) (not more)) "No matching items")
                    ((and count (not more)) (format "%s %s" (library-ui--count count) (if (= count 1) "result" "results")))
                    (more (format "%s+ results" (library-ui--count (or count 0)))) (t ""))))
    (concat "  " (if (string-empty-p cnt) "" (propertize cnt 'face 'library-ui-muted))
            (if (and warn (not (string-empty-p cnt))) "  ·  " "") (or warn ""))))

;;;; Home view & 2D stop grid

(defun library-ui--body-width ()
  "Body width in columns of the narrowest window showing `*Library*'."
  (let* ((wins (romacs-list-windows (current-buffer))) (amt (bound-and-true-p text-scale-mode-amount))
         (scale (if (and (bound-and-true-p text-scale-mode) (numberp amt) (/= amt 0))
                    (expt (or (bound-and-true-p text-scale-mode-step) 1.2) amt) 1.0)))
    (if wins (max 16 (floor (/ (apply #'min (mapcar #'window-body-width wins)) scale)))
      (romacs-list-columns (current-buffer)))))

(defun library-ui--index-home ()
  "Index Home `library-ui-stop' spans into a 2D vector and stamp `:row'/`:col'."
  (let ((rows nil) (cur-key nil) (cur nil) (cards (make-hash-table :test #'eql)) (at (point-min)) (inhibit-read-only t))
    (cl-flet ((flush ()
                (when cur
                  (let ((vec (vconcat (nreverse cur))) (r (length rows)))
                    (dotimes (c (length vec))
                      (let ((st (aref vec c)))
                        (plist-put st :row r) (plist-put st :col c)
                        (unless (eq (plist-get st :kind) 'card)
                          (put-text-property (plist-get st :beg) (plist-get st :end) 'library-ui-stop st))))
                    (push vec rows) (setq cur nil cur-key nil)))))
      (with-silent-modifications
        (while (setq at (text-property-not-all at (point-max) 'library-ui-stop nil))
          (let* ((next (next-single-property-change at 'library-ui-stop nil (point-max)))
                 (prop (get-text-property at 'library-ui-stop)) (kind (plist-get prop :kind)) (card-p (eq kind 'card)))
            (unless (eq kind 'filter)
              (if-let* ((card-p) (existing (gethash (plist-get prop :idx) cards)))
                  (put-text-property at next 'library-ui-stop existing)
                (let ((key (if card-p (cons 'card (plist-get prop :card-row))
                             (cons 'line (save-excursion (goto-char at) (pos-bol)))))
                      (st (append (list :beg at :end next :row 0 :col 0) prop)))
                  (unless (equal key cur-key) (flush) (setq cur-key key))
                  (when card-p
                    (puthash (plist-get prop :idx) st cards)
                    (plist-put st :row-beg (or (previous-single-property-change (1+ at) 'romacs-block) at))
                    (plist-put st :row-end (or (next-single-property-change at 'romacs-block) (point-max)))
                    (put-text-property at next 'library-ui-stop st))
                  (push st cur))))
            (setq at next)))
        (flush)))
    (vconcat (nreverse rows))))

(defun library-ui--home-stop ()
  "Return the currently active Home stop plist, syncing to point."
  (when (and (string-empty-p library-ui--query) library-ui--home-grid (> (length library-ui--home-grid) 0))
    (let ((at-pt (get-text-property (point) 'library-ui-stop)))
      (if (and at-pt (not (eq (plist-get at-pt :kind) 'filter)) (integerp (plist-get at-pt :row)))
          (progn (setq library-ui--home-pos (cons (plist-get at-pt :row) (plist-get at-pt :col))) at-pt)
        (when-let* ((pos library-ui--home-pos)
                    (r (min (max 0 (car pos)) (1- (length library-ui--home-grid))))
                    (row (aref library-ui--home-grid r))
                    (c (min (max 0 (cdr pos)) (1- (length row)))))
          (setq library-ui--home-pos (cons r c)) (aref row c))))))

(defun library-ui--home-goto (row col &optional keep-pref)
  "Move Home selection to `(ROW . COL)', clamping cleanly."
  (when (and library-ui--home-grid (> (length library-ui--home-grid) 0))
    (let* ((r (min (max 0 row) (1- (length library-ui--home-grid))))
           (stops (aref library-ui--home-grid r)) (c (min (max 0 col) (1- (length stops)))))
      (setq library-ui--home-pos (cons r c))
      (unless keep-pref (setq library-ui--home-col c))
      (goto-char (plist-get (aref stops c) :beg))
      (library-ui--sync-selection))))

(defun library-ui--render-home (&optional keep-pos)
  "Render the calm Home view directly in `*Library*'."
  (let ((prev-pos (and keep-pos library-ui--home-pos)))
    (setq library-ui--home-grid nil library-ui--home-pos nil)
    (romacs-list-rows-show (romacs-rows-sequence []))
    (library-ui--clear-overlays t t)
    (let* ((width (library-ui--body-width))
           (continue (and (> library-ui--total 0) (library-continue library-ui-continue-limit)))
           (inhibit-read-only t))
      (setq library-ui--result-meta nil romacs-list-drawn-width (romacs-list-columns (current-buffer)))
      (with-silent-modifications
        (erase-buffer)
        (insert "\n" (library-ui--search-line "" nil width) "\n\n")
        (if (= library-ui--total 0)
            (insert "\n" (romacs-ui-card
                          (concat "No items in your library yet.\n\nAdd a folder to " (propertize "library-sources" 'face 'bold)
                                  ":\n  " (propertize "(add-to-list 'library-sources '(\"Books\" :type book :folder \"~/Books\"))" 'face 'romacs-ui-accent)
                                  "\n\n" (romacs-key-hint "Then press \\[library-ui-refresh] to scan, or \\[library-ui-add] to add one item." 'library-ui-muted))
                          :head (romacs-ui-card-head "Your library is empty" :look 'info :icon 'library) :look 'info :id 'library-empty) "\n")
          (let ((types (plist-get library-ui--counts :types))
                (tags (plist-get library-ui--counts :tags))
                (sources (plist-get library-ui--counts :sources)))
            (dolist (line (library-ui--type-chip-lines types library-ui--total width)) (insert line "\n"))
            (when continue
              (let* ((layout (romacs-ui-cards-layout (length continue) width 2 2 28 42 3))
                     (cards (cl-loop for item in continue for i from 0 collect (library-ui--continue-card item (cdr layout) i (car layout)))))
                (insert "\n  " (propertize "Continue" 'face 'library-ui-heading)
                        (propertize (format "  %d\n\n" (length continue)) 'face 'library-ui-muted)
                        (romacs-ui-cards cards :width width :gap 2 :left 2 :min-width 28 :max-width 42 :max-columns 3 :id 'continue) "\n")))
            (when tags
              (insert "\n  " (propertize "Subjects" 'face 'library-ui-heading)
                      (propertize (format "  %s\n\n" (library-ui--count (length tags))) 'face 'library-ui-muted))
              (dolist (line (library-ui--subject-lines tags width)) (insert line "\n")))
            (when-let* ((src (library-ui--quiet-sources-line sources types width))) (insert "\n" src "\n")))))
      (setq library-ui--home-grid (library-ui--index-home))
      (if (zerop (length library-ui--home-grid))
          (goto-char (point-min))
        (let ((card-r (cl-loop for r below (length library-ui--home-grid)
                               when (eq (plist-get (aref (aref library-ui--home-grid r) 0) :kind) 'card) return r)))
          (if prev-pos (library-ui--home-goto (car prev-pos) (cdr prev-pos))
            (library-ui--home-goto (or card-r 0) 0)))))))

;;;; Results view over `romacs-list-rows' & `library-rows'

(defun library-ui--ask-slice (inner view anchor n land query parsed ctx buf)
  "Ask INNER for ANCHOR, keeping Results search bar and status attached."
  (let* ((wins (and (buffer-live-p buf) (romacs-list-windows buf)))
         (cap (if (eq anchor 'first) (min n (if wins (+ 6 (apply #'max (mapcar #'window-body-height wins))) 45)) n))
         (page (romacs-rows-ask inner view anchor cap land))
         (raw (and (romacs-rows-page-p page) (plist-get page :rows)))
         (more (and (romacs-rows-page-p page) (plist-get page :more))) (stamp (plist-get page :stamp))
         (w (plist-get ctx :width))
         (wrapped (mapcar (lambda (r)
                            (let ((it (library-row-item r)))
                              (vector (or (plist-get it :path) (car r)) (library-ui--result-row it (plist-get ctx :words) w ctx) it r)))
                          raw))
         (first-p (or (eq anchor 'first) (and (eq (car-safe anchor) 'after) (null (cadr anchor)))))
         (mk-hdr (lambda (cnt)
                   (list (vector '(chrome top) "") (vector '(chrome search) (library-ui--search-line query parsed w))
                         (vector '(chrome gap1) "") (vector '(chrome status) (library-ui--status-line query parsed cnt more))
                         (vector '(chrome gap2) "")))))
    (cond
     ((and first-p (null wrapped) more (plist-get page :last))
      (list :rows nil :first '(header . 0) :last (cons 'sql (plist-get page :last)) :less nil :more t :stamp stamp))
     (first-p
      (let* ((cnt (length wrapped))
             (all (append (funcall mk-hdr cnt)
                          (or wrapped (list (vector '(chrome empty)
                                                    (propertize "   No matching items. Press / to edit the query or ^ for Home." 'face 'library-ui-muted)))))))
        (when (buffer-live-p buf) (with-current-buffer buf (setq library-ui--result-meta (cons cnt more))))
        (list :rows all :first '(header . 0) :last (if wrapped (cons 'sql (plist-get page :last)) `(header . ,(1- (length all))))
              :less nil :more more :stamp stamp)))
     (t
      (let ((hdr (and (not (plist-get page :less)) (or (eq anchor 'last) (eq (car-safe anchor) 'before))
                      (funcall mk-hdr (and (not more) (length wrapped))))))
        (list :rows (if hdr (append hdr wrapped) wrapped) :first (if hdr '(header . 0) (cons 'sql (plist-get page :first)))
              :last (cons 'sql (plist-get page :last)) :less (unless hdr (plist-get page :less)) :more more :stamp stamp))))))

(defun library-ui--render-results (&optional keep)
  "Render Results view for `library-ui--query' via `romacs-list-rows'."
  (let* ((width (library-ui--body-width)) (parsed (library-query library-ui--query))
         (inner (library-rows parsed)) (ctx (library-ui--row-ctx (plist-get parsed :words) width))
         (inner-key (romacs-rows-source-key inner)) (buf (current-buffer)) (query library-ui--query)
         (src (romacs-rows-source
               (lambda (view anchor n land)
                 (if-let* ((ia (pcase anchor ((or 'first `(at (chrome . ,_) . ,_)) 'first)
                                      (`(,(and d (or 'after 'before 'at)) ,id sql . ,k) `(,d ,id . ,k)) ('last 'last))))
                     (library-ui--ask-slice inner view ia n land query parsed ctx buf)
                   (list :rows nil :first '(header . 0) :last '(header . 0) :less nil :more nil)))
               :filters t
               :key (lambda (row first idx)
                      (if (and (stringp (aref row 0)) (> (length row) 3))
                          (cons 'sql (and inner-key (funcall inner-key (aref row 3) first idx))) (cons 'header idx)))
               :current (lambda (stamp read) (romacs-rows-current-p inner stamp read)))))
    (setq library-ui--home-grid nil library-ui--home-pos nil
          romacs-list-rows-columns '(("Row" 1 nil)) romacs-list-rows-limit library-ui-filter-limit)
    (library-ui--clear-overlays t)
    (romacs-list-rows-show src nil keep)))

;;;; Selection & Preview card

(defun library-ui--drop-inline-preview ()
  "Remove inline preview card text from the buffer, if present."
  (when-let* ((m (car library-ui--inline-preview)) (pos (and (markerp m) (marker-position m))))
    (let ((inhibit-read-only t)) (when (<= pos (point-max)) (with-silent-modifications (delete-region pos (point-max)))))
    (set-marker m nil))
  (setq library-ui--inline-preview nil))

(defun library-ui--clear-overlays (&optional inline popup)
  "Delete selection overlays, and optionally INLINE preview and floating POPUP."
  (when (overlayp library-ui--sel-ov) (delete-overlay library-ui--sel-ov))
  (mapc #'delete-overlay library-ui--sel-inner-ovs)
  (setq library-ui--sel-ov nil library-ui--sel-inner-ovs nil)
  (when inline (library-ui--drop-inline-preview))
  (when popup
    (when (buffer-live-p (cdr library-ui--preview-popup)) (romacs-layer-hide (cdr library-ui--preview-popup)))
    (when library-ui--preview-popup (setcar library-ui--preview-popup nil))))

(defun library-ui--current-item ()
  "Return the Library item plist at point, or nil."
  (if (string-empty-p library-ui--query)
      (when-let* ((stop (library-ui--home-stop)) ((eq (plist-get stop :kind) 'card))) (plist-get stop :item))
    (when-let* ((row (romacs-list-row)) (cells (plist-get row :cells)) ((vectorp cells)) ((stringp (aref cells 0))))
      (or (and (> (length cells) 2) (aref cells 2)) (library-item (aref cells 0))))))

(defun library-ui--inline-preview-p ()
  "Whether Results view shows the preview card inline below results."
  (and library-ui-preview (not (string-empty-p library-ui--query)) library-ui--result-meta
       (not (cdr library-ui--result-meta)) (<= 1 (or (car library-ui--result-meta) 0) library-ui-inline-preview-max)))

(defun library-ui--sync-preview (item)
  "Sync inline and floating preview cards for ITEM."
  (if (not (and item (library-ui--inline-preview-p))) (library-ui--drop-inline-preview)
    (let ((path (plist-get item :path)))
      (unless (and (equal path (cdr library-ui--inline-preview))
                   (markerp (car library-ui--inline-preview)) (marker-position (car library-ui--inline-preview)))
        (library-ui--drop-inline-preview)
        (save-excursion
          (goto-char (point-max))
          (let ((inhibit-read-only t) (start (point)))
            (with-silent-modifications (insert "\n\n" (propertize (library-ui--preview-card item (library-ui--body-width)) 'library-ui-preview t) "\n"))
            (setq library-ui--inline-preview (cons (copy-marker start) path)))))))
  (let ((buf (cdr library-ui--preview-popup)))
    (if (not (and (car library-ui--preview-popup) item (display-graphic-p) (not noninteractive)))
        (when (buffer-live-p buf) (romacs-layer-hide buf))
      (let* ((win (or (get-buffer-window (current-buffer) t) (selected-window)))
             (width (max 36 (min 84 (- (window-body-width win) 4))))
             (buf (if (buffer-live-p buf) buf (setcdr library-ui--preview-popup (get-buffer-create " *library-preview*"))))
             (card (library-ui--preview-card item width)))
        (with-current-buffer buf
          (let ((inhibit-read-only t)) (erase-buffer) (setq-local cursor-type nil truncate-lines t) (insert "\n" card "\n")))
        (romacs-layer-show buf `(window-bottom ,win) :kind 'card :columns width)))))

(defun library-ui--sync-selection (&rest _)
  "Sync selection highlight and preview card for Home or Results."
  (when (derived-mode-p 'library-ui-mode)
    (mapc #'delete-overlay library-ui--sel-inner-ovs)
    (setq library-ui--sel-inner-ovs nil)
    (cl-flet ((put-sel (beg end prio blk)
                (if (overlayp library-ui--sel-ov) (move-overlay library-ui--sel-ov beg end)
                  (setq library-ui--sel-ov (make-overlay beg end)))
                (overlay-put library-ui--sel-ov 'priority prio)
                (overlay-put library-ui--sel-ov 'romacs-block blk)))
      (if (string-empty-p library-ui--query)
          (if-let* ((stop (library-ui--home-stop)))
              (pcase (plist-get stop :kind)
                ('card (let ((rb (plist-get stop :row-beg)))
                         (put-sel rb (plist-get stop :row-end) -40
                                  (romacs-ui-cards-highlight (get-text-property rb 'romacs-block) (plist-get stop :card-col)))))
                ('chip (put-sel (plist-get stop :beg) (plist-get stop :end) -30
                                (romacs-ui-row-box 'library-sel (romacs-ui-selected-face) :edge t :extent 'inline :radius 9 :bleed '(0 . -2))))
                (_ (put-sel (plist-get stop :beg) (plist-get stop :end) -30
                            (romacs-ui-row-box 'library-sel (romacs-ui-selected-face) :edge t :extent 'inline :bleed '(5 . -1)))))
            (library-ui--clear-overlays))
        (if (not (stringp (plist-get (romacs-list-row) :id)))
            (library-ui--clear-overlays)
          (let* ((bol (pos-bol)) (eol (min (point-max) (1+ (pos-eol)))) (at bol)
                 (sel (romacs-ui-row-box 'library-sel (romacs-ui-selected-face) :edge t :left 2 :inset-right 2 :bleed '(0 . -1))))
            (put-sel bol eol -40 sel)
            (while (setq at (text-property-not-all at eol 'romacs-block nil))
              (let* ((next (next-single-property-change at 'romacs-block nil eol))
                     (inner (get-text-property at 'romacs-block))
                     (nested (if (eq (car-safe inner) 'romacs-block) (list sel inner) (cons sel inner))))
                (when (<= (length nested) 4)
                  (let ((ov (make-overlay at next)))
                    (overlay-put ov 'priority -30) (overlay-put ov 'romacs-block nested)
                    (push ov library-ui--sel-inner-ovs)))
                (setq at next)))))))
    (library-ui--sync-preview (library-ui--current-item))))

;;;; Completion table

(defun library-ui--complete-table ()
  "Return a completion table backed by `library-query-complete'."
  (let ((meta (make-hash-table :test #'equal)))
    (lambda (string pred action)
      (pcase-let* ((`(,beg ,end ,cands) (library-query-complete string (length string)))
                   (beg (or beg (length string))) (end (or end (length string))) (values (mapcar #'car cands)))
        (pcase action
          ('metadata
           `(metadata (category . library-query) (display-sort-function . identity)
                      (affixation-function . ,(lambda (cs)
                                                (let ((mw (apply #'max 0 (mapcar #'string-width cs))))
                                                  (mapcar (lambda (c)
                                                            (pcase-let* ((`(,cnt . ,ic) (gethash c meta)) (g (library-ui--icon ic 'romacs-ui-accent)))
                                                              (list c (if (string-empty-p g) "  " (concat g " "))
                                                                    (if (integerp cnt) (concat (make-string (+ 2 (- mw (string-width c))) ?\s)
                                                                                               (propertize (library-ui--count cnt) 'face 'completions-annotations)) ""))))
                                                          cs))))))
          (`(boundaries . ,suffix) `(boundaries ,beg . ,(or (string-match-p "[[:space:]]" suffix) (length suffix))))
          (_ (clrhash meta) (dolist (e cands) (puthash (car e) (cons (cadr e) (caddr e)) meta))
             (let ((tok (substring string beg (min end (length string)))))
               (pcase action ('nil (if (member tok values) t tok))
                             ('t (if pred (seq-filter pred values) values))
                             ('lambda (and (member tok values) t))))))))))

(defun library-ui--complete-style-try (string _table _pred point) "Keep STRING." (cons string point))
(defun library-ui--complete-style-all (string table pred point)
  "Return every candidate TABLE computes for STRING's token at POINT."
  (let* ((before (substring string 0 point)) (all (all-completions before table pred)))
    (when all (nconc all (car (completion-boundaries before table pred ""))))))

(add-to-list 'completion-styles-alist '(library-ui--complete-style library-ui--complete-style-try library-ui--complete-style-all "Library tokens."))
(add-to-list 'completion-category-defaults '(library-query (styles library-ui--complete-style)))

;;;; Navigation, filtering & commands

(defun library-ui--stop-p (row)
  "Whether row motion stops on Results ROW."
  (stringp (cond ((vectorp row) (aref row 0)) ((listp row) (plist-get row :id)))))

(defun library-ui--load-counts ()
  "Refresh cached unfiltered counts (constant cost in core)."
  (let ((types (library-count-by 'type)))
    (setq library-ui--counts (list :types types :tags (library-count-by 'tag) :sources (library-count-by 'source))
          library-ui--total (cl-loop for (_ . cnt) in types sum cnt))))

(defun library-ui--set-query (query &optional keep)
  "Switch `*Library*' to QUERY (empty string for Home)."
  (setq library-ui--query (string-trim (or query "")))
  (if (string-empty-p library-ui--query) (library-ui--render-home keep) (library-ui--render-results keep))
  (force-mode-line-update))

(defun library-ui-filter ()
  "Filter the Library live with completion for `type:', `tag:', `is:', `in:'."
  (interactive nil library-ui-mode)
  (let* ((buf (current-buffer)) (before library-ui--query) (shown before) (done nil)
         (apply-live (lambda (text)
                       (when (buffer-live-p buf)
                         (with-current-buffer buf
                           (let ((trimmed (string-trim text)))
                             (unless (equal trimmed shown) (setq shown trimmed) (library-ui--set-query trimmed))))))))
    (unwind-protect
        (let ((res (minibuffer-with-setup-hook
                       (lambda ()
                         (setq-local romacs-complete-preselect 'prompt)
                         (add-hook 'post-command-hook
                                   (lambda () (with-demoted-errors "Library filter: %S" (funcall apply-live (minibuffer-contents-no-properties))))
                                   nil t))
                     (let ((romacs-complete-position 'window) (romacs-complete-count-format nil))
                       (completing-read "Library: " (library-ui--complete-table) nil nil before 'library-ui-query-history)))))
          (funcall apply-live res) (setq done t))
      (unless done (funcall apply-live before)))))

(defun library-ui-home () "Return to Home." (interactive nil library-ui-mode) (library-ui--load-counts) (library-ui--set-query ""))
(defun library-ui-down (&optional n)
  "Move down N rows (keeping column on Home, stepping rows in Results)."
  (interactive "p" library-ui-mode)
  (if (string-empty-p library-ui--query) (when library-ui--home-pos (library-ui--home-goto (+ (car library-ui--home-pos) (or n 1)) library-ui--home-col t))
    (romacs-list-next (or n 1))))
(defun library-ui-up (&optional n)
  "Move up N rows (keeping column on Home, stepping rows in Results)."
  (interactive "p" library-ui-mode)
  (if (string-empty-p library-ui--query) (when library-ui--home-pos (library-ui--home-goto (- (car library-ui--home-pos) (or n 1)) library-ui--home-col t))
    (romacs-list-previous (or n 1))))
(defun library-ui-right (&optional n)
  "Move right N cells, chips, or cards on Home."
  (interactive "p" library-ui-mode)
  (when (and (string-empty-p library-ui--query) library-ui--home-pos)
    (library-ui--home-goto (car library-ui--home-pos) (+ (cdr library-ui--home-pos) (or n 1)))))
(defun library-ui-left (&optional n)
  "Move left N cells, chips, or cards on Home."
  (interactive "p" library-ui-mode)
  (when (and (string-empty-p library-ui--query) library-ui--home-pos)
    (library-ui--home-goto (car library-ui--home-pos) (- (cdr library-ui--home-pos) (or n 1)))))
(defun library-ui-step (&optional dir)
  "Step sequentially by DIR (1 or -1) through all stops on Home or Results."
  (interactive nil library-ui-mode)
  (let ((dir (or dir 1)))
    (if (not (string-empty-p library-ui--query)) (if (> dir 0) (romacs-list-next 1) (romacs-list-previous 1))
      (when (and library-ui--home-grid (> (length library-ui--home-grid) 0) library-ui--home-pos)
        (let* ((r (car library-ui--home-pos)) (c (+ (cdr library-ui--home-pos) dir)) (rows (length library-ui--home-grid)))
          (cond ((>= c (length (aref library-ui--home-grid r))) (library-ui--home-goto (mod (1+ r) rows) 0))
                ((< c 0) (let ((nr (mod (1- r) rows))) (library-ui--home-goto nr (1- (length (aref library-ui--home-grid nr))))))
                (t (library-ui--home-goto r c))))))))
(defun library-ui-previous-stop () "Step to previous stop." (interactive nil library-ui-mode) (library-ui-step -1))

(defun library-ui-open (&optional event)
  "Act on the chip, card, subject, source, or result row at point (or EVENT)."
  (interactive (list last-nonmenu-event) library-ui-mode)
  (when (mouse-event-p event) (posn-set-point (event-end event)))
  (let ((stop (or (get-text-property (point) 'library-ui-stop)
                  (and (string-empty-p library-ui--query) (library-ui--home-stop)))))
    (pcase (plist-get stop :kind)
      ('filter (library-ui-filter))
      ((or 'chip 'subject 'source) (library-ui--set-query (plist-get stop :query)))
      ('card (let ((it (plist-get stop :item))) (library-open (or (plist-get it :id) (plist-get it :path)))))
      (_ (if-let* ((it (library-ui--current-item))) (library-open (or (plist-get it :id) (plist-get it :path)))
           (user-error "Nothing to open here"))))))

(defun library-ui--need-item () (or (library-ui--current-item) (user-error "No library item selected")))
(defun library-ui-toggle-preview ()
  "Toggle the preview card for the selected item."
  (interactive nil library-ui-mode)
  (if (library-ui--inline-preview-p) (progn (setq library-ui-preview (not library-ui-preview)) (library-ui--sync-selection))
    (setq library-ui--preview-popup (cons (not (car library-ui--preview-popup)) (cdr library-ui--preview-popup)))
    (library-ui--sync-preview (library-ui--current-item))))
(defun library-ui-cite ()
  "Copy a `library:' Org link for the item at point."
  (interactive nil library-ui-mode)
  (let* ((it (library-ui--need-item)) (link (library-link (or (plist-get it :id) (plist-get it :path)))))
    (kill-new link) (message "Copied %s" link)))
(defun library-ui-done (&optional undo)
  "Mark the selected item done, or with UNDO mark it active."
  (interactive "P" library-ui-mode)
  (let ((it (library-ui--need-item)))
    (library-done (or (plist-get it :id) (library-id (plist-get it :path))) undo) (library-ui--redraw t)))
(defun library-ui-tag (add remove)
  "Add tags ADD and remove tags REMOVE on the selected item."
  (interactive (progn (library-ui--need-item)
                      (list (split-string (read-string "Add tags (space-separated): ") nil t)
                            (split-string (read-string "Remove tags (space-separated): ") nil t)))
               library-ui-mode)
  (let ((it (library-ui--need-item)))
    (library-tag (or (plist-get it :id) (library-id (plist-get it :path))) add remove) (library-ui--redraw t)))
(defun library-ui-add (path title &optional type)
  "Add PATH (file, folder, or URL) with TITLE and optional TYPE."
  (interactive (list (read-string "File, folder, or URL: ") (read-string "Title: ")
                     (let ((c (completing-read "Type (optional): " (mapcar (lambda (e) (symbol-name (car e))) library-types) nil nil)))
                       (unless (string-empty-p c) (intern c))))
               library-ui-mode)
  (apply #'library-add (if (string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*:" path) path (expand-file-name path))
         title (and type (list :type type)))
  (library-ui--redraw t))
(defun library-ui-refresh () "Refresh Library sources." (interactive nil library-ui-mode) (library-refresh) (message "Refreshing library sources..."))
(defun library-ui--redraw (&optional _changed) (library-ui--load-counts) (library-ui--set-query library-ui--query t))
(defun library-ui--on-refresh ()
  (when-let* ((buf (get-buffer "*Library*"))) (with-current-buffer buf (when (derived-mode-p 'library-ui-mode) (library-ui--redraw t)))))
(defun library-ui--teardown () (library-ui--clear-overlays t t) (when (buffer-live-p (cdr library-ui--preview-popup)) (kill-buffer (cdr library-ui--preview-popup))))

(defun library-ui--header ()
  "Header line with item count and live key hints."
  (romacs-key-hints-after
   (concat " " (propertize (format "%s items" (library-ui--count library-ui--total)) 'face 'bold) "   ")
   (append '((library-ui-open . "open") (library-ui-filter . "filter"))
           (unless (string-empty-p library-ui--query) '((library-ui-home . "home")))
           '((library-ui-toggle-preview . "preview") (library-ui-cite . "cite") (library-ui-done . "done")
             (library-ui-tag . "tag") (library-ui-refresh . "refresh") (quit-window . "quit")))
   'library-ui-muted))

;;;; Mode & entry points

(defvar-keymap library-ui-mode-map
  :doc "Keymap for `library-ui-mode'."
  :parent romacs-list-rows-mode-map
  "n" #'library-ui-down "p" #'library-ui-up
  "<remap> <next-line>" #'library-ui-down "<remap> <previous-line>" #'library-ui-up
  "<remap> <forward-char>" #'library-ui-right "<remap> <backward-char>" #'library-ui-left
  "RET" #'library-ui-open "<mouse-2>" #'library-ui-open "<follow-link>" 'mouse-face
  "/" #'library-ui-filter "^" #'library-ui-home "DEL" #'library-ui-home
  "TAB" #'library-ui-step "<backtab>" #'library-ui-previous-stop
  "v" #'library-ui-toggle-preview "c" #'library-ui-cite "d" #'library-ui-done
  "t" #'library-ui-tag "a" #'library-ui-add "g" #'library-ui-refresh "?" #'romacs-mode-menu)

(keymap-popup-annotate library-ui-mode-map
  :description "Library" :exit-key "C-g"
  :group "Find & Browse" library-ui-filter "Filter & search" library-ui-open "Open item"
  library-ui-home "Home view" library-ui-toggle-preview "Toggle preview"
  :group "Organize" library-ui-cite "Copy link" library-ui-done "Mark done"
  library-ui-tag "Edit tags" library-ui-add "Add item"
  :group "Session" library-ui-refresh "Refresh sources" quit-window "Quit")

(romacs-mode-menu-register 'library-ui-mode 'library-ui-mode-map)

(define-derived-mode library-ui-mode romacs-list-rows-mode "Library"
  "Browse, filter, and resume everything in the Romacs Library.\n\\{library-ui-mode-map}"
  :interactive nil
  (setq-local romacs-list-redraw-function #'library-ui--redraw
              romacs-list-shown-function #'library-ui--redraw
              romacs-list-filter-lighter-function #'ignore
              romacs-list-rows-filter-command #'library-ui-filter
              romacs-list-stop-function #'library-ui--stop-p
              romacs-list-empty-function (lambda () (propertize "  No matching items." 'face 'library-ui-muted))
              header-line-format '((:eval (library-ui--header))))
  (add-hook 'library-ui-mode-hook (lambda () (hl-line-mode -1)) nil t)
  (dolist (pair '((romacs-list-highlight-hook . library-ui--sync-selection)
                  (post-command-hook . library-ui--sync-selection)
                  (kill-buffer-hook . library-ui--teardown)
                  (change-major-mode-hook . library-ui--teardown)
                  (text-scale-mode-hook . library-ui--redraw)))
    (add-hook (car pair) (cdr pair) nil t))
  (add-hook 'library-refresh-hook #'library-ui--on-refresh))

;;;###autoload
(defun library-ui (&optional query)
  "Open the Romacs Library screen, optionally filtered by QUERY."
  (interactive)
  (pop-to-buffer-same-window (get-buffer-create "*Library*"))
  (unless (derived-mode-p 'library-ui-mode) (library-ui-mode))
  (library-ui--load-counts) (library-ui--set-query (or query "")))

;;;###autoload
(defun library-info-dispatch ()
  "Open the Library, Manuals, or GNU Info per `library-info-command'."
  (interactive)
  (call-interactively library-info-command))

(provide 'library-ui)
;;; library-ui.el ends here
