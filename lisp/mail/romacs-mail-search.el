;;; romacs-mail-search.el --- Paged mail thread search view -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Thread list view built on `romacs-list-rows-mode' and `romacs-rows-sql'.
;; The daemon compiles a query into SQL (`from', `where', `args') which is
;; passed unchanged to `romacs-rows-sql' over the read-only SQLite index.
;;
;; `s' searches as the query is typed: the list shows the newest
;; `romacs-mail-search-live-limit' threads of each query typed so far
;; and RET keeps it (all of it).  On a page with a field, as Mail's home,
;; it is typed there, and goes on at the same place over the list.  For a query with words, each row shown
;; asks the daemon why it matched (`hits') and shows that line, its words
;; marked; a thread opens with the query, its matches marked.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-menu-registry)
(require 'romacs-key-hint)
(require 'romacs-mail)
(require 'romacs-mail-commands)
(require 'romacs-mail-desktop)
(require 'romacs-desktop-view)
(require 'romacs-mail-find)
(require 'romacs-mail-search-core)
(require 'romacs-mail-search-field)
(require 'romacs-mail-search-format)
(require 'romacs-mail-search-rows)
(require 'romacs-mail-search-slot)
(require 'romacs-mail-search-state)
(require 'romacs-mail-search-typing)
(require 'romacs-mail-view)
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
(unread in col 1 as in the thread tree, flag/attach/replied in col 3).")

(defconst romacs-mail-search--header-hints
  '(romacs-mail-search-show-thread romacs-mail-search-filter
    romacs-mail-archive romacs-mail-search romacs-mail-search-help)
  "Commands the search header line names as space permits, in order.")

(defvar-local romacs-mail-search--state (romacs-mail-search-state-new)
  "What this list is asked and shows, set by `romacs-mail-search--become' alone.")
(defvar-local romacs-mail-search--source nil "Wrapped `romacs-rows-source' currently shown.")
(defvar-local romacs-mail-search--shown nil
  "The index, query and daemon's `from', `where' and `args' the list shows,
nil while it is drawn.")
(defvar-local romacs-mail-search--seen nil "Which messages the query matched, as `search' said it, for `*'.")
(defvar-local romacs-mail-search--terms nil
  "The query's text terms, as the daemon's `search' gave them.")
(defvar-local romacs-mail-search--hits nil
  "Hash table from a thread id to why it matched (a `hits' hash table),
a list while asked, that ask's own, or `none'.")
(defconst romacs-mail-search-live-limit 200
  "Threads a search shows while its query is typed: the newest.")
(defvar-local romacs-mail-search--follower nil
  "While a query is typed (MINIBUFFER . FUNCTION): where, and what is called as
`romacs-mail-search--state' changes.")

;;; Query loading and live updates

(defun romacs-mail-search--become (state)
  "Have this list be asked and show what STATE says."
  (setq romacs-mail-search--state state)
  (romacs-mail-search--draw-field)
  (force-mode-line-update)
  (when romacs-mail-search--follower (funcall (cdr romacs-mail-search--follower))))

(defun romacs-mail-search--base ()
  "Return the unfiltered base query for the current search buffer."
  (or (romacs-mail-search-state-base romacs-mail-search--state) (romacs-mail-search--query) "*"))

(defun romacs-mail-search--query ()
  "The whole query whose threads this list shows, or nil."
  (car (romacs-mail-search-state-shown romacs-mail-search--state)))

(defun romacs-mail-search--filter ()
  "The filter those are narrowed by, or nil."
  (nth 1 (romacs-mail-search-state-shown romacs-mail-search--state)))

(defun romacs-mail-search-filtered-p ()
  "The filter the current search buffer has or is asked for, or nil."
  (or (romacs-mail-search--filter) (romacs-mail-search-state-filter romacs-mail-search--state)
      (romacs-list-rows-filter-text)))

(defun romacs-mail-search--header-line ()
  "Build the header line string for the current search buffer: the keys of the
query while that is typed in its field."
  (or (romacs-ui-field-keys 'romacs-ui-muted)
      (let ((asked (romacs-mail-search-state-asked romacs-mail-search--state)) (filter (romacs-mail-search-filtered-p)))
        (romacs-mail-search-field-header
         (romacs-mail-search--says-base) filter (null (romacs-mail-search--filter))
         asked (or (and asked (null romacs-mail-search--source)) (romacs-mail-syncing-p))
         `(,@(and filter '(romacs-mail-search-clear-filter)) ,@romacs-mail-search--header-hints)))))

(defun romacs-mail-search--says-base ()
  "The query to say this list is of, without its filter."
  (or (romacs-mail-search-state-base romacs-mail-search--state) (car (romacs-mail-search-state-asked romacs-mail-search--state))
      (romacs-mail-search--query) ""))

(defvar-keymap romacs-mail-search--field-map
  :doc "Keys of the mouse on the field over a list, which takes no selection."
  "<down-mouse-1>" #'ignore
  "<mouse-1>" #'romacs-mail-search-edit-clicked)

(defun romacs-mail-search--draw-field ()
  "Have the field over this list say what that is of.  There is none while it is
typed in a prompt over the header line, which says so, nor before a restored
list is shown."
  (unless (or (eq romacs-mail-search-typing-over 'prompt) (romacs-desktop-view-unseen-p))
    (romacs-mail-search-field-draw (romacs-mail-search--says-base) (romacs-mail-search-filtered-p)
                                   (romacs-mail-search-state-count romacs-mail-search--state) romacs-mail-search--field-map)))

(defun romacs-mail-search--fit ()
  "Draw what is as wide as this list's windows are, or as large: its field, what
is said without rows and, when they are cut to other columns, its rows."
  (romacs-mail-search--draw-field)
  (when (and (or romacs-mail-search--source (romacs-mail-search--none-p)) (romacs-mail-search--misfit-p))
    (romacs-list-rows-redraw)))

(defun romacs-mail-search--reach-field ()
  "Have the selected window show this list's field, and return that it does."
  (romacs-mail-search--draw-field)
  (romacs-list-rows-show-head)
  t)

(defun romacs-mail-search--freshen (source)
  "Draw anew what is not as SOURCE, the shown rows, has it now; return SOURCE.
Shown again a moment ago, the list may have been drawn from these rows."
  (if (not (romacs-list-rows-current-p)) (romacs-rows-changed source)
    (when-let* ((aged (romacs-mail-search--aged)))
      (romacs-rows-changed source aged)))
  source)

(defun romacs-mail-search--apply-reply (query result)
  "Show RESULT, the reply to a `search' for QUERY.
The same query and filter again, as after changed mail or a whole search
replacing a live one, are drawn in place: the row at point and the
list's filter stay.  The list is QUERY's once its rows show."
  (setq romacs-mail-search--state
        (romacs-mail-search-state-landed romacs-mail-search--state romacs-mail--conn (cdr romacs-mail-search--slot)))
  (let* ((db (or (romacs-mail-index-db) (error "Mail SQLite index is not open")))
         (where (gethash "where" result)) (args (gethash "args" result))
         (terms (gethash "terms" result)) (total (gethash "total" result)) (total (and (integerp total) total))
         (shown (list db query (gethash "from" result) (list (gethash "mail" result) (gethash "mails" result))
                      (and (stringp where) (not (string-empty-p where)) where)
                      (and (vectorp args) (append args nil)) (gethash "thread" result)))
         (hits (or (and (equal (take 2 shown) (take 2 romacs-mail-search--shown)) romacs-mail-search--hits)
                   (make-hash-table :test #'eql)))
         (terms (and (vectorp terms) (append terms nil)))
         (same (romacs-mail-search-state-own-p romacs-mail-search--state))
         (source (if (and same romacs-mail-search--source (equal shown romacs-mail-search--shown) (not (romacs-list-rows-filter-text)))
                     (romacs-mail-search--freshen romacs-mail-search--source)
                   (romacs-mail-search--show-source shown terms hits (romacs-mail-search--left same db)))))
    (romacs-mail-search--shows
     source shown (gethash "seen" result) terms hits
     (romacs-mail-search-state-answered
      romacs-mail-search--state (or total (if (romacs-mail-search--none-p) 0))
      (romacs-mail-search-core-partial-p
       romacs-mail-search--slot total (nth 2 (romacs-mail-search-state-asked romacs-mail-search--state))
       romacs-mail-search-live-limit)))
    (romacs-desktop-view-settle)))

(defun romacs-mail-search--shows (source shown seen terms hits state)
  "Have this list be what was drawn, SOURCE, as SHOWN, SEEN, TERMS and HITS say
and STATE."
  (let ((inhibit-quit t))
    (setq romacs-mail-search--source source romacs-mail-search--shown shown romacs-mail-search--seen seen
          romacs-mail-search--terms terms romacs-mail-search--hits hits)
    (romacs-mail-point-drawn)
    (romacs-mail-search--become state)))

(defun romacs-mail-search--none-p ()
  "Whether this list is drawn and has no rows.  Not all answers say how many
there are."
  (and (romacs-list-rows-drawn-p) (not (text-property-not-all (point-min) (point-max) 'romacs-list-row nil))))

(defun romacs-mail-search--left (same db)
  "Restore the desktop or keep place for the SAME search on index DB."
  (cond ((romacs-desktop-view-recipe) (cdr (romacs-desktop-view-current)))
        (same (romacs-mail-desktop-windows (eq db (car romacs-mail-search--shown))))))

(defun romacs-mail-search--readable ()
  "A function that says whether the rows the daemon is said to have now for this
list can be read: not while others may be in their place."
  (let ((list (current-buffer)) (rows (romacs-mail-search-state-kept romacs-mail-search--state)))
    (lambda () (romacs-mail-search-state-readable-p (buffer-local-value 'romacs-mail-search--state list) rows
                                                    (and (romacs-mail-connected-p) romacs-mail--conn)))))

(defun romacs-mail-search--show-source (shown terms hits how)
  "Show the rows SHOWN says, with TERMS and HITS, left as HOW; return their source.
Until they do, the list is no query's."
  (pcase-let* ((`(,db ,query ,from ,names ,where ,args ,thread) shown)
               (source (romacs-mail-search--wrap-source
                        (romacs-rows-sql db :from from :columns (append romacs-mail-search--sql-columns names)
                                         :id "id" :order '(("newest" . desc) ("id" . asc))
                                         :where where :args args)
                        query (romacs-mail-search--readable) (and terms hits)
                        (lambda (found) (when (eq hits romacs-mail-search--hits) (romacs-rows-changed romacs-mail-search--source found))))))
    (setq romacs-mail-search--shown nil)
    (romacs-mail-desktop-show-rows source how (lambda (name) (romacs-mail-search--number db thread name)))
    source))

(defun romacs-mail-search--number (db thread name)
  "The number in DB of the thread the mail NAME is in now, or nil: by THREAD,
the daemon's SQL for that."
  (and (stringp thread) name (caar (sqlite-select db thread (list name)))))

(defun romacs-mail-search--failed (err)
  "Take ERR, or that there is no index to read, for the answer to what this
list was asked."
  (let* ((live (nth 2 (romacs-mail-search-state-asked romacs-mail-search--state)))
         (why (if err (romacs-mail-error-text err) "the mail index cannot be opened")))
    (romacs-mail-search--become
     (if (and err (member (romacs-mail-error-kind err) '("disconnected" "unavailable")))
         (romacs-mail-search-state-disconnected romacs-mail-search--state why)
       ;; One that a restart brought back is asked for all of what it was.
       (romacs-mail-search-state-failed romacs-mail-search--state why (and (romacs-desktop-view-recipe) t))))
    (cond (live)
          ((romacs-mail-search-state-refused-p romacs-mail-search--state)
           (romacs-mail-desktop-refused err)
           (romacs-mail-search--draw-field))
          (t (romacs-mail--notify (format "Search error: %s" why) 'error)))))

(defun romacs-mail-search--handle-reply (result err)
  "Handle the reply RESULT/ERR to what this list was asked, if it still is."
  (when result (romacs-mail-search-slot-set (romacs-mail-search-slot-of result)))
  (when-let* ((asked (romacs-mail-search-state-asked romacs-mail-search--state)))
    ;; Only a query that searched takes the list's place: one typed half leaves the last one shown.
    (unwind-protect
        (if (or err (not (romacs-mail-index-db))) (romacs-mail-search--failed err)
          (romacs-mail-search--apply-reply (car asked) result))
      ;; Stopped, or the index could not be read.
      (when (romacs-mail-search-state-asked romacs-mail-search--state)
        (romacs-mail-search--become (romacs-mail-search-state-interrupted romacs-mail-search--state))))
    (when-let* (((romacs-mail-connected-p)) (next (romacs-mail-search-state-next romacs-mail-search--state)))
      (apply #'romacs-mail-search--run next))))

(defun romacs-mail-search--run (query &optional filter live)
  "Run daemon `search' for QUERY in the current search buffer.
FILTER is the part of it that narrows this list.  LIVE, for a query being
typed, asks only the newest threads and keeps quiet about one not yet whole."
  (let* ((slot (romacs-mail-search-slot-number)) (replaced (and slot romacs-mail-search--slot)))
    (romacs-mail-search--become
     (romacs-mail-search-state-asking romacs-mail-search--state (list query filter live) romacs-mail--conn))
    (romacs-mail-view-request
     "search" (apply #'romacs-agent-rpc-object
                     "query" query "utc_offset" (romacs-mail-utc-offset)
                     (append (and slot (list "replace" slot))
                             (and live (list "limit" romacs-mail-search-live-limit))))
     #'romacs-mail-search--handle-reply nil (apply-partially #'romacs-mail-search-slot-untaken replaced))))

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
            (when (and romacs-mail-search--shown (null romacs-mail-search--slot))
              (romacs-rows-changed romacs-mail-search--source ids))
            (romacs-mail-search--become (romacs-mail-search-state-changed romacs-mail-search--state))
            (when-let* ((next (romacs-mail-search-state-next romacs-mail-search--state)))
              (apply #'romacs-mail-search--run next))))))))

(defun romacs-mail-search--on-status (_params)
  "Refresh header-line busy indicators on open search buffers."
  (dolist (buf (buffer-list))
    (with-current-buffer buf (when (derived-mode-p 'romacs-mail-search-mode) (force-mode-line-update)))))
(defun romacs-mail-search--on-reconnect ()
  "Ask again what every search buffer is to show once there is a daemon again,
as it was asked, but where that was just done."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (when (derived-mode-p 'romacs-mail-search-mode)
        (pcase (romacs-mail-search-core-replay romacs-mail-search--state
                                                (romacs-mail-view-asked-p "search") (romacs-desktop-view-recipe))
          ('refresh (romacs-mail-search-refresh))
          ((and (pred consp) typed) (apply #'romacs-mail-search--run typed)))))))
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
  (pcase-let ((`(,thread ,_ ,subject) (and (romacs-mail-search-state-own-p romacs-mail-search--state) (romacs-mail-search--at-point))))
    (list :kind "search" :buffer (buffer-name) :query (romacs-mail-search--query) :filter (romacs-mail-search--filter)
          :thread thread :subject subject)))

(defun romacs-mail-search--row (name)
  "The number of the row whose thread the mail NAME is in, nil without one.
An older mail that comes gives a thread another name."
  (when-let* ((shown romacs-mail-search--shown) (number (romacs-mail-search--number (car shown) (nth 6 shown) name))
              (page (romacs-rows-ask romacs-mail-search--source nil `(at ,number) 1 #'ignore))
              ((romacs-rows-page-p page)) (rows (plist-get page :rows)))
    (and (length> rows 0) (eql number (aref (elt rows 0) 0)) number)))

(defun romacs-mail-search--keep-place (window)
  "Keep WINDOW's place here (`romacs-mail-point-keep-function') by the mail there:
an index that replaces this one gives its thread's number to another."
  (let ((name (if (romacs-list-pending-p window) (romacs-mail-point-saved window) (romacs-mail-point-name window))))
    (romacs-list-rows-keep-place
     window (lambda (spot)
              (pcase-let ((`(,db ,_ ,_ ,_ ,_ ,_ ,thread) romacs-mail-search--shown))
                (romacs-mail-desktop-spot spot (romacs-mail-search--number db thread name)))))))

(defun romacs-mail-search--all ()
  "The query of all the list shows and which mail that was, for `*', or a refusal."
  (unless (or (romacs-mail-search-state-own-p romacs-mail-search--state)
              (null (romacs-mail-search-state-asked romacs-mail-search--state)))
    (romacs-mail-refuse-all t))
  (if (and (romacs-mail-search-state-own-p romacs-mail-search--state)
           romacs-mail-search--shown romacs-mail-search--seen (romacs-list-rows-drawn-p) (not (romacs-list-rows-filter-text)))
      (cons (romacs-mail-search--query) romacs-mail-search--seen)
    (romacs-mail-refuse-all)))

(defun romacs-mail-search--target ()
  "What the shared mail commands act on: the thread at point."
  (let* ((meta (romacs-mail-point)) (thread (romacs-mail-term 'thread (plist-get meta :thread))))
    (list :query (romacs-mail-names-terms (append (json-parse-string (plist-get meta :mails)) nil))
          :tags (plist-get meta :tags)
          :all #'romacs-mail-search--all
          :with-message (lambda (fn) (romacs-mail-search--with-last-message fn (plist-get meta :thread)))
          :stash (list :name (plist-get meta :thread) :id thread :from (plist-get meta :authors) :subject (plist-get meta :subject)
                       :tags (plist-get meta :tags) :query (romacs-mail-search--query)))))

(defun romacs-mail-search-show-thread ()
  "Open the thread at point as `romacs-mail-thread-view' says.
A single-message thread opens directly in `romacs-mail-show-mode'."
  (interactive nil romacs-mail-search-mode)
  (let ((meta (romacs-mail-point)))
    (romacs-mail-show (plist-get meta :thread) (romacs-mail-search--query)
                      (eql (plist-get meta :total) 1) romacs-mail-search--terms)))

(defun romacs-mail-search-tree ()
  "Open the thread at point as a tree."
  (interactive nil romacs-mail-search-mode)
  (require 'romacs-mail-tree)
  (romacs-mail-tree (plist-get (romacs-mail-point) :thread) (romacs-mail-search--query)))

(defun romacs-mail-search--set-filter (filter)
  "Apply in-place FILTER (nil or blank clears) over the buffer's base query."
  (romacs-mail-search-typing-refuse)
  (let ((filter (and filter (not (string-blank-p filter)) (string-trim filter))))
    (if (romacs-desktop-view-recipe)
        (progn (romacs-mail-search--become
                (romacs-mail-search-state-wanting
                 romacs-mail-search--state
                 (list (romacs-mail-find-combine-query (romacs-mail-search--base) filter) filter nil)))
               (romacs-desktop-view-supersede))
      (romacs-mail-search--narrow-to filter))))

(defun romacs-mail-search--narrow-to (filter)
  "Search this list's base query narrowed to FILTER, unless it shows that."
  (let* ((whole (romacs-mail-find-combine-query (romacs-mail-search--base) filter))
         (had-view (romacs-list-rows-filter-text))
         (wanting (romacs-mail-search-state-wanting romacs-mail-search--state (list whole filter nil))))
    (when (and had-view romacs-mail-search--source)
      (romacs-list-rows-show romacs-mail-search--source))
    (if (and (romacs-mail-search-core-reuse-p wanting) (funcall (romacs-mail-search--readable)))
        (progn (romacs-mail-search--become (romacs-mail-search-state-taken wanting))
               (romacs-mail-point-chosen))
      (romacs-mail-search--run whole filter)
      (romacs-mail-view-await "search"))))

(defun romacs-mail-search--say (typing minibuffer)
  "Say beside what is typed in MINIBUFFER what TYPING has for it: what its
preview is asked for, or, of what was there at first, what the list under it
shows."
  (cl-flet ((state (list) (and (buffer-live-p list) (buffer-local-value 'romacs-mail-search--state list))))
    (let ((typed (state (romacs-mail-search-typing-preview typing))))
      (cond ((and typed (romacs-mail-search-state-wanted typed))
             (romacs-mail-find-status (romacs-mail-search-state-says typed) minibuffer (romacs-mail-search-state-error typed)))
            ((not (buffer-live-p minibuffer)))
            ((equal (romacs-mail-search-typing-first typing)
                    (with-current-buffer minibuffer (string-trim (minibuffer-contents-no-properties))))
             (when-let* ((list (state (romacs-mail-search-typing-page typing))))
               (romacs-mail-find-status (romacs-mail-search-state-count list) minibuffer)))
            (t (romacs-mail-find-status "" minibuffer))))))

(defun romacs-mail-search--follow (typing minibuffer shown)
  "Have MINIBUFFER, where TYPING is typed, say what this preview finds, and
the first of its threads be selected, once SHOWN, a function, is called."
  (setq romacs-mail-search--follower
        (cons minibuffer
              (lambda ()
                (romacs-mail-search--say typing minibuffer)
                (when (romacs-mail-search-state-settled-p romacs-mail-search--state)
                  (funcall shown)
                  (romacs-mail-search--to-first)
                  (dolist (w (get-buffer-window-list nil nil t)) (set-window-point w (point)))
                  (romacs-list-highlight))))))

(defun romacs-mail-search-filter (filter &optional list)
  "Filter LIST, a search buffer, by default this one, in place by FILTER; empty
input clears the filter.
It is typed as a search is (`romacs-mail-search-read'): until it is taken, the
list is as it was."
  (interactive (let ((list (current-buffer)))
                 (list (romacs-mail-search-read "Filter: " (romacs-mail-search-state-filter romacs-mail-search--state) (romacs-mail-search--base))
                       list))
               romacs-mail-search-mode)
  (with-current-buffer (romacs-mail-search-typing-over-list list 'romacs-mail-search-mode)
    (romacs-mail-search-typing-refuse)
    (pcase-let* ((`(,preview . ,size) (romacs-mail-search-typing-take)) (filter (and filter (not (string-blank-p filter)) (string-trim filter)))
                 (new (not (equal filter (romacs-mail-search-state-filter romacs-mail-search--state)))))
      (if (romacs-mail-search--take-typed preview (romacs-mail-search--base) filter) (setq new t)
        (romacs-mail-search--set-filter filter))
      (romacs-mail-search--taken size new))))

(put 'romacs-mail-search-filter :advertised-binding [?/]) ; `l' looks like a 1.

(defun romacs-mail-search-clear-filter ()
  "Clear any active filter and restore the unfiltered base search."
  (interactive nil romacs-mail-search-mode)
  (if (not (romacs-mail-search-filtered-p)) (message "No filter active")
    (romacs-mail-search--set-filter nil)))

(defun romacs-mail-search-filter-by-tag (tag &optional list)
  "Filter LIST, a search buffer, by default this one, in place to threads
tagged TAG; empty clears."
  (interactive (let ((list (current-buffer)))
                 (list (completing-read "Filter by tag: " (romacs-mail-known-tags) nil nil nil 'romacs-mail-tag-history) list))
               romacs-mail-search-mode)
  (let ((tag (string-trim (or tag ""))))
    (with-current-buffer (romacs-mail-search-typing-over-list list 'romacs-mail-search-mode)
      (romacs-mail-search--set-filter (and (not (string-empty-p tag)) (romacs-mail-find-term "tag:" tag))))))

(defun romacs-mail-search-edit (query)
  "Search QUERY, read starting from this one."
  (interactive (list (romacs-mail-search-read "Edit search: " (romacs-mail-search-state-query romacs-mail-search--state)))
               romacs-mail-search-mode)
  (romacs-mail-search query))

(defun romacs-mail-search-edit-clicked (event)
  "Edit the search of the list whose field EVENT, a click, is on."
  (interactive "e" romacs-mail-search-mode)
  (select-window (posn-window (event-start event)))
  (call-interactively #'romacs-mail-search-edit))

(defun romacs-mail-search-save (name key &optional query)
  "Save QUERY as a saved search NAME, on KEY under the jump (none when empty).
Refuse an invalid KEY or one that conflicts with another jump or popup control.
QUERY is this list's as it is when the command starts, or unless given.  It
persists in the image, as `romacs-option-save' does."
  (interactive (let ((query (romacs-mail-search-state-query romacs-mail-search--state)))
                 (list (read-string "Name: " query)
                       (read-string "Jump key (empty for none): ")
                       query))
               romacs-mail-search-mode)
  (require 'romacs-option)
  (let* ((entry (append (list :name name :query (or query (romacs-mail-search-state-query romacs-mail-search--state)))
                        (unless (equal key "") (list :key key))))
         (searches (append romacs-mail-saved-searches (list entry))))
    (unless (or (equal key "") (assq entry (cdr (romacs-mail--saved-search-keys searches #'ignore entry))))
      (user-error "Invalid or unavailable jump key: %s" key))
    (romacs-option-save 'romacs-mail-saved-searches searches))
  (message "Saved search %s" name))

(defun romacs-mail-search-refresh ()
  "Re-run the current (or pending) search query."
  (interactive nil romacs-mail-search-mode)
  (let ((state romacs-mail-search--state))
    (unless (or (romacs-desktop-view-refill) (null (romacs-mail-search-state-query state)))
      (romacs-mail-search--run (romacs-mail-search-state-query state) (nth 1 (romacs-mail-search-state-wanted state))))))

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

(romacs-mode-menu-define-default romacs-mail-search-mode-map
  "Mail Search" :description "Mail Search" :exit-key "C-g"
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
  "g" ("Refresh" romacs-mail-search-refresh)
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
  "?" ("Keys" romacs-mail-search-help)
  "q" ("Close view" quit-window))
;; Keys that repeat another's command: bound, not listed in the menu.
(keymap-set romacs-mail-search-mode-map "l" #'romacs-mail-search-filter)
(keymap-set romacs-mail-search-mode-map "<remap> <isearch-forward>" #'isearch-forward)
(keymap-set romacs-mail-search-mode-map "b" #'scroll-down-command)
(keymap-set romacs-mail-search-mode-map "u" #'romacs-mail-search-refresh)
(put 'romacs-mail-search-refresh :advertised-binding [?g])
(keymap-set romacs-mail-search-mode-map "=" #'romacs-mail-search-refresh)
(keymap-set romacs-mail-search-mode-map "x" #'quit-window)

(defun romacs-mail-search-help ()
  "Open the floating glass command menu for `romacs-mail-search-mode'."
  (interactive nil romacs-mail-search-mode)
  (romacs-mode-menu))

(define-derived-mode romacs-mail-search-mode romacs-list-rows-mode "Mail-Search"
  "Major mode for paged mail thread search results.
\\{romacs-mail-search-mode-map}"
  :interactive nil
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              romacs-list-fit-function #'romacs-mail-search--fit
              romacs-list-rows-columns romacs-mail-search--columns
              romacs-list-rows-slice romacs-mail-find-slice
              romacs-list-rows-filter-command #'romacs-mail-search-filter
              romacs-ui-field-reach-function #'romacs-mail-search--reach-field
              truncate-string-ellipsis "…"
              romacs-mail-target-function #'romacs-mail-search--target
              romacs-mail-context-function #'romacs-mail-search--view-context
              romacs-mail-next-function #'romacs-list-next
              header-line-format '(:eval (romacs-mail-search--header-line))
              romacs-list-empty-function #'romacs-mail-search-field-none
              romacs-mail-point-row-function #'romacs-mail-search--row romacs-mail-point-keep-function #'romacs-mail-search--keep-place
              romacs-mail-point-refuses-function (lambda () (romacs-mail-search-state-refuses romacs-mail-search--state))
              revert-buffer-function (lambda (&rest _) (romacs-mail-search-refresh)))
  (romacs-set-page-default romacs-mail-find-measure)
  (romacs-mail-point-guard #'romacs-mail-search--at-point)
  (romacs-mail-search-slot-track)
  (add-hook 'romacs-list-highlight-hook (lambda () (when romacs-mail-search--shown (romacs-mail-point-drawn))) nil t)
  (romacs-mail-find-track-row))

(put 'romacs-mail-search-mode 'romacs-mail-keep-index-open t)
(add-hook 'romacs-mail-search-mode-hook #'romacs-mail-find-disable-hl-line)
(defun romacs-mail-search--misfit-p ()
  "Whether the rows are cut to other columns than this list has, or to as many
of another size, as before its text was zoomed."
  (not (equal romacs-mail-search--fitted (romacs-mail-find-buffer-metrics (current-buffer)))))

;;; Across a restart

(defun romacs-mail-search--recipe ()
  "What a restart keeps of this search and the thread at point, nil for a preview."
  (when-let* (((memq romacs-mail-search-typing-over '(nil page))) (base (romacs-mail-search-state-base romacs-mail-search--state)))
    (let ((spot (romacs-list-rows-spot)) (how (cdr (romacs-desktop-view-recipe))))
      (list base
            :filter (romacs-mail-search-state-filter romacs-mail-search--state)
            :spot (or spot (plist-get how :spot))
            :thread (or (romacs-mail-point-saved) (plist-get how :thread))))))
(defun romacs-mail-search--fill (query how)
  "Search QUERY again in this restored list, narrowed as HOW says."
  (let ((filter (plist-get how :filter)))
    (setq romacs-mail-search--state (romacs-mail-search-state-new :base query))
    (romacs-mail-search--run (romacs-mail-find-combine-query query filter) filter)))
(romacs-desktop-view-define 'romacs-mail-search-mode
  :save #'romacs-mail-search--recipe :fill #'romacs-mail-search--fill :refresh #'romacs-mail-search-refresh)

;;; Searching as the query is typed

(defun romacs-mail-search--show-preview (typing)
  "Show the preview of TYPING, whose rows are there, unless its window does, or
is for something else.  The field stays where it is, over the rows."
  (let ((window (romacs-mail-search-typing-window typing)) (preview (romacs-mail-search-typing-preview typing)))
    (when (romacs-mail-search-typing-show typing preview)
      (with-current-buffer preview
        (romacs-mail-search--draw-field)
        (romacs-list-rows-redraw)
        (set-window-start window (point-min) t))
      (romacs-mail-search-typing-refit typing))))

(defun romacs-mail-search--typed (typing base text)
  "Show what TEXT finds, as TYPING has it so far in this minibuffer, from its
first answer on: a query, or, of a list of BASE's threads, a filter.  Empty, it
shows the page, unless that has a filter.  A page with the field stays until
there are threads."
  (let* ((minibuffer (current-buffer)) (field (romacs-mail-search-typing-field typing)) (page (romacs-mail-search-typing-page typing))
         (filter (and (not (string-empty-p text)) text))
         (query (if base (romacs-mail-find-combine-query base text) text)))
    (with-current-buffer (romacs-mail-search-typing-list typing #'romacs-mail-search-mode)
      (setq romacs-mail-search-typing-over (if field 'field 'prompt)
            romacs-mail-search--state (romacs-mail-search-state-of romacs-mail-search--state base))
      (romacs-mail-search--follow
       typing minibuffer
       (lambda ()
         ;; Threads of another search under this one would seem to be its own.
         (unless (and field (eql 0 (romacs-mail-search-state-total romacs-mail-search--state))
                      (buffer-live-p page) (buffer-local-value 'romacs-page-mode page))
           (romacs-mail-search--show-preview typing))))
      (if (or filter (and base (buffer-live-p page) (romacs-mail-search-state-filter (buffer-local-value 'romacs-mail-search--state page))))
          (romacs-mail-search--run query (and base filter) t)
        (romacs-mail-view-end-search)
        (romacs-mail-search--become (romacs-mail-search-state-dropped romacs-mail-search--state))
        (romacs-mail-search-typing-back typing t)))))

(defun romacs-mail-search--say-of-list (typing)
  "Have this minibuffer, where TYPING starts with what the list under it is of,
say how many threads that has, also as mail comes and goes."
  (let ((minibuffer (current-buffer)))
    (with-current-buffer (romacs-mail-search-typing-page typing)
      (setq romacs-mail-search--follower (cons minibuffer (lambda () (romacs-mail-search--say typing minibuffer)))))
    (romacs-mail-search--say typing minibuffer)))

(defun romacs-mail-search-read (prompt &optional initial base)
  "Read a query with PROMPT (INITIAL its start), or with BASE, the query of this
list, a filter of that, showing its threads as it is typed in the window it was
asked from.  Where that shows a page with a field, or a list, it is typed in the
field there, and a page stays until threads are found.  What is typed is shown
in a list of its own, left for `romacs-mail-search' or
`romacs-mail-search-filter' to keep, and the window is put back: given up,
nothing was changed."
  (romacs-mail-search-typing-claim
   (lambda ()
     (romacs-mail-search-typing-read
      (lambda (typing)
        (let ((field (romacs-mail-search-typing-field typing)) (list (current-buffer)))
          (setf (romacs-mail-search-typing-first typing) (if (or base initial) (string-trim (or initial ""))))
          (unwind-protect
              (minibuffer-with-setup-hook
                  (:append (lambda () (when (or base initial) (romacs-mail-search--say-of-list typing))))
                (romacs-mail-read-query prompt initial (apply-partially #'romacs-mail-search--typed typing base) t
                                        (if (and field base) (romacs-mail-search-field-lead base) field)))
            (when (buffer-live-p list) (with-current-buffer list (setq romacs-mail-search--follower nil))))))))))

(defun romacs-mail-search--take-typed (preview base filter)
  "Have this list show what PREVIEW, a buffer or nil, does if that is the threads
of BASE, narrowed to FILTER unless nil, and return whether it does."
  (when (buffer-live-p preview)
    (unwind-protect
        (let* ((typed (buffer-local-value 'romacs-mail-search--state preview))
               (state (and (romacs-mail-search-state-readable-p typed (romacs-mail-search-state-kept typed)
                                                                (and (romacs-mail-connected-p) romacs-mail--conn))
                           (romacs-mail-search-state-adopted typed (romacs-mail-find-combine-query base filter) base filter))))
          (pcase (romacs-mail-search-core-accept state t)
            (`(transfer . ,whole) (romacs-mail-search--take preview state whole) t)))
      (kill-buffer preview))))

(defun romacs-mail-search--adopt-preview (preview query name)
  "The list named NAME as PREVIEW was while QUERY was typed: that itself, or with
one so named what it shows in there.  Nil when there is nothing to keep, or
that is to be asked for: PREVIEW does not show it yet."
  (when (buffer-live-p preview)
    (if-let* ((list (get-buffer name))) (and (with-current-buffer list (romacs-mail-search--take-typed preview query nil)) list)
      (romacs-mail-search--name-preview
       preview (romacs-mail-search-state-adopted (buffer-local-value 'romacs-mail-search--state preview) query query nil) query name))))

(defun romacs-mail-search--name-preview (preview state query name)
  "Have PREVIEW be the list of QUERY named NAME, STATE what it shows of that, or
nil.  What it shows of another query is only painted until the answer comes."
  (pcase-let ((`(,action . ,whole) (romacs-mail-search-core-accept state nil)))
    (with-current-buffer preview
      (when (eq action 'reset)
        ;; The daemon goes on keeping this list's rows in the one place.
        (let ((slot (romacs-mail-search-slot-give preview)))
          (romacs-mail-search-mode)
          (romacs-mail-search-slot-set slot)))
      (setq romacs-mail-search--follower nil romacs-mail-search-typing-over nil)
      (romacs-mail-search--become (or state (romacs-mail-search-state-new :base query)))
      (rename-buffer name)
      (when whole (romacs-mail-search--run query))))
  preview)

(defun romacs-mail-search--take (preview state whole)
  "Show PREVIEW rows as STATE says, then request all rows if WHOLE."
  (romacs-mail-search--enter)
  (pcase-let* ((`(,query ,filter . ,_) (romacs-mail-search-state-wanted state))
               (`(,shown ,seen ,terms) (with-current-buffer preview
                                         (list romacs-mail-search--shown romacs-mail-search--seen romacs-mail-search--terms)))
               (hits (romacs-mail-search--told-hits (buffer-local-value 'romacs-mail-search--hits preview)))
               (same (and (equal query (romacs-mail-search--query)) (equal filter (romacs-mail-search--filter))))
               (how (romacs-mail-search--left same (car shown))))
    (romacs-mail-view-forget "search") ; What this list asked by itself is of rows it had.
    (romacs-mail-search-slot-set (romacs-mail-search-slot-give preview))
    (setq romacs-mail-search--state (romacs-mail-search-state-taking state))
    (unwind-protect
        (romacs-mail-search--shows (romacs-mail-search--show-source shown terms hits how) shown seen terms hits state)
      (when (romacs-mail-search-state-asked romacs-mail-search--state)
        (romacs-mail-search--become (romacs-mail-search-state-interrupted romacs-mail-search--state))))
    (when whole (romacs-mail-search--run query filter))))

(defun romacs-mail-search--taken (size new)
  "Have this list, taken for what was typed, be as that was in the selected
window: its text SIZE steps larger, or nil if it was not typed in a field, that
staying there with NEW threads under it.  Its user chose what is selected or,
until that is answered, what the answer will have there."
  (romacs-mail-search-typing-resize (current-buffer) size)
  (let ((here (eq (window-buffer) (current-buffer))))
    (when here (romacs-mail-search--fit))
    (if (romacs-mail-search-state-own-p romacs-mail-search--state)
        (progn
          (when (and here size new) (romacs-list-rows-show-first))
          (romacs-mail-point-chosen))
      (romacs-mail-view-await "search"))))

(defun romacs-mail-search--enter ()
  "Have this buffer be a list of threads, new unless it is a live one."
  (when (or (romacs-desktop-view-recipe) (not (derived-mode-p 'romacs-mail-search-mode)))
    (romacs-mail-search-mode)))

(defun romacs-mail-search--open (query name)
  "The list named NAME, a new one or that of QUERY, asked for that."
  (with-current-buffer (get-buffer-create name)
    (romacs-mail-search--enter)
    (romacs-mail-search--become (romacs-mail-search-state-of romacs-mail-search--state query))
    (romacs-mail-search--run query)
    (current-buffer)))

;;;###autoload
(defun romacs-mail-search (query)
  "Search mail threads matching QUERY, shown as it is typed, each term
completed: people by name for `from:' and `to:', tags, folders, dates."
  (interactive (list (romacs-mail-search-read "Mail search: ")))
  (pcase-let* ((q (string-trim query)) (q (if (string-empty-p q) "*" q)) (name (romacs-mail-search-typing-free-name (format "*romacs-mail-search: %s*" q)))
               (`(,preview . ,size) (romacs-mail-search-typing-take))
               (list (or (romacs-mail-search--adopt-preview preview q name) (romacs-mail-search--open q name))))
    (pop-to-buffer-same-window list)
    (romacs-mail-search--taken size t)
    list))

(provide 'romacs-mail-search)
;;; romacs-mail-search.el ends here
