;;; library-ui-home.el --- Home view and 2D grid for the Library  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Home screen, theme-derived chip/tag faces, shared formatters, and 2D stop
;; navigation for `library-ui'.  Continue cards use `romacs-ui-cards'; Subjects
;; and Romacs manuals share one full-width column layout with right-aligned
;; counts.

;;; Code:

(require 'cl-lib)
(require 'hl-line)
(require 'subr-x)
(require 'library)
(require 'library-manuals)
(require 'romacs-faces)
(require 'romacs-icons-roles)
(require 'romacs-key-hint)
(require 'romacs-list)
(require 'romacs-theme)
(require 'romacs-truncate)
(require 'romacs-ui)
(require 'romacs-ui-card)
(require 'romacs-ui-faces)

(defvar romacs-chrome-faces-functions)

(defvar-keymap library-ui-home-mouse-map
  :doc "Shared click keymap for interactive Library elements, populated by `library-ui'.")

;;;; Customization, faces & constants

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

(defface library-ui-heading '((t :inherit romacs-ui-section-heading))
  "Face for Library section headings."
  :group 'library-ui)

(defface library-ui-muted '((t :inherit romacs-ui-muted))
  "Face for counts, years, places, and subtle labels."
  :group 'library-ui)

(defface library-ui-match '((t :inherit (bold romacs-ui-accent)))
  "Face for query word matches inside result titles."
  :group 'library-ui)

(defface library-ui-ignored '((t :inherit romacs-ui-muted :strike-through t))
  "Face for ignored unknown tokens in the search line."
  :group 'library-ui)

(defface library-ui-tag-surface '((t :inherit romacs-ui-surface))
  "Chip and tag surface face, derived one step stronger on light themes."
  :group 'library-ui)

(defface library-ui-chip-focus '((t :inherit romacs-ui-surface-selected))
  "Focused Home chip surface: keeps chip fill with a neutral focus border."
  :group 'library-ui)

(defface library-ui-tag-selected '((t :inherit romacs-ui-surface))
  "Tag chip surface on the selected result row, one step away from row highlight."
  :group 'library-ui)

(defface library-ui-row-selected '((t :inherit romacs-list-row))
  "Full-row calm highlight surface for the selected result row."
  :group 'library-ui)

(defun library-ui--refresh-faces (&rest _)
  "Derive Library chip, tag, and selected-row surfaces from the active theme."
  (when-let* ((bg (romacs-color-hex (face-background 'default nil t)))
              (fg (romacs-color-hex (face-foreground 'default nil t))))
    (let* ((light (romacs-ui-faces-light-p bg))
           (focus-edge (or (and (facep 'romacs-ui-surface-selected)
                                (romacs-color-hex
                                 (face-foreground 'romacs-ui-surface-selected nil t)))
                           (romacs-color-mix bg fg 0.65)))
           (active (or (and (facep 'romacs-ui-row-active)
                            (romacs-color-hex (face-background 'romacs-ui-row-active nil t)))
                       (and (facep 'hl-line)
                            (romacs-color-hex (face-background 'hl-line nil t)))
                       (romacs-color-band bg fg 1.25)))
           (fill (or (romacs-color-band bg fg (if light 1.28 1.18))
                     (romacs-color-mix bg fg (if light 0.16 0.12))))
           (sel (or (romacs-color-band active fg 1.22)
                    (romacs-color-mix active fg 0.18))))
      (romacs-faces-derive 'library-ui-row-selected (list :background active))
      (romacs-faces-derive 'library-ui-tag-surface
                           (list :background fill :foreground (romacs-color-mix fill fg 0.24)))
      (romacs-faces-derive 'library-ui-chip-focus (list :background fill :foreground focus-edge))
      (romacs-faces-derive 'library-ui-tag-selected
                           (list :background sel :foreground (romacs-color-mix sel fg 0.24))))))

(add-hook 'romacs-chrome-faces-functions #'library-ui--refresh-faces t)
(library-ui--refresh-faces)

(defconst library-ui--emojis
  '((book . "📖") (library-book . "📖") (paper . "📄") (library-paper . "📄")
    (film . "🎬") (library-film . "🎬") (series . "📺") (library-series . "📺")
    (course . "🎓") (library-course . "🎓") (audiobook . "🎧") (library-audiobook . "🎧")
    (music . "🎵") (library-music . "🎵") (manual . "📘") (library-manual . "📘")
    (web . "🌐") (library-web . "🌐") (video . "▶") (library-video . "▶")
    (library . "📚") (tag . "🏷") (search . "🔍") (scratch . "📝") (study . "🗂"))
  "Emoji counterparts for Library item types and filter categories.")

;;;; Buffer-local Home state

(defvar-local library-ui-home--grid nil "2D vector of Home stop rows.")
(defvar-local library-ui-home--pos nil "Active Home `(ROW . COL)' stop, or nil.")
(defvar-local library-ui-home--col 0 "Preferred column preserved across vertical motion.")
(defvar-local library-ui-home--sel-ov nil "Selection overlay on the active Home stop.")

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
  (replace-regexp-in-string "\\B\\(?:[0-9]\\{3\\}\\)+\\'" ",\\&" (number-to-string (or n 0))))

(defun library-ui--count-label (count &optional capped)
  "Format known result COUNT for the search line, or nil."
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

(defun library-ui--search-right (query parsed count &optional capped prompting)
  "Build right-aligned status text for the Results search bar."
  (let* ((unk (cl-loop for sp in (plist-get parsed :unknown)
                       when (and (consp sp) (<= 0 (car sp) (cdr sp) (length query)))
                       for raw = (substring query (car sp) (cdr sp))
                       unless (and prompting (library-ui--unfinished-span-p raw))
                       collect raw))
         (ign (and unk (propertize (format "%s ignored" (string-join unk ", "))
                                   'face 'library-ui-muted)))
         (cnt (library-ui--count-label count capped)))
    (cond ((and ign cnt) (concat ign (propertize " · " 'face 'library-ui-muted) cnt))
          (ign)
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
         (res (and sym (library-type-get sym :icon))))
    (cond ((null spec) "")
          ((stringp spec) spec)
          ((stringp res) res)
          ((eq library-icons 'emoji)
           (or (alist-get sym library-ui--emojis) (alist-get res library-ui--emojis)
               (romacs-icon sym face) ""))
          (t (or (romacs-icon sym face)
                 (and (symbolp res) (not (eq res sym)) (romacs-icon res face)) "")))))

(defun library-ui--field-query (field name)
  "Format FIELD:NAME query string, quoting NAME when needed."
  (if (string-match-p "[[:space:]\"]" name)
      (format "%s:%S" field name)
    (format "%s:%s" field name)))

(defun library-ui--stop (text kind &rest props)
  "Mark TEXT as an interactive stop of KIND with PROPS."
  (propertize text 'library-ui-stop (cons :kind (cons kind props))
              'keymap library-ui-home-mouse-map 'mouse-face 'highlight
              'pointer 'hand 'help-echo (plist-get props :help)))

(defun library-ui--format-query (query parsed &optional prompting placeholder)
  "Format QUERY using PARSED terms and `:unknown' spans for the search line."
  (if (string-empty-p (string-trim (or query "")))
      (if placeholder (propertize placeholder 'face 'library-ui-muted) "")
    (let ((len (length query))
          (items nil))
      (dolist (term (plist-get parsed :terms))
        (when-let* ((b (plist-get term :beg)) (e (plist-get term :end)) ((<= 0 b e len)))
          (let* ((raw (substring query b e))
                 (fld (plist-get term :field))
                 (look (if (plist-get term :not) 'warning
                         (pcase fld ("type" 'accent) ("tag" 'info) ("is" 'success) (_ 'muted)))))
            (push (cons b (if fld (romacs-ui-tag raw :look look) raw)) items))))
      (dolist (sp (plist-get parsed :unknown))
        (when (and (consp sp) (<= 0 (car sp) (cdr sp) len))
          (let ((raw (substring query (car sp) (cdr sp))))
            (push (cons (car sp)
                        (if (and prompting (library-ui--unfinished-span-p raw))
                            (romacs-ui-tag raw :look 'muted)
                          (propertize raw 'face 'library-ui-ignored)))
                  items))))
      (if items (mapconcat #'cdr (sort items (lambda (a b) (< (car a) (car b)))) " ") query))))

(defun library-ui--search-line (query parsed width &optional right-text prompting placeholder)
  "Build the rounded search bar line for QUERY and PARSED within WIDTH."
  (let* ((icon (let ((s (romacs-icon 'search 'romacs-ui-accent)))
                 (if (and s (length> s 0)) s "/")))
         (right (and (>= width 44) right-text))
         (left (concat "   " icon "  "
                       (library-ui--format-query query parsed prompting placeholder)))
         (rw (if right (string-width right) 0))
         (fit (romacs-truncate left (max 10 (- width 6 (if (> rw 0) (+ rw 3) 0)))))
         (gap (if (and right (> (- width 4 (string-width fit) rw) 2))
                  (concat (propertize " " 'display `(space :align-to ,(- width 4 rw))) right)
                "")))
    (romacs-ui-block (library-ui--stop (concat fit gap) 'filter :help "Filter library")
                     :id 'library-search :face 'romacs-ui-surface :edge t :radius 12
                     :left 2 :inset-right 2 :bleed '(0 . 7))))

(defun library-ui--highlight-matches (title words &optional regexp)
  "Return TITLE with query WORDS (or precompiled REGEXP) marked."
  (let* ((out (copy-sequence (or title "")))
         (ws (unless regexp (cl-remove-if-not (lambda (w) (and (stringp w) (length> w 0))) words)))
         (pat (or regexp (and ws (regexp-opt (mapcar #'downcase ws))))))
    (when (and pat (length> out 0))
      (let* ((folded (library-query-fold out))
             (hay (if (= (length folded) (length out)) folded (downcase out)))
             (pos 0))
        (while (string-match pat hay pos)
          (add-face-text-property (match-beginning 0) (match-end 0) 'library-ui-match nil out)
          (setq pos (match-end 0)))))
    out))

(defun library-ui--fit-title (title words room &optional regexp)
  "Fit TITLE into ROOM columns, eliding the middle for late matches."
  (let* ((raw (or title ""))
         (ws (unless regexp (cl-remove-if-not (lambda (w) (and (stringp w) (length> w 0))) words)))
         (pat (or regexp (and ws (regexp-opt (mapcar #'downcase ws))))))
    (if (<= (string-width raw) room)
        (library-ui--highlight-matches raw words pat)
      (let* ((folded (and pat (library-query-fold raw)))
             (hay (and pat (if (= (length folded) (length raw)) folded (downcase raw))))
             (found (and hay (string-match pat hay)))
             (mbeg (and found (match-beginning 0)))
             (mend (and found (match-end 0))))
        (if (or (not found) (<= (string-width (substring raw 0 mend)) (max 1 (1- room))))
            (romacs-truncate (library-ui--highlight-matches raw words pat) room)
          (let* ((head-max (min 22 (max 6 (/ room 3))))
                 (head (string-trim-right (truncate-string-to-width raw head-max)))
                 (sp (and (> (length head) 6) (cl-position ?\s head :from-end t)))
                 (prefix (if (and sp (>= sp (/ (length head) 2))) (substring head 0 sp) head))
                 (tail-room (max 8 (- room (string-width prefix) 3)))
                 (start (max (length prefix) (- mbeg (min 14 (/ tail-room 3)))))
                 (next-sp (and (> start 0) (/= (aref raw (1- start)) ?\s)
                               (cl-position ?\s raw :start start :end mbeg)))
                 (tstart (if (and next-sp (< (1+ next-sp) mbeg)) (1+ next-sp) start))
                 (tstart (if (> (string-width (substring raw tstart mend)) tail-room) mbeg tstart))
                 (tail (romacs-truncate (substring raw tstart) tail-room)))
            (library-ui--highlight-matches (concat prefix " … " tail) words pat)))))))

(defun library-ui--complete-rows (cands meta)
  "Format completion CANDS using META `(COUNT . ICON)' with right-aligned counts."
  (let* ((max-name (apply #'max 0 (mapcar #'string-width cands)))
         (cnts (mapcar (lambda (c) (if-let* ((n (car (gethash c meta))) ((integerp n)))
                                       (library-ui--count n) ""))
                       cands))
         (max-cnt (apply #'max 0 (mapcar #'string-width cnts))))
    (cl-mapcar
     (lambda (cand cnt-s)
       (let* ((role (cdr (gethash cand meta)))
              (face (if (eq role 'tag) 'romacs-ui-info 'romacs-ui-accent))
              (glyph (library-ui--icon role face))
              (pad (+ 3 (- max-name (string-width cand)) (- max-cnt (string-width cnt-s)))))
         (list cand (if (string-empty-p glyph) "   " (concat " " glyph " "))
               (if (string-empty-p cnt-s) ""
                 (concat (make-string pad ?\s) (propertize cnt-s 'face 'library-ui-muted))))))
     cands cnts)))

(defun library-ui--complete-table ()
  "Return a completion table backed by `library-query-complete'."
  (let ((meta (make-hash-table :test #'equal)))
    (lambda (string pred action)
      (pcase-let* ((`(,beg ,end ,cands) (library-query-complete string (length string)))
                   (beg (or beg (length string))) (end (or end (length string)))
                   (values (mapcar #'car cands)))
        (pcase action
          ('metadata
           `(metadata (category . library-query) (display-sort-function . identity)
                      (affixation-function . ,(lambda (cs) (library-ui--complete-rows cs meta)))))
          (`(boundaries . ,suffix)
           `(boundaries ,beg . ,(or (string-match-p "[[:space:]]" suffix) (length suffix))))
          (_
           (clrhash meta)
           (dolist (e cands) (puthash (car e) (cons (cadr e) (caddr e)) meta))
           (let ((tok (substring string beg (min end (length string)))))
             (pcase action
               ('nil (if (member tok values) t tok))
               ('t (if pred (seq-filter pred values) values))
               ('lambda (and (member tok values) t))))))))))

(defun library-ui--complete-style-try (string _table _pred point)
  "Keep STRING as typed with point at POINT."
  (cons string point))

(defun library-ui--complete-style-all (string table pred point)
  "Return every candidate TABLE computes for STRING's token at POINT."
  (when-let* ((before (substring string 0 point)) (all (all-completions before table pred)))
    (nconc all (car (completion-boundaries before table pred "")))))

(add-to-list 'completion-styles-alist
             '(library-ui--complete-style library-ui--complete-style-try
                                          library-ui--complete-style-all "Library query tokens."))
(add-to-list 'completion-category-defaults '(library-query (styles library-ui--complete-style)))

;;;; Home components

(defun library-ui-home--chip-icon (type)
  "Render TYPE icon for a Home chip, scaling emoji slightly to clear borders."
  (let ((ic (library-ui--icon type)))
    (if (and (length> ic 0)
             (or (eq library-icons 'emoji) (stringp (library-type-get type :icon))))
        (propertize ic 'face '(:height 0.85))
      ic)))

(defun library-ui-home--chip-tag (label &optional face on bleed)
  "Build a Home chip tag for LABEL with optional FACE, ON tone, and BLEED."
  (romacs-ui-block (concat " " label " ")
                   :face (or face (romacs-ui-surface-face on))
                   :edge t :radius 9 :extent 'inline :bleed (or bleed '(0 . -3))))

(defun library-ui-home--wrap-chip-rows (chips limit)
  "Wrap CHIPS into rows within LIMIT columns, adding vertical air between rows."
  (let (rows cur (w 2))
    (dolist (c chips)
      (let ((cw (string-width c)))
        (when (and cur (> (+ w 2 cw) limit))
          (push (nreverse cur) rows)
          (setq cur nil w 2))
        (setq w (+ w (if cur 2 0) cw))
        (push c cur)))
    (when cur (push (nreverse cur) rows))
    (setq rows (nreverse rows))
    (let ((last-i (1- (length rows)))
          (air (when (display-graphic-p)
                 (propertize "\u200b" 'display '(space :width (1) :height 1.3 :ascent 58)))))
      (cl-loop for row in rows for i from 0
               for spaced = (< i last-i)
               for items = (if (not spaced) row
                             (mapcar (lambda (c)
                                       (let* ((s (copy-sequence c))
                                              (b (copy-sequence
                                                  (get-text-property 0 'romacs-block s))))
                                         (plist-put (cdr b) :bleed '(0 . (-3 . -9)))
                                         (put-text-property 0 (length s) 'romacs-block b s)
                                         (put-text-property 0 (length s)
                                                            'library-ui-chip-spaced t s)
                                         s))
                                     row))
               collect (concat "  " (string-join items "  ") (if spaced (or air "") ""))))))

(defun library-ui-home--chip-lines (counts total width)
  "Build type chip lines for COUNTS and TOTAL within WIDTH."
  (let* ((all-lbl (concat (propertize "All" 'face '(bold romacs-ui-accent)) " "
                          (propertize (library-ui--count total) 'face 'library-ui-muted)))
         (all (library-ui--stop (library-ui-home--chip-tag all-lbl nil 'accent)
                                'chip :query "" :active t :help "Show all items"))
         (rest (cl-loop for (type . cnt) in counts when (> cnt 0)
                        for ic = (library-ui-home--chip-icon type)
                        for lbl = (concat (if (string-empty-p ic) "" (concat ic " "))
                                          (library-type-get type :plural) " "
                                          (propertize (library-ui--count cnt)
                                                      'face 'library-ui-muted))
                        for q = (format "type:%s" type)
                        collect (library-ui--stop
                                 (library-ui-home--chip-tag lbl 'library-ui-tag-surface) 'chip
                                 :query q :help (format "Filter by %s" q))))
         (chips (cons all rest))
         (limit (max 24 (- width 4)))
         (sum-w (apply #'+ (mapcar #'string-width chips)))
         (n (length chips)))
    (cond
     ((< width 80) (library-ui-home--wrap-chip-rows chips limit))
     ((<= (+ 2 sum-w (* 2 (max 0 (1- n)))) limit) (list (concat "  " (string-join chips "  "))))
     ((<= (+ 2 sum-w (max 0 (1- n))) limit) (list (concat "  " (string-join chips " "))))
     (t (list (concat "  " (string-trim-right
                            (romacs-ui-fit-chips (mapcar (lambda (c) (concat c " ")) chips)
                                                 (- limit 2)))))))))

(defun library-ui-home--continue-card (item card-width idx cols)
  "Build a `romacs-ui-cards' card plist for Continue ITEM at IDX (COLS per row)."
  (let* ((icon (library-ui--icon (plist-get item :type) 'romacs-ui-accent))
         (title (or (plist-get item :title) (plist-get item :path) ""))
         (head (concat (if (string-empty-p icon) "" (concat icon " "))
                       (propertize title 'face 'bold)))
         (where (string-join (delq nil (list (library-place-text item)
                                             (library-ui--ago (plist-get item :opened))))
                             " · "))
         (prog (library-progress item)))
    (list :cover (plist-get item :cover)
          :lines (delq nil (list head
                                 (if (string-empty-p where) " "
                                   (propertize where 'face 'library-ui-muted))
                                 (and (numberp prog)
                                      (romacs-ui-progress prog (max 8 (- card-width 4))))))
          :props (list 'library-ui-stop
                       (list :kind 'card :idx idx :card-row (/ idx cols)
                             :card-col (mod idx cols) :item item)
                       'keymap library-ui-home-mouse-map 'mouse-face 'highlight
                       'pointer 'hand 'help-echo (format "Resume %s" title)))))

(defun library-ui-home--auto-cols (count width)
  "Number of equal-width Home grid columns for COUNT items inside WIDTH."
  (let ((gap (if (< width 72) 3 4)))
    (max 1 (min 4 count (/ (+ (max 20 (- width 4)) gap) (+ 19 gap))))))

(defun library-ui-home--col-cell (item name-w cnt-w room kind)
  "Format one grid cell for ITEM using shared NAME-W and CNT-W within ROOM."
  (let ((fit (romacs-truncate (car item) (if (eq kind 'subject) name-w room))))
    (if (eq kind 'subject)
        (let* ((cs (library-ui--count (cdr item)))
               (pad (+ 2 (- name-w (string-width fit)) (- cnt-w (length cs))))
               (q (library-ui--field-query "tag" (car item))))
          (library-ui--stop (concat (propertize fit 'face 'default)
                                    (make-string (max 1 pad) ?\s)
                                    (propertize cs 'face 'library-ui-muted))
                            'subject :query q :help (format "Filter by %s" q)))
      (library-ui--stop (propertize fit 'face 'default) 'manual :section (cdr item)
                        :help (format "Read Romacs manual: %s" (car item))))))

(defun library-ui-home--columns (entries width kind &optional cols col-starts)
  "Lay ENTRIES into equal-width columns spanning 2..WIDTH-2.
Counts right-align at one fixed offset inside every column.
Returns `(LINES . COL-STARTS)'."
  (when entries
    (let* ((usable (max 20 (- width 4)))
           (gap (if (< width 72) 3 4))
           (c-cnt (max 1 (min (or cols (library-ui-home--auto-cols (length entries) width))
                              (length entries))))
           (col-w (max 12 (/ (- usable (* gap (max 0 (1- c-cnt)))) c-cnt)))
           (starts (vconcat (if (and col-starts (>= (length col-starts) c-cnt))
                                (seq-take col-starts c-cnt)
                              (cl-loop for i below c-cnt collect (+ 2 (* i (+ col-w gap)))))))
           (rows (max 1 (ceiling (length entries) c-cnt)))
           (chunks (cl-loop for _i below c-cnt for tail = entries then (nthcdr rows tail)
                            while tail collect (vconcat (seq-take tail rows))))
           (cnt-w (if (eq kind 'subject)
                      (cl-loop for e in entries maximize (length (library-ui--count (cdr e))))
                    0))
           (name-lim (max 8 (- col-w (if (> cnt-w 0) (+ cnt-w 3) 1))))
           (name-w (if (eq kind 'subject)
                       (max 1 (cl-loop for e in entries
                                       maximize (min (string-width (car e)) name-lim)))
                     col-w))
           (lines nil))
      (dotimes (r rows)
        (push (cl-loop for vec in chunks for i from 0
                       when (< r (length vec))
                       concat (concat (if (= i 0) "  "
                                        (propertize " " 'display
                                                    `(space :align-to ,(aref starts i))))
                                      (library-ui-home--col-cell (aref vec r) name-w cnt-w
                                                                 col-w kind)))
              lines))
      (cons (nreverse lines) (append starts nil)))))

(defun library-ui-home--sources-line (sources type-counts width)
  "Return one quiet sources line if SOURCES tell more than TYPE-COUNTS."
  (let ((names (cl-loop for (ty . _) in type-counts
                        nconc (list (downcase (library-type-get ty :label))
                                    (downcase (library-type-get ty :plural))))))
    (when (cl-some (lambda (pair) (not (member (downcase (car pair)) names))) sources)
      (let* ((parts (cl-loop for (name . cnt) in sources
                             for q = (library-ui--field-query "in" name)
                             collect (library-ui--stop
                                      (propertize (format "%s %s" name (library-ui--count cnt))
                                                  'face 'library-ui-muted)
                                      'source :query q :help (format "Browse %s" name))))
             (sep (propertize " · " 'face 'library-ui-muted)))
        (romacs-truncate (concat "  " (propertize "Sources: " 'face 'library-ui-muted)
                                 (string-join parts sep))
                         (- width 2))))))

(defun library-ui-home--empty-card ()
  "Build the neutral, padded empty-library guidance card."
  (let ((body (romacs-key-hint
               (concat "\nAdd a folder to " (propertize "library-sources" 'face 'bold)
                       " and press \\[library-ui-refresh] to scan, "
                       "or press \\[library-ui-add] to add an item.\n")
               'library-ui-muted)))
    (romacs-ui-card body
                    :head (romacs-ui-card-head "Your library is empty" :icon 'library)
                    :inset 2 :id 'library-empty)))

;;;; 2D stop grid, selection & navigation

(defun library-ui-home--index ()
  "Index Home `library-ui-stop' spans into a 2D vector and stamp `:row'/`:col'."
  (let (rows cur-key cur (cards (make-hash-table :test #'eql)) (at (point-min))
             (inhibit-read-only t))
    (cl-flet ((flush ()
                (when cur
                  (let ((vec (vconcat (nreverse cur))) (r (length rows)))
                    (dotimes (c (length vec))
                      (let ((st (aref vec c)))
                        (plist-put st :row r) (plist-put st :col c)
                        (unless (eq (plist-get st :kind) 'card)
                          (put-text-property (plist-get st :beg) (plist-get st :end)
                                             'library-ui-stop st))))
                    (push vec rows) (setq cur nil)))))
      (with-silent-modifications
        (while (setq at (text-property-not-all at (point-max) 'library-ui-stop nil))
          (let* ((next (next-single-property-change at 'library-ui-stop nil (point-max)))
                 (prop (get-text-property at 'library-ui-stop))
                 (kind (plist-get prop :kind)) (card-p (eq kind 'card)))
            (unless (eq kind 'filter)
              (if-let* ((card-p) (ex (gethash (plist-get prop :idx) cards)))
                  (put-text-property at next 'library-ui-stop ex)
                (let ((key (if card-p (cons 'card (plist-get prop :card-row))
                             (cons 'line (save-excursion (goto-char at) (pos-bol)))))
                      (st (append (list :beg at :end next :row 0 :col 0) prop)))
                  (unless (equal key cur-key) (flush) (setq cur-key key))
                  (when card-p
                    (puthash (plist-get prop :idx) st cards)
                    (plist-put st :row-beg
                               (or (previous-single-property-change (1+ at) 'romacs-block) at))
                    (plist-put st :row-end
                               (or (next-single-property-change at 'romacs-block) (point-max)))
                    (put-text-property at next 'library-ui-stop st))
                  (push st cur))))
            (setq at next)))
        (flush)))
    (vconcat (nreverse rows))))

(defun library-ui-home-stop-at ()
  "Return the active Home stop plist, syncing to point."
  (when (and library-ui-home--grid (> (length library-ui-home--grid) 0))
    (let ((at-pt (get-text-property (point) 'library-ui-stop)))
      (if (and at-pt (not (eq (plist-get at-pt :kind) 'filter)) (integerp (plist-get at-pt :row)))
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
  (when (overlayp library-ui-home--sel-ov) (delete-overlay library-ui-home--sel-ov))
  (setq library-ui-home--sel-ov nil))

(defun library-ui-home-reset ()
  "Clear Home grid state and selection overlay."
  (setq library-ui-home--grid nil library-ui-home--pos nil)
  (library-ui-home-clear-selection))

(defun library-ui-home-sync-selection ()
  "Highlight the active Home stop with a neutral, high-contrast focus border."
  (if-let* ((stop (library-ui-home-stop-at)))
      (let* ((kind (plist-get stop :kind))
             (beg (if (eq kind 'card) (plist-get stop :row-beg) (plist-get stop :beg)))
             (end (if (eq kind 'card) (plist-get stop :row-end) (plist-get stop :end)))
             (chip-bleed (if (get-text-property beg 'library-ui-chip-spaced)
                             '(0 . (-3 . -9))
                           '(0 . -3)))
             (blk (pcase kind
                    ('card (romacs-ui-cards-highlight (get-text-property beg 'romacs-block)
                                                      (plist-get stop :card-col)))
                    ('chip (romacs-ui-row-box 'library-sel
                                              (if (plist-get stop :active)
                                                  (romacs-ui-selected-face)
                                                'library-ui-chip-focus)
                                              :edge t :extent 'inline :radius 9 :bleed chip-bleed))
                    (_ (romacs-ui-row-box 'library-sel (romacs-ui-selected-face)
                                          :edge t :extent 'inline :bleed '(5 . -1))))))
        (if (overlayp library-ui-home--sel-ov)
            (move-overlay library-ui-home--sel-ov beg end)
          (setq library-ui-home--sel-ov (make-overlay beg end)))
        (overlay-put library-ui-home--sel-ov 'priority (if (eq kind 'card) -40 -30))
        (overlay-put library-ui-home--sel-ov 'romacs-block blk))
    (library-ui-home-clear-selection)))

(defun library-ui-home--goto (row col &optional keep-pref)
  "Move Home selection to `(ROW . COL)', clamping cleanly."
  (when (and library-ui-home--grid (> (length library-ui-home--grid) 0))
    (let* ((r (min (max 0 row) (1- (length library-ui-home--grid))))
           (stops (aref library-ui-home--grid r))
           (c (min (max 0 col) (1- (length stops)))))
      (setq library-ui-home--pos (cons r c))
      (unless keep-pref (setq library-ui-home--col c))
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
    (let* ((r (car library-ui-home--pos)) (c (+ (cdr library-ui-home--pos) dir))
           (rows (length library-ui-home--grid)))
      (cond ((>= c (length (aref library-ui-home--grid r)))
             (library-ui-home--goto (mod (1+ r) rows) 0))
            ((< c 0)
             (let ((nr (mod (1- r) rows)))
               (library-ui-home--goto nr (1- (length (aref library-ui-home--grid nr))))))
            (t (library-ui-home--goto r c))))))

;;;; Home renderer

(defun library-ui-home--insert-sections (counts total continue width win-height)
  "Insert chips, CONTINUE cards, Subjects, Romacs manuals, and quiet sources."
  (let* ((types (plist-get counts :types))
         (tags (plist-get counts :tags))
         (romacs (library-manuals-romacs))
         (cols (library-ui-home--auto-cols (max (length tags) (length romacs)) width))
         (col-starts nil))
    (dolist (line (library-ui-home--chip-lines types total width)) (insert line "\n"))
    (when continue
      (let* ((layout (romacs-ui-cards-layout (length continue) width 2 2 28 nil 3))
             (cards (cl-loop for it in continue for i from 0
                             collect (library-ui-home--continue-card
                                      it (cdr layout) i (car layout)))))
        (insert "\n  " (propertize "Continue" 'face 'library-ui-heading)
                (propertize (format "  %d\n\n" (length continue)) 'face 'library-ui-muted)
                (romacs-ui-cards cards :width width :gap 2 :left 2
                                 :min-width 28 :max-width nil :max-columns 3 :id 'continue))))
    (when tags
      (let* ((used (count-lines (point-min) (point-max)))
             (rom-rows (if romacs (min 4 (ceiling (length romacs) cols)) 0))
             (max-rows (max 6 (- win-height used rom-rows 4)))
             (shown (seq-take tags (max cols (* cols max-rows))))
             (rem (max 0 (- (length tags) (length shown))))
             (grid (library-ui-home--columns shown width 'subject cols)))
        (setq col-starts (cdr grid))
        (insert "\n  " (propertize "Subjects" 'face 'library-ui-heading)
                (propertize (format "  %s%s\n\n" (library-ui--count (length tags))
                                    (if (> rem 0) (format "  +%d more" rem) ""))
                            'face 'library-ui-muted))
        (dolist (line (car grid)) (insert line "\n"))))
    (when romacs
      (let ((grid (library-ui-home--columns romacs width 'manual cols col-starts)))
        (insert "\n  " (propertize "Romacs" 'face 'library-ui-heading)
                (propertize (format "  %d\n\n" (length romacs)) 'face 'library-ui-muted))
        (dolist (line (car grid)) (insert line "\n"))))
    (when-let* ((src (library-ui-home--sources-line (plist-get counts :sources) types width)))
      (insert "\n" src "\n"))))

(defun library-ui-home-render (counts total width win-height &optional _hint keep-pos)
  "Render Home in the current `*Library*' buffer for COUNTS and TOTAL."
  (let* ((prev-pos (and keep-pos library-ui-home--pos))
         (continue (and (> total 0) (library-continue library-ui-continue-limit)))
         (inhibit-read-only t))
    (library-ui-home-reset)
    (with-silent-modifications
      (erase-buffer)
      (if (= total 0)
          (insert "\n" (library-ui-home--empty-card))
        (insert "\n" (library-ui--search-line "" nil width nil nil "type:book tag:anatomy …")
                "\n\n")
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
