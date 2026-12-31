;;; library-ui-results.el --- What a Library search finds, as rows  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The rows of `library-rows' as a list's (romacs-list-rows.el), a line each:
;; an icon, the title with what was searched for in it, the place, the year
;; and the tags.  `library-ui-results-source' draws those a window shows and
;; a few more; the list asks for the rest as it needs them.

;;; Code:

(require 'library)
(require 'library-ui-look)
(require 'romacs-list-rows)
(require 'romacs-truncate)

(defvar-local library-ui-picking nil "Whether this screen is a link picker.")

(defun library-ui-results-box (row)
  "The box of ROW when selected, its own: the row left glows a while.
It is as wide as the search line, and looks as what is selected on Home."
  (romacs-ui-box :id (list 'library-row (plist-get row :id)) :face (romacs-ui-selected-face)
                 :edge t :radius 6 :left (list (romacs-ui-space 'l)) :inset-right (list (romacs-ui-space 'l)) :bleed '(0 . 0)))

(defun library-ui-results--layout (words width)
  "Where a row WIDTH columns wide has what, and the regexp of WORDS in it.
:end is the column a title ends before, sooner beside a long place.
:place is that places end before, or nil: they show where titles have 30
columns beside them."
  (let* ((single (and library-ui-picking (< width 80)))
         (tags (and (>= width 66) (if single 10 (min 34 (/ width (if library-ui-picking 4 3))))))
         (year (and (>= width 44) (- width 8 (or tags 0))))
         (place (and (>= width (if library-ui-picking 90 60)) (>= (- year 16) 36) (- year 3))))
    (list :width width :words (let ((words (seq-remove #'string-empty-p words))) (and words (regexp-opt words)))
          :tags tags :single-tag single :year year :place place
          :end (if year (- year 2) (- width 2))
          :icons (make-hash-table :test #'eq))))

;;;; A title

(defun library-ui-results--fold-spans (title)
  "Vector mapping each index of `(library-query-fold TITLE)' to (BEG . END)."
  (let ((spans nil) (i 0) (len (length title)))
    (while (< i len)
      (let ((piece (library-query-fold (substring title i (1+ i)))) (j (1+ i)))
        (while (and (< j len) (equal "" (library-query-fold (substring title j (1+ j)))))
          (setq j (1+ j)))
        (dotimes (_ (length piece)) (push (cons i j) spans))
        (setq i j)))
    (vconcat (nreverse spans))))

(defun library-ui-results--matches (title regexp)
  "TITLE with what matches REGEXP, folded, in `library-ui-match'."
  (let ((title (copy-sequence title)) (at 0) (case-fold-search nil)
        (folded (and regexp (library-query-fold title))))
    (when folded
      (let ((spans (and (/= (length folded) (length title))
                        (library-ui-results--fold-spans title))))
        (when (or (null spans) (= (length spans) (length folded)))
          (while (and (< at (length folded)) (string-match regexp folded at))
            (let ((beg (match-beginning 0)) (end (match-end 0)))
              (when (> end beg)
                (add-face-text-property
                 (if spans (car (aref spans beg)) beg)
                 (if spans (cdr (aref spans (1- end))) end)
                 'library-ui-match nil title))
              (setq at (max (1+ at) end)))))))
    title))

(defun library-ui-results--start (title room)
  "The words TITLE starts with that are kept when its middle is cut for ROOM."
  (let* ((start (string-trim-right (truncate-string-to-width title (min 22 (max 6 (/ room 3))))))
         (space (string-match-p " [^ ]*\\'" start)))
    (if (and space (>= space (/ (length start) 2))) (substring start 0 space) start)))

(defun library-ui-results--rest (title from match room)
  "TITLE's text past FROM that has MATCH, (BEG . END), and fits ROOM."
  (let* ((beg (car match)) (end (cdr match))
         (at (min beg (max from (- beg (min 14 (/ room 3))))))
         (word (if (or (= at 0) (>= at beg) (eq (aref title (1- at)) ?\s)) at
                 (1+ (or (string-search " " (substring title 0 beg) at) (1- at)))))
         (fit (- room (if (< end (length title)) 1 0)))
         (at (if (> (string-width (substring title word end)) fit) beg word)))
    (romacs-truncate (substring title at) room)))

(defun library-ui-results--title (title room regexp)
  "TITLE in ROOM columns.  What is cut is its end or, when what REGEXP finds
first would go with that, its middle."
  (let* ((marked (library-ui-results--matches title regexp))
         (beg (and (> (string-width title) room)
                   (text-property-not-all 0 (length marked) 'face nil marked)))
         (end (and beg (next-single-property-change beg 'face marked (length marked)))))
    (if (or (null beg) (< (string-width (substring title 0 end)) room))
        (if (<= (string-width title) room) marked (romacs-truncate marked room))
      (let* ((start (library-ui-results--start title room))
             (tail (- room (string-width start) 3)))
        (if (or (< beg (length start)) (< tail 8))
            (romacs-truncate marked room)
          (concat (substring marked 0 (length start)) " … "
                  (library-ui-results--rest marked (length start) (cons beg end) tail)))))))

;;;; A row

(defun library-ui-results--joined (lead title cells)
  "LEAD and TITLE, then each of CELLS, (COLUMN . TEXT) or nil, at its column.
Of plain spaces: text with a display property is drawn, and its window laid
out again, in a way that takes several times as long for each key."
  (let ((parts (list title lead)) (at (+ (string-width lead) (string-width title))))
    (dolist (cell cells)
      (when cell
        (let ((column (max (1+ at) (car cell))))
          (push (make-string (- column at) ?\s) parts)
          (push (cdr cell) parts)
          (setq at (+ column (string-width (cdr cell)))))))
    (apply #'concat (nreverse parts))))

(defvar library-ui-results--made (make-hash-table :test #'equal)
  "The boxes of some tags: many searches show the same.")

(defun library-ui-results--chip (tag)
  "TAG in a box, and a space."
  (concat (romacs-ui-tag (propertize tag 'face 'library-ui-tag) :face 'library-ui-tag-surface :edge nil :bleed '(0 . -5)) " "))

(defun library-ui-results--chips (tags layout)
  "Those of TAGS that fit in LAYOUT, or nil: short ones first, else a long one cut."
  (when-let* ((room (plist-get layout :tags)) (tags) (made library-ui-results--made)
              (tags (library-ui--short-first tags))
              (tags (if (plist-get layout :single-tag) (take 1 tags) tags)))
    (when (> (hash-table-count made) 1000) (clrhash made))
    (romacs-ui-fit-chips
     (mapcar (lambda (tag)
               (with-memoization (gethash tag made) (library-ui-results--chip tag)))
             ;; A box adds 3 columns, and the count of the others takes 4.
             (cons (romacs-truncate (car tags) (- room 3 (if (cdr tags) 4 0))) (cdr tags)))
     room)))

(defun library-ui-results--icon (spec layout &optional face)
  "The icon of SPEC, an item's type or a role, in FACE; LAYOUT keeps it."
  (with-memoization (gethash spec (plist-get layout :icons))
    (let ((icon (library-ui--icon spec (or face 'romacs-ui-accent))))
      (if (string-empty-p icon) " " icon))))

(defun library-ui-results--place (item layout)
  "Where ITEM was left, or a check mark when it is done, or nil."
  (if (plist-get item :done) (library-ui-results--icon 'library-done layout 'library-ui-muted)
    (when-let* ((place (library-ui--place-text item)))
      (let ((text (library-ui--fitting (split-string place " · ") 17)))
        (if (integerp (alist-get 'page (plist-get item :place))) text (library-ui--muted text))))))

(defun library-ui-results-line (item layout)
  "ITEM's line, as LAYOUT has it."
  (let* ((lead (concat "   " (library-ui-results--icon (plist-get item :type) layout) "  "))
         (place-end (plist-get layout :place))
         (place (and place-end (library-ui-results--place item layout)))
         (year-at (plist-get layout :year)) (year (and year-at (plist-get item :year)))
         (chips (library-ui-results--chips (plist-get item :tags) layout))
         ;; A long place takes its room from its own title alone.
         (end (if place (min (plist-get layout :end) (- place-end (string-width place) 2)) (plist-get layout :end)))
         (title (library-ui-results--title
                 (plist-get item :title) (max 10 (- end (string-width lead)))
                 (plist-get layout :words))))
    (when library-ui-picking
      (add-face-text-property 0 (length title) 'romacs-complete-name t title))
    (library-ui-results--joined
     lead (propertize title 'mouse-face 'highlight 'help-echo (if library-ui-picking "Insert link" "Open"))
     (list (and place (cons (- place-end (string-width place)) place))
           (and year (cons year-at (library-ui--muted (number-to-string year))))
           (and chips (cons (+ year-at 7) chips))))))

;;;; The rows

(defun library-ui-results--anchor (anchor)
  "ANCHOR (romacs-rows.el), of a row these name by its item's id, as one of
`library-rows'.  An item may have another path and title since it was read."
  (pcase anchor
    (`(at ,id . ,key)
     (let ((key (or (car (library--select "SELECT words, path FROM items WHERE id = ?" id)) key)))
       `(at ,(cadr key) . ,key)))
    (_ anchor)))

(defun library-ui-results--row (item layout &optional row)
  "A result for ITEM in LAYOUT, keeping its source ROW for paging when present."
  (vector (plist-get item :id) (library-ui-results-line item layout) item row))

(defun library-ui-results-recent ()
  "The last 50 unfinished items opened, newest first, or nil if none."
  (when-let* ((items (library-continue 50))
              (layout (library-ui-results--layout nil (library-ui-width))))
    (romacs-rows-sequence (vconcat (mapcar (lambda (item) (library-ui-results--row item layout)) items)))))

(defun library-ui-results-source (query)
  "The items QUERY finds as the rows of the current buffer's list, each
[ID LINE ITEM ROW], ROW being `library-rows''s."
  (let* ((items (library-rows query)) (key (romacs-rows-source-key items)) (layout nil))
    (romacs-rows-source
     (lambda (view anchor n land)
       (unless (eql (plist-get layout :width) (library-ui-width))
         (setq layout (library-ui-results--layout (plist-get query :words) (library-ui-width))))
       (let ((page (romacs-rows-ask items view (library-ui-results--anchor anchor)
                                    (min n (library-ui-height)) land)))
         (plist-put (copy-sequence page) :rows
                    (mapcar (lambda (row) (library-ui-results--row (library-row-item row) layout row))
                            (plist-get page :rows)))))
     :filters t
     :key (and key (lambda (row first index) (funcall key (aref row 3) first index)))
     :nth (lambda (view n)
            (pcase (funcall (romacs-rows-source-nth items) view n)
              (`(,path . ,key) (when-let* ((id (plist-get (library-item path) :id))) (cons id key)))))
     :current (lambda (stamp read) (romacs-rows-current-p items stamp read)))))

(defun library-ui-results-item ()
  "The item of the row at point, or nil."
  (when-let* ((row (plist-get (romacs-list-row) :cells))) (and (vectorp row) (aref row 2))))

(defun library-ui-results-count (stored held &optional all)
  "How many results there are, in words, or nil while nothing is known.
STORED is the known count, nil or `recent' for the picker.  HELD is how many
the list has.  ALL means the whole catalog in a picker."
  (pcase (if stored (cons stored t) held)
    ('nil nil)
    ('(recent . t) "recently opened")
    ((and `(,n . t) (guard all)) (format "%s %s" (romacs-grouped n) (if (= n 1) "item" "items")))
    ('(0 . t) (unless library-ui-picking "no results"))
    ('(1 . t) "1 result")
    (`(,n . ,whole) (format "%s%s results" (romacs-grouped n) (if whole "" "+")))))

(provide 'library-ui-results)
;;; library-ui-results.el ends here
