;;; romacs-mail-home.el --- Mail home dashboard view -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The `romacs-mail' home buffer, a page (romacs-page.el): a field to search
;; with, the saved searches with their live thread counts, every tag with its
;; own, and each account with how its sync goes.  What comes from the daemon
;; writes the sections it is about, and those alone.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-menu-registry)
(require 'romacs-key-hint)
(require 'romacs-mail)
(require 'romacs-mail-commands)
(require 'romacs-mail-view)
(require 'romacs-desktop-view)
(require 'romacs-page)
(require 'romacs-quantity)

(declare-function romacs-mail-search "romacs-mail-search" (query))
(declare-function romacs-mail-compose "romacs-mail-send" (&optional to subject other-headers continue switch-function yank-action send-actions return-action))

(defconst romacs-mail-home-buffer-name "*romacs-mail*"
  "Name of the `romacs-mail' home buffer.")

(defconst romacs-mail-home--hints
  '(romacs-mail-search romacs-mail-jump romacs-mail-compose
    romacs-mail-home-refresh romacs-mail-sync quit-window romacs-mail-home-help)
  "Commands the home view's header line names, in order: the menu names all
that a narrow window has no room for.")

(defvar-local romacs-mail-home--counts nil
  "Hash table mapping saved-search query strings to integer counts or nil.")

(defvar-local romacs-mail-home--stale nil
  "Non-nil when mail changed since the counts and tags were last asked for.")

(defvar-local romacs-mail-home--filling nil
  "The newest fill of this restored view, whose tags alone settle it, or nil.
It is a list of where the first one left point and each window.")

(defvar-local romacs-mail-home--failure nil
  "Why there was no status when last asked for, until one comes, or nil.")

(defvar-local romacs-mail-home--index nil
  "What this view shows of the index, by `romacs-mail-home--index-of', or
`unsure' when a change of that was cut short.")

(defun romacs-mail-home--live ()
  "The home buffer, or nil: none, or one restored and not yet shown."
  (when-let* ((buffer (get-buffer romacs-mail-home-buffer-name)))
    (with-current-buffer buffer
      (and (derived-mode-p 'romacs-mail-home-mode) (not (romacs-desktop-view-unseen-p)) buffer))))

(defun romacs-mail-home--index-of (status)
  "What STATUS says of the index: how many files are indexed while that goes
on, else `built', or nil when it is unknown."
  (let ((index (and status (gethash "index" status))))
    (cond ((romacs-mail-indexing-p status) (or (gethash "done" (gethash "indexing" index)) 0))
          (index 'built))))

;;; What is on it

(defun romacs-mail-home--format-summary (status)
  "Format the index summary string from daemon STATUS hash table."
  (let* ((index (and (hash-table-p status) (gethash "index" status)))
         (msgs (and (hash-table-p index) (gethash "messages" index)))
         (threads (and (hash-table-p index) (gethash "threads" index)))
         (indexing (and (hash-table-p index) (gethash "indexing" index))))
    (cond
     ((hash-table-p indexing)
      (format "indexing %s/%s files" (romacs-grouped (or (gethash "done" indexing) 0))
              (romacs-grouped (or (gethash "total" indexing) 0))))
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

(defun romacs-mail-home--account-state (account)
  "How the sync of ACCOUNT goes: `running', `failed' or nil."
  (pcase (gethash "state" account) ("syncing" 'running) ("failed" 'failed)))

(defun romacs-mail-home--format-account-state (account)
  "What there is to say of the sync of ACCOUNT, a failure in full."
  (let ((err (gethash "error" account)) (last (gethash "last" account)))
    (pcase (romacs-mail-home--account-state account)
      ('running "syncing")
      ('failed (if (and (stringp err) (not (string-empty-p err))) (concat "failed: " err) "failed"))
      (_ (if (numberp last) (let ((age (romacs-age last (float-time)))) (concat "synced " age (if (equal age "now") "" " ago"))) "idle")))))

(defun romacs-mail-home--search (entry key)
  "Saved search ENTRY with its working jump KEY, if any, and count or dash."
  (let* ((query (plist-get entry :query))
         (count (and (not (romacs-mail-indexing-p (romacs-mail-status))) (gethash query romacs-mail-home--counts))))
    (romacs-page-item entry (plist-get entry :name) :action query :key key
                      :icon (romacs-mail-icon (or (plist-get entry :icon) 'mail) (or (plist-get entry :face) 'romacs-icons-blue))
                      :note (if count (romacs-grouped count) "–") :tone (and count (> count 0) 'strong))))

(defun romacs-mail-home--no-searches ()
  "What is said without saved searches: the key that saves one."
  (require 'romacs-mail-search)
  (substitute-command-keys "No saved searches: \\<romacs-mail-search-mode-map>\\[romacs-mail-search-save] in a search saves it"))

(defun romacs-mail-home--searches ()
  "The saved searches: a count that arrives writes this section anew."
  (let ((keys (make-hash-table :test #'equal)))
    (when-let* ((jump (romacs-key-hint-key #'romacs-mail-jump))
                (prefix (concat (key-description jump) " "))
                (bindings (cdr (romacs-mail--saved-search-keys romacs-mail-saved-searches #'ignore))))
      (pcase-dolist (`(,entry ,key ,_) bindings)
        (puthash entry (concat prefix key) keys)))
    (romacs-page-section 'saved "Saved searches" 'rows
                         (cl-loop for entry in (seq-uniq romacs-mail-saved-searches)
                                  collect (romacs-mail-home--search entry (gethash entry keys)))
                         :empty (unless romacs-mail-saved-searches (romacs-mail-home--no-searches)))))

(defun romacs-mail-home--short-count (n)
  "Return N in at most four columns: `987', `5.9k', `54k'."
  (cond ((< n 1000) (number-to-string n))
        ((< n 10000) (format "%.1fk" (/ n 1000.0)))
        (t (format "%dk" (round n 1000)))))

(defun romacs-mail-home--tag (tag threads waits)
  "The item of TAG, a dot in its colour, and THREADS, unless that WAITS."
  (romacs-page-item (romacs-mail-find-term "tag:" tag) tag
                    :icon (romacs-mail-tag-dot tag)
                    :note (romacs-mail-home--short-count threads) :state (and waits 'pending)
                    :help (and (not waits) (romacs-counted threads "thread"))))

(defun romacs-mail-home--tags ()
  "Every tag that has a thread.  Its count waits while the index is built."
  (let ((index (romacs-mail-home--index-of (romacs-mail-status))))
    (romacs-page-section 'tags "Tags" 'chips
                         (cl-loop for (tag . threads) in romacs-mail--tag-counts
                                  when (and (integerp threads) (> threads 0))
                                  collect (romacs-mail-home--tag tag threads (integerp index)))
                         ;; None is known before the daemon said anything.
                         :empty (if (eq index 'built) "No tags" t))))

(defun romacs-mail-home--account (account)
  "The item of ACCOUNT, which is only to read."
  (let ((name (or (gethash "name" account) "")))
    (romacs-page-item name name :action nil :state (romacs-mail-home--account-state account)
                      :note (romacs-mail-home--format-account-state account))))

(defun romacs-mail-home--accounts (status)
  "The accounts as STATUS has them."
  (romacs-page-section 'accounts "Accounts" 'rows
                       (mapcar #'romacs-mail-home--account (romacs-mail-home--account-entries status))
                       :empty (if status "No accounts: add one with romacs-mail-account" t)))

(defun romacs-mail-home--top (status)
  "The field to search with, and under it what STATUS says of the index, or
why there is none."
  (let ((failure romacs-mail-home--failure))
    (romacs-page-section 'search nil 'field
                         (list (romacs-page-item '(search) "Search mail" :help "Search mail"
                                                 :note (when-let* ((key (romacs-key-hint-key 'romacs-mail-search)))
                                                         (propertize (key-description key) 'face 'help-key-binding)))
                               (romacs-page-item 'summary (or failure (romacs-mail-home--format-summary status)) :action nil
                                                 :state (cond (failure 'failed) ((romacs-mail-indexing-p status) 'running)))))))

(defun romacs-mail-home--draw ()
  "Show the whole page as things are now."
  (let ((status (romacs-mail-status)))
    (romacs-page-show (list (romacs-mail-home--top status) (romacs-mail-home--searches)
                            (romacs-mail-home--tags) (romacs-mail-home--accounts status)))
    (setq romacs-mail-home--index (romacs-mail-home--index-of status))))

;;; What changes on it

(defun romacs-mail-home--on-tags (&rest _)
  "Have the live home buffer show the tags read anew, or in a theme's colours."
  (when-let* ((buf (romacs-mail-home--live)))
    (with-current-buffer buf (romacs-page-replace (romacs-mail-home--tags)))))

(add-hook 'romacs-mail-tags-functions #'romacs-mail-home--on-tags)
;; Once the tags' own faces are derived.
(add-hook 'romacs-chrome-faces-functions #'romacs-mail-home--on-tags t)

(defun romacs-mail-home--heard (was is status)
  "Show on its mark what was heard in STATUS: of the index, where WAS files
were indexed before and IS are now, and of each account that syncs."
  (when (and (integerp was) (integerp is) (/= was is))
    (romacs-page-heard 'search 'summary))
  (dolist (account (romacs-mail-home--account-entries status))
    (when (romacs-mail-home--account-state account) (romacs-page-heard 'accounts (gethash "name" account)))))

(defun romacs-mail-home--update-status ()
  "Show the daemon's status.  Counts wait while the index is built."
  (let* ((status (romacs-mail-status)) (was romacs-mail-home--index) (is (romacs-mail-home--index-of status))
         (turns (or (eq was 'unsure) (not (eq (integerp was) (integerp is))))))
    (when status (setq romacs-mail-home--failure nil))
    (romacs-page-replace (romacs-mail-home--top status))
    (romacs-page-replace (romacs-mail-home--accounts status))
    (when turns
      ;; A quit may leave one of them written: the next status does both then.
      (setq romacs-mail-home--index 'unsure)
      (romacs-page-replace (romacs-mail-home--searches))
      (romacs-page-replace (romacs-mail-home--tags)))
    (setq romacs-mail-home--index is)
    (romacs-mail-home--heard was is status)
    (when (and turns (eq is 'built)) (romacs-mail-home--fetch-counts))))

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
               (romacs-page-replace (romacs-mail-home--searches)))))
         (list "count" query))))))

(defun romacs-mail-home--fetch-status ()
  "Request current daemon status asynchronously."
  (romacs-mail-view-request
   "status" (romacs-agent-rpc-object)
   (lambda (result err)
     (cond (err (setq romacs-mail-home--failure (format "unavailable: %s" (romacs-mail-error-text err)))
                (romacs-page-replace (romacs-mail-home--top nil)))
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

(defun romacs-mail-home--open (action)
  "Open ACTION, a query, or ask for one."
  (if (stringp action) (romacs-mail-search action) (call-interactively #'romacs-mail-search)))

(defun romacs-mail-home-refresh ()
  "Refresh saved-search counts, the tags and daemon sync status.
Where no page is shown, whatever became of it, draw it first; a restored view
that no window shows waits for one."
  (interactive nil romacs-mail-home-mode)
  ;; What tells it that a window does may have been stopped.
  (when (get-buffer-window nil t) (romacs-desktop-view-claim))
  (unless (romacs-desktop-view-refill)
    (unless (romacs-page-shown-p) (romacs-mail-home--draw))
    (romacs-mail-home--fetch)))

(defun romacs-mail-home--fetch (&optional done)
  "Ask for all the home view shows, the tags last.
Then call DONE, if given, with the error or nil."
  (romacs-mail-home--fetch-status)
  (romacs-mail-home--fetch-mail done))

(romacs-mode-menu-define-default romacs-mail-home-mode-map
  "Mail" :description "Mail" :exit-key "C-g"
  :parent special-mode-map
  :group "Navigate"
  "RET" ("Open search or tag" romacs-page-open)
  "TAB" ("Next search or tag" romacs-page-next)
  "<backtab>" ("Previous search or tag" romacs-page-previous)
  "n" ("Next line" romacs-page-down)
  "p" ("Previous line" romacs-page-up)
  :group "Search"
  "s" ("New search" romacs-mail-search)
  "j" ("Saved search" romacs-mail-jump)
  "t" ("Search by tag" romacs-mail-search-by-tag)
  :group "Actions"
  "m" ("Compose" romacs-mail-compose)
  "g" ("Refresh" romacs-mail-home-refresh)
  "G" ("Sync" romacs-mail-sync)
  "?" ("Keys" romacs-mail-home-help)
  "q" ("Close view" quit-window))
(put 'romacs-mail-home-refresh :advertised-binding [?g])
(put 'romacs-mail-sync :advertised-binding [?G])
(keymap-set romacs-mail-home-mode-map "=" #'romacs-mail-home-refresh)
(keymap-set romacs-mail-home-mode-map "U" #'romacs-mail-sync)

(defun romacs-mail-home-help ()
  "Open the floating glass command menu for `romacs-mail-home-mode'."
  (interactive nil romacs-mail-home-mode)
  (romacs-mode-menu))

(define-derived-mode romacs-mail-home-mode special-mode "Mail"
  "Major mode for the `romacs-mail' home dashboard.
\\{romacs-mail-home-mode-map}"
  :interactive nil
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              romacs-mail-home--counts (make-hash-table :test #'equal)
              romacs-page-open-function #'romacs-mail-home--open
              romacs-page-draw-function #'romacs-mail-home--draw
              header-line-format
              '((:eval (romacs-key-hint-escape-percent
                        (or (romacs-ui-field-keys 'romacs-ui-muted)
                            (let* ((room (1- (window-width)))
                                   (hints (romacs-view-keys-hints romacs-mail-home--hints room)))
                              (if (<= (string-width hints) room) (concat " " hints) ""))))))
              romacs-mail-context-function (lambda () (list :kind "home" :buffer (buffer-name)))
              revert-buffer-function (lambda (&rest _) (romacs-mail-home-refresh)))
  (romacs-set-page-default romacs-mail-find-measure)
  (romacs-page-mode)
  (add-hook 'window-buffer-change-functions #'romacs-mail-home--freshen nil t))

;;; Across a restart

(defun romacs-mail-home--recipe ()
  "What a restart keeps of the home view: the name of the item selected."
  (cons 'home (romacs-page-selected-name)))

(defun romacs-mail-home--name (how)
  "The name of the item HOW, a recipe's, is of: older ones have its query."
  (if (not (stringp how)) how
    (if-let* ((entry (seq-find (lambda (entry) (equal how (plist-get entry :query))) romacs-mail-saved-searches))) (list 'saved entry)
      (list 'tags how))))

(defun romacs-mail-home--fill (_home how)
  "Draw the restored home view on the item HOW says and ask for its counts.
A tag may come with the tags alone: point goes there then, and each window,
if it is still where it was put."
  (let* ((home (current-buffer)) (name (romacs-mail-home--name how))
         ;; The fill before settles nothing from here on, though this is stopped.
         (before (prog1 romacs-mail-home--filling (setq romacs-mail-home--filling nil)))
         (put (progn (romacs-mail-home--draw) (or before (romacs-page-places))))
         ;; Where it is there already, no place is one to wait at.
         (fill (if (and name (apply #'romacs-page-goto-from put name)) (list '(nil)) (copy-sequence put))))
    (setq romacs-mail-home--filling fill)
    (romacs-mail-home--fetch
     (lambda (err)
       (when (and (null err) (buffer-live-p home) (eq fill (buffer-local-value 'romacs-mail-home--filling home)))
         (with-current-buffer home
           (setq romacs-mail-home--filling nil)
           (when (romacs-desktop-view-recipe)
             (when name (apply #'romacs-page-goto-from fill name))
             (romacs-desktop-view-settle))))))))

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
        (romacs-mail-home--draw)
        (romacs-mail-home-refresh)))
    (pop-to-buffer-same-window buf)))

(provide 'romacs-mail-home)
;;; romacs-mail-home.el ends here
