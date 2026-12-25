;;; romacs-mail-search.el --- Paged mail thread search view -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Thread list view built on `romacs-list-rows-mode' and `romacs-rows-sql'.
;; The daemon compiles a query into SQL (`from', `where', `args') which is
;; passed unchanged to `romacs-rows-sql' over the read-only SQLite index.
;;
;; `s' searches as the query is typed: the list shows the newest
;; `romacs-mail-search-live-limit' threads of each query typed so far
;; and RET keeps it (all of it).  For a query with words, each row shown
;; asks the daemon why it matched (`hits') and shows that line, its words
;; marked; a thread opens with the query, its matches marked.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'keymap-popup)
(require 'romacs-key-hint)
(require 'romacs-mail)
(require 'romacs-mail-commands)
(require 'romacs-mail-desktop)
(require 'romacs-desktop-view)
(require 'romacs-mail-find)
(require 'romacs-working)
(require 'romacs-rows)
(require 'romacs-list-rows)

(declare-function romacs-mail-show "romacs-mail-show" (thread-id &optional query single terms))
(declare-function romacs-mail-tree "romacs-mail-tree" (thread-id &optional query))
(declare-function romacs-option-save "romacs-option" (symbol value))
(declare-function romacs-mail-compose "romacs-mail-send" (&optional to subject other-headers continue switch-function yank-action send-actions return-action))
(declare-function romacs-mail-reply "romacs-mail-send" (message &optional all))
(declare-function romacs-mail-forward "romacs-mail-send" (message))

(defconst romacs-mail-search--sql-columns
  '("newest" "subject" "authors" "total" "unread" "tags" "attach")
  "Thread columns selected from the daemon's SQL relation (doc/mail-protocol.org).")

(defconst romacs-mail-search--columns
  '(("State" 1 5) ("Date" 2 6 :align right) ("Thread" 4 nil))
  "Display columns of `romacs-mail-search-mode': invariant state slots
(unread in col 1, flag/attach/replied in col 3) matching `romacs-mail-tree'.")

(defconst romacs-mail-search--lead 13 "Columns the State and Date take, with their gaps.")
(defconst romacs-mail-search--subject-col 38 "Column where a wide row's subject starts.")
(defconst romacs-mail-search--narrow-width 88 "Columns under which a search list is narrow.")
(defconst romacs-mail-search--narrow-subject-col 20 "Column where a narrow row's subject starts.")
(defconst romacs-mail-search--header-hints
  '(romacs-mail-search-show-thread romacs-mail-search-filter romacs-mail-search-help
    romacs-mail-archive romacs-mail-search)
  "Commands the search header line names as space permits, in order.")
(defconst romacs-mail-search--state-tags '("unread" "flagged" "replied" "attachment")
  "Tags already rendered as state glyphs and hidden from tag chips.")

(defvar-local romacs-mail-search--base-query nil "Unfiltered base query for this search buffer.")
(defvar-local romacs-mail-search--filter nil "Active in-place filter narrowing base query, or nil.")
(defvar-local romacs-mail-search--query nil "Effective query string displayed by this search buffer.")
(defvar-local romacs-mail-search--source nil "Wrapped `romacs-rows-source' currently shown.")
(defvar-local romacs-mail-search--slot nil
  "(CONNECTION . ID) of the slot the daemon keeps this list's rows in, or nil.")
(defvar-local romacs-mail-search--slot-dirty nil "Non-nil when an in-flight replace may have overwritten our slot.")
(defvar-local romacs-mail-search--partial nil "Non-nil when the list holds only the newest matching threads.")
(defvar-local romacs-mail-search--live nil
  "Non-nil while the list is a live search's preview: it asks the newest
threads only, also when it searches again for changed mail.")
(defvar-local romacs-mail-search--pending nil "The query asked and not yet answered, or nil.")
(defvar-local romacs-mail-search--pending-filter nil "Filter of the in-flight `search' request, applied on success.")
(defvar-local romacs-mail-search--changed nil
  "Non-nil when mail changed while a search was asked: search again
once it is answered.")
(defvar-local romacs-mail-search--shown nil
  "The index, query and daemon's `from', `where' and `args' the list shows,
nil while it is drawn.")
(defvar-local romacs-mail-search--seen nil "Which messages the query matched, as `search' said it, for `*'.")
(defvar-local romacs-mail-search--terms nil
  "The query's text terms, as the daemon's `search' gave them.")
(defvar-local romacs-mail-search--hits nil
  "Hash table from a thread id to why it matched (a `hits' hash table),
`wait' while asked, or `none'.")
(defconst romacs-mail-search-live-limit 200
  "Threads a search shows while its query is typed: the newest.")
(defvar-local romacs-mail-search--on-reply nil
  "Function told how many threads a reply found (nil after an error).")
(defvar romacs-mail-search--preview nil
  "The search buffer shown while a query is typed, for the search to keep.")

(defvar-local romacs-mail-search--before nil "How the list was before a filter that was given up, as a recipe has it.")

;;; Pure row formatting

(defun romacs-mail-search--hidden-tags (query)
  "Return tags hidden from search chips for QUERY."
  (append romacs-mail-search--state-tags (romacs-mail-find-query-tags query)))

(defun romacs-mail-search--author (authors hit unread narrow column)
  "Fit the sender of HIT or AUTHORS before COLUMN in a NARROW or wide row.
Use the first name in narrow lists, and the heavier face when UNREAD."
  (let* ((sender (and hit (gethash "author" hit)))
         (from (and (stringp sender) (romacs-mail-split-from sender)))
         (who (if from (or (car from) (cdr from) "") authors))
         (name (if narrow (romacs-mail-find-first-name who) who)))
    (propertize (romacs-mail-truncate-width name (- column romacs-mail-search--lead 2))
                'face (if unread 'romacs-mail-author 'romacs-mail-author-read))))

(defun romacs-mail-search--narrow-p (width)
  "Whether a list WIDTH columns wide is narrow: one state glyph, short
dates and first names, the hit line before tags and counts."
  (< (or width 100) romacs-mail-search--narrow-width))

(defun romacs-mail-search--subject-and-hit (subject total hit budget narrow char-px)
  "Fit SUBJECT, message TOTAL and the excerpt of HIT in BUDGET columns.
The subject takes what it needs up to half the room (a third when NARROW),
never under 14 columns, and the hit the rest; the hit has none when that
is too short to read, the subject then all of it.  CHAR-PX is the font
cell width."
  (let* ((count (if (and (integerp total) (> total 1) (not (and narrow hit)))
                    (propertize (format " (%d)" total) 'face 'romacs-mail-count)
                  ""))
         (room (min budget (max 14 (/ budget (if narrow 3 2)))
                    (+ (string-width subject) (string-width count))))
         (hit (and hit (>= (- budget room) (if narrow 14 20)) hit))
         (room (if hit room budget)))
    (concat (romacs-mail-find-fit-subject subject count room char-px)
            (if hit (concat "  " (romacs-mail-find-excerpt hit (- budget room 2))) ""))))

(defun romacs-mail-search--format-row (raw sql-key &optional hidden width char-px hit)
  "Format RAW and SQL-KEY as a thread row WIDTH columns wide, omitting HIDDEN tags.
CHAR-PX is the font cell width.  A search HIT supplies its own author and
highlighted excerpt.  Narrow rows give up tags and count for that excerpt."
  (let* ((id (nth 0 raw))
         (newest (nth 1 raw))
         (subject (or (nth 2 raw) "(no subject)"))
         (authors (or (nth 3 raw) ""))
         (total (or (nth 4 raw) 1))
         (unread (or (nth 5 raw) 0))
         (tags (split-string (or (nth 6 raw) "") " " t))
         (attach (or (nth 7 raw) 0))
         (unread-p (or (and (integerp unread) (> unread 0)) (member "unread" tags)))
         (narrow (romacs-mail-search--narrow-p width))
         (column (if narrow romacs-mail-search--narrow-subject-col romacs-mail-search--subject-col))
         (avail (max 20 (- (or width 100) column)))
         (text (romacs-mail-find-hit-text hit 'romacs-mail-snippet))
         (chips (if (and narrow text) ""
                  (romacs-mail-format-tags-bounded tags (or hidden romacs-mail-search--state-tags)
                                                   (min 40 (max 12 (/ avail 2))))))
         (chips-w (string-width chips))
         (budget (max 10 (- avail (if (> chips-w 0) (+ chips-w 3) 1))))
         (author (romacs-mail-search--author authors (and text hit) unread-p narrow column))
         (title (romacs-mail-search--subject-and-hit
                 (romacs-mail-find-subject subject unread-p) total text budget narrow char-px))
         (body (concat author (propertize " " 'display `(space :align-to ,(romacs-mail-find-align column char-px))) title
                       (when (> chips-w 0) (romacs-mail-find-chips-pad chips-w char-px)) chips))
         (state (romacs-ui-state-slots
                 (list (and unread-p (romacs-mail-glyph 'unread 'romacs-mail-unread-mark))
                       (romacs-mail-find-secondary-mark tags attach))))
         (meta (list :thread (nth 8 raw) :newest newest :subject subject :authors authors
                     :total total :unread unread :tags tags :attach attach :mails (nth 9 raw))))
    (vector id state (propertize (romacs-mail-compact-date newest) 'face 'romacs-mail-date)
            author body chips meta sql-key)))

(defun romacs-mail-search--format-page (page key-fn &optional buf hidden hits)
  "Return PAGE with its `:rows' formatted using KEY-FN for BUF and HIDDEN tags.
HITS maps a thread id to why it matched."
  (let* ((raw-rows (plist-get page :rows))
         (start (or (plist-get page :start) 0))
         (n (plist-get page :n))
         (slice (if n (seq-subseq raw-rows start (+ start n))
                  (if (> start 0) (seq-subseq raw-rows start) raw-rows)))
         (metrics (romacs-mail-find-buffer-metrics buf))
         (first-key (plist-get page :first))
         ;; Measured as the list shows them.
         (formatted (with-current-buffer (if (buffer-live-p buf) buf (current-buffer))
                      (vconcat
                       (seq-map-indexed
                        (lambda (raw idx)
                          (let ((hit (and hits (gethash (nth 0 raw) hits))))
                            (romacs-mail-search--format-row
                             raw (funcall key-fn raw first-key idx) hidden
                             (car metrics) (cdr metrics) (and (hash-table-p hit) hit))))
                        slice)))))
    (list :rows formatted
          :first (plist-get page :first)
          :last (plist-get page :last)
          :less (plist-get page :less)
          :more (plist-get page :more)
          :stamp (plist-get page :stamp))))

;;; Rows read, and why they matched

(defconst romacs-mail-search--ages-last 300
  "The seconds the ages in a list's rows (`12m', `3h') stand as they were
read when the list is shown again.")

(defun romacs-mail-search--wrap-source (sql-source &optional query terms hits)
  "Wrap `romacs-rows-sql' SQL-SOURCE to yield formatted mail thread rows for QUERY.
HITS keeps why each row matched the TERMS of QUERY."
  (let* ((key-fn (romacs-rows-source-key sql-source))
         (buf (current-buffer))
         (hidden (romacs-mail-search--hidden-tags query))
         (format (lambda (p)
                   (let ((page (romacs-mail-search--format-page p key-fn buf hidden hits)))
                     (when (and terms hits) (romacs-mail-search--want-hits buf query hits (plist-get page :rows)))
                     page))))
    (romacs-rows-source
     (lambda (view anchor n land)
       (let ((page (romacs-rows-ask sql-source view anchor n
                                    (lambda (p) (funcall land (funcall format p))))))
         (if (romacs-rows-page-p page)
             (funcall format page)
           page)))
     :id 0
     :key (lambda (row &rest _) (aref row 7))
     :current (lambda (stamp read)
                (and (< (- (float-time) read) romacs-mail-search--ages-last)
                     (romacs-rows-current-p sql-source stamp read)))
     :cancel (lambda (ticket) (romacs-rows-cancel sql-source ticket)))))

(defun romacs-mail-search--want-hits (buf query hits rows)
  "Ask the daemon why the threads of ROWS (formatted rows) in BUF matched QUERY,
those not in HITS yet; draw them again when it answers.  After an error
they are asked again when their page is next read."
  (when (and (romacs-mail-connected-p) (buffer-live-p buf))
    (let ((want nil))
      (seq-doseq (row rows)
        (let ((id (aref row 0)))
          (unless (gethash id hits)
            (puthash id 'wait hits)
            (push id want))))
      (when want
        (romacs-mail-request
         "hits" (romacs-agent-rpc-object "query" query
                                         "threads" (vconcat want)
                                         "utc_offset" (romacs-mail-utc-offset))
         (lambda (result err)
           (let ((found nil))
             (unless err
               (seq-doseq (hit (gethash "hits" result))
                 (puthash (gethash "thread" hit) hit hits)
                 (push (gethash "thread" hit) found)))
             (dolist (id want)
               (when (eq (gethash id hits) 'wait)
                 (if err (remhash id hits) (puthash id 'none hits))))
             (when (and found (buffer-live-p buf))
               (with-current-buffer buf
                 (when (and (eq hits romacs-mail-search--hits) romacs-mail-search--source)
                   (romacs-rows-changed romacs-mail-search--source found)))))))))))

;;; Query loading and live updates

(defun romacs-mail-search--base ()
  "Return the unfiltered base query for the current search buffer."
  (or romacs-mail-search--base-query romacs-mail-search--query "*"))

(defun romacs-mail-search-filtered-p ()
  "Return non-nil when the current search buffer has an active or pending filter."
  (and (or romacs-mail-search--filter
           (and romacs-mail-search--pending romacs-mail-search--pending-filter)
           (romacs-list-rows-filter-text))
       t))

(defun romacs-mail-search--header-line ()
  "Build the header line string for the current search buffer."
  (let* ((win (get-buffer-window (current-buffer)))
         (width (if win (window-body-width win) (frame-width)))
         (pending-f (and romacs-mail-search--pending romacs-mail-search--pending-filter))
         (filter (or romacs-mail-search--filter pending-f (romacs-list-rows-filter-text)))
         (clearable (romacs-mail-search-filtered-p))
         (clear-w (if clearable (string-width (romacs-key-hints '(romacs-mail-search-clear-filter) 'romacs-mail-muted width)) 0))
         (lead (romacs-mail-find-search-lead
                (romacs-mail-icon 'search 'romacs-mail-section)
                (or romacs-mail-search--base-query romacs-mail-search--pending romacs-mail-search--query "")
                filter (and (null romacs-mail-search--filter) pending-f 'romacs-mail-count)
                (if romacs-mail-search--pending (propertize " ..." 'face 'romacs-mail-count) "")
                (if (or (null romacs-mail-search--source) (romacs-mail-syncing-p))
                    (concat " " (romacs-working-still 4 'running)) "")
                (max 0 (- width (if clearable (+ clear-w 4) 4)))))
         (room (- width (string-width lead) 4))
         (cmds (if clearable (cons 'romacs-mail-search-clear-filter romacs-mail-search--header-hints)
                 romacs-mail-search--header-hints))
         (hints (if (> room 6) (romacs-key-hints cmds 'romacs-mail-muted room) "")))
    (romacs-mail-find-escape-header (if (string-empty-p hints) lead (concat lead "   " hints)))))

(defun romacs-mail-search--aged ()
  "The ids of the rows whose date reads otherwise by now than when drawn.
The newest are first: past the ages, a week back, the dates stay."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (cl-loop for row = (and (not (eobp)) (romacs-list-row)) while row
               for cells = (plist-get row :cells)
               for newest = (plist-get (aref cells 6) :newest)
               for aged = (not (equal (aref cells 2) (romacs-mail-compact-date newest)))
               while (or aged (not newest) (< (- (float-time) newest) (* 7 86400)))
               when aged collect (plist-get row :id)
               do (forward-line 1)))))

(defun romacs-mail-search--freshen (source)
  "Draw anew what is not as SOURCE, the shown rows, has it now; return SOURCE.
Shown again a moment ago, the list may have been drawn from these rows."
  (if (not (romacs-list-rows-current-p)) (romacs-rows-changed source)
    (when-let* ((aged (romacs-mail-search--aged)))
      (romacs-rows-changed source aged)))
  source)

(defun romacs-mail-search--apply-reply (query filter result)
  "Show RESULT, the reply to a `search' for QUERY as narrowed by FILTER.
The same query's rows again, as after changed mail or a whole search
replacing a live one, are drawn in place: the row at point and the
list's filter stay.  The list is QUERY's once its rows show."
  (let* ((db (or (romacs-mail-index-db) (error "Mail SQLite index is not open")))
         (where (gethash "where" result)) (args (gethash "args" result))
         (terms (gethash "terms" result)) (total (gethash "total" result))
         (slot (gethash "search" result)) (conn romacs-mail--conn)
         (shown (list db query (gethash "from" result) (list (gethash "mail" result) (gethash "mails" result))
                      (and (stringp where) (not (string-empty-p where)) where)
                      (and (vectorp args) (append args nil)) (gethash "thread" result)))
         (hits (or (and (equal (take 2 shown) (take 2 romacs-mail-search--shown)) romacs-mail-search--hits)
                   (make-hash-table :test #'eql)))
         (terms (and (vectorp terms) (append terms nil)))
         (source (if (and romacs-mail-search--source (equal shown romacs-mail-search--shown)
                          (not romacs-mail-search--before) (not (romacs-list-rows-filter-text)))
                     (romacs-mail-search--freshen romacs-mail-search--source)
                   (romacs-mail-search--show-source shown terms hits (romacs-mail-search--left query)))))
    (let ((inhibit-quit t))
      (setq romacs-mail-search--source source romacs-mail-search--shown shown romacs-mail-search--seen (gethash "seen" result)
            romacs-mail-search--query query romacs-mail-search--filter filter
            romacs-mail-search--terms terms romacs-mail-search--hits hits
            romacs-mail-search--slot (and (integerp slot) (cons conn slot)) romacs-mail-search--slot-dirty nil
            romacs-mail-search--partial (and (integerp total) (> total romacs-mail-search-live-limit)))
      (romacs-mail-point-drawn)
      (force-mode-line-update))
    (when romacs-mail-search--on-reply (funcall romacs-mail-search--on-reply total))
    (romacs-desktop-view-settle)))

(defun romacs-mail-search--left (query)
  "How the list was left that QUERY's new one replaces: before a filter given
up, a restored one, or the same search as the index was before; else nil."
  (or romacs-mail-search--before
      (when (or (romacs-desktop-view-recipe) (equal query romacs-mail-search--query))
        (cdr (romacs-desktop-view-current)))))

(defun romacs-mail-search--show-source (shown terms hits how)
  "Show the rows SHOWN says, with TERMS and HITS, left as HOW; return their source.
Until they do, the list is no query's."
  (pcase-let* ((`(,db ,query ,from ,names ,where ,args ,thread) shown)
               (source (romacs-mail-search--wrap-source
                        (romacs-rows-sql db :from from :columns (append romacs-mail-search--sql-columns names)
                                         :id "id" :order '(("newest" . desc) ("id" . asc))
                                         :where where :args args)
                        query terms hits)))
    (setq romacs-mail-search--shown nil)
    (romacs-mail-search--fit-columns)
    (romacs-mail-desktop-show-rows source how (lambda (name) (romacs-mail-search--number db thread name)))
    source))

(defun romacs-mail-search--number (db thread name)
  "The number in DB of the thread the mail NAME is in now, or nil: by THREAD,
the daemon's SQL for that."
  (and (stringp thread) name (caar (sqlite-select db thread (list name)))))

(defun romacs-mail-search--handle-reply (query live filter result err)
  "Handle the current `search' reply RESULT/ERR for QUERY, LIVE, and FILTER."
  (setq romacs-mail-search--pending nil romacs-mail-search--pending-filter nil)
  (force-mode-line-update)
  (cond
   ((romacs-mail-desktop-refused-p err (romacs-mail-index-db)
                                   (and (not live) (null romacs-mail-search--source) (equal query romacs-mail-search--base-query))))
   ((and err live) (when romacs-mail-search--on-reply (funcall romacs-mail-search--on-reply nil)))
   (err (romacs-mail--notify (format "Search error: %s" (romacs-mail-error-text err)) 'error)
        (let ((fallback (or (and romacs-mail-search--slot-dirty romacs-mail-search--query)
                            (and (null romacs-mail-search--source) romacs-mail-search--base-query))))
          (when (and fallback (not (equal query fallback)))
            (romacs-mail-search--run fallback nil (and romacs-mail-search--query romacs-mail-search--filter)))))
   ;; Only a query that searched takes the list's place: one typed half leaves the last one shown.
   (t (romacs-mail-search--apply-reply query filter result)))
  (setq romacs-mail-search--before nil)
  (when (and romacs-mail-search--changed romacs-mail-search--query)
    (setq romacs-mail-search--changed nil)
    (romacs-mail-search--run romacs-mail-search--query romacs-mail-search--live romacs-mail-search--filter)))

(defun romacs-mail-search--run (query &optional live filter)
  "Run daemon `search' for QUERY in the current search buffer.
LIVE, for a query being typed, asks only the newest threads and keeps
quiet about a query not yet whole.  FILTER becomes `romacs-mail-search--filter'
only when the request succeeds."
  (let* ((slot (and (eq (car romacs-mail-search--slot) romacs-mail--conn) (cdr romacs-mail-search--slot)))
         (params (apply #'romacs-agent-rpc-object
                        "query" query "utc_offset" (romacs-mail-utc-offset)
                        (append (and slot (list "replace" slot))
                                (and live (list "limit" romacs-mail-search-live-limit))))))
    (setq romacs-mail-search--live live romacs-mail-search--pending query
          romacs-mail-search--pending-filter filter
          romacs-mail-search--slot-dirty (or romacs-mail-search--slot-dirty (and slot t)))
    (force-mode-line-update)
    (romacs-mail-view-request
     "search" params
     (lambda (result err) (romacs-mail-search--handle-reply query live filter result err)))))

(defun romacs-mail-search--on-changed (params)
  "Notify every live search buffer that thread rows in PARAMS changed.
Why the changed threads matched is asked again, all threads' when PARAMS
names none.  Direct views draw at once (`romacs-rows-changed'); all search
again, materialized ones with `replace' so archived or deleted rows leave
the list, for which mail it is; while a search is asked, once it is answered."
  (let ((ids (append (and (hash-table-p params) (gethash "threads" params)) nil)))
    (dolist (buf (buffer-list))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when (derived-mode-p 'romacs-mail-search-mode)
            (when romacs-mail-search--hits
              (if ids (dolist (id ids) (remhash id romacs-mail-search--hits))
                (clrhash romacs-mail-search--hits)))
            (cond
             ;; Also the first search, before there are rows.
             (romacs-mail-search--pending (setq romacs-mail-search--changed t))
             ((null romacs-mail-search--query))
             (t (when (and romacs-mail-search--shown (null romacs-mail-search--slot))
                  (romacs-rows-changed romacs-mail-search--source ids))
                (romacs-mail-search--run romacs-mail-search--query romacs-mail-search--live romacs-mail-search--filter)))))))))

(defun romacs-mail-search--on-status (_params)
  "Refresh header-line busy indicators on open search buffers."
  (dolist (buf (buffer-list))
    (with-current-buffer buf (when (derived-mode-p 'romacs-mail-search-mode) (force-mode-line-update)))))
(defun romacs-mail-search--on-reconnect ()
  "Re-run searches in all open search buffers after daemon reconnect,
but those that have just asked."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (when (and (derived-mode-p 'romacs-mail-search-mode) (not (romacs-mail-view-asked-p "search")) (or romacs-mail-search--query (romacs-desktop-view-recipe)))
        (romacs-mail-search-refresh)))))
(add-hook 'romacs-mail-changed-functions #'romacs-mail-search--on-changed)
(add-hook 'romacs-mail-status-functions #'romacs-mail-search--on-status)
(add-hook 'romacs-mail-reconnect-functions #'romacs-mail-search--on-reconnect)

;;; Row inspection and actions

(defun romacs-mail-search--current-meta ()
  "The metadata plist of the thread row at point, or nil."
  (when-let* ((cells (plist-get (romacs-list-row) :cells)) ((>= (length cells) 7))) (aref cells 6)))

(defun romacs-mail-search--at-point ()
  "The thread at point, as `romacs-mail-point-function' gives it."
  (when-let* ((meta (romacs-mail-search--current-meta)))
    (list (plist-get meta :thread) meta (plist-get meta :subject))))

(defun romacs-mail-search--view-context ()
  "This list and the thread at point, as `romacs-mail-context-function' has it."
  (pcase-let ((`(,thread ,_ ,subject) (romacs-mail-search--at-point)))
    (list :kind "search" :buffer (buffer-name) :query romacs-mail-search--query :filter romacs-mail-search--filter
          :thread thread :subject subject)))

(defun romacs-mail-search--row (name)
  "The number of the row whose thread the mail NAME is in, nil without one.
An older mail that comes gives a thread another name."
  (when-let* ((shown romacs-mail-search--shown) (number (romacs-mail-search--number (car shown) (nth 6 shown) name))
              (rows (plist-get (romacs-rows-ask romacs-mail-search--source nil `(at ,number) 1 #'ignore) :rows)))
    (and (length> rows 0) (eql number (aref (elt rows 0) 0)) number)))

(defun romacs-mail-search--all ()
  "The query of all the list shows and which mail that was, for `*', or a refusal."
  (unless (member romacs-mail-search--pending (list nil romacs-mail-search--query)) (romacs-mail-refuse-all t))
  (if (and romacs-mail-search--shown romacs-mail-search--seen (romacs-list-rows-drawn-p) (not (romacs-list-rows-filter-text)))
      (cons romacs-mail-search--query romacs-mail-search--seen)
    (romacs-mail-refuse-all)))

(defun romacs-mail-search--target ()
  "What the shared mail commands act on: the thread at point."
  (let* ((meta (romacs-mail-point)) (thread (romacs-mail-term 'thread (plist-get meta :thread))))
    (list :query (romacs-mail-names-terms (append (json-parse-string (plist-get meta :mails)) nil))
          :tags (plist-get meta :tags)
          :all #'romacs-mail-search--all
          :with-message (lambda (fn) (romacs-mail-search--with-last-message fn (plist-get meta :thread)))
          :stash (list :id thread :from (plist-get meta :authors) :subject (plist-get meta :subject)
                       :tags (plist-get meta :tags) :query romacs-mail-search--query))))

(defun romacs-mail-search-show-thread ()
  "Open the thread at point as `romacs-mail-thread-view' says.
A single-message thread opens directly in `romacs-mail-show-mode'."
  (interactive nil romacs-mail-search-mode)
  (let ((meta (romacs-mail-point)))
    (romacs-mail-show (plist-get meta :thread) romacs-mail-search--query
                      (eql (plist-get meta :total) 1) romacs-mail-search--terms)))

(defun romacs-mail-search-tree ()
  "Open the thread at point as a tree."
  (interactive nil romacs-mail-search-mode)
  (require 'romacs-mail-tree)
  (romacs-mail-tree (plist-get (romacs-mail-point) :thread) romacs-mail-search--query))

(defun romacs-mail-search--set-filter (filter)
  "Apply in-place FILTER (nil or blank clears) over the buffer's base query."
  (let ((filter (and filter (not (string-blank-p filter)) (string-trim filter))))
    (if (romacs-desktop-view-recipe)
        (progn (setq romacs-mail-search--filter filter romacs-mail-search--pending nil)
               (romacs-desktop-view-supersede))
      (romacs-mail-search--narrow-to filter))))

(defun romacs-mail-search--narrow-to (filter)
  "Search this list's base query narrowed to FILTER, unless it shows that."
  (let* ((base (romacs-mail-search--base))
         (effective (romacs-mail-find-combine-query base filter))
         (had-view (romacs-list-rows-filter-text)))
    (setq romacs-mail-search--base-query base)
    (when (and had-view romacs-mail-search--source)
      (romacs-list-rows-show romacs-mail-search--source))
    (if (and (equal romacs-mail-search--query effective)
             (equal romacs-mail-search--filter filter)
             (not (or romacs-mail-search--before romacs-mail-search--partial
                      romacs-mail-search--pending romacs-mail-search--slot-dirty)))
        (force-mode-line-update)
      (romacs-mail-search--run effective nil filter))
    (romacs-mail-view-await "search")))

(defun romacs-mail-search--live-reply (buf minibuffer)
  "Return an `--on-reply' callback updating MINIBUFFER and BUF's point."
  (lambda (total)
    (romacs-mail-find-status (if total (romacs-counted total "thread") "") minibuffer)
    (goto-char (point-min))
    (dolist (w (get-buffer-window-list buf nil t)) (set-window-point w (point)))
    (romacs-list-highlight)))

(defun romacs-mail-search--preview-filter (buf base text minibuffer)
  "Preview filter TEXT over BASE in search buffer BUF, updating MINIBUFFER."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let ((filter (and text (not (string-blank-p text)) (string-trim text))))
        (setq romacs-mail-search--base-query base
              romacs-mail-search--on-reply (romacs-mail-search--live-reply buf minibuffer))
        (romacs-mail-find-status "..." minibuffer)
        (romacs-mail-search--run (romacs-mail-find-combine-query base text) t filter)))))

(defun romacs-mail-search--read-filter ()
  "Read an in-place filter over the search header line, previewing as typed."
  (let ((buf (current-buffer)) (base (romacs-mail-search--base))
        (before (cdr (romacs-desktop-view-current)))
        (old (if romacs-mail-search--pending romacs-mail-search--pending-filter romacs-mail-search--filter))
        (previewed nil) (done nil))
    (unwind-protect
        (prog1 (romacs-mail-read-query
                "Filter: " (or old "")
                (lambda (text)
                  (setq previewed t)
                  (romacs-mail-search--preview-filter buf base text (current-buffer)))
                t)
          (setq done t))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (setq romacs-mail-search--on-reply nil romacs-mail-search--live nil)
          (when (and (not done) previewed)
            (setq romacs-mail-search--before before)
            (romacs-mail-search--set-filter old)))))))

(defun romacs-mail-search-filter (filter)
  "Filter this search buffer in place by FILTER; empty input clears the filter."
  (interactive (list (romacs-mail-search--read-filter)) romacs-mail-search-mode)
  (romacs-mail-search--set-filter filter))

(defun romacs-mail-search-clear-filter ()
  "Clear any active filter and restore the unfiltered base search."
  (interactive nil romacs-mail-search-mode)
  (if (not (romacs-mail-search-filtered-p)) (message "No filter active")
    (romacs-mail-search--set-filter nil)))

(defun romacs-mail-search-filter-by-tag (tag)
  "Filter this search buffer in place to threads tagged TAG; empty clears."
  (interactive (list (completing-read "Filter by tag: " (romacs-mail-known-tags) nil nil nil
                                      'romacs-mail-tag-history))
               romacs-mail-search-mode)
  (let ((tag (string-trim (or tag ""))))
    (romacs-mail-search--set-filter (and (not (string-empty-p tag)) (concat "tag:" tag)))))

(defun romacs-mail-search-edit (query)
  "Search QUERY, read starting from this one."
  (interactive (list (romacs-mail-search-read "Edit search: " romacs-mail-search--query))
               romacs-mail-search-mode)
  (romacs-mail-search query))

(defun romacs-mail-search-save (name key)
  "Save this query as a saved search NAME, on KEY under the jump (none when empty).
It persists in the image, as `romacs-option-save' does."
  (interactive (list (read-string "Name: " romacs-mail-search--query)
                     (let ((key (read-string "Jump key (empty for none): ")))
                       (unless (or (string-empty-p key) (key-valid-p key))
                         (user-error "Not a key: %s" key))
                       key))
               romacs-mail-search-mode)
  (require 'romacs-option)
  (romacs-option-save
   'romacs-mail-saved-searches
   (append romacs-mail-saved-searches
           (list (append (list :name name :query romacs-mail-search--query)
                         (and (not (string-empty-p key)) (list :key key))))))
  (message "Saved search %s" name))

(defun romacs-mail-search-refresh ()
  "Re-run the current (or pending) search query."
  (interactive nil romacs-mail-search-mode)
  (let ((query (or romacs-mail-search--pending romacs-mail-search--query romacs-mail-search--base-query))
        (filter (cond (romacs-mail-search--pending romacs-mail-search--pending-filter)
                      (romacs-mail-search--query romacs-mail-search--filter))))
    (unless (or (romacs-desktop-view-refill) (null query)) (romacs-mail-search--run query nil filter))))

(defun romacs-mail-search--with-last-message (action &optional thread)
  "Fetch THREAD, else the one at point, and pass its last message to ACTION."
  (require 'romacs-mail-send)
  (let ((thread (or thread (plist-get (romacs-mail-point) :thread))))
    (romacs-mail-request
     "show" (romacs-agent-rpc-object "thread" thread)
     (lambda (result err)
       (if err
           (romacs-mail--notify (format "Show failed: %s" (romacs-mail-error-text err)) 'error)
         (if-let* ((messages (append (gethash "messages" result) nil))) (funcall action (car (last messages)))
           (romacs-mail--notify "Thread has no messages" 'error)))))))

(defun romacs-mail-search-reply ()
  "Reply to the last message in the thread at point."
  (interactive nil romacs-mail-search-mode)
  (romacs-mail-search--with-last-message (lambda (m) (romacs-mail-reply m nil))))
(defun romacs-mail-search-reply-all ()
  "Reply to all recipients of the last message in the thread at point."
  (interactive nil romacs-mail-search-mode)
  (romacs-mail-search--with-last-message (lambda (m) (romacs-mail-reply m t))))
(defun romacs-mail-search-forward ()
  "Forward the last message in the thread at point."
  (interactive nil romacs-mail-search-mode)
  (romacs-mail-search--with-last-message #'romacs-mail-forward))

;;; Mode and entry point

(keymap-popup-define romacs-mail-search-mode-map
  "Mail Search"
  :parent romacs-list-rows-mode-map
  :group "Read"
  "RET" ("Open thread" romacs-mail-search-show-thread)
  "z" ("Open as tree" romacs-mail-search-tree)
  "SPC" ("Scroll down" scroll-up-command)
  "DEL" ("Scroll up" scroll-down-command)
  "<" ("First thread" romacs-list-rows-first)
  ">" ("Last thread" romacs-list-rows-last)
  :group "Query"
  "/" ("Filter" romacs-mail-search-filter)
  "L" ("Clear filter" romacs-mail-search-clear-filter)
  "t" ("Filter by tag" romacs-mail-search-filter-by-tag)
  "s" ("New search" romacs-mail-search)
  "E" ("Edit search" romacs-mail-search-edit)
  "j" ("Saved search" romacs-mail-jump)
  "S" ("Save this search" romacs-mail-search-save)
  "=" ("Refresh" romacs-mail-search-refresh)
  "G" ("Sync" romacs-mail-sync)
  :group "Tag"
  "a" ("Archive" romacs-mail-archive)
  "+" ("Add tags" romacs-mail-add-tag)
  "-" ("Remove tags" romacs-mail-remove-tag)
  "*" ("Tag all matching" romacs-mail-tag-all)
  "k" ("Tag menu" romacs-mail-tag-jump)
  :group "Message"
  "d" ("Delete" romacs-mail-delete)
  "c" ("Copy" :keymap romacs-mail-stash-map)
  :group "Compose"
  "m" ("New message" romacs-mail-compose)
  "r" ("Reply" romacs-mail-search-reply)
  "R" ("Reply all" romacs-mail-search-reply-all)
  "f" ("Forward" romacs-mail-search-forward)
  :group "View"
  "?" ("Help" romacs-mail-search-help)
  "q" ("Quit" quit-window))
;; Keys that repeat another's command: bound, not listed in the menu.
(keymap-set romacs-mail-search-mode-map "l" #'romacs-mail-search-filter)
(keymap-set romacs-mail-search-mode-map "<remap> <isearch-forward>" #'isearch-forward)
(keymap-set romacs-mail-search-mode-map "b" #'scroll-down-command)
(keymap-set romacs-mail-search-mode-map "u" #'romacs-mail-search-refresh)
(keymap-set romacs-mail-search-mode-map "g" #'romacs-mail-search-refresh)
(keymap-set romacs-mail-search-mode-map "x" #'quit-window)

(defun romacs-mail-search-help ()
  "Open the floating glass command menu for `romacs-mail-search-mode'."
  (interactive nil romacs-mail-search-mode)
  (keymap-popup romacs-mail-search-mode-map))

(define-derived-mode romacs-mail-search-mode romacs-list-rows-mode "Mail-Search"
  "Major mode for paged mail thread search results.
\\{romacs-mail-search-mode-map}"
  :interactive nil
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              romacs-list-rows-columns romacs-mail-search--columns
              romacs-list-rows-slice romacs-mail-find-slice
              romacs-list-rows-filter-command #'romacs-mail-search-filter
              truncate-string-ellipsis "…"
              romacs-mail-target-function #'romacs-mail-search--target
              romacs-mail-context-function #'romacs-mail-search--view-context
              romacs-mail-next-function #'romacs-list-next
              header-line-format '(:eval (romacs-mail-search--header-line))
              romacs-list-empty-function (lambda () (propertize "No matching threads." 'face 'romacs-mail-muted))
              romacs-mail-point-row-function #'romacs-mail-search--row
              revert-buffer-function (lambda (&rest _) (romacs-mail-search-refresh)))
  (romacs-mail-point-guard #'romacs-mail-search--at-point)
  (add-hook 'romacs-list-highlight-hook (lambda () (when romacs-mail-search--shown (romacs-mail-point-drawn))) nil t)
  (add-hook 'window-size-change-functions #'romacs-mail-search--resized nil t)
  (romacs-mail-find-track-row))

(put 'romacs-mail-search-mode 'romacs-mail-keep-index-open t)
(add-hook 'romacs-mail-search-mode-hook #'romacs-mail-find-disable-hl-line)
(defvar-local romacs-mail-search--narrow nil "Whether the list was last laid out narrow.")
(defun romacs-mail-search--fit-columns ()
  "Note whether the list is narrow for its width; non-nil when that changed."
  (let ((narrow (romacs-mail-search--narrow-p (romacs-list-columns (current-buffer)))))
    (unless (eq narrow romacs-mail-search--narrow)
      (setq romacs-mail-search--narrow narrow) t)))
(defun romacs-mail-search--resized (window)
  "Lay the list in WINDOW out again when its width crosses into narrow or out."
  (with-current-buffer (window-buffer window)
    (when (and romacs-mail-search--source (romacs-mail-search--fit-columns))
      (romacs-list-rows-redraw))))

;;; Across a restart

(defun romacs-mail-search--recipe ()
  "What a restart keeps of this search and the thread at point, nil for a preview."
  (when romacs-mail-search--base-query
    (let ((spot (romacs-list-rows-spot)) (how (cdr (romacs-desktop-view-recipe))))
      (list romacs-mail-search--base-query
            :filter (if romacs-mail-search--pending romacs-mail-search--pending-filter romacs-mail-search--filter)
            :spot (or spot (plist-get how :spot))
            :thread (or (romacs-mail-point-saved) (plist-get how :thread))))))
(defun romacs-mail-search--fill (query how)
  "Search QUERY again in this restored list, narrowed as HOW says."
  (let ((filter (plist-get how :filter)))
    (setq romacs-mail-search--base-query query romacs-mail-search--filter filter)
    (romacs-mail-search--run (romacs-mail-find-combine-query query filter) nil filter)))
(romacs-desktop-view-define 'romacs-mail-search-mode
  :save #'romacs-mail-search--recipe :fill #'romacs-mail-search--fill :refresh #'romacs-mail-search-refresh)

;;; Searching as the query is typed

(defun romacs-mail-search-read (prompt &optional initial)
  "Read a query with PROMPT (INITIAL its start), showing its threads as it
is typed in the window it was asked from.  The list is left for
`romacs-mail-search' to keep; \\[keyboard-quit] puts the window back."
  (let* ((window (selected-window))
         (before (list (window-buffer window) (window-start window) (window-point window)))
         (preview nil) (done nil))
    (when (buffer-live-p romacs-mail-search--preview) (kill-buffer romacs-mail-search--preview))
    (unwind-protect
        (prog1 (romacs-mail-read-query
                prompt initial
                (lambda (query)
                  (when (window-live-p window)
                    (let ((minibuffer (current-buffer)))
                      (unless (buffer-live-p preview)
                        (setq preview (generate-new-buffer "*romacs-mail-search*"))
                        (with-current-buffer preview (romacs-mail-search-mode)))
                      (unless (eq (window-buffer window) preview)
                        (set-window-buffer window preview))
                      (romacs-mail-find-status "..." minibuffer)
                      (with-current-buffer preview
                        (setq romacs-mail-search--on-reply (romacs-mail-search--live-reply preview minibuffer))
                        (romacs-mail-search--run query t))))))
          (setq done t romacs-mail-search--preview preview))
      (unless done
        (when (buffer-live-p preview) (kill-buffer preview))
        (when (and (window-live-p window) (buffer-live-p (car before)))
          (set-window-buffer window (car before))
          (set-window-start window (nth 1 before) t)
          (set-window-point window (nth 2 before)))))))

(defun romacs-mail-search--adopt-preview (query name)
  "The list shown while QUERY was typed, named NAME and showing all of
QUERY's threads, or nil when there is none to keep."
  (let ((preview romacs-mail-search--preview))
    (setq romacs-mail-search--preview nil)
    (when (buffer-live-p preview)
      (if (get-buffer name)
          (progn (kill-buffer preview) nil)
        (with-current-buffer preview
          (setq romacs-mail-search--base-query query
                romacs-mail-search--filter nil
                romacs-mail-search--on-reply nil
                romacs-mail-search--live nil)
          (rename-buffer name)
          (when (or (not (equal romacs-mail-search--query query)) romacs-mail-search--partial)
            (romacs-mail-search--run query)))
        preview))))

;;;###autoload
(defun romacs-mail-search (query)
  "Search mail threads matching QUERY, shown as it is typed, each term
completed: people by name for `from:' and `to:', tags, folders, dates."
  (interactive (list (romacs-mail-search-read "Mail search: ")))
  (let* ((q (string-trim query))
         (q (if (string-empty-p q) "*" q))
         (name (format "*romacs-mail-search: %s*" q))
         (buf (or (romacs-mail-search--adopt-preview q name)
                  (let ((buf (get-buffer-create name)))
                    (with-current-buffer buf
                      (when (or (romacs-desktop-view-recipe) (not (derived-mode-p 'romacs-mail-search-mode)))
                        (romacs-mail-search-mode))
                      (setq romacs-mail-search--base-query q)
                      (romacs-mail-search--run q))
                    buf))))
    (pop-to-buffer-same-window buf)))

(provide 'romacs-mail-search)
;;; romacs-mail-search.el ends here
