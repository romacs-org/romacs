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

(defconst library-ui-results-box
  (romacs-ui-box :id 'library-row :face 'library-ui-row-selected :rail 'romacs-ui-accent :radius 0
                 :bleed '(0 . 0))
  "The box of the selected row.")

(defun library-ui-results--layout (words width)
  "Where a row WIDTH columns wide has what, and the regexp of WORDS in it.
:end is the column every title ends before.  :place is that places end
before, or nil: they show where titles have 30 columns beside them."
  (let* ((tags (and (>= width 66) (max 12 (min 34 (/ width 3)))))
         (year (and (>= width 44) (- width 8 (or tags 0))))
         (place (and (>= width 60) (>= (- year 16) 36) (- year 3))))
    (list :width width :words (and words (regexp-opt words)) :tags tags :year year :place place
          :end (cond (place (- place 13)) (year (- year 2)) (t (- width 2)))
          :icons (make-hash-table :test #'eq))))

;;;; A title

(defun library-ui-results--matches (title regexp)
  "TITLE with what matches REGEXP, folded, in `library-ui-match'."
  (let ((title (copy-sequence title)) (at 0) (folded (and regexp (library-query-fold title))))
    ;; Folded otherwise, as decomposed accents are, no place in it is one here.
    (when (and folded (= (length folded) (length title)))
      (while (string-match regexp folded at)
        (add-face-text-property (match-beginning 0) (match-end 0) 'library-ui-match nil title)
        (setq at (match-end 0))))
    title))

(defun library-ui-results--start (title room)
  "The words TITLE starts with that are kept when its middle is cut for ROOM."
  (let* ((start (string-trim-right (truncate-string-to-width title (min 22 (max 6 (/ room 3))))))
         (space (string-match-p " [^ ]*\\'" start)))
    (if (and space (>= space (/ (length start) 2))) (substring start 0 space) start)))

(defun library-ui-results--rest (title from match room)
  "TITLE's text past FROM that has MATCH, (BEG . END), and fits ROOM."
  (let* ((at (max from (- (car match) (min 14 (/ room 3)))))
         (word (if (or (= at 0) (eq (aref title (1- at)) ?\s)) at
                 (1+ (or (string-search " " (substring title 0 (car match)) at) (1- at)))))
         (at (if (> (string-width (substring title word (cdr match))) room) (car match) word)))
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
      (let ((start (library-ui-results--start title room)))
        (concat (substring marked 0 (length start)) " … "
                (library-ui-results--rest marked (length start) (cons beg end)
                                          (max 8 (- room (string-width start) 3))))))))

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
  "TAG in a box, which with its text has another face in the selected row."
  (let ((bleed '(0 . -3)))
    (concat (propertize (romacs-ui-tag (propertize tag 'face 'library-ui-tag)
                                       :face 'library-ui-tag-surface :edge nil :bleed bleed)
                        'romacs-list-selected-face 'library-ui-tag-current
                        'romacs-list-selected
                        (romacs-ui-box :id (cons 'library-tag tag) :face 'library-ui-tag-selected
                                       :edge t :radius 9 :extent 'inline :bleed bleed))
            " ")))

(defconst library-ui-results--short-tag 16 "The columns a short tag has at most.")

(defun library-ui-results--short-p (tag)
  "Whether TAG is a short one."
  (<= (string-width tag) library-ui-results--short-tag))

(defun library-ui-results--chips (tags layout)
  "Those of TAGS that fit in LAYOUT, or nil: short ones first, else a long one cut."
  (when-let* ((room (plist-get layout :tags)) (tags) (made library-ui-results--made)
              (tags (append (seq-filter #'library-ui-results--short-p tags)
                            (seq-remove #'library-ui-results--short-p tags))))
    (when (> (hash-table-count made) 1000) (clrhash made))
    (romacs-ui-fit-chips
     (mapcar (lambda (tag)
               (with-memoization (gethash tag made) (library-ui-results--chip tag)))
             ;; A box adds 3 columns, and the count of the others takes 4.
             (cons (romacs-truncate (car tags) (- room 3 (if (cdr tags) 4 0))) (cdr tags)))
     room)))

(defun library-ui-results--icon (type layout)
  "The icon of TYPE, which LAYOUT keeps."
  (with-memoization (gethash type (plist-get layout :icons))
    (let ((icon (library-ui--icon type 'romacs-ui-accent)))
      (if (string-empty-p icon) " " icon))))

(defun library-ui-results-line (item layout)
  "ITEM's line, as LAYOUT has it."
  (let* ((lead (concat "   " (library-ui-results--icon (plist-get item :type) layout) "  "))
         (place-end (plist-get layout :place))
         (place (and place-end (not (plist-get item :done)) (library-place-text item)))
         (place (and place (library-ui--muted (romacs-truncate place 11))))
         (year-at (plist-get layout :year)) (year (and year-at (plist-get item :year)))
         (chips (library-ui-results--chips (plist-get item :tags) layout))
         (title (library-ui-results--title
                 (plist-get item :title) (max 10 (- (plist-get layout :end) (string-width lead)))
                 (plist-get layout :words))))
    (library-ui-results--joined
     lead (propertize title 'mouse-face 'highlight 'help-echo "Open")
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
                    (mapcar (lambda (row)
                              (let ((item (library-row-item row)))
                                (vector (plist-get item :id)
                                        (library-ui-results-line item layout) item row)))
                            (plist-get page :rows)))))
     :filters t
     :key (and key (lambda (row first index) (funcall key (aref row 3) first index)))
     :current (lambda (stamp read) (romacs-rows-current-p items stamp read)))))

(defun library-ui-results-item ()
  "The item of the row at point, or nil."
  (when-let* ((row (plist-get (romacs-list-row) :cells))) (and (vectorp row) (aref row 2))))

(defun library-ui-results-count (stored held)
  "How many results there are, in words, or nil while nothing is known.
STORED is how many the Library knows there are, or nil, and HELD how many
the list has, `romacs-list-rows-held''s: with more to come it says so."
  (pcase (if stored (cons stored t) held)
    ('nil nil)
    ('(1 . t) "1 result")
    (`(,n . ,whole) (format "%s%s results" (library-ui--count n) (if whole "" "+")))))

(provide 'library-ui-results)
;;; library-ui-results.el ends here
