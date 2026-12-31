;;; romacs-agent-mail-ops.el --- Async mail operations for agent MCP tools -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Non-blocking `romacs-mcp-defer' RPC bridge and tool handlers for
;; `romacs-agent-mail': status, search, read, attachment, contacts, tag,
;; draft, send, and sync.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-mcp)
(require 'romacs-display)
(require 'romacs-agent-mail-core)
(require 'romacs-agent-mail-query)
(require 'romacs-agent-mail-compose)

(declare-function romacs-agent-rpc-object "romacs-agent-rpc" (&rest pairs))
(declare-function romacs-mail-request "romacs-mail" (method params &optional callback admit))
(declare-function romacs-mail-index-db "romacs-mail" ())
(declare-function romacs-mail-tag-message "romacs-mail-tag" (name add remove))
(declare-function romacs-mail-term "romacs-mail" (field name))
(declare-function romacs-mail-with-attachments "romacs-mail-commands" (msg ready &optional on-error))
(declare-function romacs-mail-search "romacs-mail-search" (query))
(declare-function romacs-mail-send-keep-unsaved "romacs-mail-send" (spool why))
(declare-function romacs-mail-send-unconfirmed-text "romacs-mail-send" (reason))
(declare-function romacs-mail-send-unconfirmed "romacs-mail-send" (err))
(declare-function romacs-mail-send-draft-went "romacs-mail-send" (draft))
(declare-function romacs-mail-send-draft-unconfirmed "romacs-mail-send" (draft unconfirmed))
(declare-function romacs-mail-account-maildir "romacs-mail-bridge" (name maildir &optional root))
(declare-function romacs-mail-account-get "romacs-mail-bridge" (plist key &optional fallback))
(declare-function romacs-mail-connection "romacs-mail-bridge" ())
(declare-function romacs-mail-folders-current-p "romacs-mail-bridge" ())
(declare-function romacs-mail-known-folders "romacs-mail-bridge" ())
(declare-function romacs-mail-tags-refresh "romacs-mail-find" (&optional done))
(declare-function romacs-mail-tags-and-folders "romacs-mail-bridge" ())
(declare-function romacs-mail-view-context "romacs-mail-bridge" (buffer))

(defvar romacs-mail-accounts)
(defvar romacs-mail-root)
(defvar romacs-mail-saved-searches)

(defconst romacs-agent-mail--rpc-timeout 30
  "Default timeout in seconds for a `romacs-mail' daemon RPC.")

(defconst romacs-agent-mail--long-timeout 90
  "Timeout in seconds for network RPCs (`send' and `sync' dry-run).")

(defvar romacs-agent-mail--free-slots nil
  "(CONNECTION . NUMBERS) of the search slots nobody reads, or nil.
A daemon numbers its own: another one's CONNECTION has none of them.")

(defun romacs-agent-mail--acquire-slot (connection)
  "Take the number of a search slot free on CONNECTION, or nil."
  (when (and connection (eq connection (car romacs-agent-mail--free-slots)))
    (pop (cdr romacs-agent-mail--free-slots))))

(defun romacs-agent-mail--release-slot (connection slot)
  "Let SLOT, a number of CONNECTION's or nil, be used again while that lasts."
  (when (and slot connection (eq connection (romacs-mail-connection)))
    (unless (eq connection (car romacs-agent-mail--free-slots))
      (setq romacs-agent-mail--free-slots (list connection)))
    (cl-pushnew slot (cdr romacs-agent-mail--free-slots))))

(defun romacs-agent-mail--utc-offset ()
  "Return local UTC offset in seconds east of UTC."
  (or (car (current-time-zone)) 0))

;;;; Deferred async RPC bridge

(defun romacs-agent-mail--err-text (err)
  "Format daemon JSON-RPC error hash table ERR into a concise string."
  (let* ((msg (and (hash-table-p err) (gethash "message" err)))
         (data (and (hash-table-p err) (gethash "data" err)))
         (kind (and (hash-table-p data) (gethash "kind" data))))
    (cond ((and (stringp kind) (stringp msg)) (format "%s (%s)" msg kind))
          ((stringp msg) msg)
          (t "Mail daemon request failed"))))

(defun romacs-agent-mail--defer (timeout start &optional cleanup late)
  "Run async START with `(RESOLVE REJECT)', deferring up to TIMEOUT seconds.
CLEANUP runs with no arguments when the deferred request retires.  LATE,
called at the timeout with what is said then, returns what to say instead.
With LATE, START gets a third function, which returns non-nil while the
request still waits: not answered, timed out, cancelled or its client gone."
  (let ((state nil)
        (wanted-p (romacs-mcp-call-wanted-function))
        (deadline (+ (float-time) timeout)))
    (cl-labels ((resolve (value)
                  (unless state
                    (setq state (list 'ok value))
                    (romacs-mcp-deferred-wake)))
                (reject (msg)
                  (unless state
                    (setq state (list 'err msg))
                    (romacs-mcp-deferred-wake)))
                (waiting-p () (and (null state) (< (float-time) deadline) (funcall wanted-p))))
      (apply start #'resolve #'reject (and late (list #'waiting-p)))
      (pcase state
        (`(ok ,val) val)
        (`(err ,msg) (user-error "%s" msg))
        (_ (romacs-mcp-defer
            (lambda ()
              (pcase state
                (`(ok ,val) (list val))
                (`(err ,msg) (user-error "%s" msg))
                (_ (when (>= (float-time) deadline)
                     (setq state 'late)
                     (user-error "%s" (funcall (or late #'identity)
                                               (format "Mail daemon did not answer within %ds" timeout)))))))
            deadline
            (lambda ()
              (unless state (setq state 'cancelled))
              (when cleanup (funcall cleanup)))))))))

(defun romacs-agent-mail--rpc (method params on-ok on-err &optional admit)
  "Send METHOD with PARAMS, calling ON-OK or ON-ERR.
ADMIT is checked by `romacs-mail-request' just before dispatch."
  (require 'romacs-mail)
  (romacs-mail-request
   method (or params (romacs-agent-rpc-object))
   (lambda (result err)
     (if err
         (funcall on-err (romacs-agent-mail--err-text err))
       (condition-case failure
           (funcall on-ok result)
         ((error quit) (funcall on-err (error-message-string failure))))))
   admit))

(defun romacs-agent-mail--search-rpc (on-ok on-err &rest params)
  "Ask the daemon to `search' with PARAMS, its rows in a slot no other needs.
ON-OK reads them, then the slot is free again.  ON-ERR is as in
`romacs-agent-mail--rpc'."
  (require 'romacs-mail-bridge)
  (let* ((asked (romacs-mail-connection))
         (slot (romacs-agent-mail--acquire-slot asked)))
    (romacs-agent-mail--rpc
     "search" (apply #'romacs-agent-rpc-object (append params (and slot (list "replace" slot))))
     (lambda (res)
       ;; The one that answers, which can be gone once ON-OK has read it.
       (let ((answered (romacs-mail-connection)) (used (gethash "search" res)))
         (unwind-protect (funcall on-ok res)
           (romacs-agent-mail--release-slot answered (if (integerp used) used slot)))))
     (lambda (err) (romacs-agent-mail--release-slot asked slot) (funcall on-err err)))))

;;;; Live view inspection

(defun romacs-agent-mail--plist-json (plist)
  "Convert keyword PLIST to a JSON hash table, mapping nil to `:null'."
  (let ((obj (romacs-mcp--object)))
    (cl-loop for (k v) on plist by #'cddr
             when (keywordp k)
             do (puthash (substring (symbol-name k) 1) (if (null v) :null v) obj))
    obj))

(defun romacs-agent-mail--live-context ()
  "Return visible Romacs mail view state for `romacs_context', or nil.
Never loads `romacs-mail' when it is not already loaded."
  (when (featurep 'romacs-mail)
    (require 'romacs-mail-bridge)
    (let* ((bufs (delete-dups
                  (cl-loop for win in (cons (frame-selected-window)
                                            (cl-mapcan (lambda (f) (window-list f 'no-minibuffer))
                                                       (cons (selected-frame) (visible-frame-list))))
                           collect (window-buffer win))))
           (views (cl-loop for buf in bufs
                           for ctx = (romacs-mail-view-context buf)
                           when ctx collect
                           (romacs-agent-mail--linked (romacs-agent-mail--plist-json ctx)))))
      (when views
        (romacs-mcp--object "active" (car views) "views" (vconcat views))))))

;;;; mail_status

(defun romacs-agent-mail--merge-accounts (status-res)
  "Combine `romacs-mail-accounts' metadata with daemon STATUS-RES account states."
  (require 'romacs-mail-bridge)
  (let ((by-name (make-hash-table :test #'equal))
        (from-daemon (and (hash-table-p status-res) (gethash "accounts" status-res))))
    (when (vectorp from-daemon)
      (seq-doseq (a from-daemon) (puthash (gethash "name" a) a by-name)))
    (vconcat
     (mapcar (lambda (entry)
               (let* ((name (car entry))
                      (plist (cdr entry))
                      (st (gethash name by-name))
                      (last (and (hash-table-p st) (gethash "last" st))))
                 (romacs-mcp--object
                  "name" name "address" (or (plist-get plist :address) "")
                  "display" (or (plist-get plist :name) "")
                  "maildir" (romacs-mail-account-maildir name (plist-get plist :maildir) romacs-mail-root)
                  "can_send" (if (romacs-mail-account-get plist :smtp) t :false)
                  "can_sync" (if (romacs-mail-account-get plist :imap) t :false)
                  "state" (or (and (hash-table-p st) (gethash "state" st)) "idle")
                  "error" (or (and (hash-table-p st) (gethash "error" st)) :null)
                  "last" (or last :null)
                  "last_iso" (romacs-agent-mail--iso-date last))))
             romacs-mail-accounts))))

(defun romacs-agent-mail--saved-searches ()
  "Return configured `romacs-mail-saved-searches' as a JSON vector."
  (vconcat
   (mapcar (lambda (entry)
             (romacs-mcp--object
              "name" (or (plist-get entry :name) "")
              "query" (or (plist-get entry :query) "")
              "key" (or (plist-get entry :key) :null)))
           romacs-mail-saved-searches)))

(defun romacs-agent-mail--read-tags (on-ok on-err)
  "Have the session read its tags and folders anew, then call ON-OK, or ON-ERR."
  (romacs-mail-tags-refresh
   (lambda (err)
     (if err (funcall on-err (romacs-agent-mail--err-text err))
       (condition-case failure (funcall on-ok)
         ((error quit) (funcall on-err (error-message-string failure))))))))

(defun romacs-agent-mail--status (_arguments)
  "Return accounts, index stats, tags, folders, saved searches, and active view."
  (require 'romacs-mail-bridge)
  (require 'romacs-mail-find)
  (romacs-agent-mail--defer
   romacs-agent-mail--rpc-timeout
   (lambda (resolve reject)
     (let ((status-res :pending) (tags-read nil))
       (cl-flet ((finish ()
                   (when (and tags-read (not (eq status-res :pending)))
                     (pcase-let ((view (romacs-agent-mail--live-context)) (`(,tags ,folders) (romacs-mail-tags-and-folders)))
                       (funcall resolve
                                (romacs-mcp--object
                                 "accounts" (romacs-agent-mail--merge-accounts status-res)
                                 "index" (or (and (hash-table-p status-res) (gethash "index" status-res)) :null)
                                 "tags" (vconcat (cl-loop for (tag . threads) in tags
                                                          collect (romacs-mcp--object "tag" tag "threads" threads)))
                                 "folders" (vconcat folders)
                                 "saved_searches" (romacs-agent-mail--saved-searches)
                                 "view" (or (and view (gethash "active" view)) :null)))))))
         (romacs-agent-mail--rpc "status" nil (lambda (r) (setq status-res r) (finish)) reject)
         (romacs-agent-mail--read-tags (lambda () (setq tags-read t) (finish)) reject))))))

;;;; mail_search

(defconst romacs-agent-mail--folder-readings 3
  "The readings of the folders one call asks for while mail keeps changing.")

(defun romacs-agent-mail--with-folders (need-p fn on-err waiting-p)
  "Call FN with the folders of now, when NEED-P, or else with nil.
They are read when not known, and again when mail changed meanwhile, but
only while WAITING-P holds.  ON-ERR gets what went wrong."
  (if (not need-p)
      (funcall fn nil)
    (require 'romacs-mail-bridge)
    (require 'romacs-mail-find)
    (let ((left romacs-agent-mail--folder-readings))
      (cl-labels ((ask () (cl-decf left) (romacs-mail-tags-refresh #'answered))
                  (answered (err)
                    (when (funcall waiting-p)
                      (condition-case failure
                          (cond ((romacs-mail-folders-current-p) (funcall fn (romacs-mail-known-folders)))
                                (err (funcall on-err (romacs-agent-mail--err-text err)))
                                ((> left 0) (ask))
                                (t (user-error "Mail changed each time its folders were read: nothing was done, try again")))
                        ((error quit) (funcall on-err (error-message-string failure)))))))
        (if (romacs-mail-folders-current-p)
            (funcall fn (romacs-mail-known-folders))
          (ask))))))

(defun romacs-agent-mail--show-beside (open waiting-p)
  "Show the buffer that OPEN returns beside the user while WAITING-P holds.
The hooks that run as it opens can outlast the call: made for one that is
over, the buffer goes."
  (let* ((before (buffer-list)) (buf (save-window-excursion (funcall open))))
    (when (buffer-live-p buf)
      (cond ((funcall waiting-p) (romacs-display-buffer-beside buf))
            ((not (memq buf before)) (kill-buffer buf))))))

(defun romacs-agent-mail--finish-search (query rows total offset limit terms want-hits show-p resolve)
  "Show the threads of QUERY while SHOW-P holds, and RESOLVE with ROWS.
Their `hits' are fetched when WANT-HITS."
  (when (funcall show-p)
    (require 'romacs-mail-search)
    (romacs-agent-mail--show-beside (lambda () (romacs-mail-search query)) show-p))
  (let ((next-off (romacs-agent-mail-core-next-offset offset (length rows) total)))
    (cl-flet ((answer (hit-map)
                (funcall resolve
                         (romacs-mcp--object
                          "query" query "total" total "offset" offset
                          "limit" limit "next_offset" next-off
                          "threads" (vconcat
                                     (mapcar (lambda (raw)
                                               (romacs-agent-mail--format-thread
                                                raw (and hit-map (gethash (nth 0 raw) hit-map))))
                                             rows))))))
      (if (and want-hits rows (vectorp terms) (> (length terms) 0))
          (romacs-agent-mail--rpc
           "hits" (romacs-agent-rpc-object "query" query
                                           "threads" (vconcat (mapcar #'car rows))
                                           "utc_offset" (romacs-agent-mail--utc-offset))
           (lambda (res)
             (let ((map (make-hash-table :test #'eql)))
               (when (and (hash-table-p res) (vectorp (gethash "hits" res)))
                 (seq-doseq (h (gethash "hits" res))
                   (puthash (gethash "thread" h) h map)))
               (answer map)))
           (lambda (_err) (answer nil)))
        (answer nil)))))

(defun romacs-agent-mail--run-search (query opts resolve reject waiting-p)
  "Execute daemon search or count for QUERY with OPTS plist.
A view opens only while WAITING-P holds."
  (let ((limit (plist-get opts :limit))
        (offset (plist-get opts :offset))
        (has-attach (plist-get opts :has-attach))
        (count-only (plist-get opts :count-only)))
    (if (and count-only (null has-attach))
        (romacs-agent-mail--rpc
         "count" (romacs-agent-rpc-object "query" query "utc_offset" (romacs-agent-mail--utc-offset))
         (lambda (res)
           (funcall resolve (romacs-mcp--object "query" query "total" (or (gethash "count" res) 0))))
         reject)
      (apply
       #'romacs-agent-mail--search-rpc
       (lambda (res)
         (pcase-let ((`(,rows . ,total)
                      (romacs-agent-mail--read-search-page
                       (romacs-mail-index-db) res offset (if count-only 0 limit) has-attach)))
           (if count-only
               (funcall resolve (romacs-mcp--object "query" query "total" total))
             (romacs-agent-mail--finish-search
              query rows total offset limit (gethash "terms" res)
              (plist-get opts :want-hits) (if (plist-get opts :show) waiting-p #'ignore) resolve))))
       reject "query" query "utc_offset" (romacs-agent-mail--utc-offset)
       (and (null has-attach) (not count-only) (list "limit" (+ offset limit)))))))

(defun romacs-agent-mail--search (arguments)
  "Search, filter, or count mail threads according to ARGUMENTS."
  (require 'romacs-mail)
  (let ((opts (list :limit (max 1 (min 100 (or (romacs-mcp-arg arguments "limit") 20)))
                    :offset (max 0 (or (romacs-mcp-arg arguments "offset") 0))
                    :has-attach (romacs-agent-mail--bool-arg arguments "has_attachment")
                    :count-only (eq (romacs-agent-mail--bool-arg arguments "count_only") t)
                    :want-hits (not (eq (romacs-agent-mail--bool-arg arguments "hits") :false))
                    :show (eq (romacs-agent-mail--bool-arg arguments "show") t)))
        (need-folders (not (null (romacs-mcp-arg arguments "account")))))
    (romacs-agent-mail--defer
     romacs-agent-mail--rpc-timeout
     (lambda (resolve reject waiting-p)
       (romacs-agent-mail--with-folders
        need-folders
        (lambda (folders)
          (romacs-agent-mail--run-search
           (romacs-agent-mail--build-query arguments folders) opts resolve reject waiting-p))
        reject waiting-p))
     nil #'identity)))

;;;; mail_contacts

(defun romacs-agent-mail--contacts (arguments)
  "Search known contacts in the mail index by name or address."
  (require 'romacs-mail)
  (let ((query (or (romacs-mcp-arg arguments "query") ""))
        (limit (max 1 (min 50 (or (romacs-mcp-arg arguments "limit") 20)))))
    (romacs-agent-mail--defer
     romacs-agent-mail--rpc-timeout
     (lambda (resolve reject)
       (romacs-agent-mail--rpc
        "addresses" (romacs-agent-rpc-object "text" query "limit" limit)
        (lambda (res)
          (funcall resolve
                   (romacs-mcp--object
                    "query" query
                    "contacts" (or (and (hash-table-p res) (gethash "addresses" res)) []))))
        reject)))))

;;;; mail_tag

(defconst romacs-agent-mail--filter-fields
  '("query" "from" "to" "subject" "text" "tags" "exclude_tags" "folder" "account" "date" "unread" "flagged")
  "The arguments that choose mail by what it is.")

(defun romacs-agent-mail--tag-target (arguments folders)
  "Return (QUERY DEFAULT-SHOWN BY-NAME) for `mail_tag' ARGUMENTS and FOLDERS.
BY-NAME when QUERY names each message, so that it can reach no other."
  (let ((threads (delete-dups (append (romacs-agent-mail--names arguments "thread")
                                      (romacs-agent-mail--names arguments "threads"))))
        (messages (delete-dups (append (ensure-list (romacs-agent-mail--one-name arguments "message" "message_id"))
                                       (romacs-agent-mail--names arguments "messages"))))
        (has-filter (cl-some (lambda (k) (romacs-mcp-arg arguments k)) romacs-agent-mail--filter-fields)))
    (when (cdr (delq nil (list threads messages has-filter)))
      (user-error "Give threads, messages or a query with filters, not more than one of them: nothing was changed"))
    (cond
     (threads (list (mapconcat (lambda (name) (romacs-mail-term 'thread name)) threads " or ") nil nil))
     (messages (list (mapconcat (lambda (name) (romacs-mail-term 'id name)) messages " or ") nil t))
     (has-filter (list (romacs-agent-mail--change-query arguments folders) t nil))
     (t (user-error "Specify target: thread, threads, message, messages, query, or filter fields")))))

(defun romacs-agent-mail--tag-dry-run (query shown add remove resolve reject)
  "Preview threads matching QUERY for `mail_tag' dry-run without mutating tags."
  (romacs-agent-mail--search-rpc
   (lambda (res)
     (pcase-let ((`(,rows . ,total)
                  (romacs-agent-mail--read-search-page (romacs-mail-index-db) res 0 10 nil)))
       (funcall resolve
                (romacs-mcp--object
                 "dry_run" t "query" query "shown" (if shown t :false)
                 "add" (vconcat add) "remove" (vconcat remove)
                 "matching_threads" total
                 "matching_messages" (string-to-number (car (split-string (or (gethash "seen" res) "") "\\.")))
                 "note" (if (> total (length rows))
                            (format "Only the newest %d of %d matching threads are shown here: a change with this seen is of all %d"
                                    (length rows) total total)
                          :null)
                 "seen" (gethash "seen" res)
                 "preview" (vconcat (mapcar #'romacs-agent-mail--format-thread rows))))))
   reject
   ;; What `tag' would change, hidden mail too unless SHOWN.
   "change" (if shown query (format "(%s) and %s" query romacs-agent-mail--any-excluded))
   "utc_offset" (romacs-agent-mail--utc-offset)))

(defun romacs-agent-mail--tag (arguments)
  "Apply tag actions or add/remove lists to matching mail, with optional dry-run."
  (require 'romacs-mail)
  (romacs-agent-mail--refuse-blank arguments (append '("seen") romacs-agent-mail--name-fields romacs-agent-mail--filter-fields))
  (pcase-let* ((`(,add . ,remove) (romacs-agent-mail--action-tags arguments))
               (dry-run (eq (romacs-agent-mail--bool-arg arguments "dry_run") t))
               (shown-arg (romacs-agent-mail--bool-arg arguments "shown"))
               (seen (romacs-agent-mail--seen-arg arguments))
               (need-folders (not (null (romacs-mcp-arg arguments "account")))))
    (romacs-agent-mail--defer
     romacs-agent-mail--rpc-timeout
     (lambda (resolve reject waiting-p)
       (romacs-agent-mail--with-folders
        need-folders
        (lambda (folders)
          (pcase-let* ((`(,query ,default-shown ,by-name) (romacs-agent-mail--tag-target arguments folders))
                       (shown (if shown-arg (eq shown-arg t) default-shown)))
            (unless (or dry-run seen by-name)
              (user-error "Search or dry-run first and pass its seen, so that only the mail you saw changes: nothing was changed"))
            (if dry-run
                (romacs-agent-mail--tag-dry-run query shown add remove resolve reject)
              (romacs-agent-mail--rpc
               "tag" (romacs-agent-rpc-object
                      "change" query "shown" (if shown t :false) "seen" (or seen :null)
                      "utc_offset" (romacs-agent-mail--utc-offset)
                      "add" (vconcat add) "remove" (vconcat remove))
               (lambda (res)
                 (funcall resolve
                          (romacs-mcp--object
                           "messages_changed" (or (and (hash-table-p res) (gethash "messages" res)) 0)
                           "query" query "shown" (if shown t :false)
                           "add" (vconcat add) "remove" (vconcat remove))))
               reject waiting-p))))
        reject waiting-p))
     nil #'identity)))

;;;; mail_draft, mail_send, mail_sync

(defun romacs-agent-mail--fetch-target-message (arguments on-msg on-err &optional admit with-attachments)
  "Fetch the target message for reply/forward in ARGUMENTS and pass it to ON-MSG.
When WITH-ATTACHMENTS is non-nil, bind `romacs-agent-mail--forward-paths'
to the extracted attachment paths while calling ON-MSG.
ADMIT is checked before the fetch goes out."
  (let ((target (or (romacs-agent-mail--target arguments)
                    (user-error "Specify message or thread to reply to or forward"))))
    (romacs-agent-mail--rpc
     "show" (apply #'romacs-agent-rpc-object target)
     (lambda (res)
       (let* ((msgs (and (hash-table-p res) (gethash "messages" res)))
              (msg (and (vectorp msgs) (> (length msgs) 0) (aref msgs (1- (length msgs))))))
         (cond ((not msg) (funcall on-err "Target thread has no messages"))
               (with-attachments
                (require 'romacs-mail-commands)
                (romacs-mail-with-attachments
                 msg (lambda (m paths)
                       (condition-case failure
                           (let ((romacs-agent-mail--forward-paths paths)) (funcall on-msg m))
                         ((error quit) (funcall on-err (error-message-string failure)))))
                 on-err))
               (t (funcall on-msg msg)))))
     on-err admit)))

(defun romacs-agent-mail--draft (arguments)
  "Create, list, get, update, or discard a Romacs mail draft buffer."
  (require 'romacs-mail)
  (let ((action (or (romacs-mcp-arg arguments "action") "create"))
        (draft-name (romacs-agent-mail--nonempty-arg arguments "draft"))
        (mode (or (romacs-mcp-arg arguments "mode") "compose"))
        (show (not (eq (romacs-agent-mail--bool-arg arguments "show") :false))))
    (pcase action
      ("list" (romacs-mcp--object "drafts" (romacs-agent-mail--list-drafts)))
      ("get"
       (unless draft-name (user-error "action \"get\" requires draft buffer name"))
       (romacs-agent-mail--compose-summary (romacs-agent-mail--find-draft-buffer draft-name)))
      ("update"
       (unless draft-name (user-error "action \"update\" requires draft buffer name"))
       (let* ((buf (romacs-agent-mail--find-draft-buffer draft-name))
              (summary (romacs-agent-mail--update-draft buf arguments)))
         (when (eq (romacs-agent-mail--bool-arg arguments "show") t)
           (romacs-display-buffer-beside buf))
         summary))
      ("discard"
       (unless draft-name (user-error "action \"discard\" requires draft buffer name"))
       (romacs-agent-mail--discard-draft draft-name))
      ("create"
       (romacs-agent-mail--defer
        romacs-agent-mail--rpc-timeout
        (lambda (resolve reject waiting-p)
          (cl-flet ((finish (orig-msg)
                      (when (funcall waiting-p)
                        (let* ((buf (romacs-agent-mail--build-compose mode arguments orig-msg))
                               (summary (romacs-agent-mail--compose-summary buf)))
                          ;; Its hooks can outlast the call.
                          (if (not (funcall waiting-p)) (romacs-agent-mail--kill-draft buf)
                            (when show (romacs-display-buffer-beside buf))
                            (puthash "shown" (if show t :false) summary)
                            (funcall resolve summary))))))
            (if (equal mode "compose")
                (finish nil)
              (romacs-agent-mail--fetch-target-message arguments #'finish reject waiting-p (equal mode "forward")))))
        nil #'identity))
      (_ (user-error "Unknown mail_draft action %S; expected create, list, get, update, or discard" action)))))

(defun romacs-agent-mail--sent (result encoded buf resolve)
  "Answer RESOLVE that the server took ENCODED, as the daemon's RESULT says.
Then tag the message replied to and kill the compose buffer BUF, or have it
show no failure if it was edited since: none of it can make the mail unsent,
so what fails there is only told."
  (let* ((summary (plist-get encoded :summary))
         (replied-id (plist-get encoded :replied-id))
         (copy-error (gethash "sent_copy_error" result)))
    (remhash "draft" summary)
    (puthash "status" "sent" summary)
    (puthash "message_id" (or (gethash "message_id" result) "") summary)
    (when copy-error
      (puthash "sent_copy_error" copy-error summary)
      (when-let* ((file (romacs-mail-send-keep-unsaved
                         (plist-get encoded :spool) (concat "Sent, but no copy saved: " copy-error))))
        (puthash "message_file" file summary)))
    (funcall resolve summary)
    (dolist (step (list (lambda ()
                          (when (and (stringp replied-id) (not (string-empty-p replied-id)))
                            (romacs-mail-tag-message replied-id '("replied") nil)))
                        (lambda () (romacs-mail-send-draft-went buf))
                        (lambda () (romacs-agent-mail--kill-draft buf (plist-get encoded :tick)))))
      (condition-case failure
          (funcall step)
        ((error quit) (message "Mail sent, but then: %s" (error-message-string failure)))))))

(defun romacs-agent-mail--send-failed (err encoded release draft-buf owned-buf reject)
  "Answer REJECT that ENCODED was not sent, or may have been, as ERR says.
The transient compose buffer OWNED-BUF goes.  Unless the server may have
the message, so does the spool file, and RELEASE is called to let the
caller's DRAFT-BUF be sent again; else that file is kept, and named, and
DRAFT-BUF says so to a user who sends it again."
  (let* ((spool (plist-get encoded :spool))
         (unconfirmed (romacs-mail-send-unconfirmed err))
         (file (and unconfirmed (romacs-mail-send-keep-unsaved spool unconfirmed))))
    ;; First: what follows can quit.
    (if unconfirmed (romacs-mail-send-draft-unconfirmed draft-buf unconfirmed) (funcall release))
    (funcall reject (cond (file (format "%s (the message is in %s)" unconfirmed file))
                          (unconfirmed)
                          (t (romacs-agent-mail--err-text err))))
    (unless unconfirmed (ignore-errors (delete-file spool)))
    (romacs-agent-mail--kill-draft owned-buf)))

(defun romacs-agent-mail--send-encoded (encoded draft-buf owned-buf dry-run resolve reject
                                                 &optional admit release)
  "Send ENCODED plist via daemon (or return dry-run) and clean up buffers.
DRAFT-BUF is a caller-owned draft; OWNED-BUF is a transient compose buffer.
ADMIT is asked as the send is written, as in `romacs-mail-request'.
RELEASE is called when DRAFT-BUF may be sent again."
  (let ((spool (plist-get encoded :spool))
        (from (plist-get encoded :from))
        (summary (plist-get encoded :summary)))
    (if dry-run
        (progn
          (ignore-errors (delete-file spool))
          (when (buffer-live-p owned-buf)
            (romacs-agent-mail--kill-draft owned-buf)
            (remhash "draft" summary))
          (puthash "status" "dry_run" summary)
          (puthash "size_bytes" (plist-get encoded :size) summary)
          (puthash "recipient_policy" (plist-get encoded :policy) summary)
          (funcall resolve summary))
      ;; Not `romacs-agent-mail--rpc': a failure once it is sent is no rejection.
      (romacs-mail-request
       "send" (romacs-agent-rpc-object "path" spool "from" from)
       (lambda (result err)
         (if err
             (romacs-agent-mail--send-failed err encoded (or release #'ignore) draft-buf owned-buf reject)
           (romacs-agent-mail--sent result encoded (or owned-buf draft-buf) resolve)))
       admit))))

(defun romacs-agent-mail--draft-to-send (arguments)
  "The name of the draft that ARGUMENTS have sent, or nil when they compose.
A draft says itself what goes to whom: one given blank, or with anything
that composes, is refused."
  (romacs-agent-mail--refuse-blank arguments '("draft"))
  (when-let* ((draft (romacs-agent-mail--nonempty-arg arguments "draft")))
    (let ((more (cl-loop for key being the hash-keys of arguments
                         when (and (romacs-mcp-arg arguments key) (not (member key '("draft" "dry_run" "instance"))))
                         collect key)))
      (when more
        (user-error "The draft %S is sent as it is, not with %s: update it with mail_draft, or leave draft out; nothing was sent"
                    draft (string-join more ", "))))
    draft))

(defun romacs-agent-mail--send (arguments)
  "Send a draft buffer or compose/reply/forward and send through `romacs-mail'."
  (require 'romacs-mail-send)
  (let* ((draft-name (romacs-agent-mail--draft-to-send arguments))
         (mode (or (romacs-mcp-arg arguments "mode") "compose"))
         (dry-run (eq (romacs-agent-mail--bool-arg arguments "dry_run") t))
         (dispatched nil) (claimed nil)
         ;; Once: a later send of the draft has a claim of its own.
         (release (lambda ()
                    (when claimed (romacs-agent-mail--release-draft (prog1 claimed (setq claimed nil)))))))
    (romacs-agent-mail--defer
     romacs-agent-mail--long-timeout
     (lambda (resolve reject waiting-p)
       (cl-labels ((send (draft owned)
                     (let ((buf (or draft owned)))
                       ;; Before signing, which can wait and let another send in.
                       (unless dry-run
                         (romacs-agent-mail--claim-draft buf)
                         (setq claimed draft))
                       (condition-case err
                           (romacs-agent-mail--send-encoded
                            (romacs-agent-mail--encode-to-spool buf) draft owned dry-run resolve reject
                            ;; Signing and a starting daemon can outlast the request.
                            (lambda () (setq dispatched (funcall waiting-p)))
                            release)
                         ((error quit)
                          (unless dispatched (funcall release))
                          (signal (car err) (cdr err))))))
                   (finish (orig-msg)
                     ;; Spares a retired request the composing and signing.
                     (when (funcall waiting-p)
                       (let ((buf (romacs-agent-mail--build-compose mode arguments orig-msg)))
                         (condition-case err
                             (send nil buf)
                           ((error quit)
                            (romacs-agent-mail--kill-draft buf)
                            (funcall reject (error-message-string err))))))))
         (cond (draft-name (send (romacs-agent-mail--find-draft-buffer draft-name) nil))
               ((equal mode "compose") (finish nil))
               (t (romacs-agent-mail--fetch-target-message arguments #'finish reject nil (equal mode "forward"))))))
     ;; The daemon can take minutes to start, and to say that nothing went.
     (lambda () (unless dispatched (funcall release)))
     ;; Once dispatched the answer still comes, and tidies up.
     (lambda (why)
       (if dispatched (romacs-mail-send-unconfirmed-text why)
         (format "The mail was not sent: %s" why))))))

(defun romacs-agent-mail--syncable-accounts ()
  "Return names of the accounts in `romacs-mail-accounts' that can sync."
  (require 'romacs-mail-bridge)
  (cl-loop for entry in romacs-mail-accounts
           when (romacs-mail-account-get (cdr entry) :imap)
           collect (car entry)))

(defun romacs-agent-mail--sync (arguments)
  "Trigger background IMAP sync or inspect a dry-run sync plan."
  (require 'romacs-mail)
  (romacs-agent-mail--refuse-blank arguments '("account"))
  (let* ((account (romacs-agent-mail--nonempty-arg arguments "account"))
         (dry-run (eq (romacs-agent-mail--bool-arg arguments "dry_run") t))
         (syncable (romacs-agent-mail--syncable-accounts))
         (params (apply #'romacs-agent-rpc-object
                        (append (and account (list "account" account))
                                (and dry-run (list "dry_run" t))))))
    (if (and (null account) (not dry-run) (null syncable))
        (romacs-mcp--object "status" "noop" "account" "all"
                            "syncable_accounts" []
                            "message" "No configured accounts have IMAP sync enabled")
      (romacs-agent-mail--defer
       (if dry-run romacs-agent-mail--long-timeout romacs-agent-mail--rpc-timeout)
       (lambda (resolve reject waiting-p)
         (romacs-agent-mail--rpc
          "sync" params
          (lambda (res)
            (if dry-run
                (funcall resolve
                         (romacs-mcp--object
                          "dry_run" t
                          "accounts" (or (and (hash-table-p res) (gethash "accounts" res)) [])))
              (funcall resolve
                       (romacs-mcp--object "status" "started" "account" (or account "all")
                                           "syncable_accounts" (vconcat (if account (list account) syncable))))))
          reject waiting-p))
       nil #'identity))))

(provide 'romacs-agent-mail-ops)
;;; romacs-agent-mail-ops.el ends here
