;;; vc-log-graph.el --- A repository's history, a line per commit  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `vc-log-graph-show' lists the commits of a scope (a repository's head
;; or every ref, a range, a file through its renames) a line each: the
;; graph of its parents, the short id, ref tags, subject, author and
;; age.  Its rows come from one backend process streaming its lines
;; (romacs-rows.el): the list asks for a screen of them and paints as the
;; first arrive, the rest come as the process goes on, and a line is read
;; and laid out only once the list asks for it.  The process dies with
;; the buffer.
;;
;; The backend answers, through `vc-call-backend':
;;
;;   `log-graph ROOT SCOPE LINES DONE'  starts the stream and returns a
;;       stopper (`vc-change-cancel'); LINES gets (ID PARENTS . DISPLAY),
;;       a list at a time, DONE nil at the end or an error.
;;   `log-graph-parse ENTRY'  an entry as :id :short :parents :refs :author :time
;;       :subject, :refs each (KIND . NAME), KIND `current', `head',
;;       `branch', `remote', `tag' or `other'.
;;   `commit-info ROOT ID CALLBACK'  the commit's message, people and what
;;       it changed, as (INFO ERROR), shown by vc-commit.el.
;;
;; A commit's change opens in the change view (vc-change.el), from its
;; first parent; a marked commit and the one at point show the change
;; between them.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'vc)
(require 'romacs-desktop-view)
(require 'romacs-rows)
(require 'romacs-list-rows)
(require 'romacs-view-keys)
(require 'vc-icon)
(require 'romacs-quantity)
(require 'vc-review-probe)
(require 'vc-log-track)
(require 'romacs-truncate)
(require 'vc-change)
(require 'vc-commit)
(require 'vc-log-bisect)
(require 'vc-log-filter)
(require 'vc-log-lanes)
(require 'vc-ops)
(require 'vc-ref-tag)

(defgroup vc-log-graph nil
  "Logs of commits, a line each under their graph."
  :group 'vc
  :prefix "vc-log-graph-")

(defcustom vc-log-graph-author-width 13
  "The columns a log's author column takes."
  :type 'natnum)

(defface vc-log-graph-id '((t :inherit romacs-ui-row-muted))
  "A commit's short id in a log.")

(defface vc-log-graph-marked '((t :inherit secondary-selection :extend t))
  "The marked commit's line in a log.")

(defface vc-log-graph-hint '((t :inherit shadow))
  "A log's header hints.")

(defvar-local vc-log-graph--trunk nil "The preferred branch for ref tags.")
(defconst vc-log-graph--subject-room 24
  "The columns a subject keeps before tags are cut, when it is that long.")

(defconst vc-log-graph--author-from 68
  "The columns a log takes at least to show its authors: in fewer they
would leave a subject no room.")

(defvar vc-log-graph--icon-version 0 "Icon settings used by cached rows.")

(defun vc-log-graph--text (graph refs subject width &optional sparse)
  "Align SUBJECT after GRAPH, with REFS grouped at the far edge of WIDTH."
  (let* ((body (vc-commit-format-subject subject))
         (gap (cond (sparse "")
                    ((romacs-icons-show-p 'vc)
                     (romacs-icons-cell (when-let* ((role (vc-commit-type subject)))
                                          (romacs-icons-for-role role)) 'vc))
                    (t " ")))
         (room (and width (- width (length graph) (string-width gap))))
         (tags (if (null refs) ""
                 (vc-ref-tag-fit refs (and room (- room (min (string-width body) vc-log-graph--subject-room)))
                                 vc-log-graph--trunk))))
    (concat graph gap
            (if (string-empty-p tags) body
              (concat (if room (romacs-truncate body (max 1 (- room (string-width tags))) ?\s) body)
                      " " (string-remove-suffix " " tags))))))

(defun vc-log-graph-row (index record now &optional width previous sparse)
  "Make a row for RECORD at INDEX, with WIDTH columns for graph and subject.
NOW is the listing time, PREVIOUS the preceding commit's record.
SPARSE reserves two columns for links between visible commits."
  (let* ((graph (if sparse
                    (vc-log-track--sparse-cell (vc-log-track--sparse nil record nil))
                  (vc-log-graph--graph (plist-get record :graph) (vc-log-track-width width))))
         (refs (plist-get record :refs))
         (author (or (plist-get record :author) "")))
    (vector (plist-get record :id) (plist-get record :short)
            (vc-log-graph--text graph refs (plist-get record :subject) width sparse)
            (if (equal author (plist-get previous :author))
                (propertize author 'face 'romacs-ui-row-muted) author)
            (romacs-age (plist-get record :time) now)
            index record width (mapconcat #'cdr refs " ") vc-log-graph--icon-version sparse)))

(defun vc-log-graph--columns (id-width &optional width)
  "The columns of a log WIDTH columns wide (nil: any), its ids ID-WIDTH
wide.  No cell of a plain row has a `display' property, which would have
Lisp print the row, at ten times the cost: the age ends where the list's
text does."
  `(("Commit" 1 ,id-width :face vc-log-graph-id)
    ("Subject" 2 fill)
    ,@(when (or (null width) (>= width vc-log-graph--author-from))
        `(("Author" 3 ,vc-log-graph-author-width)))
    ("Age" 4 4 :align right :face romacs-ui-row-muted)))

;;; The feed: a stream's lines, made rows as they are asked for

(cl-defstruct (vc-log-graph--feed (:constructor vc-log-graph--feed-make) (:copier nil))
  "The lines of one log, as they stream in; each made a row once asked for."
  (lines (make-vector 1024 nil)) (count 0) done error parse (now (float-time)) pending
  (lanes []) filtered origins (width #'ignore) (positions (make-hash-table :test 'equal)))

(defvar-local vc-log-graph--mark nil "The marked commit's id, or nil.")

(defun vc-log-graph--feed-add (feed lines)
  "Route each of LINES once, leaving the display fields for page reads.
Keep only the open lanes between batches.  Jumping to the end costs
the same as reading the first page."
  (let* ((count (vc-log-graph--feed-count feed))
         (need (+ count (length lines)))
         (vector (vc-log-graph--feed-lines feed)))
    (when (> need (length vector))
      (setq vector (vconcat vector (make-vector (- (max need (* 2 (length vector))) (length vector)) nil)))
      (setf (vc-log-graph--feed-lines feed) vector))
    (dolist (line lines)
      (when (and vc-log-graph--mark (equal vc-log-graph--mark (car line)))
        (puthash vc-log-graph--mark count (vc-log-graph--feed-positions feed)))
      (let ((step (vc-log-lanes-step (vc-log-graph--feed-lanes feed) (car line) (cadr line)
                                     (vc-log-graph--feed-filtered feed))))
        (setf (vc-log-graph--feed-lanes feed) (car step))
        (let* ((next (car step))
               (first (and (cadr line) (if (= (length next) 1) 0
                                         (cl-position (caadr line) next :test #'equal)))))
          (when-let* ((origins (vc-log-graph--feed-origins feed)))
            (when first (aset origins first count))
            (when (cdadr line)
              (cl-loop for mask across (cdr step) for i from 0
                       when (and (/= mask 3) (/= 0 (logand mask 2)))
                       do (aset origins i count))))
          (aset vector count (cons (cdr step) (cons first line))))
        (setq count (1+ count))))
    (setf (vc-log-graph--feed-count feed) count)))

(defun vc-log-graph--feed-read (feed start end)
  "Make FEED's lines from START to END rows laid out for the width its
WIDTH function gives now: those not made yet, or for another width."
  (let ((lines (vc-log-graph--feed-lines feed))
        (parse (vc-log-graph--feed-parse feed))
        (now (vc-log-graph--feed-now feed))
        (sparse (or (vc-log-graph--feed-filtered feed) (and (romacs-list-rows-filter-text) t)))
        (width (funcall (vc-log-graph--feed-width feed))))
    (cl-loop for i from start below end
             for line = (aref lines i)
             unless (and (vectorp line) (eql (aref line 7) width)
                         (eql (aref line 9) vc-log-graph--icon-version) (eq (aref line 10) sparse))
             do (let* ((record (if (consp line) (append (list :graph (car line) :first-lane (cadr line))
                                                    (funcall parse (cddr line)))
                                (aref line 6)))
                       (prior (and (> i 0) (aref lines (1- i))))
                       (previous (and prior (if (vectorp prior) (aref prior 6) (funcall parse (cddr prior)))))
                       (row (vc-log-graph-row i record now width previous sparse)))
                  (when (consp line)
                    (puthash (aref row 0) i (vc-log-graph--feed-positions feed)))
                  (aset lines i row)))))

(defun vc-log-graph--find (feed id)
  "The index of ID among FEED's decoded rows, or nil."
  (gethash id (vc-log-graph--feed-positions feed)))

(defun vc-log-graph--near (feed id key n)
  "Where FEED's row named ID is, looked for within N lines of KEY, where it
was, those lines read first; or nil.  A new listing moves a row by the
commits added or gone above it: a page's worth, its cost."
  (let ((from (max 0 (- key n))) (to (min (vc-log-graph--feed-count feed) (+ key n))))
    (when (< from to) (vc-log-graph--feed-read feed from to))
    (vc-log-graph--find feed id)))

(defun vc-log-graph--span (feed anchor n)
  "The lines of FEED a page of N rows at ANCHOR has, as (START . END)."
  (let ((count (vc-log-graph--feed-count feed)))
    (cl-flet ((span (from to)
                (let ((start (max 0 (min from count)))) (cons start (max start (min to count))))))
      (pcase anchor
        ('first (span 0 n))
        ('last (span (- count n) count))
        (`(after ,_ . ,key) (span (1+ key) (+ 1 key n)))
        (`(before ,_ . ,key) (span (- key n) key))
        (`(at ,id . ,key) (let ((at (or (and id (vc-log-graph--near feed id (or key 0) n)) key 0)))
                            (span at (+ at n))))))))

(defun vc-log-graph--page (feed anchor n)
  "FEED's page of N rows at ANCHOR, as romacs-rows.el gives one."
  (pcase-let ((`(,start . ,end) (vc-log-graph--span feed anchor n)))
    (vc-log-graph--feed-read feed start end)
    (list :rows (vc-log-graph--feed-lines feed) :start start :n (- end start)
          :first start :last (1- end) :less (> start 0)
          :more (or (< end (vc-log-graph--feed-count feed)) (not (vc-log-graph--feed-done feed))))))

(defun vc-log-graph--waits-p (feed anchor n page)
  "Whether PAGE, of N rows at ANCHOR, waits for FEED's lines still to come:
none came for it yet; or, at a row named by id that has not come, its
lines have not reached a page past where it was.  Its old line is no
answer while it may still come: a new listing moves it down."
  (and (not (vc-log-graph--feed-done feed))
       (pcase anchor
         (`(before . ,_) nil)
         (`(at ,(and id (pred identity)) . ,key)
          (or (= (plist-get page :n) 0)
              (and (< (vc-log-graph--feed-count feed) (+ (or key 0) n))
                   (not (vc-log-graph--near feed id (or key 0) n)))))
         (_ (= (plist-get page :n) 0)))))

(defun vc-log-graph--ask (feed view anchor n land)
  "FEED's page of N rows at ANCHOR in VIEW, or a ticket when its rows have
not come yet: LAND gets the page when they do."
  (when (plist-get view :order) (signal 'romacs-rows-unsupported (list view)))
  (let ((page (vc-log-graph--page feed anchor n)))
    (if (vc-log-graph--waits-p feed anchor n page)
        (car (push (list anchor n land) (vc-log-graph--feed-pending feed)))
      page)))

(defun vc-log-graph--feed-land (feed)
  "Land FEED's pages waited for whose rows came, or all once it is done."
  (let ((waiting (reverse (vc-log-graph--feed-pending feed))))
    (setf (vc-log-graph--feed-pending feed) nil)
    (pcase-dolist ((and ticket `(,anchor ,n ,land)) waiting)
      ;; A ticket landing one before may have been given back.
      (when land
        (let ((page (vc-log-graph--page feed anchor n)))
          (if (vc-log-graph--waits-p feed anchor n page)
              (push ticket (vc-log-graph--feed-pending feed))
            (funcall land page)))))))

(defun vc-log-graph--feed-cancel (feed ticket)
  "Give FEED back TICKET: its page is no longer wanted."
  (setf (nth 2 ticket) nil
        (vc-log-graph--feed-pending feed) (delq ticket (vc-log-graph--feed-pending feed))))

(defun vc-log-graph--feed-end (feed error)
  "FEED has all its lines, or failed with ERROR: land what waits."
  (setf (vc-log-graph--feed-done feed) t (vc-log-graph--feed-error feed) error)
  (vc-log-graph--feed-land feed))

(defun vc-log-graph-source (feed)
  "A source of rows (romacs-rows.el) over FEED, each row's KEY its line.
A filter matches the cells a view shows, the author, shown or not, and
every ref's name besides."
  (let ((rows (romacs-rows-source (lambda (view anchor n land) (vc-log-graph--ask feed view anchor n land))
                                  :id 0
                                  :key (lambda (row &rest _) (aref row 5))
                                  :cancel (lambda (ticket) (vc-log-graph--feed-cancel feed ticket)))))
    (romacs-rows-source (lambda (view anchor n land)
                          (romacs-rows-ask rows (if (plist-get view :filter)
                                                    (plist-put (copy-sequence view) :cells (seq-union (plist-get view :cells) '(3 8)))
                                                  view)
                                           anchor n land))
                        :id 0 :filters t :current #'always ; a line that came stays as it is
                        :key (romacs-rows-source-key rows)
                        :cancel (lambda (ticket) (romacs-rows-cancel rows ticket)))))

;;; The view

(defvar-local vc-log-graph--root nil "The worktree the log is of.")
(defvar-local vc-log-graph--backend nil "The backend listing the log.")
(defvar-local vc-log-graph--scope nil "What the log lists, as `vc-log-graph-show' takes it.")
(defvar-local vc-log-graph--base-scope nil "The initial scope before interactive filters.")
(defvar-local vc-log-graph--preview 'auto "An automatic inspector window, `auto' to open one, or nil.")
(defvar-local vc-log-graph--follow-timer nil "Idle timer updating a visible commit inspector.")
(defvar-local vc-log-graph--title nil "What the header calls the log.")
(defvar-local vc-log-graph--feed nil "The lines of the log's current listing.")
(defvar-local vc-log-graph--stops nil "What stops the backend calls under way.")
(defvar-local vc-log-graph--fitted nil "Whether the id column fits the listing's first commit.")
(defvar-local vc-log-graph--to-end nil "Whether the log goes to its end once it is read whole.")
(defvar-local vc-log-graph--mark-overlay nil "The overlay showing the marked commit's line.")

(defconst vc-log-graph--hints
  '((vc-log-graph-show-commit . "change") (vc-log-graph-describe . "message")
    (vc-log-filter-map-popup . "search") (romacs-list-rows-filter . "filter")
    (vc-log-graph-mark . "mark"))
  "The commands the header hints at.")

(defun vc-log-graph--status ()
  "How the log's listing goes, for the header: running, failed, or done."
  (let ((feed vc-log-graph--feed))
    (cond ((null feed) nil)
          ((vc-log-graph--feed-error feed) (propertize "failed" 'face 'error))
          ((not (vc-log-graph--feed-done feed))
           (propertize (if vc-log-graph--to-end
                           (format "going to the end, %d lines read..." (vc-log-graph--feed-count feed))
                         "...")
                       'face 'vc-log-graph-hint)))))

(defun vc-log-graph--header ()
  "Keep the listing state and active filters ahead of the log title."
  (let* ((file (plist-get vc-log-graph--scope :file))
         (path (unless (equal file (plist-get vc-log-graph--base-scope :file)) file))
         (forms (vc-log-filter-badge-forms vc-log-graph--scope path))
         (badges (car (last forms)))
         (status (vc-log-graph--status))
         (filter (when (or path (vc-log-filter-active-p vc-log-graph--scope))
                   (propertize (or (vc-icon 'filter 'default) "[F]") 'help-echo "Filtered")))
         (icon (vc-icon-space 'commit))
         (names (vc-ref-tag-header-names (or vc-log-graph--title "")))
         (titles (cl-loop for name in names
                          collect (concat (when badges (concat badges "  ")) icon
                                          (propertize (string-replace "%" "%%" name) 'face 'vc-change-title)))))
    (romacs-view-keys-forms (append forms titles) vc-log-graph--hints
                            (if (and filter status) (concat filter "  " status) (or filter status)))))

(defun vc-log-graph--empty ()
  "What the log shows with no row: why, or that it is still listing."
  (let ((feed vc-log-graph--feed))
    (propertize (cond ((and feed (vc-log-graph--feed-error feed)) (concat "  " (vc-log-graph--feed-error feed)))
                      ((and feed (vc-log-graph--feed-done feed)) "  No commits.")
                      (t "  Reading the log..."))
                'face (if (and feed (vc-log-graph--feed-error feed)) 'error 'vc-log-graph-hint))))

(defun vc-log-graph--stop ()
  "Stop the log's backend calls, their listing dropped first: what they
say as they stop goes nowhere."
  (when vc-log-graph--follow-timer
    (cancel-timer vc-log-graph--follow-timer)
    (setq vc-log-graph--follow-timer nil)
    (vc-log-track-motion nil))
  (let ((stops vc-log-graph--stops))
    (setq vc-log-graph--feed nil vc-log-graph--stops nil)
    (mapc #'vc-change-cancel stops)))

(defun vc-log-graph--fill-width ()
  "The columns the log's text cell has now."
  (let ((fixed (cl-loop for column in romacs-list-rows-columns
                        sum (if (numberp (nth 2 column)) (nth 2 column) 0))))
    (max 8 (- (romacs-list-columns (current-buffer)) fixed (1- (length romacs-list-rows-columns))))))

(defun vc-log-graph--fit-columns (id-width)
  "Give the log the columns its windows have room for, its ids ID-WIDTH
wide; non-nil if they are others than it had."
  (let ((columns (vc-log-graph--columns id-width (romacs-list-columns (current-buffer)))))
    (unless (equal columns romacs-list-rows-columns)
      (setq romacs-list-rows-columns columns))))

(defun vc-log-graph--fit ()
  "Fit the log to its windows, whose columns may be others now."
  (if (vc-log-graph--fit-columns (nth 2 (assoc "Commit" romacs-list-rows-columns)))
      (romacs-list-rows-redraw)
    (romacs-list-fit)))

(defun vc-log-graph--id-width (feed from)
  "The short id width of FEED's first row at FROM."
  (when (< from (vc-log-graph--feed-count feed))
    (vc-log-graph--feed-read feed from (1+ from))
    (max 7 (string-width (aref (aref (vc-log-graph--feed-lines feed) from) 1)))))

(defun vc-log-graph--arrived (feed lines)
  "LINES of FEED, the log's, came: its id column fits the first commit's,
then pages land.  A log printed before that commit came is drawn again."
  (let ((from (vc-log-graph--feed-count feed)))
    (vc-log-graph--feed-add feed lines)
    (unless vc-log-graph--fitted
      (when-let* ((width (vc-log-graph--id-width feed from)))
        (setq vc-log-graph--fitted t)
        (vc-log-graph--fit-columns width)
        (when (> (or (plist-get romacs-list-rows--ends :rows) 0) 0) (romacs-list-rows-redraw))))
    (vc-log-graph--feed-land feed)
    (when vc-log-graph--to-end (force-mode-line-update))
    (romacs-desktop-view-settle)))

(defun vc-log-graph--ended (feed error)
  "FEED, the log's, has all its lines, or failed with ERROR: a log asked
to go to its end goes."
  (vc-log-graph--feed-end feed error)
  ;; A range cannot know which parents are missing until Git reaches EOF.
  ;; Cap just the unresolved lanes, even on an already painted page.
  (when-let* ((origins (vc-log-graph--feed-origins feed)))
    (setq vc-log-track-caps
          (cl-loop for id across (vc-log-graph--feed-lanes feed) for i from 0
                   when id collect (cons i (aref origins i)))))
  (vc-log-track--update)
  (when error (message "Log: %s" error))
  (when vc-log-graph--to-end
    (vc-log-graph--stay)
    (romacs-list-rows-show-last))
  (force-mode-line-update)
  (unless error (romacs-desktop-view-settle)))

(defun vc-log-graph--current (buffer feed function)
  "FUNCTION calling FUNCTION with FEED and its arguments in BUFFER, while
FEED is BUFFER's listing; dropped once it is not."
  (lambda (&rest args)
    (when (and (buffer-live-p buffer) (eq feed (buffer-local-value 'vc-log-graph--feed buffer)))
      (with-current-buffer buffer (apply function feed args)))))

(defun vc-log-graph-refresh (&optional keep)
  "List the log's commits anew, from one new backend listing; with KEEP,
each window stays on its commit, or goes to KEEP's (`romacs-list-rows-spot').
The row filter stays."
  (interactive nil vc-log-graph-mode)
  (unless (romacs-desktop-view-refill) (vc-log-graph--list keep)))

(defun vc-log-graph--list (keep)
  "List the log anew for `vc-log-graph-refresh', which says what KEEP does."
  (vc-log-graph--stop)
  (vc-log-graph--stay)
  (let* ((buffer (current-buffer))
         (feed (vc-log-graph--feed-make
                :origins (when (cl-some (lambda (k) (plist-get vc-log-graph--scope k))
                                        '(:since :until :exclude :exclude-branch :revisions))
                           (make-vector vc-log-lanes-limit nil))
                :filtered (cl-some (lambda (key) (plist-get vc-log-graph--scope key))
                                   '(:file :author :grep :pickaxe :diff-regexp :no-merges))
                :parse (vc-log-graph--bisect-parse (vc-find-backend-function vc-log-graph--backend 'log-graph-parse)
                                                   (vc-log-graph-bisect-refs (ignore-errors (vc-ops-bisect-state vc-log-graph--root))))
                :width (lambda () (and (buffer-live-p buffer) (with-current-buffer buffer (vc-log-graph--fill-width)))))))
    (setq vc-log-track-caps nil vc-log-track-sparse (vc-log-graph--feed-filtered feed)
          vc-log-graph--feed feed vc-log-graph--fitted nil vc-ops-stale nil
          vc-log-graph--trunk (vc-review-named-trunk vc-log-graph--root))
    (vc-log-graph--fit-columns 9)
    (push (vc-call-backend vc-log-graph--backend 'log-graph vc-log-graph--root vc-log-graph--scope
                           (vc-log-graph--current buffer feed #'vc-log-graph--arrived)
                           (vc-log-graph--current buffer feed #'vc-log-graph--ended))
          vc-log-graph--stops)
    (romacs-list-rows-show (vc-log-graph-source feed) (romacs-list-rows-view) keep)))

;;; Commands

(defun vc-log-graph--commit ()
  "The row of the commit at point, or a `user-error'."
  (let ((row (plist-get (romacs-list-row) :cells)))
    (if (vectorp row) row
      (user-error "No commit on this line"))))

(defun vc-log-graph--title-of (row)
  "A change view's title for ROW's commit: its short id and subject."
  (concat (aref row 1) " " (plist-get (aref row 6) :subject)))

(defun vc-log-graph-show-commit ()
  "Show the commit at point's change from its first parent."
  (interactive nil vc-log-graph-mode)
  (let ((row (vc-log-graph--commit)))
    (vc-change-show vc-log-graph--root (car (plist-get (aref row 6) :parents)) (aref row 0)
                    (vc-log-graph--title-of row))))

(defun vc-log-graph--show-mark ()
  "Show the marked commit's line, if it is in the buffer."
  (let ((at (and vc-log-graph--mark (save-excursion (romacs-list-goto vc-log-graph--mark)))))
    (cond (at (unless vc-log-graph--mark-overlay
                (setq vc-log-graph--mark-overlay (make-overlay at at))
                (overlay-put vc-log-graph--mark-overlay 'face 'vc-log-graph-marked))
              (move-overlay vc-log-graph--mark-overlay at (save-excursion (goto-char at) (min (point-max) (1+ (pos-eol))))))
          (vc-log-graph--mark-overlay
           (delete-overlay vc-log-graph--mark-overlay)
           (setq vc-log-graph--mark-overlay nil)))))

(defun vc-log-graph-mark ()
  "Mark the commit at point, or unmark it: the change from it to another
commit shows next."
  (interactive nil vc-log-graph-mode)
  (let ((id (aref (vc-log-graph--commit) 0)))
    (setq vc-log-graph--mark (unless (equal id vc-log-graph--mark) id))
    (vc-log-graph--show-mark)))

(defun vc-log-graph--marked-range ()
  "(BASE . TARGET): the marked commit and the one at point, BASE the one
further down the log, the older, whatever a filter shows; or a
`user-error'."
  (let* ((row (vc-log-graph--commit))
         (mark (or vc-log-graph--mark (user-error "No commit is marked")))
         (line (vc-log-graph--find vc-log-graph--feed mark))
         (older-mark (cond (line (> line (aref row 5)))
                           ((vc-log-graph--feed-done vc-log-graph--feed)
                            (user-error "The marked commit is not in this log"))
                           (t (user-error "Still reading the log for the marked commit")))))
    (if older-mark (cons mark (aref row 0)) (cons (aref row 0) mark))))

(defun vc-log-graph-show-marked ()
  "Show the change between the marked commit and the one at point, from
the older to the other (`vc-log-graph--marked-range')."
  (interactive nil vc-log-graph-mode)
  (pcase-let ((`(,base . ,target) (vc-log-graph--marked-range)))
    (vc-change-show vc-log-graph--root base target
                    (format "%s..%s" (vc-change-short base) (vc-change-short target)))))

(defun vc-log-graph--commit-at-point ()
  "The id of the commit at point, or nil."
  (let ((row (plist-get (romacs-list-row) :cells)))
    (and (vectorp row) (aref row 0))))

(defun vc-log-graph--name-at-point ()
  "A branch at the commit at point, local first, or nil."
  (let* ((row (plist-get (romacs-list-row) :cells))
         (refs (and (vectorp row) (plist-get (aref row 6) :refs))))
    (cdr (or (seq-find (lambda (ref) (memq (car ref) '(current branch))) refs)
             (assq 'remote refs)))))

(defun vc-log-graph--shows-p (id)
  "Whether this log, as listed so far, has commit ID."
  (and vc-log-graph--feed (not (null (vc-log-graph--find vc-log-graph--feed id)))))

(defun vc-log-graph--loaded-p (id)
  "Whether the feed's decoded row for ID occurs in the displayed page."
  (when-let* ((feed vc-log-graph--feed) (i (vc-log-graph--find feed id))
              (row (aref (vc-log-graph--feed-lines feed) i)))
    (and (vectorp row) (text-property-any (point-min) (point-max) 'romacs-list-row row))))

(defun vc-log-graph--range-at-point ()
  "The marked range around point's commit (`vc-log-graph--marked-range'),
or nil with no commit marked."
  (and vc-log-graph--mark (vc-log-graph--commit-at-point) (vc-log-graph--marked-range)))

(defun vc-log-graph--repository-changed (key)
  "The repository KEY names changed: list its logs anew, once shown."
  (dolist (buffer (buffer-list))
    (when (and (eq (buffer-local-value 'major-mode buffer) 'vc-log-graph-mode)
               (buffer-local-value 'vc-log-graph--root buffer)
               (equal (vc-ops-repository (buffer-local-value 'vc-log-graph--root buffer)) key))
      (vc-ops-view-changed buffer))))

(add-hook 'vc-ops-changed-functions #'vc-log-graph--repository-changed)

(defun vc-log-graph-copy-id ()
  "Copy the full id of the commit at point to the kill ring."
  (interactive nil vc-log-graph-mode)
  (let ((id (aref (vc-log-graph--commit) 0)))
    (kill-new id)
    (message "Copied %s" id)))

(defun vc-log-graph--inspector-window ()
  "Return a visible window showing this log's commit inspector, or nil."
  (when vc-log-graph--root
    (seq-find (lambda (window)
                (let ((buf (window-buffer window)))
                  (and (eq (buffer-local-value 'major-mode buf) 'vc-commit-mode)
                       (equal vc-log-graph--root (vc-commit-root buf)))))
              (window-list))))

(defun vc-log-graph--preview-room ()
  "Allow a side pane or a lower pane that leaves at least 16 commit rows."
  (let ((height (vc-commit-preview-height)))
    (or (null height) (and (>= (window-total-width) 75) (>= (- (window-body-height) height) 16)))))

(defun vc-log-graph--close-preview ()
  "Close only the inspector window opened automatically by this log."
  (when (and (windowp vc-log-graph--preview) (window-live-p vc-log-graph--preview)
             (eq vc-log-graph--preview (vc-log-graph--inspector-window))
             (window-deletable-p vc-log-graph--preview))
    (delete-window vc-log-graph--preview)
    (setq vc-log-graph--preview 'auto)))

(defun vc-log-graph--follow-update (buffer feed)
  "Follow BUFFER's current choice once motion in FEED settles."
  (when (and (buffer-live-p buffer) (eq feed (buffer-local-value 'vc-log-graph--feed buffer)))
    (with-current-buffer buffer
      (setq vc-log-graph--follow-timer nil)
      (vc-log-track-motion nil)
      (when (eq buffer (window-buffer (selected-window)))
        (let ((id (vc-log-graph--commit-at-point))
              (pane (vc-log-graph--inspector-window)))
          (cond
           ((not id) (when (vc-log-graph--feed-done feed) (vc-log-graph--close-preview)))
           ((and vc-log-graph--root
                 (or pane (and (eq vc-log-graph--preview 'auto) (vc-log-graph--preview-room)))
                 (vc-find-backend-function vc-log-graph--backend 'commit-info))
            (vc-commit-show vc-log-graph--root vc-log-graph--backend id
                            (vc-log-filter-highlight-regexp vc-log-graph--scope) nil (current-buffer))
            (unless pane (setq vc-log-graph--preview (vc-log-graph--inspector-window))))))))))

(defun vc-log-graph--schedule-follow ()
  "Let one idle timer follow the latest choice across repeated keys."
  (when vc-log-graph--feed (vc-log-track-motion (selected-window)))
  (when (and vc-log-graph--feed (not vc-log-graph--follow-timer))
    (setq vc-log-graph--follow-timer
          (run-with-idle-timer 0.2 nil #'vc-log-graph--follow-update (current-buffer) vc-log-graph--feed))))

(defun vc-log-graph-describe ()
  "Inspect the commit at point's full message, trailers and diffstat.
Display or toggle a `vc-commit-mode' inspector window that follows point
as you navigate."
  (interactive nil vc-log-graph-mode)
  (let* ((id (aref (vc-log-graph--commit) 0))
         (win (vc-log-graph--inspector-window))
         (buf (and win (window-buffer win))))
    (setq vc-log-graph--preview nil)
    (if (and buf (equal id (with-current-buffer buf (or (car vc-commit--pending) vc-commit--id)))
             (> (length (window-list)) 1))
        (delete-window win)
      (vc-commit-show vc-log-graph--root vc-log-graph--backend id
                      (vc-log-filter-highlight-regexp vc-log-graph--scope) nil (current-buffer)))))

(defun vc-log-graph--stay ()
  "Go to the log's end no more once it is read: another command ran."
  (setq vc-log-graph--to-end nil)
  (remove-hook 'pre-command-hook #'vc-log-graph--stay t)
  (force-mode-line-update))

(defun vc-log-graph-last ()
  "Move to the log's last commit, the mark left where point was.  While
the log is still being read, go there once it is, its last page shown
without the rows between; any command meanwhile stays where it is."
  (interactive nil vc-log-graph-mode)
  (if (vc-log-graph--feed-done vc-log-graph--feed)
      (romacs-list-rows-show-last)
    (setq vc-log-graph--to-end t)
    (add-hook 'pre-command-hook #'vc-log-graph--stay nil t)
    (force-mode-line-update)))

(defvar-keymap vc-log-graph-mode-map
  :doc "Keys of a log graph."
  :parent romacs-list-rows-mode-map
  "<remap> <end-of-buffer>" #'vc-log-graph-last
  "RET" #'vc-log-graph-show-commit
  "." #'vc-log-graph-mark
  "=" #'vc-log-graph-show-marked
  "i" #'vc-log-graph-describe
  "s" #'vc-log-filter-map-popup
  "w" #'vc-log-graph-copy-id
  "g" #'vc-log-graph-refresh
  "b" #'vc-ops-branch-map-popup
  "m" #'vc-ops-merge-map-popup
  "r" #'vc-ops-rebase-map-popup
  "A" #'vc-ops-cherry-pick-map-popup
  "V" #'vc-ops-revert-map-popup
  "X" #'vc-ops-reset-map-popup
  "t" #'vc-ops-tag-map-popup
  "B" #'vc-ops-bisect-map-popup
  "z" #'vc-ops-stash-map-popup
  "f" #'vc-ops-fetch-map-popup
  "F" #'vc-ops-pull-map-popup
  "P" #'vc-ops-push-map-popup)

(define-derived-mode vc-log-graph-mode romacs-list-rows-mode "Log"
  "A log of commits, a line each under their graph.
\\{vc-log-graph-mode-map}"
  :interactive nil
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              romacs-list-rows-slice 100
              romacs-list-rows-columns (vc-log-graph--columns 9)
              romacs-list-fit-function #'vc-log-graph--fit
              romacs-list-empty-function #'vc-log-graph--empty
              truncate-string-ellipsis "…" ; One column's pixels: the columns after it count on that.
              revert-buffer-function (lambda (&rest _) (vc-log-graph-refresh))
              vc-ops-revision-function #'vc-log-graph--commit-at-point
              vc-ops-range-function #'vc-log-graph--range-at-point
              vc-ops-name-function #'vc-log-graph--name-at-point
              vc-commit-parent-loaded-function #'vc-log-graph--loaded-p
              vc-ops-shows-function #'vc-log-graph--shows-p)
  (romacs-view-keys-live-header
   #'vc-log-graph--header
   (lambda () (list vc-log-graph--title vc-log-graph--scope (vc-log-graph--status) (vc-icon 'commit))))
  (romacs-set-page-default 160)         ; A subject stands after its graph and names.
  (romacs-list-inset 6)
  (vc-log-track-setup)
  (add-hook 'romacs-list-highlight-hook #'vc-log-graph--show-mark nil t)
  (dolist (hook '(quit-window-hook kill-buffer-hook change-major-mode-hook))
    (add-hook hook #'vc-log-graph--close-preview nil t))
  (add-hook 'post-command-hook #'vc-log-graph--schedule-follow nil t)
  (add-hook 'romacs-list-highlight-hook #'vc-log-graph--schedule-follow nil t)
  (vc-ops-refresh-when-shown (lambda () (unless (romacs-desktop-view-supersede) (vc-log-graph--list t))))
  (dolist (hook '(kill-buffer-hook change-major-mode-hook)) (add-hook hook #'vc-log-graph--stop nil t)))

(defun vc-log-graph--refresh-icons ()
  "Refit loaded pages and leave unseen rows for their next page read."
  (cl-incf vc-log-graph--icon-version)
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'vc-log-graph-mode)
        (romacs-list-rows-redraw)))))

(add-hook 'romacs-icons-refresh-hook #'vc-log-graph--refresh-icons)

;; Across a restart: what the log lists and the commit at point.
(romacs-desktop-view-define 'vc-log-graph-mode
  :save (lambda ()
          (when vc-log-graph--root
            `((,vc-log-graph--root ,vc-log-graph--backend ,vc-log-graph--scope)
              :base ,vc-log-graph--base-scope :title ,vc-log-graph--title
              :preview ,(cond ((eq vc-log-graph--preview 'auto) 'auto)
                              ((and vc-log-graph--preview
                                    (eq vc-log-graph--preview (vc-log-graph--inspector-window))) 'owned)
                              (t 'manual))
              :spot ,(or (romacs-list-rows-spot) (plist-get (cdr (romacs-desktop-view-recipe)) :spot)))))
  :fill (pcase-lambda (`(,root ,backend ,scope) how)
          (setq default-directory root vc-log-graph--root root
                vc-log-graph--backend backend vc-log-graph--scope scope
                vc-log-graph--base-scope (plist-get how :base) vc-log-graph--title (plist-get how :title)
                vc-log-graph--preview (pcase (plist-get how :preview)
                                        ('manual nil)
                                        ('owned (or (vc-log-graph--inspector-window) 'auto))
                                        (_ 'auto)))
          (vc-change-check-root root backend)
          (vc-log-graph--list (plist-get how :spot)))
  :refresh #'vc-log-graph-refresh)

;;; Opening a log

(defun vc-log-graph--suffix (title)
  "Distinguish named histories from the default log."
  (if (member title '(nil "head" "log")) "" (concat " · " title)))

(defun vc-log-graph--buffer-name (root title)
  "Reuse the log of ROOT called TITLE, including a view awaiting restore."
  (or (cl-loop for buffer in (buffer-list)
               when (and (eq (buffer-local-value 'major-mode buffer) 'vc-log-graph-mode)
                         (with-current-buffer buffer
                           (let ((recipe (romacs-desktop-view-recipe)))
                             (and (equal root (or vc-log-graph--root (caar recipe)))
                                  (equal (vc-log-graph--suffix title)
                                         (vc-log-graph--suffix (or vc-log-graph--title (plist-get (cdr recipe) :title))))))))
               return (buffer-name buffer))
      (let ((name (format "Log · %s%s" (file-name-nondirectory (directory-file-name root))
                          (vc-log-graph--suffix title))))
        (if (get-buffer name)
            (generate-new-buffer-name (format "%s <%s>" name (abbreviate-file-name root)))
          name))))

;;;###autoload
(defun vc-log-graph-show (root scope &optional title)
  "Show the log of SCOPE in the worktree ROOT, called TITLE; return its buffer.
SCOPE is a plist: :revisions, the revisions whose history it lists (by
default the head), :all non-nil for every ref's, :exclude, revisions
whose history it leaves out, and :file, a file, relative to ROOT, whose
history it follows through renames.  A log of the same scope lists
its commits anew, and stays on the commit at point unless that was the
first."
  (vc-log-graph--show nil root scope title))

(defun vc-log-graph--show (backend root scope title)
  "Display SCOPE in ROOT under TITLE, detecting BACKEND if nil."
  (let* ((root (file-name-as-directory (expand-file-name root)))
         (backend (or backend (vc-responsible-backend root t)
                      (user-error "%s is under no version control" root)))
         (title (or title "log"))
         (buffer (get-buffer-create (vc-log-graph--buffer-name root title))))
    (with-current-buffer buffer
      (if (and (derived-mode-p 'vc-log-graph-mode) (eq vc-log-graph--backend backend)
               (equal vc-log-graph--scope scope))
          (vc-log-graph-refresh (not (romacs-list-rows-at-first-p)))
        (vc-log-graph-mode)
        (setq default-directory root vc-log-graph--root root vc-log-graph--backend backend
              vc-log-graph--scope scope vc-log-graph--base-scope scope vc-log-graph--title title)
        (vc-log-graph-refresh)))
    (pop-to-buffer buffer)
    buffer))

;;;###autoload
(defun vc-log-graph-repository (&optional all)
  "Show the log of the current repository's head; with ALL, of every ref.
Outside a repository, prompt for a directory.
A backend without log graphs shows its root log (`vc-print-root-log')."
  (interactive "P")
  (let* ((here (or (bound-and-true-p vc-dir-backend)
                   (vc-responsible-backend default-directory t)))
         (default-directory (if here default-directory (vc-log-graph--read-directory)))
         (backend (or here (vc-responsible-backend default-directory))))
    (pcase (vc-log-graph--here backend)
      (`(,_ ,root)
       (vc-log-graph--show backend root (and all '(:all t)) (if all "all refs" "head")))
      (_ (let ((vc-buffer-overriding-fileset (list backend (list default-directory))))
           (call-interactively #'vc-print-root-log))))))

;;;###autoload
(defun vc-log-graph-file (&optional ask)
  "Show the log of the current buffer's file, followed through renames.
With ASK, out of a file's buffer, or with a backend without log graphs,
show the log of the current fileset (`vc-print-log'), with its prompts."
  (interactive "P")
  (pcase (and buffer-file-name (not ask) (vc-log-graph--here))
    (`(,backend ,root)
     (let ((file (file-relative-name (file-truename buffer-file-name) (file-truename root))))
       (vc-log-graph--show backend root (list :file file) file)))
    (_ (call-interactively #'vc-print-log))))

;;;###autoload
(defun vc-log-graph-range (base target)
  "Show the log of the commits TARGET has and BASE lacks."
  (interactive (let* ((root (vc-change--root))
                      (base (vc-change-read-revision "Log from revision: " root)))
                 (list base (vc-change-read-revision (format "Log from %s to revision: " base) root))))
  (vc-log-graph-show (vc-change--root) (list :revisions (list target) :exclude (list base))
                     (format "%s..%s" base target)))

(provide 'vc-log-graph)
;;; vc-log-graph.el ends here
