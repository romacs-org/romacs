;;; romacs-mail-home.el --- Mail home dashboard view -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The `romacs-mail' home buffer: saved searches with semantic icons,
;; key pills, live async thread counts updated in place, every tag with
;; its thread count (RET searches it), per-account
;; `romacs-working' sync indicators, and a `keymap-popup' help menu.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'keymap-popup)
(require 'romacs-key-hint)
(require 'romacs-mail)
(require 'romacs-mail-commands)
(require 'romacs-desktop-view)
(require 'romacs-working)
(require 'romacs-ui)
(require 'romacs-quantity)

(declare-function romacs-mail-search "romacs-mail-search" (query))
(declare-function romacs-mail-compose "romacs-mail-send" (&optional to subject other-headers continue switch-function yank-action send-actions return-action))
(declare-function hl-line-highlight "hl-line" ())

(defconst romacs-mail-home-buffer-name "*romacs-mail*"
  "Name of the `romacs-mail' home buffer.")

(defconst romacs-mail-home--hints
  '(romacs-mail-search romacs-mail-jump romacs-mail-compose romacs-mail-home-refresh
    romacs-mail-sync romacs-mail-home-help quit-window)
  "Commands the home view's hint line names, in order.")

(defconst romacs-mail-home--working-cols 6
  "Width in columns of each syncing account's `romacs-working' indicator.")

(defconst romacs-mail-home--header-cols 8
  "Width in columns of the header indexing `romacs-working' indicator.")

(defvar-local romacs-mail-home--counts nil
  "Hash table mapping saved-search query strings to integer counts or nil.")

(defvar-local romacs-mail-home--stale nil
  "Non-nil when mail changed since the counts and tags were last asked for.")

(defvar-local romacs-mail-home--filling nil
  "The newest fill of this restored view, whose tags alone settle it.")

(defvar-local romacs-mail-home--working-ids nil
  "List of `romacs-working' ids owned by this home buffer.")

(defvar-local romacs-mail-home--drawn nil
  "What this home buffer's layout was drawn for, by `romacs-mail-home--follows'.")

(defun romacs-mail-home--live ()
  "The home buffer, or nil: none, or one restored and not yet shown."
  (when-let* ((buffer (get-buffer romacs-mail-home-buffer-name)))
    (with-current-buffer buffer
      (and (derived-mode-p 'romacs-mail-home-mode) (not (romacs-desktop-view-unseen-p)) buffer))))

(defun romacs-mail-home--stop-working ()
  "Stop all `romacs-working' indicators owned by the current home buffer."
  (dolist (id romacs-mail-home--working-ids)
    (romacs-working-stop id))
  (setq romacs-mail-home--working-ids nil))

(defun romacs-mail-home--format-summary (status)
  "Format the index summary string from daemon STATUS hash table."
  (let* ((index (and (hash-table-p status) (gethash "index" status)))
         (msgs (and (hash-table-p index) (gethash "messages" index)))
         (threads (and (hash-table-p index) (gethash "threads" index)))
         (indexing (and (hash-table-p index) (gethash "indexing" index))))
    (cond
     ((hash-table-p indexing)
      (format "indexing %s/%s files" (or (gethash "done" indexing) 0)
              (or (gethash "total" indexing) 0)))
     ((and (integerp threads) (integerp msgs))
      (concat (romacs-counted threads "thread") " · " (romacs-counted msgs "message")))
     (t "connecting..."))))

(defun romacs-mail-home--account-entries (status)
  "Return a list of account status hash tables from STATUS or configured accounts."
  (let ((from-status (and (hash-table-p status) (gethash "accounts" status))))
    (if (and (vectorp from-status) (> (length from-status) 0))
        (append from-status nil)
      (mapcar (lambda (entry)
                (romacs-agent-rpc-object "name" (car entry) "state" "idle"
                                         "error" :null "last" :null))
              romacs-mail-accounts))))

(defun romacs-mail-home--follows (status accounts)
  "What the layout of a view of STATUS with ACCOUNTS follows: (INDEX . STATES).
INDEX is how many files are indexed while that goes on, else `built', or
nil when it is unknown.  STATES has (NAME . STATE) of each account."
  (let ((index (and status (gethash "index" status))))
    (cons (cond ((romacs-mail-indexing-p status) (or (gethash "done" (gethash "indexing" index)) 0))
                (index 'built))
          (mapcar (lambda (account)
                    (cons (or (gethash "name" account) "") (or (gethash "state" account) "idle")))
                  accounts))))

(defun romacs-mail-home--status-step (drawn now)
  "What takes a layout that follows DRAWN to NOW (`romacs-mail-home--follows').
`rebuild'; `recount', that and new counts, as the index is built; `advance'
when only more files are indexed; or nil."
  (pcase-let ((`(,was . ,states) drawn) (`(,is . ,new-states) now))
    (cond ((and (integerp was) (eq is 'built)) 'recount)
          ((not (and (equal states new-states) (eq (integerp was) (integerp is)))) 'rebuild)
          ((and (integerp is) (/= was is)) 'advance))))

(defun romacs-mail-home--format-account-state (acc)
  "Format state, relative last sync time, or error for account hash table ACC."
  (let ((state (or (gethash "state" acc) "idle"))
        (err (gethash "error" acc))
        (last (gethash "last" acc)))
    (pcase state
      ("syncing" (propertize "syncing" 'face 'romacs-working-running))
      ("failed"
       (concat (propertize "failed" 'face 'error)
               (if (and (stringp err) (not (string-empty-p err)))
                   (concat "  " (propertize err 'face 'error))
                 "")))
      (_ (propertize (if (numberp last) (romacs-age last (float-time)) "idle")
                     'face 'romacs-mail-muted)))))

(defun romacs-mail-home--format-count (count indexing-p)
  "Format saved-search COUNT string, using a dim dash while INDEXING-P.
A count of mail waiting is in `romacs-mail-count'; nothing waiting (zero,
a dash, a count still coming) is quiet, in `romacs-ui-muted'."
  (let ((txt (cond (indexing-p "–")
                   ((integerp count) (number-to-string count))
                   (t "..."))))
    (propertize (format "%8s" txt) 'face (if (and (integerp count) (> count 0) (not indexing-p))
                                            'romacs-mail-count
                                          'romacs-ui-muted))))

(defun romacs-mail-home--search-key (entry)
  "The keys that open saved search ENTRY here: the jump's, then its own."
  (let ((jump (romacs-key-hint-key #'romacs-mail-jump))
        (key (romacs-mail-saved-search-key entry)))
    (if (and jump key)
        (propertize (concat (key-description jump) " " key) 'face 'help-key-binding)
      "")))

(defun romacs-mail-home--insert-search-row (entry count indexing-p)
  "Insert one saved-search row for ENTRY with integer COUNT or INDEXING-P."
  (let* ((name (plist-get entry :name))
         (query (plist-get entry :query))
         (key (romacs-mail-home--search-key entry))
         (icon-face (or (plist-get entry :face) 'romacs-icons-blue))
         (icon (romacs-mail-icon (or (plist-get entry :icon) 'mail) icon-face))
         (name-face (if (and (not indexing-p) (integerp count) (> count 0))
                        'romacs-mail-subject-unread
                      'romacs-mail-subject))
         (start (point)))
    (insert "  "
            key (make-string (max 1 (- 6 (string-width key))) ?\s)
            (if (string-empty-p icon) " " icon)
            " "
            (propertize (format "%-18s" name)
                        'face name-face
                        'romacs-mail-home-name query)
            " "
            (propertize (romacs-mail-home--format-count count indexing-p)
                        'romacs-mail-home-count query)
            "\n")
    (add-text-properties start (point)
                         (list 'romacs-mail-search-query query
                               'mouse-face 'highlight))))

(defun romacs-mail-home--short-count (n)
  "Return N in at most four columns: `987', `5.9k', `54k'."
  (cond ((< n 1000) (number-to-string n))
        ((< n 10000) (format "%.1fk" (/ n 1000.0)))
        (t (format "%dk" (round n 1000)))))

(defun romacs-mail-home--tags-section (counts width)
  "Return the Tags section's lines for COUNTS, ((TAG . THREADS) ...), WIDTH wide.
Each tag is a chip and its count; RET on one searches `tag:TAG'."
  (let ((lines nil) (line nil) (col 0))
    (pcase-dolist (`(,tag . ,threads) counts)
      (when (and (integerp threads) (> threads 0))
        (let* ((item (propertize (concat (romacs-mail-format-tag
                                          tag (if (<= (+ 2 (string-width tag)) (- width 8)) t (max 6 (- width 8))))
                                         (propertize (concat " " (romacs-mail-home--short-count threads))
                                                     'face 'romacs-mail-count))
                                 'romacs-mail-search-query (concat "tag:" tag)
                                 'mouse-face 'highlight
                                 'help-echo (concat tag ": " (romacs-counted threads "thread"))))
               (w (+ 2 (string-width item))))
          (when (and line (> (+ col w) width))
            (push (apply #'concat (nreverse line)) lines)
            (setq line nil col 0))
          (push (concat "  " item) line)
          (setq col (+ col w)))))
    (when line (push (apply #'concat (nreverse line)) lines))
    (mapconcat (lambda (l) (concat l "\n")) (nreverse lines) "")))

(defun romacs-mail-home--section (title)
  "TITLE as a section heading line: its name, then a hairline to the edge."
  (concat (propertize title 'face 'romacs-mail-section) " " (romacs-ui-rule :align-to 'right) "\n"))

(defun romacs-mail-home--insert-tags ()
  "Insert the Tags section, marked so it is redrawn in place: `...' while
the index is built, a quiet `No tags' when none has a thread."
  (let* ((start (point))
         (win (get-buffer-window (current-buffer)))
         (tags (romacs-mail-home--tags-section romacs-mail--tag-counts
                                               (- (if win (window-body-width win) (frame-width)) 2))))
    (insert (romacs-mail-home--section "Tags")
            (if (string-empty-p tags)
                (concat "  " (propertize (if (romacs-mail-indexing-p (romacs-mail-status)) "..." "No tags") 'face 'romacs-ui-muted) "\n")
              tags))
    (put-text-property start (point) 'romacs-mail-home-tags t)))

(defun romacs-mail-home--update-tags ()
  "Redraw the Tags section of the live home buffer in place."
  (when-let* ((buf (romacs-mail-home--live)))
    (with-current-buffer buf
      (when-let* ((span (romacs-mail-home--find-span 'romacs-mail-home-tags t)))
        (let ((inhibit-read-only t)
              (spot (romacs-mail-home--spot (point)))
              (spots (romacs-mail-home--window-spots)))
          (with-silent-modifications
            (save-excursion
              (delete-region (car span) (cdr span))
              (goto-char (car span))
              (romacs-mail-home--insert-tags)))
          (goto-char (romacs-mail-home--back spot))
          (pcase-dolist (`(,window . ,spot) spots)
            (set-window-point window (romacs-mail-home--back spot)))
          (romacs-mail-home--highlight))))))

(add-hook 'romacs-mail-tags-functions #'romacs-mail-home--update-tags)

(defun romacs-mail-home--insert-account-row (acc)
  "Insert one account status row for ACC.
Syncing accounts place `romacs-working' at column 0; idle and failed accounts
show a steady check or error glyph without dotted braille cells."
  (let* ((name (or (gethash "name" acc) ""))
         (state (or (gethash "state" acc) "idle"))
         (start (point)))
    (cond
     ((equal state "syncing")
      (let ((wid (list 'romacs-mail-home (current-buffer) name)))
        (insert (romacs-working-still romacs-mail-home--working-cols 'running)
                "  "
                (propertize (format "%-16s" name) 'face 'romacs-mail-header-value)
                " "
                (propertize (romacs-mail-home--format-account-state acc)
                            'romacs-mail-home-account-state name)
                "\n")
        (push wid romacs-mail-home--working-ids)
        (romacs-working-show wid (current-buffer) start
                             romacs-mail-home--working-cols 'running)))
     (t
      (let ((glyph (if (equal state "failed")
                       (let ((ic (romacs-mail-icon 'error 'error)))
                         (if (string-empty-p ic) (propertize "⊘" 'face 'error) ic))
                     (propertize "✓" 'face 'romacs-mail-muted))))
        (insert "  "
                glyph
                "  "
                (propertize (format "%-16s" name) 'face 'romacs-mail-header-value)
                " "
                (propertize (romacs-mail-home--format-account-state acc)
                            'romacs-mail-home-account-state name)
                "\n"))))))

(defun romacs-mail-home--goto-first-search ()
  "Place point on the first saved-search line, if present."
  (when-let* ((pos (text-property-not-all (point-min) (point-max) 'romacs-mail-search-query nil)))
    (goto-char pos)))

(defun romacs-mail-home--insert-header (indexing-p)
  "Insert the fixed title banner and 1-line working slot below it.
Icon and \"Mail\" stay fixed on line 1; while INDEXING-P, line 2 hosts the
column-0 `romacs-working' indicator so layout never jumps when indexing ends."
  (let ((icon (romacs-mail-icon 'mail 'romacs-mail-section))
        (summary (propertize (romacs-mail-home--format-summary (romacs-mail-status))
                             'face 'romacs-mail-muted
                             'romacs-mail-home-summary t)))
    (insert (if (string-empty-p icon) "" (concat icon " "))
            (propertize "Mail" 'face 'romacs-mail-header-subject)
            "   "
            summary
            "\n")
    (if indexing-p
        (let ((hdr-wid (list 'romacs-mail-home-header (current-buffer)))
              (start (point)))
          (insert (romacs-working-still romacs-mail-home--header-cols 'running) "\n")
          (push hdr-wid romacs-mail-home--working-ids)
          (romacs-working-show hdr-wid (current-buffer) start
                               romacs-mail-home--header-cols 'running))
      (insert "\n"))))

(defun romacs-mail-home--spot (position)
  "What a redraw keeps of POSITION: (QUERY TAG LINE).
QUERY is the search or tag there, TAG whether it is in the Tags section."
  (list (get-text-property position 'romacs-mail-search-query)
        (get-text-property position 'romacs-mail-home-tags)
        (line-number-at-pos position)))

(defun romacs-mail-home--row (spot)
  "Where the search or tag of SPOT (`romacs-mail-home--spot') starts, or nil."
  (pcase-let ((`(,query ,tag ,_) spot))
    (when query
      (save-excursion
        (goto-char (or (and tag (car (romacs-mail-home--find-span 'romacs-mail-home-tags t))) (point-min)))
        (when-let* ((match (text-property-search-forward 'romacs-mail-search-query query #'equal)))
          (prop-match-beginning match))))))

(defun romacs-mail-home--back (spot)
  "Where SPOT is now: its search or tag, else the start of its line."
  (or (romacs-mail-home--row spot)
      (save-excursion (goto-char (point-min)) (forward-line (1- (nth 2 spot))) (point))))

(defun romacs-mail-home--window-spots ()
  "The windows showing the home view, each with its spot: (WINDOW . SPOT)."
  (mapcar (lambda (window) (cons window (romacs-mail-home--spot (window-point window))))
          (get-buffer-window-list (current-buffer) nil t)))

(defun romacs-mail-home--highlight ()
  "Highlight the row at point: no command follows a redraw."
  (when (bound-and-true-p hl-line-mode)
    (hl-line-highlight)))

(defun romacs-mail-home--build (&optional keep-query)
  "Build the `romacs-mail' home buffer layout from scratch.
Preserves point on KEEP-QUERY when given, else starts on the first search.
Each window keeps its own search or tag, else goes where point does."
  (let* ((inhibit-read-only t)
         (spots (romacs-mail-home--window-spots))
         (indexing-p (romacs-mail-indexing-p (romacs-mail-status)))
         (accounts (romacs-mail-home--account-entries (romacs-mail-status))))
    (romacs-mail-home--stop-working)
    (setq romacs-mail-home--drawn (romacs-mail-home--follows (romacs-mail-status) accounts))
    (with-silent-modifications
      (erase-buffer)
      (romacs-mail-home--insert-header indexing-p)
      (insert (romacs-mail-home--section "Saved searches"))
      (dolist (entry romacs-mail-saved-searches)
        (romacs-mail-home--insert-search-row
         entry
         (and romacs-mail-home--counts
              (gethash (plist-get entry :query) romacs-mail-home--counts))
         indexing-p))
      (insert "\n")
      (romacs-mail-home--insert-tags)
      (insert "\n" (romacs-mail-home--section "Accounts"))
      (if accounts
          (dolist (acc accounts) (romacs-mail-home--insert-account-row acc))
        (insert "  " (propertize "No accounts configured: add one with" 'face 'romacs-mail-muted)
                " " (romacs-ui-chip "romacs-mail-account" :tone 'muted) "\n"))
      (insert "\n"
              (romacs-key-hints romacs-mail-home--hints 'romacs-mail-muted)
              "\n"))
    (if-let* ((span (and keep-query (romacs-mail-home--find-span 'romacs-mail-search-query keep-query))))
        (goto-char (car span))
      (romacs-mail-home--goto-first-search))
    (pcase-dolist (`(,window . ,spot) spots)
      (set-window-point window (or (romacs-mail-home--row spot) (point))))
    (romacs-mail-home--highlight)))

;;; In-place updates

(defun romacs-mail-home--find-span (prop value)
  "Find (START . END) of the first span where PROP equals VALUE, or nil."
  (let ((pos (point-min)) (found nil))
    (while (and (< pos (point-max)) (not found))
      (if (equal (get-text-property pos prop) value)
          (setq found (cons pos (or (next-single-property-change pos prop) (point-max))))
        (setq pos (or (next-single-property-change pos prop) (point-max)))))
    found))

(defun romacs-mail-home--replace-span (prop value new-text)
  "Replace the text of the span where PROP equals VALUE with NEW-TEXT in place."
  (when-let* ((span (romacs-mail-home--find-span prop value)))
    (let ((inhibit-read-only t)
          (keep (text-properties-at (car span))))
      (with-silent-modifications
        (save-excursion
          (goto-char (car span))
          (delete-region (car span) (cdr span))
          (let ((s (point)))
            (insert new-text)
            (put-text-property s (point) prop value)
            (when-let* ((q (plist-get keep 'romacs-mail-search-query)))
              (add-text-properties s (point) (list 'romacs-mail-search-query q 'mouse-face 'highlight))))))
      (romacs-mail-home--highlight))))

(defun romacs-mail-home--update-count (query count)
  "Update saved-search QUERY's displayed COUNT and name weight in place."
  (let ((indexing-p (romacs-mail-indexing-p (romacs-mail-status))))
    (romacs-mail-home--replace-span
     'romacs-mail-home-count query
     (romacs-mail-home--format-count count indexing-p))
    (when-let* ((span (romacs-mail-home--find-span 'romacs-mail-home-name query)))
      (let ((inhibit-read-only t))
        (with-silent-modifications
          (put-text-property (car span) (cdr span) 'face
                             (if (and (not indexing-p) (integerp count) (> count 0))
                                 'romacs-mail-subject-unread
                               'romacs-mail-subject)))))))

(defun romacs-mail-home--show-status (status accounts)
  "Put STATUS's summary and the states of its ACCOUNTS in their places."
  (romacs-mail-home--replace-span
   'romacs-mail-home-summary t
   (propertize (romacs-mail-home--format-summary status) 'face 'romacs-mail-muted))
  (dolist (acc accounts)
    (let ((name (or (gethash "name" acc) "")))
      (when (equal (gethash "state" acc) "syncing")
        (romacs-working-advance (list 'romacs-mail-home (current-buffer) name)))
      (romacs-mail-home--replace-span
       'romacs-mail-home-account-state name (romacs-mail-home--format-account-state acc)))))

(defun romacs-mail-home--update-status ()
  "Show the daemon's status, in place while the layout stays."
  (let* ((status (romacs-mail-status))
         (accounts (romacs-mail-home--account-entries status))
         (now (romacs-mail-home--follows status accounts))
         (step (romacs-mail-home--status-step romacs-mail-home--drawn now)))
    (if (memq step '(rebuild recount))
        (romacs-mail-home--build (get-text-property (pos-bol) 'romacs-mail-search-query))
      (setq romacs-mail-home--drawn now)
      (when (eq step 'advance)
        (romacs-working-advance (list 'romacs-mail-home-header (current-buffer))))
      (romacs-mail-home--show-status status accounts))
    (when (eq step 'recount) (romacs-mail-home--fetch-counts))))

;;; Async requests and hooks

(defun romacs-mail-home--fetch-counts ()
  "Request live thread counts asynchronously for every saved search."
  (unless (romacs-mail-indexing-p (romacs-mail-status))
    (dolist (entry romacs-mail-saved-searches)
      (let ((query (plist-get entry :query)))
        (romacs-mail-view-request
         "count" (romacs-agent-rpc-object "query" query
                                          "utc_offset" (romacs-mail-utc-offset))
         (lambda (result err)
           (when (and (not err) (hash-table-p result))
             (let ((n (gethash "count" result)))
               (puthash query n romacs-mail-home--counts)
               (romacs-mail-home--update-count query n))))
         (list "count" query))))))

(defun romacs-mail-home--fetch-status ()
  "Request current daemon status asynchronously."
  (romacs-mail-view-request
   "status" (romacs-agent-rpc-object)
   (lambda (result err)
     (cond (err (romacs-mail-home--replace-span
                 'romacs-mail-home-summary t
                 (propertize (format "unavailable: %s" (romacs-mail-error-text err)) 'face 'error)))
           ((hash-table-p result)
            (romacs-mail--take-status result))))))

(defun romacs-mail-home--on-status (_status)
  "Have the live home buffer show the daemon's status."
  (when-let* ((buf (romacs-mail-home--live)))
    (with-current-buffer buf (romacs-mail-home--update-status))))

(defun romacs-mail-home--fetch-mail (&optional done)
  "Ask for the counts and the tags.
Then call DONE, if given, with the error or nil."
  (setq romacs-mail-home--stale nil)
  (romacs-mail-home--fetch-counts)
  (romacs-mail-tags-refresh done))

(defun romacs-mail-home--freshen (&rest _)
  "Ask for the counts and tags again if mail changed and the home view shows."
  (when-let* ((buf (romacs-mail-home--live))
              ((buffer-local-value 'romacs-mail-home--stale buf))
              ((get-buffer-window buf 'visible)))
    (with-current-buffer buf (romacs-mail-home--fetch-mail))))

(defun romacs-mail-home--on-changed (_params)
  "Have the home view ask again: once for a burst of changes, or when shown."
  (when-let* ((buf (romacs-mail-home--live)))
    (with-current-buffer buf (setq romacs-mail-home--stale t))
    (when (get-buffer-window buf 'visible) (run-at-time 0 nil #'romacs-mail-home--freshen))))

(defun romacs-mail-home--on-reconnect ()
  "Refresh the live home buffer after the daemon reconnects."
  (when-let* ((buf (romacs-mail-home--live)))
    (with-current-buffer buf
      (unless (romacs-mail-view-asked-p "status") (romacs-mail-home-refresh)))))

(add-hook 'romacs-mail-status-functions #'romacs-mail-home--on-status)
(add-hook 'romacs-mail-changed-functions #'romacs-mail-home--on-changed)
(add-hook 'romacs-mail-reconnect-functions #'romacs-mail-home--on-reconnect)

;;; Commands

(defun romacs-mail-home-open-at-point ()
  "Open the saved search on the current line."
  (interactive nil romacs-mail-home-mode)
  (if-let* ((query (or (get-text-property (point) 'romacs-mail-search-query)
                       (get-text-property (pos-bol) 'romacs-mail-search-query)
                       (let ((at (next-single-property-change (pos-bol) 'romacs-mail-search-query nil (pos-eol))))
                         (and (< at (pos-eol)) (get-text-property at 'romacs-mail-search-query))))))
      (romacs-mail-search query)
    (user-error "No saved search or tag on this line")))

(defun romacs-mail-home--item-on-line ()
  "Return where the line's first saved search or tag starts, or nil."
  (text-property-not-all (pos-bol) (pos-eol) 'romacs-mail-search-query nil))

(defun romacs-mail-home--line-step (step)
  "Move STEP lines at a time to the next line with a saved search or tag."
  (let ((start (point)) (found nil))
    (while (and (not found) (= (forward-line step) 0) (not (eobp)))
      (setq found (romacs-mail-home--item-on-line)))
    (goto-char (or found start))))

(defun romacs-mail-home-next ()
  "Move to the next line with a saved search or tag."
  (interactive nil romacs-mail-home-mode)
  (romacs-mail-home--line-step 1))

(defun romacs-mail-home-previous ()
  "Move to the previous line with a saved search or tag."
  (interactive nil romacs-mail-home-mode)
  (romacs-mail-home--line-step -1))

(defun romacs-mail-home-refresh ()
  "Refresh saved-search counts, the tags and daemon sync status."
  (interactive nil romacs-mail-home-mode)
  (unless (romacs-desktop-view-refill) (romacs-mail-home--fetch)))

(defun romacs-mail-home--fetch (&optional done)
  "Ask for all the home view shows, the tags last.
Then call DONE, if given, with the error or nil."
  (romacs-mail-home--fetch-status)
  (romacs-mail-home--fetch-mail done))

(defun romacs-mail-home-next-item ()
  "Move to the next saved search or tag."
  (interactive nil romacs-mail-home-mode)
  (let* ((here (or (and (get-text-property (point) 'romacs-mail-search-query)
                        (next-single-property-change (point) 'romacs-mail-search-query))
                   (point)))
         (next (text-property-not-all here (point-max) 'romacs-mail-search-query nil)))
    (if next (goto-char next) (romacs-mail-home--goto-first-search))))

(defun romacs-mail-home-previous-item ()
  "Move to the start of the saved search or tag before point."
  (interactive nil romacs-mail-home-mode)
  (let ((pos (point-min)) (found nil))
    (while (< pos (point))
      (when (and (get-text-property pos 'romacs-mail-search-query)
                 (or (= pos (point-min))
                     (not (equal (get-text-property (1- pos) 'romacs-mail-search-query)
                                 (get-text-property pos 'romacs-mail-search-query)))))
        (setq found pos))
      (setq pos (next-single-property-change pos 'romacs-mail-search-query nil (point-max))))
    (when found (goto-char found))))

(keymap-popup-define romacs-mail-home-mode-map
  "Mail"
  :parent special-mode-map
  :group "Navigate"
  "RET" ("Open search or tag" romacs-mail-home-open-at-point)
  "TAB" ("Next search or tag" romacs-mail-home-next-item)
  "<backtab>" ("Previous search or tag" romacs-mail-home-previous-item)
  "n" ("Next line" romacs-mail-home-next)
  "p" ("Previous line" romacs-mail-home-previous)
  :group "Search"
  "s" ("New search" romacs-mail-search)
  "j" ("Saved search" romacs-mail-jump)
  "t" ("Search by tag" romacs-mail-search-by-tag)
  :group "Actions"
  "m" ("Compose" romacs-mail-compose)
  "=" ("Refresh" romacs-mail-home-refresh)
  "G" ("Sync" romacs-mail-sync)
  "?" ("Help" romacs-mail-home-help)
  "q" ("Quit" quit-window))
;; Keys that repeat another's command: bound, not listed in the menu.
(keymap-set romacs-mail-home-mode-map "g" #'romacs-mail-home-refresh)
(keymap-set romacs-mail-home-mode-map "U" #'romacs-mail-sync)

(defun romacs-mail-home-help ()
  "Open the floating glass command menu for `romacs-mail-home-mode'."
  (interactive nil romacs-mail-home-mode)
  (keymap-popup romacs-mail-home-mode-map))

(define-derived-mode romacs-mail-home-mode special-mode "Mail"
  "Major mode for the `romacs-mail' home dashboard.
\\{romacs-mail-home-mode-map}"
  :interactive nil
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              romacs-mail-home--counts (make-hash-table :test #'equal)
              truncate-lines t
              hl-line-face 'romacs-list-row
              romacs-mail-context-function (lambda () (list :kind "home" :buffer (buffer-name)))
              revert-buffer-function (lambda (&rest _) (romacs-mail-home-refresh)))
  (hl-line-mode 1)
  (add-hook 'window-buffer-change-functions #'romacs-mail-home--freshen nil t)
  (add-hook 'kill-buffer-hook #'romacs-mail-home--stop-working nil t)
  (add-hook 'change-major-mode-hook #'romacs-mail-home--stop-working nil t))

;;; Across a restart

(defun romacs-mail-home--recipe ()
  "What a restart keeps of the home view: the saved search or tag at point."
  (cons 'home (or (get-text-property (point) 'romacs-mail-search-query)
                  (get-text-property (pos-bol) 'romacs-mail-search-query))))

(defun romacs-mail-home--fill (_home row)
  "Draw the restored home view on ROW and ask for its counts.
A tag's row comes with the tags: point goes there then, if it is still
where it was put."
  (romacs-mail-home--build row)
  (let* ((home (current-buffer)) (at (get-text-property (point) 'romacs-mail-search-query))
         (fill (setq romacs-mail-home--filling (list at))))
    (romacs-mail-home--fetch
     (lambda (err)
       (when (and (null err) (buffer-live-p home) (eq fill (buffer-local-value 'romacs-mail-home--filling home)))
         (with-current-buffer home
           (when-let* (((romacs-desktop-view-recipe)) (row)
                       ((equal at (get-text-property (point) 'romacs-mail-search-query)))
                       (span (romacs-mail-home--find-span 'romacs-mail-search-query row)))
             (goto-char (car span))
             (pcase-dolist (`(,window . (,query . ,_)) (romacs-mail-home--window-spots))
               (when (equal at query) (set-window-point window (point))))
             (romacs-mail-home--highlight))
           (romacs-desktop-view-settle)))))))

(romacs-desktop-view-define 'romacs-mail-home-mode
  :save #'romacs-mail-home--recipe :fill #'romacs-mail-home--fill :refresh #'romacs-mail-home-refresh)

;;;###autoload
(defun romacs-mail ()
  "Open the built-in Romacs mail home dashboard."
  (interactive)
  (let ((buf (get-buffer-create romacs-mail-home-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-mail-home-mode)
        (romacs-mail-home-mode))
      (unless (romacs-desktop-view-refill)
        (romacs-mail-home--build)
        (romacs-mail-home-refresh)))
    (pop-to-buffer-same-window buf)))

(provide 'romacs-mail-home)
;;; romacs-mail-home.el ends here
