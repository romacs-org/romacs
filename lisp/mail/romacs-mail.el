;;; romacs-mail.el --- Built-in mail client and daemon protocol -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Mail options, account configuration and the asynchronous JSON-RPC 2.0
;; client for the `romacs-mail' daemon (doc/mail-protocol.org).  Thread
;; lists page the daemon's SQLite index through a read-only connection.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'xdg)
(require 'romacs-agent-rpc)
(require 'romacs-icons-roles)
(require 'romacs-key-hint)
(require 'romacs-mail-look)
(require 'romacs-mail-point)
(require 'romacs-mail-runtime)

(declare-function romacs-layer-notify "romacs-layer" (text &optional kind))

(defgroup romacs-mail nil
  "Built-in mail client for Romacs."
  :group 'mail
  :prefix "romacs-mail-")

;;; Options

(defcustom romacs-mail-program nil
  "Path to the `romacs-mail' helper binary.
When nil, look beside `invocation-directory' and then on `exec-path'."
  :type '(choice (const :tag "Auto-detect" nil) file)
  :group 'romacs-mail)

(defcustom romacs-mail-root "~/Mail"
  "Root directory holding Maildirs indexed by `romacs-mail'."
  :type 'directory
  :group 'romacs-mail)

(defcustom romacs-mail-ignore '(".notmuch" "bin" "git")
  "Directory names under `romacs-mail-root' excluded from indexing."
  :type '(repeat string)
  :group 'romacs-mail)

(defcustom romacs-mail-readonly nil
  "When non-nil, tell the daemon never to modify files under `romacs-mail-root'."
  :type 'boolean
  :group 'romacs-mail)

(defcustom romacs-mail-autostart t
  "When non-nil, connect to the `romacs-mail' daemon once idle after startup.
Only connects when `romacs-mail-accounts' is non-nil; the SQLite index is
not opened until a mail view needs it."
  :type 'boolean
  :group 'romacs-mail)

(defcustom romacs-mail-accounts nil
  "Configured mail accounts, each (NAME . PLIST).
Use `romacs-mail-account' to add or replace entries.  Sent to the daemon
on every connect as `configure'."
  :type '(repeat (cons :tag "Account"
                       (string :tag "Account name")
                       (plist :key-type symbol :value-type sexp)))
  :group 'romacs-mail)

(defcustom romacs-mail-saved-searches
  '((:name "Inbox"  :query "tag:inbox"  :key "i" :icon mail-inbox  :face romacs-icons-blue)
    (:name "Unread" :query "tag:unread" :key "u" :icon mail-unread :face romacs-icons-cyan)
    (:name "Today"  :query "date:today" :key "t" :icon mail-today  :face romacs-working-waiting)
    (:name "Sent"   :query "tag:sent"   :key "S" :icon mail-sent   :face romacs-icons-green)
    (:name "Drafts" :query "tag:draft"  :key "d" :icon mail-draft  :face font-lock-constant-face)
    (:name "All"    :query "*"          :key "a" :icon mail-all    :face romacs-mail-muted))
  "Saved searches displayed in the `romacs-mail' home view.
Each element is a plist with :name, :query, :key, optional :icon and :face."
  :type '(repeat (plist :key-type symbol :value-type sexp))
  :group 'romacs-mail)

(defcustom romacs-mail-thread-view 'tree
  "How opening a multi-message thread shows it; single messages open directly.
`tree': a tree of its messages; press RET to open a message in a buffer.
`flat': every message in one buffer, oldest first."
  :type '(choice (const :tag "Tree" tree)
                 (const :tag "All messages in one buffer" flat))
  :group 'romacs-mail)

;;; Account configuration (pure expansion)

(defun romacs-mail--provider-defaults (provider)
  "Return default plist keys for PROVIDER symbol, or nil."
  (pcase provider
    ('gmail '(:imap "imap.gmail.com:993"
              :smtp "smtp.gmail.com:465"
              :sent "[Gmail]/Sent Mail"))
    (_ nil)))

(defun romacs-mail--plist-get-or (plist key defaults &optional fallback)
  "Return KEY from PLIST if present, else from DEFAULTS, else FALLBACK."
  (cond ((plist-member plist key) (plist-get plist key))
        ((plist-member defaults key) (plist-get defaults key))
        (t fallback)))

(defun romacs-mail--parse-host-port (spec default-port)
  "Split SPEC (`\"host[:port]\"') into (HOST . PORT) using DEFAULT-PORT."
  (if (string-match "\\`\\(.+\\):\\([0-9]+\\)\\'" spec)
      (cons (match-string 1 spec) (string-to-number (match-string 2 spec)))
    (cons spec default-port)))

(defun romacs-mail--default-tls (port)
  "Return default TLS mode string for PORT."
  (if (memq port '(465 993)) "tls" "starttls"))

(defun romacs-mail--mode-string (mode)
  "Normalize sync MODE symbol or string to a JSON wire value."
  (cond ((null mode) :null)
        ((symbolp mode) (symbol-name mode))
        (t mode)))

(defun romacs-mail--expand-folders (folders)
  "Expand FOLDERS into a JSON array of [PATTERN MODE] pairs."
  (let ((items (cond ((null folders) '("*"))
                     ((stringp folders) (list folders))
                     (t folders))))
    (vconcat
     (mapcar (lambda (item)
               (if (consp item)
                   (vector (car item) (romacs-mail--mode-string (cdr item)))
                 (vector item :null)))
             items))))

(defun romacs-mail--normalize-maildir (name maildir root)
  "Return MAILDIR for account NAME relative to ROOT when under ROOT."
  (cond
   ((null maildir) name)
   ((file-name-absolute-p maildir)
    (let ((abs-dir (directory-file-name (expand-file-name maildir)))
          (abs-root (file-name-as-directory (expand-file-name root))))
      (if (string-prefix-p abs-root (file-name-as-directory abs-dir))
          (directory-file-name (file-relative-name abs-dir abs-root))
        abs-dir)))
   (t (directory-file-name maildir))))

(defun romacs-mail--expand-endpoint (spec default-port user pass tls)
  "Expand SPEC with DEFAULT-PORT, USER, PASS and TLS, or return `:null'."
  (if (null spec)
      :null
    (pcase-let ((`(,host . ,port) (romacs-mail--parse-host-port spec default-port)))
      (romacs-agent-rpc-object
       "host" host "port" port
       "tls" (or (and tls (romacs-mail--mode-string tls)) (romacs-mail--default-tls port))
       "user" user "pass" (or pass :null)))))

(defun romacs-mail--expand-account (entry root)
  "Expand account ENTRY (NAME . PLIST) against ROOT into wire JSON."
  (let* ((name (car entry))
         (plist (cdr entry))
         (defs (romacs-mail--provider-defaults (plist-get plist :provider)))
         (address (or (plist-get plist :address) ""))
         (display (or (plist-get plist :name) ""))
         (maildir (romacs-mail--normalize-maildir name (plist-get plist :maildir) root))
         (pass (plist-get plist :pass))
         (smtp (romacs-mail--expand-endpoint
                (romacs-mail--plist-get-or plist :smtp defs) 587
                (or (plist-get plist :smtp-user) address)
                (or (plist-get plist :smtp-pass) pass)
                (plist-get plist :smtp-tls)))
         (imap (romacs-mail--expand-endpoint
                (romacs-mail--plist-get-or plist :imap defs) 993
                (or (plist-get plist :imap-user) address)
                (or (plist-get plist :imap-pass) pass)
                (plist-get plist :imap-tls))))
    (when (hash-table-p imap)
      (puthash "sync" (romacs-mail--mode-string (or (plist-get plist :sync) 'two-way)) imap)
      (puthash "folders" (romacs-mail--expand-folders (plist-get plist :folders)) imap)
      (puthash "idle" (or (romacs-mail--plist-get-or plist :idle defs "INBOX") :null) imap))
    (romacs-agent-rpc-object
     "name" name "address" address "display" display "maildir" maildir
     "smtp" smtp "imap" imap "sent" (romacs-mail--plist-get-or plist :sent defs "Sent"))))

(defun romacs-mail--configure-params ()
  "Build the `configure' RPC parameter table from current options."
  (romacs-agent-rpc-object
   "root" romacs-mail-root
   "ignore" (vconcat romacs-mail-ignore)
   "readonly" (if romacs-mail-readonly t :false)
   "accounts" (vconcat (mapcar (lambda (entry)
                                 (romacs-mail--expand-account entry romacs-mail-root))
                               romacs-mail-accounts))))

(defvar romacs-mail--conn nil
  "Active `romacs-mail--conn' instance, or nil.")

(defvar romacs-mail--autostart-timer nil
  "Idle timer scheduled to connect to the `romacs-mail' daemon after startup.")

;;;###autoload
(defun romacs-mail-account (name &rest plist)
  "Register or replace mail account NAME in `romacs-mail-accounts' with PLIST.
PLIST accepts :address, :name (display name), :imap \"host[:port]\",
:smtp \"host[:port]\", :maildir, :sync (two-way, pull or pull-push),
:folders, :sent, :pass, :idle and :provider (gmail)."
  (let ((entry (cons name plist)))
    (setq romacs-mail-accounts
          (if (assoc name romacs-mail-accounts)
              (mapcar (lambda (old) (if (equal (car old) name) entry old))
                      romacs-mail-accounts)
            (append romacs-mail-accounts (list entry)))))
  (cond
   ((romacs-mail-connected-p)
    (romacs-mail--dispatch-request
     romacs-mail--conn "configure" (romacs-mail--configure-params) nil))
   (after-init-time
    (romacs-mail--schedule-autostart)))
  romacs-mail-accounts)

(defun romacs-mail-account-from (entry)
  "Format the RFC 5322 From string for account ENTRY."
  (let ((address (plist-get (cdr entry) :address))
        (display (plist-get (cdr entry) :name)))
    (if (and display (not (string-empty-p display)))
        (format "%s <%s>" display address)
      (or address ""))))

(defun romacs-mail--notify (text &optional kind icon-role icon-face)
  "Log TEXT in *Messages* and show a toast of KIND when layers are loaded.
When ICON-ROLE is non-nil (and KIND is not `error', which already renders
an error icon), prefix TEXT with that icon in ICON-FACE."
  (let* ((glyph (and icon-role (not (eq kind 'error))
                     (romacs-mail-icon icon-role icon-face)))
         (shown (if (and (stringp glyph) (not (string-empty-p glyph)))
                    (concat glyph " " text)
                  text))
         (inhibit-message (fboundp 'romacs-layer-notify)))
    (message "%s" shown)
    (when (fboundp 'romacs-layer-notify)
      (romacs-layer-notify shown kind))))

;;; Names of mail, and tagging by them

(defun romacs-mail-name (mail)
  "The name of MAIL, a `show' message or `tree' row, which no other mail has.
The numbers beside it are the index's own, and another mail's tomorrow."
  (gethash "mail" mail))

(defun romacs-mail-name-rows (result)
  "Have the messages of RESULT, a `tree' reply, go by their names throughout."
  (let ((names (make-hash-table :test #'eql)))
    (seq-doseq (row (gethash "rows" result)) (puthash (gethash "id" row) (romacs-mail-name row) names))
    (seq-doseq (row (gethash "rows" result))
      (puthash "id" (romacs-mail-name row) row)
      (puthash "parent" (gethash (gethash "parent" row) names :null) row))
    (when (vectorp (gethash "matches" result))
      (puthash "matches" (vconcat (delq nil (mapcar (lambda (id) (gethash id names)) (gethash "matches" result)))) result))))

(defun romacs-mail-message-id (name)
  "The Message-ID in NAME, a mail's name: what other programs know it by."
  (let ((case-fold-search nil))
    (replace-regexp-in-string "~[0-9a-f]\\{32\\}\\'" "" name)))

(defun romacs-mail-reference (text)
  "TEXT, a mail's name or a Message-ID, as the daemon tells them apart.
Strangers write Message-IDs and can make one another mail's name, so one
goes in brackets."
  (let ((case-fold-search nil))
    (if (string-match-p "\\`<.*>\\'\\|~[0-9a-f]\\{32\\}\\'" text) text (format "<%s>" text))))

(defun romacs-mail-term (field name)
  "The query term FIELD, `id' or `thread', of exactly the mail NAME.
Strangers write Message-IDs: only so do names go into a query."
  (format "%s:\"%s\"" field (replace-regexp-in-string "[\\\"]" "\\\\\\&" (romacs-mail-reference name) t)))

(defun romacs-mail-tag-thread (name add remove)
  "Apply ADD and REMOVE tag lists to the thread the mail NAME is in now."
  (romacs-mail-tag-named (romacs-mail-term 'thread name) add remove t))

(defun romacs-mail-tag-message (name add remove)
  "Apply ADD and REMOVE tag lists to the mail NAME."
  (romacs-mail-tag-named (romacs-mail-term 'id name) add remove))

(defun romacs-mail-tag-named (terms add remove &optional told)
  "Apply ADD and REMOVE tag lists to the mail of TERMS, a query by names.
When one names no mail, nothing changes and that is said.  TOLD, for a
command, says also that all of it was so already."
  (romacs-mail--tag (list "change" terms) add remove
                    (and told (lambda (count) (when (eql count 0) (romacs-mail--notify "No tag changed"))))))

(defun romacs-mail-tag-query (query add remove &optional shown)
  "Apply ADD and REMOVE tag lists to the messages QUERY matches.
SHOWN leaves out what a search does not show: spam, deleted and muted
mail QUERY does not name."
  (romacs-mail--tag (list "query" query "shown" (if shown t :false)) add remove))

(defun romacs-mail--tag (which add remove &optional done)
  "Apply ADD and REMOVE tag lists to the mail WHICH says, `tag' parameters.
DONE is called with how many messages changed."
  (romacs-mail-request
   "tag" (apply #'romacs-agent-rpc-object
                "utc_offset" (or (car (current-time-zone)) 0) "add" (vconcat add) "remove" (vconcat remove) which)
   (lambda (result err)
     (cond (err (romacs-mail--notify (format "Tag failed: %s" (or (gethash "message" err) "error")) 'error))
           (done (funcall done (gethash "messages" result)))))))

;;; Daemon connection and RPC

(defvar romacs-mail-status-functions nil
  "Functions called with `status' event params (a hash table).")

(defvar romacs-mail-changed-functions nil
  "Functions called with `changed' event params (a hash table).")

(defvar romacs-mail-snippets-functions nil
  "Functions called with `snippets' event params (a hash table): a
thread's snippets by message id, read after its `tree' reply.")

(defvar romacs-mail-reconnect-functions nil
  "Functions called with no arguments after reconnecting to the daemon.")

(defvar romacs-mail--status nil
  "Most recent `status' event params received from the daemon.")

(cl-defstruct (romacs-mail--conn (:constructor romacs-mail--conn-make) (:copier nil))
  "State of the single connection to the `romacs-mail' daemon.
REFUSED is the error every request gets of a daemon that cannot be asked.
RETIRING is t for one that ends: what is queued goes to the next.
PENDING has (METHOD . CALLBACK) of each request not answered, by its id."
  rpc ready refused retiring hello index-path db
  (next 0)
  (pending (make-hash-table :test #'eql))
  queued retry-timer (attempts 0) spawned connecting)

(defvar romacs-mail--reconnect-timer nil
  "Timer scheduling async daemon reconnect/respawn after an unexpected drop.")

(defvar romacs-mail--reconnect-delay 0.25
  "Current backoff seconds before attempting reconnect after daemon drop.")

(defvar romacs-mail--was-connected nil
  "Non-nil once a connection completed `hello' before a drop.")

(defconst romacs-mail--outdated
  "The mail daemon that runs is older than this Romacs and could act on the wrong mail: \
the command romacs-mail-restart-daemon replaces it"
  "Why nothing is asked of a daemon without the `client' request.")

(defconst romacs-mail--upgrading
  "The mail index is being upgraded, which can take some minutes.  \
Nothing was done: ask again when it is finished"
  "Why nothing is asked of a daemon that is not ready for that.")

(defvar romacs-mail--replaced nil
  "Non-nil once a daemon of another program retired for this session.
Only one does: two editors with different programs would take turns.")

(defun romacs-mail--schedule-retry (conn)
  "Schedule another socket attempt for CONN while startup is pending."
  ;; Poll quickly for ten seconds.  The daemon before can take minutes to
  ;; send its last message and leave, so allow five more at 1 Hz.
  (let* ((attempt (cl-incf (romacs-mail--conn-attempts conn)))
         (delay (cond ((<= attempt 200) 0.05)
                      ((and (romacs-mail--conn-spawned conn) (<= attempt 500)) 1))))
    (when delay
      (setf (romacs-mail--conn-retry-timer conn)
            (run-at-time delay nil #'romacs-mail--retry-connect))
      (when (= attempt 201)
        (romacs-mail--notify "Waiting for the mail daemon to start"))
      t)))

(defun romacs-mail-unsaved-dir ()
  "Return the directory for sent messages that have no Sent copy.
It is beside the index and, unlike the outbox, outlasts the login."
  (expand-file-name "romacs/mail/unsaved" (xdg-data-home)))

(defun romacs-mail--program ()
  "Locate the `romacs-mail' executable, or nil when not found."
  (or romacs-mail-program
      (let ((beside (and invocation-directory
                         (expand-file-name "romacs-mail" invocation-directory))))
        (and beside (file-executable-p beside) beside))
      (executable-find "romacs-mail")))

(defun romacs-mail--socket-live-p (conn)
  "Return non-nil while CONN has a live socket, even before `hello'."
  (when-let* ((rpc (romacs-mail--conn-rpc conn)))
    (romacs-agent-rpc-live-p rpc)))

(defun romacs-mail-connected-p ()
  "Return non-nil when connected to the daemon and `hello' was received."
  (and romacs-mail--conn
       (romacs-mail--conn-ready romacs-mail--conn)
       (romacs-mail--socket-live-p romacs-mail--conn)))

(defun romacs-mail-syncing-p ()
  "Return non-nil when any account is syncing or indexing is active."
  (when (hash-table-p romacs-mail--status)
    (let ((accounts (gethash "accounts" romacs-mail--status))
          (index (gethash "index" romacs-mail--status)))
      (or (and (hash-table-p index) (hash-table-p (gethash "indexing" index)))
          (and (vectorp accounts)
               (cl-some (lambda (acc) (equal (gethash "state" acc) "syncing"))
                        accounts))))))

(defun romacs-mail-awaiting-p (method)
  "Whether a METHOD request is queued, or sent and not yet answered."
  (when-let* ((conn romacs-mail--conn))
    (or (assoc method (romacs-mail--conn-queued conn))
        (assoc method (hash-table-values (romacs-mail--conn-pending conn))))))

(defun romacs-mail-index-db ()
  "Return the read-only SQLite handle for the daemon's index, or nil."
  (when-let* ((conn romacs-mail--conn)
              (path (romacs-mail--conn-index-path conn)))
    (or (romacs-mail--conn-db conn)
        (when (file-readable-p path)
          (setf (romacs-mail--conn-db conn) (sqlite-open path t))))))

(defun romacs-mail--error (kind message)
  "Construct a synthetic JSON-RPC error hash table with KIND and MESSAGE."
  (romacs-agent-rpc-object
   "code" -32603 "message" message
   "data" (romacs-agent-rpc-object "kind" kind)))

(defun romacs-mail--fail-callbacks (callbacks err)
  "Invoke every callback in CALLBACKS with nil and ERR."
  (dolist (cb callbacks)
    (when (functionp cb)
      (ignore-errors (funcall cb nil err)))))

(defun romacs-mail--take-queued (conn)
  "Remove and return CONN's requests in the order they were queued."
  (prog1 (nreverse (romacs-mail--conn-queued conn))
    (setf (romacs-mail--conn-queued conn) nil)))

(defun romacs-mail--index-in-use-p ()
  "Return non-nil if a buffer's mode keeps the index open for paging."
  (cl-some (lambda (buf)
             (when (buffer-live-p buf)
               (cl-some (lambda (mode) (get mode 'romacs-mail-keep-index-open))
                        (derived-mode-all-parents (buffer-local-value 'major-mode buf)))))
           (buffer-list)))

(defun romacs-mail--teardown (conn close-db)
  "Tear down CONN, failing pending requests and closing SQLite if CLOSE-DB."
  (when-let* ((timer (romacs-mail--conn-retry-timer conn)))
    (cancel-timer timer)
    (setf (romacs-mail--conn-retry-timer conn) nil))
  (when-let* ((db (romacs-mail--conn-db conn)))
    (setf (romacs-mail--conn-db conn) nil)
    (when (and close-db (not (romacs-mail--index-in-use-p)))
      (ignore-errors (sqlite-close db))))
  (let ((queued (mapcar #'caddr (romacs-mail--take-queued conn)))
        (pending (mapcar #'cdr (hash-table-values (romacs-mail--conn-pending conn)))))
    (clrhash (romacs-mail--conn-pending conn))
    (when-let* ((rpc (romacs-mail--conn-rpc conn)))
      (romacs-agent-rpc-close rpc))
    ;; What was pending may be done; what was queued never went out.
    (romacs-mail--fail-callbacks
     pending (romacs-mail--error "disconnected" "Mail daemon left before it answered: it may have done this"))
    (romacs-mail--fail-callbacks queued (romacs-mail--error "unavailable" "Mail daemon disconnected"))))

(defun romacs-mail-disconnect ()
  "Close the daemon connection explicitly without scheduling auto-reconnect."
  (when romacs-mail--autostart-timer
    (cancel-timer romacs-mail--autostart-timer)
    (setq romacs-mail--autostart-timer nil))
  (when romacs-mail--reconnect-timer
    (cancel-timer romacs-mail--reconnect-timer)
    (setq romacs-mail--reconnect-timer nil))
  (setq romacs-mail--was-connected nil
        romacs-mail--reconnect-delay 0.25)
  (when-let* ((conn romacs-mail--conn))
    (setq romacs-mail--conn nil)
    (romacs-mail--teardown conn t)))

(defun romacs-mail--schedule-reconnect ()
  "Schedule an async reconnect/respawn with exponential backoff."
  (unless romacs-mail--reconnect-timer
    (let ((delay romacs-mail--reconnect-delay))
      (setq romacs-mail--reconnect-delay (min 5.0 (* 2.0 delay))
            romacs-mail--reconnect-timer
            (run-at-time delay nil #'romacs-mail--do-reconnect)))))

(defun romacs-mail--do-reconnect ()
  "Reconnect timer callback: clear timer and connect/respawn daemon."
  (setq romacs-mail--reconnect-timer nil)
  (unless (romacs-mail-connected-p)
    (romacs-mail-connect)))

(defun romacs-mail--spawn-daemon ()
  "Start `romacs-mail serve' detached without blocking the main loop.
It outlives this session: with `setsid', else (macOS has none) as a
process this one starts and does not keep.  Nil: its directory is not private."
  (when-let* ((program (romacs-mail--program)) (socket (romacs-mail-socket-path)))
    (ignore-error (error quit)
      (romacs-mail-ensure-runtime-dirs)
      (if (executable-find "setsid")
          (make-process :name "romacs-mail-serve" :command (list "setsid" "--fork" program "serve" "--socket" socket)
                        :connection-type 'pipe :noquery t :buffer nil :sentinel #'ignore)
        (call-process program nil 0 nil "serve" "--socket" socket))
      t)))

(defun romacs-mail--give-up (conn why)
  "Leave CONN for the reason WHY: say it, and fail what is queued."
  (when (eq conn romacs-mail--conn)
    (let ((queued (mapcar #'caddr (romacs-mail--take-queued conn))))
      (setq romacs-mail--conn nil)
      (romacs-mail--notify why 'error)
      (romacs-mail--fail-callbacks queued (romacs-mail--error "unavailable" why)))))

(defun romacs-mail--open-socket (conn)
  "Connect CONN to the daemon, unless CONN is given up meanwhile."
  (let ((proc (make-network-process
               :name "romacs-mail" :family 'local :service (romacs-mail-socket-path)
               :noquery t :coding 'no-conversion
               :filter #'romacs-mail--filter
               :sentinel #'romacs-mail--sentinel)))
    (if (not (eq conn romacs-mail--conn)) (delete-process proc)
      (process-put proc 'romacs-mail-conn conn)
      (setf (romacs-mail--conn-rpc conn) (romacs-agent-rpc-make proc conn)))))

(defun romacs-mail--try-socket (conn)
  "Attempt a local socket connection for CONN; nil when it is to be retried.
A full listener makes it wait, and CONN can be given up meanwhile: so it is
when the socket's directory is another user's, who would read the mail.  A
\\[keyboard-quit] ends that wait alone: CONN has requests of others queued."
  (setf (romacs-mail--conn-connecting conn) t)
  (unwind-protect
      (condition-case nil
          (progn
            (condition-case err (romacs-mail-ensure-runtime-dirs) (error (romacs-mail--give-up conn (error-message-string err))))
            (when (eq conn romacs-mail--conn) (romacs-mail--open-socket conn))
            t)
        ((error quit) (not (eq conn romacs-mail--conn))))
    (setf (romacs-mail--conn-connecting conn) nil)))

(defun romacs-mail--retry-connect ()
  "Timer callback retrying socket connection after spawning the daemon."
  (when-let* ((conn romacs-mail--conn))
    (setf (romacs-mail--conn-retry-timer conn) nil)
    (unless (or (romacs-mail--try-socket conn)
                (romacs-mail--schedule-retry conn))
      (romacs-mail--give-up conn "Mail daemon did not answer")
      (when romacs-mail--was-connected
        (romacs-mail--schedule-reconnect)))))

(defun romacs-mail-connect ()
  "Ensure a non-blocking connection to the `romacs-mail' daemon is active."
  (if (and romacs-mail--conn
           (or (romacs-mail--socket-live-p romacs-mail--conn)
               (romacs-mail--conn-connecting romacs-mail--conn)
               (romacs-mail--conn-retry-timer romacs-mail--conn)))
      romacs-mail--conn
    (let ((conn (romacs-mail--conn-make)))
      (setq romacs-mail--conn conn)
      (unless (romacs-mail--try-socket conn)
        (setf (romacs-mail--conn-spawned conn) (romacs-mail--spawn-daemon))
        (romacs-mail--schedule-retry conn))
      conn)))

(defun romacs-mail--dispatch-request (conn method params callback &optional admit)
  "Write JSON-RPC request METHOD with PARAMS on CONN and record CALLBACK.
ADMIT is as in `romacs-mail-request': nothing waits between it and the write."
  (if (and admit (not (funcall admit)))
      ;; Later: what CALLBACK does must not hold up the requests after this one.
      (progn (run-at-time 0 nil #'romacs-mail--fail-callbacks (list callback)
                          (romacs-mail--error "withdrawn" "The request was withdrawn before it was sent"))
             nil)
    (let ((id (cl-incf (romacs-mail--conn-next conn))))
      (puthash id (cons method callback) (romacs-mail--conn-pending conn))
      (romacs-agent-rpc-send
       (romacs-mail--conn-rpc conn)
       (romacs-agent-rpc-request id method (or params (romacs-agent-rpc-object))))
      id)))

(defun romacs-mail-request (method params &optional callback admit)
  "Send async RPC METHOD with PARAMS; call CALLBACK with (RESULT ERROR).
Connects and queues the request if the handshake has not finished yet.
ADMIT, a function of no arguments, is asked once, as the request is about
to be written: when it returns nil the request is not, and CALLBACK gets
an error of kind `withdrawn'."
  (let ((conn (romacs-mail-connect)))
    (cond
     ((not (eq conn romacs-mail--conn))
      (romacs-mail--fail-callbacks
       (list callback) (romacs-mail--error "unavailable" "Mail daemon disconnected")))
     ((romacs-mail-connected-p) (romacs-mail--dispatch-request conn method params callback admit))
     ((romacs-mail--conn-refused conn)
      (when callback (funcall callback nil (romacs-mail--conn-refused conn)))
      nil)
     (t (push (list method params callback admit) (romacs-mail--conn-queued conn))
        nil))))

;;;###autoload
(defun romacs-mail-restart-daemon ()
  "Have the mail daemon that runs replaced by this Romacs's.
It answers what it was asked first.  One too old for that is ended at once,
so this asks before: a message it is sending could be cut short."
  (interactive)
  (when (or (romacs-mail-connected-p)
            (y-or-n-p "A message the mail daemon is sending now could be lost or arrive twice.  End it? "))
    (romacs-mail-ensure-runtime-dirs)
    (make-process
     :name "romacs-mail-stop" :command (list (romacs-mail--program) "stop" "--socket" (romacs-mail-socket-path))
     :buffer (generate-new-buffer " *romacs-mail-stop*")
     :connection-type 'pipe :noquery t
     :sentinel (lambda (process _event)
                 (unless (process-live-p process)
                   (let* ((output (process-buffer process))
                          (said (if (buffer-live-p output)
                                    (with-current-buffer output (string-trim (buffer-string)))
                                  "")))
                     (when (buffer-live-p output) (kill-buffer output))
                     (unless (zerop (process-exit-status process))
                       (romacs-mail--notify (format "The mail daemon was not ended: %s" (car (split-string said "\n")))
                                            'error)))
                   (romacs-mail-connect))))))

;;; What views ask

(defvar-local romacs-mail-view--asked nil
  "The newest request of each method whose reply this view takes, an alist.
It is there until answered, and a change of mode forgets it.")

(defun romacs-mail-view-forget (method)
  "Take no reply to what this view last asked by METHOD."
  (setf (alist-get method romacs-mail-view--asked nil t #'equal) nil))

(defun romacs-mail-view-asked-p (method)
  "Whether this view waits for the answer to what it last asked by METHOD."
  (and (assoc method romacs-mail-view--asked) t))

(defun romacs-mail-view-request (method params callback)
  "Send METHOD with PARAMS for this view, then CALLBACK in it with (RESULT ERROR).
A reply to a request before the last, or to a mode before this, is dropped."
  (let ((view (current-buffer)) (request (list method)))
    (setf (alist-get method romacs-mail-view--asked nil nil #'equal) request)
    (romacs-mail-request
     method params
     (lambda (result err)
       (when (and (buffer-live-p view)
                  (eq request (alist-get method (buffer-local-value 'romacs-mail-view--asked view) nil nil #'equal)))
         (with-current-buffer view
           (romacs-mail-view-forget method)
           (funcall callback result err)
           (romacs-mail-point-drawn (and (not err) request))))))))

(defun romacs-mail-view-await (method)
  "Let the answer to what this view last asked by METHOD put another mail at
point: the user's command asked, and acts next on what that shows."
  (when-let* ((request (alist-get method romacs-mail-view--asked nil nil #'equal)))
    (romacs-mail-point-await request)))

(defun romacs-mail--handle-hello (conn msg)
  "Process daemon welcome MSG on CONN: say this client gives no numbers.
A daemon that cannot take that is asked for nothing."
  (let ((index (gethash "index" msg)))
    (setf (romacs-mail--conn-hello conn) msg
          (romacs-mail--conn-index-path conn) (and (stringp index) index)))
  (if (seq-contains-p (gethash "capabilities" msg) "client" #'equal)
      (romacs-mail--dispatch-request
       conn "client"
       (unless romacs-mail--replaced
         (romacs-agent-rpc-object "program" (or (romacs-mail--program) :null)))
       (lambda (result err)
         (cond (err (romacs-mail--refuse conn "outdated" romacs-mail--outdated))
               ((eq t (gethash "retiring" result))
                (setq romacs-mail--replaced t)
                (setf (romacs-mail--conn-retiring conn) t))
               (t (romacs-mail--ready conn)))))
    (romacs-mail--refuse conn "outdated" romacs-mail--outdated)))

(defun romacs-mail--refuse (conn kind why)
  "Answer every request on CONN with WHY, of KIND, until it is ready."
  (let ((err (romacs-mail--error kind why)))
    (setf (romacs-mail--conn-refused conn) err)
    (setq romacs-mail--was-connected t) ; Views read once it is ready or replaced.
    (romacs-mail--fail-callbacks (mapcar #'caddr (romacs-mail--take-queued conn)) err)))

(defun romacs-mail--handle-early (conn method params)
  "Take METHOD with PARAMS, what the daemon on CONN says before its `hello'.
It upgrades the index, or cannot: each request is then answered with that."
  (if (equal method "upgrading")
      (progn (romacs-mail--refuse conn "upgrading" romacs-mail--upgrading)
             (romacs-mail--notify "The mail index is being upgraded.  Mail is back when that is done"))
    (romacs-mail--handle-event method params)
    (romacs-mail--refuse conn "unavailable" (format "Mail %s failed: %s" (gethash "op" params) (gethash "message" params)))))

(defun romacs-mail--ready (conn)
  "Send `configure' and the queued calls on CONN, which takes them now."
  (let ((reconnected romacs-mail--was-connected))
    (when (romacs-mail--conn-refused conn)
      (romacs-mail--notify "The mail index is upgraded"))
    (setf (romacs-mail--conn-ready conn) t
          (romacs-mail--conn-refused conn) nil)
    (setq romacs-mail--was-connected t
          romacs-mail--reconnect-delay 0.25)
    (romacs-mail--dispatch-request conn "configure" (romacs-mail--configure-params) nil)
    (dolist (req (romacs-mail--take-queued conn))
      (apply #'romacs-mail--dispatch-request conn req))
    (when reconnected
      (run-hooks 'romacs-mail-reconnect-functions))))

(defun romacs-mail--notify-arrived (params)
  "Show a notification toast with mail icon for `arrived' event PARAMS."
  (let ((count (gethash "count" params))
        (folder (or (gethash "folder" params) "Inbox")))
    (when (and (integerp count) (> count 0))
      (romacs-mail--notify (format "%d new in %s" count folder)
                           nil 'mail-inbox 'romacs-working-running))))

(defun romacs-mail--handle-event (method params)
  "Dispatch daemon notification METHOD with PARAMS."
  (pcase method
    ("status"
     (setq romacs-mail--status params)
     (run-hook-with-args 'romacs-mail-status-functions params))
    ("changed" (run-hook-with-args 'romacs-mail-changed-functions params))
    ("snippets" (run-hook-with-args 'romacs-mail-snippets-functions params))
    ("arrived" (romacs-mail--notify-arrived params))
    ("error" (romacs-mail--notify (format "Mail %s failed: %s" (gethash "op" params)
                                          (gethash "message" params))
                                  'error))))

(defun romacs-mail--receive (conn msg)
  "Route parsed JSON hash table MSG received on CONN."
  (let ((id (gethash "id" msg))
        (method (gethash "method" msg)))
    (cond
     ((gethash "hello" msg)
      (romacs-mail--handle-hello conn msg))
     ((integerp id)
      (let ((callback (cdr (gethash id (romacs-mail--conn-pending conn)))))
        (remhash id (romacs-mail--conn-pending conn))
        ;; The next message is not lost with this one.
        (condition-case-unless-debug err
            (when callback (funcall callback (gethash "result" msg) (gethash "error" msg)))
          (error (romacs-mail--notify (error-message-string err) 'error)))))
     ((stringp method)
      (let ((params (or (gethash "params" msg) (romacs-agent-rpc-object))))
        (if (romacs-mail--conn-hello conn)
            (romacs-mail--handle-event method params)
          (romacs-mail--handle-early conn method params)))))))

(defun romacs-mail--drop (conn)
  "Handle an unexpected drop on CONN: keep open SQLite handles and reconnect.
What waited for a daemon that retires is asked of the next one.  One that
ended before it was ready would end so again: the next request starts it."
  (when (eq conn romacs-mail--conn)
    (let* ((unready (and (not (romacs-mail--conn-hello conn)) (romacs-mail--conn-refused conn)))
           (retiring (romacs-mail--conn-retiring conn))
           (waiting (and retiring (romacs-mail--take-queued conn))))
      (setq romacs-mail--conn nil)
      (romacs-mail--teardown conn nil)
      (cond
       (retiring
        (let ((next (romacs-mail-connect)))
          (if (eq next romacs-mail--conn)
              (setf (romacs-mail--conn-queued next)
                    (append (romacs-mail--conn-queued next) (nreverse waiting)))
            ;; It was given up while its connect waited.
            (romacs-mail--fail-callbacks
             (mapcar #'caddr waiting) (romacs-mail--error "unavailable" "Mail daemon disconnected")))))
       ((null unready) (romacs-mail--schedule-reconnect))
       ((equal "upgrading" (gethash "kind" (gethash "data" unready)))
        (romacs-mail--notify "The mail daemon ended before the index was upgraded.  Nothing is lost: the next mail command tries again"
                             'error))))))

(defun romacs-mail--filter (process chunk)
  "Process filter for the `romacs-mail' socket PROCESS receiving CHUNK."
  (when-let* ((conn (process-get process 'romacs-mail-conn)))
    (let ((lines (romacs-agent-rpc-lines (romacs-mail--conn-rpc conn) chunk)))
      (if (eq lines 'over)
          (romacs-mail--drop conn)
        (dolist (line lines)
          (when-let* ((msg (romacs-agent-rpc-parse line)))
            (romacs-mail--receive conn msg)))))))

(defun romacs-mail--sentinel (process _event)
  "Process sentinel for the `romacs-mail' socket PROCESS."
  (unless (process-live-p process)
    (when-let* ((conn (process-get process 'romacs-mail-conn)))
      (romacs-mail--drop conn))))

(defun romacs-mail--autostart-run ()
  "Connect to the `romacs-mail' daemon when autostart still applies."
  (setq romacs-mail--autostart-timer nil)
  (when (and romacs-mail-autostart romacs-mail-accounts (not noninteractive)
             (not (romacs-mail-connected-p)))
    (romacs-mail-connect)))

;;;###autoload
(defun romacs-mail--schedule-autostart ()
  "Schedule an async daemon connect after Romacs has been idle for 2 seconds."
  (when (and romacs-mail-autostart romacs-mail-accounts (not noninteractive)
             (not (romacs-mail-connected-p))
             (not romacs-mail--autostart-timer))
    (setq romacs-mail--autostart-timer
          (run-with-idle-timer 2 nil #'romacs-mail--autostart-run))))

(add-hook 'emacs-startup-hook #'romacs-mail--schedule-autostart)
;;;###autoload (add-hook 'emacs-startup-hook (lambda () (when (and (bound-and-true-p romacs-mail-accounts) (or (not (boundp 'romacs-mail-autostart)) romacs-mail-autostart) (not noninteractive)) (romacs-mail--schedule-autostart))))

(provide 'romacs-mail)
;;; romacs-mail.el ends here
