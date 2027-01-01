;;; gnosis-dashboard-themata.el --- Themata view of the Gnosis dashboard  -*- lexical-binding: t; -*-
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; Copyright (C) 2023-2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>
;; Keywords: extensions
;; URL: https://thanosapollo.org/projects/gnosis

;; This program is free software; you can redistribute it and/or modify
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

;; Browse, filter and edit themata in a dashboard table.

;;; Code:

(require 'gnosis-dashboard-rows)
(require 'gnosis-card)

(defun gnosis-dashboard-edit-thema ()
  "Edit the thema at point in the current database-owned view."
  (interactive)
  (gnosis-dashboard--command-owner)
  (gnosis-edit-thema (or (gnosis-dashboard--row-id) (user-error "No thema here"))))

(defun gnosis-dashboard-suspend-thema ()
  "Suspend or unsuspend themata.
With \\[universal-argument], unsuspend.  Without it, suspend.
For a single thema, toggle its current value even when marked.
Retain marks if confirmation is declined or the operation fails."
  (interactive nil gnosis-dashboard-themata-mode)
  (let* ((owner (gnosis-dashboard--command-owner))
         (ids (gnosis-dashboard--target-ids))
         (suspend-value (if (= (length ids) 1)
                            (if (gnosis-suspended-p (car ids)) 0 1)
                          (if current-prefix-arg 0 1)))
         (action (if (= suspend-value 1) "Suspend" "Unsuspend")))
    (when (y-or-n-p (if (= (length ids) 1)
                       (format "%s thema? " action)
                     (format "%s %d themata? " action (length ids))))
      (gnosis-dashboard--command-owner owner)
      (gnosis-toggle-suspend-themata ids suspend-value t)
      (gnosis-dashboard--clear-marks)
      (gnosis-dashboard--update-entries ids)
      (when (and (not current-prefix-arg) (> (length ids) 1))
        (message "Use %s to unsuspend."
                 (propertize "C-u s" 'face 'font-lock-constant-face))))))

(defun gnosis-dashboard-delete ()
  "Delete marked themata or thema at point."
  (interactive nil gnosis-dashboard-themata-mode)
  (let ((owner (gnosis-dashboard--command-owner))
        (ids (gnosis-dashboard--target-ids)))
    (when (y-or-n-p (romacs-icons-question 'delete (format "Delete %d themata?" (length ids))))
      (gnosis-dashboard--command-owner owner)
      (gnosis-delete-themata ids)
      (gnosis-dashboard--clear-marks)
      (gnosis-dashboard--remove-entries ids))))
(put 'gnosis-dashboard-delete 'romacs-danger t)

(defun gnosis-dashboard-search-thema (&optional str)
  "Search for themata with STR."
  (interactive)
  ;; Save current themata view and position to history
  ;; before showing new search results
  (when gnosis-dashboard-themata-current-ids
    (gnosis-dashboard--push-current-view))
  (gnosis-dashboard-output-themata
   (gnosis-collect-thema-ids
    :query (or str (read-string "Search for thema: ")))))

(defun gnosis-dashboard-filter-themata (&optional str ids)
  "Filter themata IDS by searching within them for STR.
If IDS is not provided, use current themata being displayed."
  (interactive)
  (let* ((owner (unless ids (gnosis-dashboard--command-owner)))
         (ids (or ids gnosis-dashboard-themata-current-ids))
         (query (or str (read-string "Filter current themata: "))))
    (when owner (gnosis-dashboard--command-owner owner))
    ;; Validate inputs
    (unless ids (user-error "No themata to filter"))
    (when (string-empty-p query) (user-error "Search query cannot be empty"))
    (let* ((matches (gnosis-collect-thema-ids :query query))
           (filtered (if (eq ids 'all) matches (gnosis-dashboard--keep ids matches))))
      (if filtered
          (progn
            ;; Save current position and IDs to history
            (gnosis-dashboard--push-current-view)
            (gnosis-dashboard-output-themata filtered))
        (message "No themata match the filter")))))

(defun gnosis-dashboard-themata-show-new (max-reviews)
  "Show themata with at most MAX-REVIEWS total reviews.
With prefix arg, prompt for count.  Default 0 (never reviewed)."
  (interactive (list (if current-prefix-arg
                         (read-number "Max reviews: " 0)
                       0)))
  (let ((ids (gnosis-get-themata-by-reviews max-reviews)))
    (if ids
        (progn
          (setq gnosis-dashboard--history nil)
          (gnosis-dashboard-output-themata ids))
      (message "No themata with at most %d reviews" max-reviews))))

(defun gnosis-dashboard-filter-themata-by-reviews (&optional max-reviews)
  "Filter current themata to those with at most MAX-REVIEWS total reviews.
With prefix arg, prompt for count.  Default 0 (never reviewed)."
  (interactive)
  (let* ((owner (gnosis-dashboard--command-owner))
         (max-reviews (or max-reviews
                          (if current-prefix-arg
                              (read-number "Max reviews: " 0)
                            0))))
    (gnosis-dashboard--command-owner owner)
    (unless gnosis-dashboard-themata-current-ids
      (user-error "No themata to filter"))
    (let ((filtered (gnosis-get-themata-by-reviews
                     max-reviews (unless (eq gnosis-dashboard-themata-current-ids 'all)
                                   gnosis-dashboard-themata-current-ids))))
      (if filtered
          (progn
            (gnosis-dashboard--push-current-view)
            (gnosis-dashboard-output-themata filtered))
	(message "No themata in current view with at most %d reviews"
		 max-reviews)))))

(defun gnosis-dashboard-themata-back ()
  "Go back to the previous themata view, nodes view, or main dashboard."
  (interactive)
  (gnosis-dashboard--back))

(keymap-popup-define gnosis-dashboard-themata-mode-map
  "Themata" :exit-key keymap-popup-cancel-with-q
  :parent gnosis-dashboard-rows-common-map
  :description (lambda ()
                 (format "Themata (%s)"
                         (propertize
                          (if (eq gnosis-dashboard-themata-current-ids 'all) "All"
                            (number-to-string (length gnosis-dashboard-themata-current-ids)))
                          'face 'font-lock-type-face)))
  :group "Navigate"
  "q" ("Back" gnosis-dashboard-themata-back)
  "SPC" ("Search" gnosis-dashboard-search-thema)
  "l" ("Filter current" gnosis-dashboard-filter-themata)
  "n" ("Filter new/low reviews" gnosis-dashboard-filter-themata-by-reviews)
  "RET" ("Edit at point" gnosis-dashboard-edit-thema)
  :group "Links"
  "C-x M-l" ("Copy link" romacs-link-copy)
  "C-x M-b" ("Backlinks" romacs-link-backlinks)
  :group "Edit"
  "e" ("Edit thema" gnosis-dashboard-edit-thema :stay-open t)
  "a" ("Add thema" gnosis-add-thema :stay-open t)
  "s" ("Suspend" gnosis-dashboard-suspend-thema :stay-open t)
  "d" ("Delete" gnosis-dashboard-delete :stay-open t)
  "b" ("Bulk link" gnosis-dashboard-bulk-link :stay-open t)
  "t" ("Modify tags" gnosis-dashboard-modify-tags :stay-open t))

(define-derived-mode gnosis-dashboard-themata-mode
  romacs-list-rows-table-mode "Gnosis Themata"
  "Major mode for gnosis dashboard themata output."
  :keymap gnosis-dashboard-themata-mode-map
  :interactive nil
  (gnosis-dashboard--rows-setup)
  (gnosis-dashboard--fit-rows #'gnosis-dashboard--compute-column-format)
  (add-hook 'romacs-list-rows-after-install-functions #'gnosis-dashboard--install-ranks nil t)
  (add-hook 'romacs-list-rows-cut-hook #'gnosis-dashboard--discard-ranks nil t))

(defconst gnosis-dashboard--link-regexp "\\[\\[[^]]+\\]\\[\\(.*?\\)\\]\\]"
  "An Org link, its description in group 1.")

(defun gnosis-dashboard--text-cell (value)
  "VALUE as one line of text, Org links shown by their description.
Newlines and tabs show as spaces."
  (let ((text (if (stringp value) value (format "%s" (or value "")))))
    (when (string-match-p "[\n\t]" text)
      (setq text (replace-regexp-in-string "[\n\t]" " " text t t)))
    (if (string-search "[[" text)
        (replace-regexp-in-string gnosis-dashboard--link-regexp "\\1" text)
      text)))

(defun gnosis-dashboard--list-cell (items)
  "ITEMS, a list, as one line: its nonblank elements joined by commas."
  (mapconcat #'identity
             (cl-loop for item in (ensure-list items)
                      for text = (string-trim (gnosis-dashboard--text-cell item))
                      unless (string-empty-p text) collect text)
             ", "))

(defun gnosis-dashboard--type-cell (type)
  "Thema TYPE as `gnosis-thema-types' names it."
  (let ((type (format "%s" type)))
    (or (car (assoc-string type gnosis-thema-types t)) (capitalize type))))

(defun gnosis-dashboard--due-cell (suspended due-day reps today)
  "The Due cell of a thema: SUSPENDED, else new (no REPS), else DUE-DAY.
Dates before TODAY are overdue, dates on TODAY due now, later ones
scheduled."
  (cond ((eql suspended 1) (propertize "Suspended" 'face 'gnosis-dashboard-suspended))
        ((eql reps 0) (propertize "New" 'face 'gnosis-dashboard-new))
        ((not (integerp due-day)) "")
        (t (let ((date (apply #'format "%04d-%02d-%02d" (gnosis--int-to-date due-day))))
             (cond ((< due-day today) (propertize date 'face 'gnosis-dashboard-overdue))
                   ((= due-day today) (propertize date 'face 'gnosis-dashboard-due))
                   (t (propertize date 'face 'gnosis-dashboard-scheduled)))))))

(defun gnosis-dashboard--themata-cells (fields today)
  "Format the SQL FIELDS of a thema for the logical day TODAY."
  (pcase-let* ((`(,keimenon ,hypothesis ,answer ,tags ,type ,suspended ,due ,reps)
                (mapcar #'gnosis-sqlite--decode fields))
               (cells (list (gnosis-dashboard--text-cell keimenon)
                            (gnosis-dashboard--list-cell hypothesis)
                            (gnosis-dashboard--list-cell answer)
                            (gnosis-dashboard--list-cell tags)
                            (gnosis-dashboard--type-cell type))))
    (vconcat (if (eql suspended 1)
                 (mapcar (lambda (cell) (propertize cell 'face 'gnosis-dashboard-dim)) cells)
               cells)
             (list (gnosis-dashboard--due-cell suspended due reps today)))))

(defconst gnosis-dashboard--themata-tags
  "(SELECT '(' || GROUP_CONCAT(tag, ' ') || ')' FROM thema_tag WHERE thema_id = t.id)")

(defconst gnosis-dashboard--due-order
  "CASE WHEN s.suspended = 1 THEN 'Suspended' WHEN s.reps = 0 THEN 'New'
        WHEN s.due_day IS NULL THEN ''
        ELSE printf('%04d-%02d-%02d', s.due_day/10000, s.due_day/100%100, s.due_day%100) END")

(defun gnosis-dashboard--themata-query (db ids &optional offset)
  "Read DB in primary key order for `all', or IDS ranked from OFFSET."
  (let* ((args (unless (eq ids 'all) (list (gnosis-dashboard--json-ids ids))))
         (sql (romacs-rows-sql
               db :id "t.id"
               :from (concat (when args
                               (format "(SELECT _sub.rowid + %d AS _rank, _sub.value AS wanted
                                   FROM json_each(?) _sub) CROSS JOIN " (or offset 0)))
                             "themata t JOIN scheduler_state s ON s.thema_id = t.id")
               :where (and args "t.id = wanted")
               :args args :order (and args '(("_rank" . asc)))
               :columns (list "t.keimenon" "t.hypothesis" "t.answer" gnosis-dashboard--themata-tags
                              "t.type" "s.suspended" "s.due_day" "s.reps"))))
    ;; A removed ID may be reused.  Keep the bound subset in step with deletions.
    (when args
      (setf (romacs-rows-source-change sql)
            (lambda (_changed)
              (unless (eq ids gnosis-dashboard-themata-current-ids)
                (setq ids gnosis-dashboard-themata-current-ids)
                (setcar args (gnosis-dashboard--json-ids ids))))))
    sql))

(defconst gnosis-dashboard--text-columns
  `((keimenon "t.keimenon" gnosis-dashboard--text-cell)
    (hypothesis "t.hypothesis" gnosis-dashboard--list-cell)
    (answer "t.answer" gnosis-dashboard--list-cell)
    (tags ,gnosis-dashboard--themata-tags gnosis-dashboard--list-cell)))

(defvar-local gnosis-dashboard--rank-cache nil
  "Last (DB SUBSET ORDER STAMP ROWS SOURCE) for a text sort.
SUBSET is immutable.  A different list means a different request.")

(defvar-local gnosis-dashboard--pending-ranks nil
  "Ranks shared by reads for a page that has not been installed yet.")

(defun gnosis-dashboard--discard-ranks ()
  "Discard a candidate order without changing the displayed deletion anchors."
  (setq gnosis-dashboard--pending-ranks nil))

(defun gnosis-dashboard--install-ranks (stamp)
  "Publish the ranks matching the installed view and its day and SQL STAMP."
  (let ((cache gnosis-dashboard--pending-ranks))
    (when (and cache (eq gnosis-dashboard--database (car cache))
               (equal (car (plist-get (romacs-list-rows-view) :order)) (nth 2 cache))
               (equal (cdr-safe stamp) (nth 3 cache)))
      (setq gnosis-dashboard--rank-cache cache))
    (gnosis-dashboard--discard-ranks)))

(defun gnosis-dashboard--sorted-ids (db ids order)
  "Read just the IDs and ORDER's field from DB for IDS, breaking ties by ID."
  (pcase-let* ((`(,_ ,column ,cell) (assq (car order) gnosis-dashboard--text-columns))
               (subset (unless (eq ids 'all) (list (gnosis-dashboard--json-ids ids))))
               (rows (sqlite-select
                      db (concat "SELECT t.id, " column
                                 " FROM themata t JOIN scheduler_state s ON s.thema_id = t.id"
                                 (when subset " WHERE t.id IN (SELECT value FROM json_each(?))")
                                 " ORDER BY t.id") subset))
               (key (lambda (row) (funcall cell (gnosis-sqlite--decode (cadr row)))))
               (sorted (sort rows :key key :lessp #'string< :reverse (eq (cdr order) 'desc)
                             :in-place t)))
    ;; Keep only the ID column for the sequence's indexed anchor lookup.
    (dolist (row sorted) (setcdr row nil))
    (vconcat sorted)))

(defun gnosis-dashboard--ranks (db ids order)
  "Return the current text sort cache for DB, IDS and ORDER."
  (let ((stamp (romacs-rows-sql-stamp db)))
    (or (seq-find (lambda (cache)
                    (and (eq db (car cache)) (eq ids (nth 1 cache))
                         (equal order (nth 2 cache)) (equal stamp (nth 3 cache))))
                  (list gnosis-dashboard--rank-cache gnosis-dashboard--pending-ranks))
        (let ((rows (gnosis-dashboard--sorted-ids db ids order)))
          (list db ids order stamp rows (romacs-rows-sequence rows))))))

(defun gnosis-dashboard--rank-page (db ids order anchor n)
  "Fetch N rows of IDS in text ORDER at ANCHOR from DB.
Bind only this page to json_each.  Its SQL ranks include the offset
so even a filtered page can resume from its last examined row."
  (let* ((cache (gnosis-dashboard--ranks db ids order))
         (at (if (consp anchor)
                 (cons (car anchor) (cons (cadr anchor)
                                          (if (integerp (caddr anchor)) (caddr anchor) 0)))
               anchor))
         (span (romacs-rows-ask (nth 5 cache) nil at n #'ignore))
         (start (plist-get span :start))
         (end (+ start (plist-get span :n)))
         (wanted (mapcar #'car (substring (plist-get span :rows) start end)))
         (query (gnosis-dashboard--themata-query db wanted start))
         (page (romacs-rows-ask query nil 'first n #'ignore)))
    (unless (equal (nth 3 cache) (plist-get page :stamp))
      (user-error "Themata changed while sorting, refresh the dashboard"))
    (plist-put page :less (plist-get span :less))
    (plist-put page :more (plist-get span :more))
    (setq gnosis-dashboard--pending-ranks cache)
    page))

(defun gnosis-dashboard--themata-orders (db ids)
  "Route text orders to cached ranks and all other orders to SQL for DB and IDS."
  (let* ((sql (gnosis-dashboard--themata-query db ids))
         (ask (romacs-rows-source-ask sql))
         (nth-row (romacs-rows-source-nth sql))
         (change (romacs-rows-source-change sql)))
    (setf (romacs-rows-source-ask sql)
          (lambda (view anchor n land)
            (let ((order (car (plist-get view :order))))
              (if (assq (car order) gnosis-dashboard--text-columns)
                  (gnosis-dashboard--rank-page db ids order anchor n)
                (funcall ask view anchor n land))))
          (romacs-rows-source-nth sql)
          (lambda (view n)
            (let ((order (car (plist-get view :order))))
              (if (assq (car order) gnosis-dashboard--text-columns)
                  (let* ((rows (nth 4 (gnosis-dashboard--ranks db ids order)))
                         (rank (1- (min n (length rows)))))
                    (when (>= rank 0)
                      (let ((id (car (aref rows rank)))) (list id rank id))))
                (funcall nth-row view n))))
          (romacs-rows-source-change sql)
          (lambda (changed)
            (setq ids gnosis-dashboard-themata-current-ids
                  gnosis-dashboard--rank-cache nil)
            (gnosis-dashboard--discard-ranks)
            (when change (funcall change changed))))
    sql))

(defun gnosis-dashboard--themata-source (db ids marks)
  "Refresh the requested IDS and MARKS in DB, retaining hidden marks."
  (let* ((ids (gnosis-dashboard--existing-themata db ids))
         (query (gnosis-dashboard--themata-orders db ids)))
    (list (gnosis-dashboard--sql-source query #'gnosis-dashboard--themata-cells)
          ids (if (eq ids 'all) (gnosis-dashboard--existing-themata db marks)
                (and marks (gnosis-dashboard--keep marks ids))))))

(defun gnosis-dashboard--update-entries (ids &optional spots)
  "Re-read changed IDS, respecting the current order and filter at SPOTS."
  (gnosis-dashboard--check-rendering)
  (romacs-rows-changed (romacs-list-rows-source) ids)
  (when spots
    (romacs-list-rows-show (romacs-list-rows-source) (romacs-list-rows-view) spots))
  (romacs-list-rows-freshen t))

(defun gnosis-dashboard--rank-successor (spot ranked gone)
  "Find the first ID after SPOT in RANKED that is not in GONE."
  (let* ((id (cadr spot))
         (rank (car-safe (caddr spot)))
         (at (if (and (integerp rank) (< -1 rank (length ranked))
                      (equal id (car (aref ranked rank))))
                 rank
               (cl-position id ranked :key #'car :test #'equal))))
    (when at
      (cl-loop for i from (1+ at) below (length ranked)
               for next = (car (aref ranked i))
               unless (gethash next gone) return next))))

(defun gnosis-dashboard--remove-entries (ids)
  "Remove deleted IDS and follow each window's surviving successor."
  (gnosis-dashboard--check-rendering)
  (let* ((subset gnosis-dashboard-themata-current-ids)
         (order (car (plist-get (romacs-list-rows-view) :order)))
         (text (assq (car order) gnosis-dashboard--text-columns))
         (cache gnosis-dashboard--rank-cache)
         (ranked (and text (eq gnosis-dashboard--database (car cache))
                      (eq subset (nth 1 cache)) (equal order (nth 2 cache))
                      (nth 4 cache)))
         (spots (when (or text (and (not order) (listp subset)))
                  (romacs-list-rows-spots)))
         ;; A save can invalidate the ranks while narrowing defers the draw.
         (shown (if text (unless ranked (gnosis-dashboard--shown-ids)) subset))
         (gone (make-hash-table :test 'equal)))
    (dolist (id ids) (puthash id t gone))
    ;; Only a rank shifts under deletion.  SQL values remain valid anchors.
    (dolist (spot (cdr spots))
      (when (gethash (cadr spot) gone)
        (when-let* ((next (if ranked
                              (gnosis-dashboard--rank-successor spot ranked gone)
                            (seq-find (lambda (id) (not (gethash id gone)))
                                      (cdr (member (cadr spot) shown))))))
          (setcar (cdr spot) next))))
    (unless (eq subset 'all)
      (setq gnosis-dashboard-themata-current-ids (seq-remove (lambda (id) (gethash id gone)) subset)))
    (gnosis-dashboard--update-entries (and (eq subset 'all) (not text) ids) spots)))

(defun gnosis-dashboard-update-entry (id)
  "Update thema ID in the current themata view after `gnosis-save-hook'.
Other views read fresh data when next opened."
  (when (and (not buffer-file-name)
             (eq major-mode 'gnosis-dashboard-themata-mode)
             (eq gnosis-dashboard--database gnosis-db))
    (gnosis-dashboard--update-entries (list id))))

(add-hook 'gnosis-save-hook #'gnosis-dashboard-update-entry)

(defvar gnosis-dashboard-chunk-size 500
  "Obsolete cache-warming chunk size; rows are now read on demand.")
(make-obsolete-variable 'gnosis-dashboard-chunk-size
                        "Cache warming is no longer needed" "0.10.6")

(defun gnosis-dashboard-warm-cache ()
  "Do nothing; dashboard rows are now read on demand."
  (declare (obsolete "Rows are read on demand; no warming is needed" "0.10.6"))
  nil)

(define-obsolete-function-alias 'gnosis-dashboard-rebuild-cache
  #'gnosis-dashboard-return "0.10.6")

(defun gnosis-dashboard--compute-column-format (width)
  "Fit Themata into WIDTH, reserving the date before optional metadata.
Allow ten columns each for question and answer before adding Type,
Tags and Hypothesis.  In smaller windows share what remains."
  (let* ((gap (if (< width 32) 1 2))
         (room (- width 2 (* 2 gap)))
         (due (max 1 (min 11 (- room 2))))
         (avail (- room due))
         (full (- avail (* 3 gap)))
         ;; Type costs 5 + 2, then Tags and Hypothesis cost 10 + 2 each.
         (spare (- avail 20))
         (type (when (>= spare 7) (min 7 (max 5 (/ (* full 8) 100)))))
         (tags (when (>= spare 19) (min 22 (max 10 (/ (* full 17) 100)))))
         (hyp (when (>= spare 31) (min 14 (max 10 (/ (* full 15) 100)))))
         (main (- avail (cl-loop for size in (list type tags hyp) when size sum (+ size gap))))
         (ans (if (< main 20) (max 1 (/ main 2)) (max 10 (/ (* main 45) 100))))
         (keim (max 1 (- main ans))))
    (delq nil
          `(("Keimenon" 1 ,keim :gap ,gap :elide display :sort keimenon)
            ,(when hyp
               `("Hypothesis" 2 ,hyp :gap ,gap :elide display :face gnosis-dashboard-hypothesis
                 :sort hypothesis))
            ("Answer" 3 ,ans :gap ,gap :elide display :face gnosis-dashboard-answer
             :sort answer)
            ,(when tags
               `("Tags" 4 ,tags :gap ,gap :elide display :face gnosis-dashboard-tags
                 :sort tags))
            ,(when type
               `("Type" 5 ,type :gap ,gap :elide display :face gnosis-dashboard-type
                 :sort "trim(t.type, char(34))"))
            ("Due" 6 ,due :sort ,gnosis-dashboard--due-order)))))

(defun gnosis-dashboard-output-themata (thema-ids &optional restore-id)
  "Display THEMA-IDS in first occurrence order, or `all' in ID order.
Select RESTORE-ID directly, even when it is beyond the first page."
  (cl-assert (or (listp thema-ids) (eq thema-ids 'all)))
  (let* ((db (gnosis--ensure-db))
         (ids (if (eq thema-ids 'all) 'all
                (gnosis-dashboard--existing-themata db (gnosis-dashboard--dedupe-ids thema-ids))))
         (query (gnosis-dashboard--themata-orders db ids)))
    ;; Fail a locked or invalid query before replacing the previous view.
    (romacs-rows-ask query nil 'first 1 #'ignore)
    (pop-to-buffer-same-window (gnosis-dashboard--buffer))
    (delay-mode-hooks
      (gnosis-dashboard-themata-mode)
      (setq gnosis-dashboard--current '(:type themata)
            gnosis-dashboard-themata-current-ids ids
            gnosis-dashboard--database db
            gnosis-dashboard--rows-source-function #'gnosis-dashboard--themata-source)
      (romacs-list-rows-show
       (gnosis-dashboard--sql-source query #'gnosis-dashboard--themata-cells)
       nil (and restore-id (or (eq ids 'all) (member restore-id ids))
                (list restore-id (list restore-id) 0 0))))
    (run-mode-hooks)))

(defun gnosis-dashboard-view-all-themata ()
  "Display all themata and reset dashboard navigation history."
  (interactive)
  (gnosis-dashboard-output-themata 'all)
  (setq gnosis-dashboard--history nil))

(defun gnosis-dashboard-bulk-link ()
  "Link a string in marked themata or every thema matching the view."
  (interactive nil gnosis-dashboard-themata-mode)
  (let* ((owner (gnosis-dashboard--command-owner))
         (ids (gnosis-dashboard--target-ids t))
         (string (read-string "String to replace: "))
         (_ (gnosis-dashboard--command-owner owner))
         (nodes (gnosis-study-topic-candidates))
         (node-title (gnosis-completing-read
                      "Select node: "
                      (mapcar #'car nodes) t))
         (node-id (cdr (assoc node-title nodes)))
         (_ (gnosis-dashboard--command-owner owner))
         (updated (gnosis-bulk-link-themata
                   ids string node-id
                   (lambda () (gnosis-dashboard--command-owner owner)))))
    (when updated
      (gnosis-dashboard--update-entries updated)
      (gnosis-dashboard--clear-marks))))

(defun gnosis-dashboard-modify-tags ()
  "Add or remove tags on marked or displayed thema at point.
Uses +tag/-tag syntax: +foo adds tag foo, -bar removes tag bar."
  (interactive nil gnosis-dashboard-themata-mode)
  (let* ((owner (gnosis-dashboard--command-owner))
         (ids (gnosis-dashboard--target-ids))
         (tags (gnosis-get-tags--unique))
         (candidates (cl-loop for tag in tags
                              nconc (list (concat "+" tag)
                                          (concat "-" tag))))
         (input (completing-read-multiple
                 "Modify tags (+add -remove): " candidates))
         (parsed (gnosis-tags--parse-filter input))
         (add-tags (car parsed))
         (remove-tags (cdr parsed)))
    (when (or add-tags remove-tags)
      (gnosis-dashboard--command-owner owner)
      (gnosis-modify-thema-tags ids add-tags remove-tags)
      (gnosis-dashboard--clear-marks)
      (gnosis-dashboard-return)
      (message "Modified tags on %d themata" (length ids)))))

(defun gnosis-dashboard-suffix-query (query)
  "Search for thema content for QUERY."
  (interactive "sSearch for thema content: ")
  (gnosis-dashboard-output-themata (gnosis-collect-thema-ids :query query)))

(defun gnosis-dashboard-themata-show-orphaned ()
  "Show themata with orphaned links (referencing deleted nodes)."
  (interactive nil gnosis-dashboard-themata-mode)
  (gnosis-nodes-refresh)
  (let* ((orphaned-rows (gnosis--orphaned-links))
         (thema-ids (when orphaned-rows
                      (cl-remove-duplicates (mapcar #'car orphaned-rows)))))
    (if thema-ids
        (progn
          (setq gnosis-dashboard--history nil)
          (gnosis-dashboard-output-themata thema-ids))
      (message "No themata with orphaned links"))))

(defun gnosis-dashboard-view-by-tags ()
  "Prompt for tags and display matching themata."
  (interactive)
  (let* ((filter (gnosis-tags-filter-prompt))
	 (ids (gnosis-filter-by-tags (car filter) (cdr filter))))
    (when ids
      (gnosis-dashboard--push-current-view
       (cons 'tags
             (mapcar #'car
                     (gnosis-sqlite-select
                      (gnosis--ensure-db)
                      "SELECT DISTINCT tag FROM thema_tag"))))
      (gnosis-dashboard-output-themata ids))))



(provide 'gnosis-dashboard-themata)
;;; gnosis-dashboard-themata.el ends here
