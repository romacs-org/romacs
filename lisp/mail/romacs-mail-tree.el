;;; romacs-mail-tree.el --- Mail thread tree -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; One row per message in reply order (`tree', doc/mail-protocol.org).
;; RET opens and marks it read.  Moving in the tree never fetches messages.
;;
;; Filters (`l', `/', `t', `O') retain dim ancestors.  As you type, the daemon
;; matches words in author, subject and own lines, replacing snippets with hits.
;; Searches dim nonmatches and select the newest hit.  See lisp/mail/AGENTS.md.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-menu-registry)
(require 'romacs-mail-buffer)
(require 'romacs-mail-commands)
(require 'romacs-mail-desktop)
(require 'romacs-mail-find)
(require 'romacs-mail-message)
(require 'romacs-mail-show)
(require 'romacs-mail-tree-format)
(require 'romacs-mail-tree-rows)
(require 'romacs-mail-view)
(require 'romacs-list-rows)

(declare-function romacs-mail-compose "romacs-mail-send" (&optional to subject other-headers continue switch-function yank-action send-actions return-action))
(declare-function romacs-mail-reply "romacs-mail-send" (message &optional all))
(declare-function romacs-mail-forward "romacs-mail-send" (message))
(declare-function romacs-mail-search "romacs-mail-search" (query))

(defvar romacs-complete-preselect)

(defconst romacs-mail-tree--header-hints
  '(romacs-mail-tree-show-message romacs-mail-tree-filter romacs-mail-tree-reply-sender
    romacs-mail-tree-toggle-subtree romacs-mail-tree-toggle-view romacs-mail-tree-help)
  "Commands the tree header line names as space permits, in order.")

(defvar-local romacs-mail-tree--thread-id nil "Name of a mail in the thread this tree is of.")
(defvar-local romacs-mail-tree--number nil "The index's number for that thread, by which events name it.")
(defvar-local romacs-mail-tree--query nil "The search this tree was opened from, or nil.")
(defvar-local romacs-mail-tree--viewer nil "The buffer showing an opened message of this thread.")
(defvar-local romacs-mail-tree--changed nil "Non-nil until the next fetch takes in a burst of changes.")

(defvar romacs-mail-tree--filter-history nil "Tree filters read.")

;;; Header line

(defun romacs-mail-tree--clearable-p ()
  "Return non-nil when the tree has any active or pending filter to clear."
  (and (or (romacs-mail-tree--searching-p) romacs-mail-tree--query (romacs-list-rows-filter-text)) t))

(defun romacs-mail-tree--filter-ready-p ()
  "Return non-nil when the rows shown are what matches the filter."
  (and (romacs-mail-tree--filter) (not (romacs-mail-view-asked-p "filter"))
       (not (eq (romacs-mail-tree--answer) 'failed)) romacs-mail-tree--rows (hash-table-p romacs-mail-tree--context)))

(defun romacs-mail-tree--header-filter (&optional budget)
  "What narrows this tree, for its header line, fitting within BUDGET columns."
  (let ((filter (or (romacs-mail-tree--filter) (romacs-list-rows-filter-text))))
    (romacs-mail-find-header-badges
     filter (romacs-mail-tree--only) (and romacs-mail-tree--query-matches romacs-mail-tree--query)
     (cond ((eq (romacs-mail-tree--answer) 'failed) (propertize "failed" 'face 'error))
           ((romacs-mail-tree--filter-ready-p)
            (- (length romacs-mail-tree--visible) (hash-table-count romacs-mail-tree--context)))
           ((and (not filter) (not (romacs-mail-tree--only)) romacs-mail-tree--query-matches)
            (hash-table-count romacs-mail-tree--query-matches)))
     budget)))

(defun romacs-mail-tree--marked-only-p ()
  "Return non-nil when showing the full thread with search matches marked."
  (and romacs-mail-tree--query-matches
       (not (or romacs-mail-tree--narrowing (romacs-list-rows-filter-text)))))

(defun romacs-mail-tree--clear-hint ()
  "Return the key hint clearing the current filter or search marks."
  (if (romacs-mail-tree--marked-only-p)
      (romacs-key-hint "\\[romacs-mail-tree-clear-filter] unmark" 'romacs-mail-muted)
    (romacs-key-hints '(romacs-mail-tree-clear-filter) 'romacs-mail-muted)))

(defun romacs-mail-tree--header-hints-str (clearable room)
  "Format tree header hints fitting within ROOM columns for CLEARABLE state."
  (if (<= room 6)
      ""
    (if (not clearable)
        (romacs-mail-view-hints romacs-mail-tree--header-hints room)
      (let* ((lead (romacs-mail-tree--clear-hint))
             (sep (propertize " · " 'face 'romacs-mail-muted))
             (rest-cmds (remq 'romacs-mail-tree-filter romacs-mail-tree--header-hints))
             (rest-room (- room (string-width lead) (string-width sep)))
             (rest (if (> rest-room 6) (romacs-mail-view-hints rest-cmds rest-room) "")))
        (cond ((> (string-width lead) room) "")
              ((string-empty-p rest) lead)
              (t (concat lead sep rest)))))))

(defun romacs-mail-tree--header-line ()
  "Build the header line of a tree buffer."
  (let* ((rows romacs-mail-tree--rows)
         (win (get-buffer-window (current-buffer)))
         (width (if win (window-max-chars-per-line win) (frame-width)))
         (narrow (romacs-mail-tree--narrow-p width))
         (clearable (romacs-mail-tree--clearable-p))
         (clear-w (if clearable (string-width (romacs-mail-tree--clear-hint)) 0))
         (subject (or (and (> (length rows) 0) (gethash "subject" (aref rows 0))) "Loading thread..."))
         (parts (and (> (length rows) 0) (romacs-mail-tree--summary-parts (romacs-mail-tree--thread-summary))))
         (keys (when (car parts)
                 (romacs-key-hints (if narrow
                                       '((romacs-mail-tree-previous-unread . "↑") (romacs-mail-tree-next-unread . "↓"))
                                     '((romacs-mail-tree-previous-unread . "prev") (romacs-mail-tree-next-unread . "next")))
                                   'romacs-mail-muted nil "  ")))
         (avail (max 0 (- width clear-w (if (< width 50) 4 6))))
         (min-f (romacs-mail-find-min-badge-width (or (romacs-mail-tree--filter) (romacs-list-rows-filter-text))
                                                  (romacs-mail-tree--only) romacs-mail-tree--query-matches avail))
         ;; The first three keys and the menu come before the end of a filter or subject and who wrote and when.
         (first (seq-difference (append (take 3 romacs-mail-tree--header-hints) (last romacs-mail-tree--header-hints)) (and clearable '(romacs-mail-tree-filter))))
         (keep (+ (if clearable 3 0) (string-width (romacs-key-hints first 'romacs-mail-muted))))
         (beside (- avail keep 36)) ; Less than 20 would cut what narrows for keys that still do not fit.
         (filter (romacs-mail-tree--header-filter (max min-f (min 32 (- avail 38) (if (< beside 20) 32 beside)))))
         (room (- avail (string-width filter)))
         (lead (romacs-mail-tree--header-title subject narrow parts keys (and romacs-mail-tree--truncated (length rows))
                                               (max (min 36 room) (- room keep))))
         (filter (romacs-mail-tree--header-filter (max (string-width filter) (- avail (string-width lead) keep))))
         (details (if (and parts (not narrow) (not clearable)) (concat "  " (caddr parts)) ""))
         (used (+ (string-width lead) (string-width filter)))
         (details (if (<= (+ used (string-width details) keep) avail) details ""))
         (hints (romacs-mail-tree--header-hints-str clearable (- (+ avail clear-w) used (string-width details))))
         (line (concat lead filter details (unless (string-empty-p hints) (concat "   " hints)))))
    (romacs-mail-view-header line)))

;;; Loading

(defun romacs-mail-tree--thread ()
  "The mail naming this tree's thread, or a `user-error' when a restored
tree has not read it, or found it gone."
  (or (and (not (romacs-desktop-view-recipe)) romacs-mail-tree--thread-id) (user-error "This thread has not been read yet")))

(defun romacs-mail-tree--names ()
  "The messages known to be in the thread, by any of which it is asked for."
  (let ((names (delete-dups `(,romacs-mail-tree--thread-id
                              ,@(mapcar #'romacs-mail-name romacs-mail-tree--rows)
                              ,@(when-let* ((row (plist-get (cdr (romacs-desktop-view-recipe)) :row))) (list row))))))
    (if (cdr names) (vconcat names) (car names))))

(defun romacs-mail-tree--fetch (&optional first)
  "Select the opening row on FIRST or a refresh replacing that fetch."
  (let ((query romacs-mail-tree--query) (first (or first (romacs-mail-view-asked-p "tree" 'open))))
    (romacs-mail-view-request
     "tree" (apply #'romacs-agent-rpc-object "thread" (romacs-mail-tree--names)
                   (and query (list "query" query "utc_offset" (romacs-mail-utc-offset))))
     (lambda (result err) (romacs-mail-tree--take result err first query))
     nil nil (and first 'open))))

(defun romacs-mail-tree--take (result err first query)
  "Show the reply RESULT, or say ERR; FIRST and QUERY as `-take-reply' has them."
  (let ((recipe (romacs-desktop-view-recipe)))
    (cond
     (err (let ((inhibit-quit t))
            (when (romacs-mail-desktop-failed err romacs-mail-tree--rows)
              (setq romacs-mail-tree--rows nil romacs-mail-tree--by-id nil romacs-mail-tree--source nil romacs-mail-tree--number nil))))
     (recipe
      (romacs-mail-tree--narrow nil (plist-get (cdr recipe) :only))
      (romacs-mail-tree--take-reply result t query)
      (romacs-mail-tree--return (romacs-mail-desktop-now (cdr recipe) (mapcar #'romacs-mail-name romacs-mail-tree--rows)))
      (romacs-desktop-view-settle))
     (t (romacs-mail-tree--take-reply result first query)))))

(defun romacs-mail-tree--take-reply (result first query)
  "Show the `tree' RESULT for QUERY; FIRST selects the opening row."
  (romacs-mail-name-rows result)
  (setq romacs-mail-tree--number (gethash "thread" result)
        romacs-mail-tree--truncated (eq (gethash "truncated" result) t))
  (when (equal query romacs-mail-tree--query)
    (romacs-mail-tree--take-matches result))
  (romacs-mail-tree--apply (gethash "rows" result) first)
  ;; Replace even a pending request: it can miss a newly arrived reply.
  (let ((words (romacs-mail-tree--text-terms (romacs-mail-tree--filter))))
    (when (and words romacs-mail-tree--thread-id) (romacs-mail-tree--ask-filter words))))

(defun romacs-mail-tree--apply (rows first)
  "Take ROWS (a vector) as this tree's; FIRST selects the opening row."
  (let ((rows (if (vectorp rows) rows []))
        (by-id (make-hash-table :test #'equal)))
    (seq-doseq (row rows)
      (let* ((id (gethash "id" row))
             (old (and romacs-mail-tree--by-id (gethash id romacs-mail-tree--by-id)))
             (text (and old (gethash "snippet" old))))
        (when (and (length> text 0) (length= (gethash "snippet" row) 0))
          (puthash "snippet" text row))
        (puthash id row by-id)))
    ;; Even the last search hit disappearing needs a new context and formatter.
    (let ((in-place (and (not (or first romacs-mail-tree--query romacs-mail-tree--narrowing))
                         (romacs-mail-tree--same-shape-p rows))))
      (unless in-place (setq romacs-mail-tree--source nil))
      (unless (gethash romacs-mail-tree--thread-id by-id)
        (setq romacs-mail-tree--thread-id (and (> (length rows) 0) (gethash "id" (aref rows 0)))))
      (setq romacs-mail-tree--rows rows
            romacs-mail-desktop-members (mapcar #'romacs-mail-name rows)
            romacs-mail-tree--by-id by-id
            romacs-mail-tree--descendant-counts (romacs-mail-tree--descendant-counts rows)
            romacs-mail-tree--summary-cache nil)
      (when (> (length rows) 0)
        (romacs-mail-buffer-rename "*romacs-mail-tree:" "Mail" (aref rows 0)))
      (setq-local romacs-mail-author-palette (romacs-mail-author-palette rows))
      (if in-place
          (romacs-mail-tree--refresh-in-place)
        (romacs-mail-tree--redisplay (not first))
        (when (and first (> (length romacs-mail-tree--visible) 0))
          (romacs-mail-tree--move-to-index (romacs-mail-tree--first-row romacs-mail-tree--visible)))))
    (force-mode-line-update)))

(defun romacs-mail-tree--fetch-changed (buf)
  "Refresh BUF once for all changes received together."
  (when (and (buffer-live-p buf) (buffer-local-value 'romacs-mail-tree--changed buf))
    (with-current-buffer buf (romacs-mail-tree-refresh))))
(defun romacs-mail-tree--on-changed (params)
  "Read again the open trees whose thread is in `changed' PARAMS or was not found."
  (let ((ids (and (hash-table-p params) (gethash "threads" params))))
    (dolist (buf (buffer-list))
      (with-current-buffer buf
        (when (and (derived-mode-p 'romacs-mail-tree-mode) (not romacs-mail-tree--changed)
                   (or (romacs-desktop-view-recipe)
                       (and romacs-mail-tree--number
                            (or (not (vectorp ids)) (zerop (length ids)) (seq-contains-p ids romacs-mail-tree--number)))))
          (setq romacs-mail-tree--changed t)
          (run-at-time 0 nil #'romacs-mail-tree--fetch-changed buf))))))

(defun romacs-mail-tree--on-reconnect ()
  "Forget old index numbers and refetch open trees unless already requested."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (when (derived-mode-p 'romacs-mail-tree-mode)
        (setq romacs-mail-tree--changed nil romacs-mail-tree--number nil)
        (unless (or (romacs-mail-view-asked-p "tree") (romacs-desktop-view-refill) (null romacs-mail-tree--rows))
          (romacs-mail-tree--fetch))))))

(add-hook 'romacs-mail-changed-functions #'romacs-mail-tree--on-changed)

(defun romacs-mail-tree--snippet-filter-p ()
  "Whether new snippets can change local filter matches."
  (and (romacs-mail-tree--filter-ready-p) (null (romacs-mail-tree--answer))
       (romacs-mail-tree--text-terms (romacs-mail-tree--filter))))

(defun romacs-mail-tree--resume-filter ()
  "Recheck a paused local filter once its page has been drawn."
  (unless (romacs-list-pending-p)
    (remove-hook 'romacs-list-highlight-hook #'romacs-mail-tree--resume-filter t)
    (when (and romacs-mail-tree--source (romacs-mail-tree--snippet-filter-p))
      (romacs-mail-tree--refresh-filter))))

(defun romacs-mail-tree--on-snippets (params)
  "Fill the snippets of `snippets' event PARAMS into open trees with their mails."
  (when-let* ((snippets (gethash "snippets" params)) ((hash-table-p snippets)))
    (dolist (buf (buffer-list))
      (with-current-buffer buf
        (when-let* (((and (derived-mode-p 'romacs-mail-tree-mode) romacs-mail-tree--by-id))
                    (changed (romacs-mail-tree--update-snippets romacs-mail-tree--by-id snippets))
                    (_ romacs-mail-tree--source))
          (cond ((romacs-mail-tree--snippet-filter-p)
                 (if (romacs-mail-tree--drawn-p) (romacs-mail-tree--refresh-filter)
                   (add-hook 'romacs-list-highlight-hook #'romacs-mail-tree--resume-filter nil t)))
                ((romacs-mail-tree--drawn-p) (romacs-mail-tree--refresh-in-place changed))))))))

(add-hook 'romacs-mail-snippets-functions #'romacs-mail-tree--on-snippets)
(add-hook 'romacs-mail-reconnect-functions #'romacs-mail-tree--on-reconnect)

;;; Opening messages

(defun romacs-mail-tree--viewer-buffer ()
  "Return this tree's message buffer, found or made again when it was killed."
  (if (buffer-live-p romacs-mail-tree--viewer) romacs-mail-tree--viewer
    (setq romacs-mail-tree--viewer
          (romacs-mail-buffer-for-tree romacs-mail-tree--thread-id romacs-mail-desktop-members))))

(defun romacs-mail-tree--mark-read-locally (row &optional restore)
  "Show ROW read immediately, or RESTORE its previous tags on failure."
  (puthash "tags" (or restore (vconcat (remove "unread" (romacs-mail-message-tags row)))) row)
  (setq romacs-mail-tree--summary-cache nil)
  (if (and restore (member "tag:unread" (romacs-mail-tree--terms (romacs-mail-tree--filter))))
      (romacs-mail-tree--refresh-filter)
    (romacs-mail-tree--refresh-in-place (list (romacs-mail-tree--visible-parent row)))))

(defun romacs-mail-tree--mark-viewer ()
  "Mark the words of `romacs-mail-tree--marked-terms' in the message buffer."
  (when (buffer-live-p romacs-mail-tree--viewer)
    (let ((terms (romacs-mail-tree--marked-terms)))
      (with-current-buffer romacs-mail-tree--viewer (romacs-mail-show-mark-terms terms)))))

(defun romacs-mail-tree-message-read (tree id)
  "Show ID read in TREE and return a function to recover on failure."
  (cl-flet ((lookup () (when-let* ((rows (and (buffer-live-p tree) (buffer-local-value 'romacs-mail-tree--by-id tree))))
                         (gethash id rows))))
    (when-let* ((row (lookup)) ((romacs-mail-tree--unread-p row)) (tags (gethash "tags" row)))
      (with-current-buffer tree (romacs-mail-tree--mark-read-locally row))
      (lambda ()
        (when (eq row (lookup))
          (with-current-buffer tree
            (romacs-mail-tree--mark-read-locally row tags)
            (when (and (romacs-mail-connected-p) (not (romacs-mail-view-asked-p "tree")))
              (romacs-mail-tree-refresh))))))))

(defun romacs-mail-tree-last-matching-p (tree &optional id)
  "Return non-nil when no matching message follows ID in TREE."
  (with-current-buffer tree
    (null (romacs-mail-tree--viewer-match 1 id))))

(defun romacs-mail-tree--viewer-ops (tree)
  "Return the callbacks of a message buffer opened from TREE as it shows now."
  (let ((shown (with-current-buffer tree (and (not romacs-mail-tree--cut) (mapcar #'romacs-mail-name romacs-mail-tree--rows)))))
    (list :step (lambda (n id viewer) (romacs-mail-tree-step tree n id viewer))
          :last-p (lambda (id) (romacs-mail-tree-last-matching-p tree id))
          :target (lambda (id) (romacs-mail-tree-message-target tree id))
          :thread (lambda (id) (if shown (romacs-mail-names-terms (if (member id shown) shown (cons id shown))) (romacs-mail-refuse-all)))
          :read (lambda (id) (romacs-mail-tree-message-read tree id)))))

(defun romacs-mail-tree-step (tree n &optional id viewer)
  "Move TREE to the next matching message after ID (previous when N < 0).
Show it in VIEWER (else TREE's message buffer); return its id, or nil."
  (with-current-buffer tree
    (let ((next (romacs-mail-tree--viewer-match (if (< n 0) -1 1) id)))
      (if (null next)
          (progn (message "No such message") nil)
        (let ((next-id (gethash "id" (aref romacs-mail-tree--visible next)))
              (buf (or viewer (romacs-mail-tree--viewer-buffer))))
          (romacs-mail-point-reset next-id)
          (romacs-mail-tree--goto next-id)
          (dolist (win (get-buffer-window-list tree nil t))
            (set-window-point win (point)))
          (romacs-mail-find-mark-row)
          (romacs-mail-show-message-in buf next-id tree
                                       (romacs-mail-tree--marked-terms)
                                       (unless viewer (romacs-mail-tree--viewer-ops tree)))
          next-id)))))

(defun romacs-mail-tree--viewer-message (id)
  "Return the message the viewer shows when it is of ID, else nil."
  (let ((viewer romacs-mail-tree--viewer))
    (and (buffer-live-p viewer)
         (with-current-buffer viewer
           (and (equal romacs-mail-show--message-id id) (car romacs-mail-show--messages))))))

(defun romacs-mail-tree--with-message (fn &optional id)
  "Call FN with the full message (as `show' gives it) of message ID, else
of the row at point."
  (let* ((id (or id (gethash "id" (romacs-mail-point))))
         (shown (romacs-mail-tree--viewer-message id)))
    (require 'romacs-mail-send)
    (if shown
        (romacs-mail-with-file shown fn)
      (romacs-mail-request
       "show" (romacs-agent-rpc-object "message" id)
       (lambda (result err)
         (let ((msgs (and (hash-table-p result) (gethash "messages" result))))
           (if (or err (not (vectorp msgs)) (= (length msgs) 0))
               (romacs-mail--notify "Could not load the message" 'error)
             (funcall fn (aref msgs 0)))))))))

(defun romacs-mail-tree-message-target (tree &optional id)
  "What the shared mail commands act on for message ID in TREE.
Falls back to TREE's row at point when ID is nil."
  (with-current-buffer tree
    (romacs-mail-tree--target id)))

(defun romacs-mail-tree--at-point ()
  "The row at point, as `romacs-mail-point-function' gives it."
  (when-let* ((id (plist-get (romacs-list-row) :id)) (row (and romacs-mail-tree--by-id (gethash id romacs-mail-tree--by-id))))
    (list id row (concat (romacs-mail-tree--name row) ", " (gethash "subject" row)))))

(defun romacs-mail-tree--view-context ()
  "This tree and the message at point, as `romacs-mail-context-function' has it."
  (let* ((id (romacs-mail-tree--id-at-point)) (row (and id romacs-mail-tree--by-id (gethash id romacs-mail-tree--by-id))))
    (list :kind "tree" :buffer (buffer-name) :thread romacs-mail-tree--thread-id :message id
          :subject (and row (gethash "subject" row))
          :filter (romacs-mail-tree--filter) :query romacs-mail-tree--query)))

(defun romacs-mail-tree--all ()
  "The query of all the tree shows, for `*', or a refusal."
  (when (and (romacs-mail-tree--filter) (not (romacs-mail-tree--filter-ready-p))) (romacs-mail-refuse-all t))
  (when (romacs-list-rows-filter-text) (romacs-mail-refuse-all))
  (romacs-mail-tree--messages (if romacs-mail-tree--narrowed (seq-filter #'romacs-mail-tree--matching-p romacs-mail-tree--visible)
                                romacs-mail-tree--rows)))

(defun romacs-mail-tree--messages (rows)
  "The query of ROWS, refusing a tree still to be drawn or truncated."
  (romacs-mail-tree--thread)
  (when (or romacs-mail-tree--cut (not (romacs-mail-tree--drawn-p))) (romacs-mail-refuse-all))
  (romacs-mail-names-terms (mapcar #'romacs-mail-name rows)))

(defun romacs-mail-tree--target (&optional id)
  "What the shared mail commands act on: message ID's row, else the one at point."
  (let* ((row (if id
                  (or (gethash id romacs-mail-tree--by-id) (user-error "No such message here"))
                (romacs-mail-point)))
         (thread (romacs-mail-term 'thread (romacs-mail-tree--thread)))
         (shown (romacs-mail-tree--viewer-message (gethash "id" row))))
    (list :query (romacs-mail-term 'id (gethash "id" row))
          :tags (romacs-mail-message-tags row)
          :all #'romacs-mail-tree--all
          :with-message (let ((tree (current-buffer)) (id (gethash "id" row)))
                          (lambda (fn) (with-current-buffer tree (romacs-mail-tree--with-message fn id))))
          :stash (list :name (gethash "id" row) :id (format "<%s>" (romacs-mail-message-id (gethash "id" row))) :from (gethash "from" row)
                       :to (and shown (gethash "to" shown)) :subject (gethash "subject" row)
                       :path (and shown (gethash "path" shown))
                       :tags (romacs-mail-message-tags row) :query thread))))

;;; Commands

(defun romacs-mail-tree-next-matching ()
  "Move to the next message matching the filter (any, without one)."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-tree--move-to-index (romacs-mail-tree--matching-index 1)))

(defun romacs-mail-tree-previous-matching ()
  "Move to the previous message matching the filter (any, without one)."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-tree--move-to-index (romacs-mail-tree--matching-index -1)))

(defun romacs-mail-tree-next-unread ()
  "Move to the next unread message."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-tree--move-to-index
   (romacs-mail-tree--find-unread romacs-mail-tree--visible (romacs-mail-tree--visible-index) 1)))

(defun romacs-mail-tree-previous-unread ()
  "Move to the previous unread message."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-tree--move-to-index
   (romacs-mail-tree--find-unread romacs-mail-tree--visible (romacs-mail-tree--visible-index) -1)))

(defun romacs-mail-tree-next-sibling ()
  "Move to the next reply to the same message."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-tree--move-to-index
   (romacs-mail-tree--sibling romacs-mail-tree--visible (romacs-mail-tree--visible-index) 1)))

(defun romacs-mail-tree-previous-sibling ()
  "Move to the previous reply to the same message."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-tree--move-to-index
   (romacs-mail-tree--sibling romacs-mail-tree--visible (romacs-mail-tree--visible-index) -1)))

(defun romacs-mail-tree-parent ()
  "Move to the message this one replies to."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-tree--move-to-index
   (romacs-mail-tree--parent-index romacs-mail-tree--visible (romacs-mail-tree--visible-index))))

(defun romacs-mail-tree-toggle-subtree ()
  "Hide or show the replies under the message at point."
  (interactive nil romacs-mail-tree-mode)
  (let ((id (gethash "id" (romacs-mail-point))))
    (when (and (not (and romacs-mail-tree--collapsed (gethash id romacs-mail-tree--collapsed)))
               (= 0 (romacs-mail-tree--fold-count romacs-mail-tree--rows id)))
      (user-error "No replies to fold"))
    (unless romacs-mail-tree--collapsed
      (setq romacs-mail-tree--collapsed (make-hash-table :test #'equal)))
    (if (gethash id romacs-mail-tree--collapsed)
        (remhash id romacs-mail-tree--collapsed)
      (puthash id t romacs-mail-tree--collapsed))
    (romacs-mail-tree--redisplay t)))

(defun romacs-mail-tree--refilter (&optional keep-id)
  "Show the rows the filter keeps, point on KEEP-ID's row, else the first match."
  (let ((keep (or keep-id (romacs-mail-tree--id-at-point))))
    (romacs-mail-tree--redisplay)
    (let* ((at (and keep (gethash keep romacs-mail-tree--index)))
           (index (if (and at (romacs-mail-tree--matching-p (aref romacs-mail-tree--visible at)))
                      at
                    (romacs-mail-tree--find romacs-mail-tree--visible -1 1 #'romacs-mail-tree--matching-p))))
      (when index (romacs-mail-tree--goto (gethash "id" (aref romacs-mail-tree--visible index))))
      (dolist (window (get-buffer-window-list nil nil t)) (set-window-point window (point)))
      (romacs-mail-point-drawn)
      (romacs-mail-find-mark-row)
      (romacs-mail-tree--mark-ancestors)
      (romacs-mail-tree--tell-reader)
      (force-mode-line-update))))

(defun romacs-mail-tree--set-filter (text)
  "Filter the tree by TEXT; nil or blank shows every message.
Its words go to the daemon, the tree following its answer."
  (let ((text (and text (not (string-blank-p text)) (string-trim text))))
    (unless (and (equal text (romacs-mail-tree--filter)) (not (eq (romacs-mail-tree--answer) 'failed)))
      (let ((words (romacs-mail-tree--text-terms text)))
        (romacs-mail-tree--narrow text (romacs-mail-tree--only))
        (if (and words (romacs-mail-connected-p))
            (romacs-mail-tree--ask-filter words)
          (romacs-mail-view-forget "filter")
          (romacs-mail-tree--refilter)
          (romacs-mail-tree--mark-viewer))))))

(defun romacs-mail-tree--refresh-filter ()
  "Recompute filter matches, keeping each window on its row."
  (romacs-mail-tree--redisplay t)
  (romacs-mail-tree--tell-reader)
  (force-mode-line-update))

(defun romacs-mail-tree--ask-filter (words)
  "Ask which messages hold WORDS, keeping each window on its row on refresh."
  (romacs-mail-view-request
   "filter" (romacs-agent-rpc-object "thread" (romacs-mail-tree--names) "words" (vconcat words))
   (lambda (result err)
     (let ((keep (romacs-mail-tree--found)) (found (make-hash-table :test #'equal)))
       (if err (romacs-mail--notify (format "Filter failed: %s" (romacs-mail-error-text err)) 'error)
         (seq-doseq (m (gethash "matches" result)) (puthash (romacs-mail-name m) m found)))
       (romacs-mail-tree--narrow (romacs-mail-tree--filter) (romacs-mail-tree--only) (if err 'failed found))
       (if keep (romacs-mail-tree--refresh-filter)
         (romacs-mail-tree--refilter)
         (romacs-mail-tree--mark-viewer)))))
  (romacs-mail-tree--tell-reader)
  (force-mode-line-update))

(defvar-local romacs-mail-tree--reader nil
  "The minibuffer reading this tree's filter, told how many messages match.")

(defun romacs-mail-tree--tell-reader ()
  "Tell the filter's reader how many messages match, or \"...\" while that is asked."
  (when (buffer-live-p romacs-mail-tree--reader)
    (romacs-mail-find-status
     (cond ((not (romacs-mail-tree--filter)) "")
           ((eq (romacs-mail-tree--answer) 'failed) "failed")
           ((not (romacs-mail-tree--filter-ready-p)) "...")
           (t (romacs-counted (- (length romacs-mail-tree--visible)
                                 (hash-table-count romacs-mail-tree--context))
                              "match" "matches")))
     romacs-mail-tree--reader)))

(defun romacs-mail-tree--filter-candidates (rows)
  "Return completion candidates (`tag:TAG' and author names) for thread ROWS."
  (let ((tags (delete-dups (mapcan #'romacs-mail-message-tags (append rows nil))))
        (authors (delete-dups (mapcar #'romacs-mail-tree--name (append rows nil)))))
    (append (mapcar (lambda (tag) (concat "tag:" tag)) (sort tags #'string<))
            (sort authors #'string<))))

(defun romacs-mail-tree--read-filter ()
  "Read a filter over the tree's header line, completing tags and authors."
  (romacs-mail-tree--thread)
  (let ((tree (current-buffer)) (back (romacs-mail-point-keep (selected-window)))
        (old (romacs-mail-tree--filter))
        (cands (romacs-mail-tree--filter-candidates romacs-mail-tree--rows)))
    (unwind-protect
        (condition-case nil
            (minibuffer-with-setup-hook
                (lambda ()
                  (setq-local romacs-complete-preselect 'prompt)
                  (let ((mb (current-buffer)))
                    (with-current-buffer tree (setq romacs-mail-tree--reader mb) (romacs-mail-tree--tell-reader)))
                  (add-hook 'after-change-functions
                            (lambda (&rest _)
                              (let ((text (minibuffer-contents-no-properties)))
                                (save-match-data (with-current-buffer tree (romacs-mail-tree--set-filter text)))))
                            nil t))
              (romacs-mail-find-over-window
               (lambda () (completing-read "Words or tag: " cands nil nil old 'romacs-mail-tree--filter-history))))
          (quit (with-current-buffer tree (romacs-mail-tree--set-filter old) (funcall back))
                (signal 'quit nil)))
      (when (buffer-live-p tree)
        (with-current-buffer tree (setq romacs-mail-tree--reader nil))))))

(defun romacs-mail-tree-filter (text)
  "Show the messages matching TEXT, words in the author, subject or snippet
and `tag:T', their ancestors dim for context.  Empty TEXT shows all."
  (interactive (list (romacs-mail-tree--read-filter)) romacs-mail-tree-mode)
  (romacs-mail-tree--thread)
  (romacs-mail-tree--set-filter text)
  (if (romacs-mail-view-asked-p "filter") (romacs-mail-view-await "filter") (romacs-mail-point-chosen)))
(put 'romacs-mail-tree-filter :advertised-binding [?/])

(defun romacs-mail-tree-filter-by-tag (tag)
  "Show the messages tagged TAG, read from this thread's tags; empty clears."
  (interactive (list (completing-read "Filter by tag: "
                                      (delete-dups (mapcan #'romacs-mail-message-tags (append romacs-mail-tree--rows nil)))
                                      nil nil nil 'romacs-mail-tag-history))
               romacs-mail-tree-mode)
  (let ((tag (string-trim (or tag ""))))
    (romacs-mail-tree-filter (and (not (string-empty-p tag)) (concat "tag:" tag)))))

(defun romacs-mail-tree-clear-filter ()
  "Clear every active or pending filter and show all messages of the thread."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-tree--thread)
  (if (not (romacs-mail-tree--clearable-p))
      (message "No filter active")
    (romacs-mail-tree--narrow nil nil)
    (setq romacs-mail-tree--query nil romacs-mail-tree--query-matches nil romacs-mail-tree--query-terms nil)
    (romacs-mail-view-forget "filter")
    (if romacs-mail-tree--rows (romacs-mail-tree--refilter) (force-mode-line-update))
    (romacs-mail-tree--mark-viewer)
    (romacs-mail-point-chosen)))

(defun romacs-mail-tree-only-author ()
  "Show only the messages from the sender at point; again, show all."
  (interactive nil romacs-mail-tree-mode)
  (let ((row (romacs-mail-point)))
    (romacs-mail-tree--narrow (romacs-mail-tree--filter) (and (not (romacs-mail-tree--only)) (gethash "from" row))
                              (romacs-mail-tree--answer))
    (romacs-mail-tree--refilter (gethash "id" row))))

(defun romacs-mail-tree-show-message ()
  "Open the message at point in a buffer."
  (interactive nil romacs-mail-tree-mode)
  (let* ((tree (current-buffer))
         (id (gethash "id" (romacs-mail-point)))
         (terms (romacs-mail-tree--marked-terms))
         (buf (romacs-mail-tree--viewer-buffer)))
    (pop-to-buffer-same-window buf)
    (romacs-mail-show-message-in buf id tree terms (romacs-mail-tree--viewer-ops tree))))

(defun romacs-mail-tree-reply ()
  "Reply to all recipients of the message at point."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-tree--with-message (lambda (m) (romacs-mail-reply m t))))

(defun romacs-mail-tree-reply-sender ()
  "Reply to the sender of the message at point."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-tree--with-message (lambda (m) (romacs-mail-reply m nil))))

(defun romacs-mail-tree-forward ()
  "Forward the message at point."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-tree--with-message #'romacs-mail-forward))

(defun romacs-mail-tree--next ()
  "Go to the next matching message, if there is one."
  (when-let* ((index (romacs-mail-tree--matching-index 1))) (romacs-mail-tree--move-to-index index)))

(defun romacs-mail-tree-archive-message-then-next-or-exit ()
  "Archive the message at point, then move to the next matching one or quit."
  (interactive nil romacs-mail-tree-mode)
  (let ((last (romacs-mail-tree-last-matching-p (current-buffer))))
    (romacs-mail-archive)
    (when last (quit-window))))

(defun romacs-mail-tree-archive-thread ()
  "Archive every message of the thread."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-point-check)
  (romacs-mail-tag-named (romacs-mail-tree--messages romacs-mail-tree--rows) '("archived") '("inbox" "unread") t))
(defun romacs-mail-tree-archive-thread-then-exit ()
  "Archive every message of the thread, then quit."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-tree-archive-thread)
  (quit-window))
(defun romacs-mail-tree-refresh ()
  "Fetch the tree again."
  (interactive nil romacs-mail-tree-mode)
  (setq romacs-mail-tree--changed nil)
  (unless (romacs-desktop-view-refill) (romacs-mail-tree--fetch)))
(defun romacs-mail-tree-toggle-view ()
  "Show this thread flat, every message in one buffer."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mail-show-flat (romacs-mail-tree--thread) t))

(romacs-mode-menu-define-default romacs-mail-tree-mode-map
  "Mail Tree" :description "Mail Tree" :exit-key "C-g"
  :parent romacs-list-rows-mode-map
  :group "Move"
  "n" ("Next matching" romacs-mail-tree-next-matching)
  "p" ("Previous matching" romacs-mail-tree-previous-matching)
  "N" ("Next message" romacs-list-next)
  "P" ("Previous message" romacs-list-previous)
  "}" ("Next unread" romacs-mail-tree-next-unread)
  "{" ("Previous unread" romacs-mail-tree-previous-unread)
  "]" ("Next sibling" romacs-mail-tree-next-sibling)
  "[" ("Previous sibling" romacs-mail-tree-previous-sibling)
  "^" ("Parent" romacs-mail-tree-parent)
  :group "Read"
  "RET" ("Open message" romacs-mail-tree-show-message)
  "SPC" ("Scroll down" scroll-up-command)
  "DEL" ("Scroll up" scroll-down-command)
  :group "View"
  "/" ("Filter" romacs-mail-tree-filter)
  "L" ("Clear filter" romacs-mail-tree-clear-filter)
  "t" ("Filter by tag" romacs-mail-tree-filter-by-tag)
  "O" ("Only this author" romacs-mail-tree-only-author)
  "TAB" ("Fold replies" romacs-mail-tree-toggle-subtree)
  "T" ("Flat view" romacs-mail-tree-toggle-view)
  :group "Tag"
  "a" ("Archive, next" romacs-mail-archive)
  "x" ("Archive, next or quit" romacs-mail-tree-archive-message-then-next-or-exit)
  "A" ("Archive thread" romacs-mail-tree-archive-thread)
  "X" ("Archive thread, quit" romacs-mail-tree-archive-thread-then-exit)
  "+" ("Add tags" romacs-mail-add-tag)
  "-" ("Remove tags" romacs-mail-remove-tag)
  "*" ("Tag thread" romacs-mail-tag-all)
  "k" ("Tag menu" romacs-mail-tag-jump)
  :group "Message"
  "d" ("Delete" romacs-mail-delete)
  "c" ("Copy" :keymap romacs-mail-stash-map)
  "V" ("Raw message" romacs-mail-view-raw)
  "w" ("Save attachment" romacs-mail-save-attachment)
  "|" ("Pipe message" romacs-mail-pipe-message)
  :group "Compose"
  "r" ("Reply" romacs-mail-tree-reply-sender)
  "R" ("Reply all" romacs-mail-tree-reply)
  "f" ("Forward" romacs-mail-tree-forward)
  "m" ("New message" romacs-mail-compose)
  :group "Mail"
  "s" ("Search" romacs-mail-search)
  "j" ("Saved search" romacs-mail-jump)
  "G" ("Sync" romacs-mail-sync)
  "g" ("Refresh" romacs-mail-tree-refresh)
  "?" ("Keys" romacs-mail-tree-help)
  "q" ("Close view" quit-window))
(put 'romacs-mail-tree-toggle-subtree :advertised-binding [9])
(keymap-set romacs-mail-tree-mode-map "l" #'romacs-mail-tree-filter)
(keymap-set romacs-mail-tree-mode-map "<remap> <isearch-forward>" #'isearch-forward)
(put 'romacs-mail-tree-refresh :advertised-binding [?g])
(keymap-set romacs-mail-tree-mode-map "=" #'romacs-mail-tree-refresh)
(keymap-set romacs-mail-tree-mode-map "H" #'romacs-mail-tree-toggle-subtree)

(defun romacs-mail-tree-help ()
  "Open the floating glass command menu for `romacs-mail-tree-mode'."
  (interactive nil romacs-mail-tree-mode)
  (romacs-mode-menu))

(define-derived-mode romacs-mail-tree-mode romacs-list-rows-mode "Mail-Tree"
  "Major mode for viewing a mail thread as a tree.
\\{romacs-mail-tree-mode-map}"
  :interactive nil
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              romacs-list-rows-columns romacs-mail-tree--columns
              romacs-list-fit-function #'romacs-mail-tree--fit
              romacs-list-rows-slice romacs-mail-find-slice
              romacs-list-rows-filter-command #'romacs-mail-tree-filter
              truncate-string-ellipsis "…"
              romacs-mail-target-function #'romacs-mail-tree--target
              romacs-mail-context-function #'romacs-mail-tree--view-context
              romacs-mail-next-function #'romacs-mail-tree--next
              romacs-pane-header 'below header-line-format '(:eval (romacs-mail-tree--header-line))
              romacs-list-empty-function (lambda () (propertize "Loading thread..." 'face 'romacs-mail-muted))
              revert-buffer-function (lambda (&rest _) (romacs-mail-tree-refresh)))
  (setq-local romacs-mail-point-row-function (lambda (name) (and romacs-mail-tree--index (gethash name romacs-mail-tree--index))))
  (romacs-mail-tree--remap-faces)
  (romacs-mail-point-guard #'romacs-mail-tree--at-point)
  (add-hook 'romacs-list-highlight-hook #'romacs-mail-point-drawn nil t)
  (romacs-set-page-default romacs-mail-find-measure)
  (romacs-mail-find-track-row)
  (add-hook 'post-command-hook #'romacs-mail-tree--mark-ancestors nil t)
  (add-hook 'romacs-list-highlight-hook #'romacs-mail-tree--mark-ancestors nil t))

;;; Across a restart

(defun romacs-mail-tree--recipe ()
  "What a restart keeps: the thread, how it is narrowed, the message at point."
  (when romacs-mail-tree--thread-id
    (list (list romacs-mail-tree--thread-id)
          :query romacs-mail-tree--query :filter (romacs-mail-tree--filter) :only (romacs-mail-tree--only)
          :row (romacs-mail-point-saved) :members romacs-mail-desktop-members)))

(defun romacs-mail-tree--fill (thread how)
  "Fetch this restored tree of THREAD, HOW's search marked."
  (setq romacs-mail-tree--thread-id (car (romacs-mail-desktop-names thread))
        romacs-mail-tree--query (plist-get how :query))
  (romacs-mail-tree--fetch t))

(defun romacs-mail-tree--return (how)
  "Go to the row HOW was left on, and filter as HOW was."
  (when-let* ((id (plist-get how :row)))
    (romacs-mail-tree--goto id t)
    (romacs-mail-point-reset id))
  (romacs-desktop-view-goto (point))
  (romacs-mail-tree--set-filter (plist-get how :filter)))

(romacs-desktop-view-define 'romacs-mail-tree-mode
  :save #'romacs-mail-tree--recipe :fill #'romacs-mail-tree--fill :refresh #'romacs-mail-tree-refresh)

(defun romacs-mail-tree--find-buffer (thread)
  "Return the tree buffer whose thread the mail THREAD is in, or nil."
  (romacs-mail-desktop-buffer 'romacs-mail-tree-mode thread))

;;;###autoload
(defun romacs-mail-tree (thread &optional query)
  "Show the thread of the mail THREAD, a name or Message-ID, as a tree.
QUERY, the search it was found by, marks the messages it matches."
  (interactive "sMessage-ID: ")
  (let ((buf (or (romacs-mail-tree--find-buffer thread)
                 (get-buffer-create (format "*romacs-mail-tree: %s*" thread)))))
    (with-current-buffer buf
      (romacs-mail-desktop-enter 'romacs-mail-tree-mode)
      (setq romacs-mail-tree--thread-id thread
            romacs-mail-desktop-members (cl-adjoin thread romacs-mail-desktop-members :test #'equal)
            romacs-mail-tree--query (and query (not (member (string-trim query) '("" "*"))) query)
            romacs-mail-tree--query-matches nil romacs-mail-tree--query-terms nil)
      ;; Opened anew, a buried tree forgets how it was narrowed.
      (romacs-mail-tree--narrow nil nil)
      ;; No fold hides what a search found.
      (when romacs-mail-tree--query (setq romacs-mail-tree--collapsed nil))
      (romacs-mail-view-forget "filter"))
    (pop-to-buffer-same-window buf)
    (with-current-buffer buf
      (romacs-mail-tree--fetch t)
      (romacs-mail-view-await "tree"))
    buf))

;; A mode hook: `romacs-list-mode' turns `hl-line-mode' on after the mode's body.
(add-hook 'romacs-mail-tree-mode-hook #'romacs-mail-find-disable-hl-line)

(provide 'romacs-mail-tree)
;;; romacs-mail-tree.el ends here
