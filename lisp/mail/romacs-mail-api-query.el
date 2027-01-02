;;; romacs-mail-api-query.el --- Query compiler, SQLite paging, and formatting for headless mail API -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Structured notmuch query composition, tag action presets, SHA-256 `seen'
;; optimistic-concurrency digest, SQLite pagination over `romacs-mail-index-db',
;; and JSON formatting helpers for `romacs-mail-api-*'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-rpc)
(require 'romacs-link)
(require 'romacs-mail-api-core)

(autoload 'romacs-mail-link-name "romacs-mail-link")
(autoload 'romacs-mail-link-target "romacs-mail-link")
(autoload 'romacs-mail-link "romacs-mail-link")

(declare-function sqlite-select "sqlite.c" (db query &optional values return-type))
(declare-function romacs-mail-account-maildir "romacs-mail-bridge" (name maildir &optional root))
(declare-function romacs-mail-account-get "romacs-mail-bridge" (plist key &optional fallback))
(declare-function romacs-mail-reference "romacs-mail" (text))

(defvar romacs-mail-accounts)
(defvar romacs-mail-root)
(defvar romacs-mail-saved-searches)

(defconst romacs-mail-api--action-presets
  '(("archive"     ("archived") ("inbox" "unread"))
    ("mark_read"   nil          ("unread"))
    ("mark_unread" ("unread")   nil)
    ("flag"        ("flagged")  nil)
    ("unflag"      nil          ("flagged"))
    ("spam"        ("spam")     ("inbox"))
    ("not_spam"    nil          ("spam"))
    ("delete"      ("deleted")  ("inbox"))
    ("undelete"    nil          ("deleted"))
    ("mute"        ("muted")    ("inbox"))
    ("unmute"      nil          ("muted")))
  "Tag workflow presets mapping action names to (ADD REMOVE) tag lists.")

(defconst romacs-mail-api-name-fields
  '("thread" "threads" "message" "messages" "message_id")
  "The arguments that name mail.")

(defconst romacs-mail-api-filter-fields
  '("query" "from" "to" "subject" "text" "tags" "exclude_tags" "folder" "account" "date" "unread" "flagged")
  "The arguments that choose mail by what it is.")

(defconst romacs-mail-api-any-excluded
  "(tag:spam or not tag:spam) and (tag:deleted or not tag:deleted) and (tag:muted or not tag:muted)"
  "A term that matches all mail, and by naming them has a search show these too.")

(defun romacs-mail-api-bool-arg (arguments name)
  "Return ARGUMENTS boolean field NAME as `t', `:false', or nil when absent."
  (let ((value (gethash name arguments :absent)))
    (cond ((memq value '(:absent :null nil)) nil)
          ((memq value '(t :false)) value)
          (t (user-error "%s must be a boolean" name)))))

(defun romacs-mail-api-string-list (arguments name)
  "Return ARGUMENTS field NAME as a list of nonempty strings.
Accepts a single string or an array of strings; nil when absent."
  (let ((value (romacs-mail-api-core-arg arguments name)))
    (cond
     ((null value) nil)
     ((stringp value)
      (let ((trimmed (string-trim value)))
        (unless (string-empty-p trimmed) (list trimmed))))
     ((vectorp value)
      (cl-loop for item across value
               unless (stringp item) do (user-error "%s items must be strings" name)
               for trimmed = (string-trim item)
               unless (string-empty-p trimmed) collect trimmed))
     (t (user-error "%s must be a string or an array of strings" name)))))

(defun romacs-mail-api-nonempty-arg (arguments name)
  "Return trimmed nonempty string field NAME from ARGUMENTS, or nil."
  (let ((val (romacs-mail-api-core-arg arguments name)))
    (when (stringp val)
      (let ((trimmed (string-trim val)))
        (unless (string-empty-p trimmed) trimmed)))))

(defun romacs-mail-api-refuse-blank (arguments fields)
  "Signal a `user-error' when ARGUMENTS give one of FIELDS with nothing in it.
Passed over, it would have a command change more than was asked for."
  (dolist (field fields)
    (let* ((value (romacs-mail-api-core-arg arguments field))
           (items (if (vectorp value) (append value nil) (list value)))
           (blank (if (member field romacs-mail-api-name-fields) "\\`[<>[:blank:]\n\r]*\\'" "\\`[[:blank:]\n\r]*\\'")))
      (when (or (null items)
                (cl-some (lambda (item) (and (stringp item) (string-match-p blank item))) items))
        (user-error "%s was given with nothing in it: say what it is, or leave it out; nothing was changed" field)))))

(defun romacs-mail-api-names (arguments field)
  "The mails ARGUMENTS give in FIELD, one or an array, as a list.
A number is refused: by now it can be another mail's."
  (require 'romacs-mail)
  (let ((value (romacs-mail-api-core-arg arguments field)))
    (cl-loop for item in (if (vectorp value) (append value nil) (ensure-list value))
             unless (stringp item)
             do (user-error "%s takes the string that mail_search or mail_read gave, not a number, \
which may be other mail by now: search again" field)
             for name = (string-trim item)
             unless (member name '("" "<>")) collect
             (if-let* ((path (romacs-link-path "mail" name)))
                 (cond ((and (string-prefix-p "mail:" name) (equal path (romacs-mail-link-target path)))
                        (romacs-mail-link-name path))
                       ((romacs-mail-link name) name)
                       (t (user-error "Invalid mail link")))
               (romacs-mail-reference name)))))

(defun romacs-mail-api-seen (names)
  "Which mails NAMES are, a vector, as `seen' of doc/mail-protocol.org."
  (let ((sum 0))
    (seq-doseq (name names)
      (setq sum (+ sum (string-to-number (substring (secure-hash 'sha256 (encode-coding-string name 'utf-8)) 0 16) 16))))
    (format "%d.%016x" (length names) (mod sum (expt 2 64)))))

(defun romacs-mail-api-seen-arg (arguments)
  "What ARGUMENTS give as `seen': one, or those of several threads as one."
  (when-let* ((given (romacs-mail-api-string-list arguments "seen")))
    (let ((count 0) (sum 0))
      (dolist (seen given)
        (unless (string-match "\\`\\([0-9]+\\)\\.\\([0-9a-f]\\{16\\}\\)\\'" seen)
          (user-error "seen takes what mail_search or a dry_run gave, not %S: nothing was changed" seen))
        (setq count (+ count (string-to-number (match-string 1 seen)))
              sum (+ sum (string-to-number (match-string 2 seen) 16))))
      (format "%d.%016x" count (mod sum (expt 2 64))))))

(defun romacs-mail-api-one-name (arguments &rest fields)
  "The one mail ARGUMENTS name in FIELDS, or nil when they give none of them."
  (romacs-mail-api-refuse-blank arguments fields)
  (let ((names (delete-dups (cl-mapcan (lambda (field) (romacs-mail-api-names arguments field)) fields))))
    (when (cdr names)
      (user-error "%s name different mail: give one; nothing was changed"
                  (string-join (cl-remove-if-not (lambda (field) (romacs-mail-api-core-arg arguments field)) fields) " and ")))
    (car names)))

(defun romacs-mail-api-target (arguments)
  "The (\"message\" NAME) or (\"thread\" NAME) that ARGUMENTS give, or nil."
  (when-let* ((name (romacs-mail-api-one-name arguments "thread" "message" "message_id")))
    (list (if (romacs-mail-api-names arguments "thread") "thread" "message") name)))

(defun romacs-mail-api--quote-value (value)
  "Quote VALUE for a notmuch prefixed term when it contains special characters."
  (if (string-match-p "[[:space:]()\"]" value)
      (concat "\"" (replace-regexp-in-string "[\\\"]" "\\\\\\&" value) "\"")
    value))

(defun romacs-mail-api--prefixed (prefix value)
  "Format a notmuch term PREFIX:VALUE with safe quoting."
  (concat prefix ":" (romacs-mail-api--quote-value (string-trim value))))

(defun romacs-mail-api-find-account (spec accounts)
  "Find account entry (NAME . PLIST) in ACCOUNTS matching SPEC by name or address."
  (when (and (stringp spec) (not (string-empty-p (string-trim spec))))
    (let* ((needle (downcase (string-trim spec)))
           (bare (if (string-match "<\\([^>]+\\)>" needle) (match-string 1 needle) needle)))
      (or (cl-find-if (lambda (e) (equal (downcase (car e)) needle)) accounts)
          (cl-find-if (lambda (e)
                        (let ((addr (plist-get (cdr e) :address)))
                          (and (stringp addr) (equal (downcase addr) bare))))
                      accounts)))))

(defun romacs-mail-api--account-folders (account-spec folders)
  "Return FOLDERS belonging to ACCOUNT-SPEC's maildir."
  (require 'romacs-mail-bridge)
  (let ((entry (romacs-mail-api-find-account account-spec romacs-mail-accounts)))
    (unless entry
      (user-error "Unknown mail account: %s" account-spec))
    (let* ((maildir (romacs-mail-account-maildir
                     (car entry) (plist-get (cdr entry) :maildir) romacs-mail-root))
           (prefix (concat maildir "/")))
      (cl-remove-if-not
       (lambda (f) (or (equal f maildir) (string-prefix-p prefix f)))
       folders))))

(defun romacs-mail-api--append-flag-term (clauses flag tag)
  "Append TAG or negated TAG to CLAUSES when FLAG is `t' or `:false'."
  (cond ((eq flag t) (cons (concat "tag:" tag) clauses))
        ((eq flag :false) (cons (concat "not tag:" tag) clauses))
        (t clauses)))

(defun romacs-mail-api--account-clause (account folders)
  "Build a notmuch folder disjunction for ACCOUNT over FOLDERS."
  (let ((acct-folders (romacs-mail-api--account-folders account folders)))
    (unless acct-folders
      (user-error "No indexed folders found for account %s" account))
    (format "(%s)" (mapconcat (lambda (f) (romacs-mail-api--prefixed "folder" f))
                              acct-folders " or "))))

(defun romacs-mail-api-change-query (arguments folders)
  "The query of `romacs-mail-api-build-query' for ARGUMENTS and FOLDERS,
of mail to change: signal `user-error' when they do not say which.
A `*' in it is the daemon's to refuse, as it reads the query."
  (let ((named (copy-hash-table arguments)))
    (remhash "include_excluded" named)
    (when (equal (romacs-mail-api-build-query named folders) "*")
      (user-error "Name the mail to change: every filter given is blank")))
  (romacs-mail-api-build-query arguments folders))

(defun romacs-mail-api-build-query (arguments &optional folders)
  "Compose a notmuch query string from structured filter fields in ARGUMENTS.
FOLDERS is the list of known daemon folders used to expand `account'."
  (let ((clauses nil)
        (raw (romacs-mail-api-nonempty-arg arguments "query")))
    (when raw (push (format "(%s)" raw) clauses))
    (dolist (pair '(("from" . "from") ("to" . "to") ("subject" . "subject")
                    ("folder" . "folder") ("date" . "date")))
      (when-let* ((val (romacs-mail-api-nonempty-arg arguments (car pair))))
        (push (romacs-mail-api--prefixed (cdr pair) val) clauses)))
    (when-let* ((text (romacs-mail-api-nonempty-arg arguments "text")))
      (push (format "(%s)" text) clauses))
    (dolist (tag (romacs-mail-api-string-list arguments "tags"))
      (push (romacs-mail-api--prefixed "tag" tag) clauses))
    (dolist (tag (romacs-mail-api-string-list arguments "exclude_tags"))
      (push (concat "not " (romacs-mail-api--prefixed "tag" tag)) clauses))
    (when-let* ((account (romacs-mail-api-nonempty-arg arguments "account")))
      (push (romacs-mail-api--account-clause account folders) clauses))
    (setq clauses (romacs-mail-api--append-flag-term
                   clauses (romacs-mail-api-bool-arg arguments "unread") "unread"))
    (setq clauses (romacs-mail-api--append-flag-term
                   clauses (romacs-mail-api-bool-arg arguments "flagged") "flagged"))
    (when (eq (romacs-mail-api-bool-arg arguments "include_excluded") t)
      (push romacs-mail-api-any-excluded clauses))
    (cond ((null clauses) "*")
          ((and (null (cdr clauses)) raw) raw)
          (t (string-join (nreverse clauses) " and ")))))

(defun romacs-mail-api-action-tags (arguments)
  "Resolve `action', `add', and `remove' in ARGUMENTS to (ADD . REMOVE)."
  (let* ((action (romacs-mail-api-core-arg arguments "action"))
         (preset (when action
                   (or (assoc action romacs-mail-api--action-presets)
                       (user-error "Unknown mail_tag action %S; expected one of: %s"
                                   action (mapconcat #'car romacs-mail-api--action-presets ", ")))))
         (add (delete-dups (append (nth 1 preset) (romacs-mail-api-string-list arguments "add"))))
         (remove (delete-dups (append (nth 2 preset) (romacs-mail-api-string-list arguments "remove")))))
    (unless (or add remove)
      (user-error "Specify action, add, or remove tags"))
    (cons add remove)))

(defun romacs-mail-api-read-search-page (db result offset limit &optional has-attachment)
  "Read `(ROWS . TOTAL)' from SQLite DB for daemon `search' RESULT.
Applies OFFSET, LIMIT, and optional HAS-ATTACHMENT (`t' or `:false')."
  (unless db (user-error "Mail SQLite index is not available"))
  (let* ((from (gethash "from" result))
         (name (concat (gethash "mail" result) ", " (gethash "mails" result)))
         (raw-where (gethash "where" result))
         (base-where (and (stringp raw-where) (not (string-empty-p raw-where)) raw-where))
         (raw-args (gethash "args" result))
         (args (and (vectorp raw-args) (append raw-args nil)))
         (attach-cond (cond ((eq has-attachment t) "attach = 1")
                            ((eq has-attachment :false) "attach = 0")))
         (where (cond ((and base-where attach-cond) (format "(%s) AND %s" base-where attach-cond))
                      (base-where base-where)
                      (attach-cond attach-cond)))
         (where-sql (if where (concat " WHERE " where) ""))
         (rows (sqlite-select
                db
                (format "SELECT id, newest, subject, authors, total, unread, tags, attach, %s \
FROM %s%s ORDER BY newest DESC, id ASC LIMIT ? OFFSET ?" name from where-sql)
                (append args (list limit offset))))
         (daemon-total (and (null attach-cond) (gethash "total" result)))
         (total (if (integerp daemon-total)
                    daemon-total
                  (or (caar (sqlite-select db (format "SELECT COUNT(*) FROM %s%s" from where-sql) args))
                      0))))
    (cons rows total)))

(defun romacs-mail-api-iso-date (unix-seconds)
  "Format UNIX-SECONDS as an ISO-8601 timestamp string, or `:null'."
  (if (numberp unix-seconds)
      (format-time-string "%Y-%m-%dT%H:%M:%S%z" (seconds-to-time unix-seconds))
    :null))

(defun romacs-mail-api-linked (object)
  "Add a citation to OBJECT only when it names a stable message."
  (when-let* ((link (or (romacs-mail-link (gethash "message" object))
                        (romacs-mail-link (gethash "thread" object)))))
    (puthash "link" link object))
  object)

(defun romacs-mail-api-plist-json (plist)
  "Convert keyword PLIST to a JSON hash table, mapping nil to `:null'."
  (let ((obj (romacs-rpc-object)))
    (cl-loop for (k v) on plist by #'cddr
             when (keywordp k)
             do (puthash (substring (symbol-name k) 1) (if (null v) :null v) obj))
    obj))

(defun romacs-mail-api-merge-accounts (status-res)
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
                 (romacs-rpc-object
                  "name" name "address" (or (plist-get plist :address) "")
                  "display" (or (plist-get plist :name) "")
                  "maildir" (romacs-mail-account-maildir name (plist-get plist :maildir) romacs-mail-root)
                  "can_send" (if (romacs-mail-account-get plist :smtp) t :false)
                  "can_sync" (if (romacs-mail-account-get plist :imap) t :false)
                  "state" (or (and (hash-table-p st) (gethash "state" st)) "idle")
                  "error" (or (and (hash-table-p st) (gethash "error" st)) :null)
                  "last" (or last :null)
                  "last_iso" (romacs-mail-api-iso-date last))))
             romacs-mail-accounts))))

(defun romacs-mail-api-saved-searches ()
  "Return configured `romacs-mail-saved-searches' as a JSON vector."
  (vconcat
   (mapcar (lambda (entry)
             (romacs-rpc-object
              "name" (or (plist-get entry :name) "")
              "query" (or (plist-get entry :query) "")
              "key" (or (plist-get entry :key) :null)))
           romacs-mail-saved-searches)))

(defun romacs-mail-api-format-thread (raw &optional hit)
  "Format SQLite thread row RAW and optional HIT hash table as a JSON object."
  (let* ((newest (nth 1 raw))
         (tags (vconcat (split-string (or (nth 6 raw) "") " " t)))
         (obj (romacs-rpc-object
               "thread" (nth 8 raw)
               "seen" (romacs-mail-api-seen (json-parse-string (nth 9 raw)))
               "date" newest
               "date_iso" (romacs-mail-api-iso-date newest)
               "subject" (or (nth 2 raw) "")
               "authors" (or (nth 3 raw) "")
               "total" (or (nth 4 raw) 0)
               "unread" (or (nth 5 raw) 0)
               "tags" tags
               "has_attachment" (if (and (integerp (nth 7 raw)) (> (nth 7 raw) 0)) t :false))))
    (when (hash-table-p hit)
      (puthash "hit"
               (romacs-mail-api-linked
                (romacs-rpc-object
                 "message" (or (gethash "mail" hit) :null)
                 "author" (or (gethash "author" hit) :null)
                 "snippet" (or (gethash "snippet" hit) :null)))
               obj))
    (romacs-mail-api-linked obj)))

(defun romacs-mail-api-format-tree-row (row &optional match-map)
  "Format daemon `tree' ROW hash table as JSON, noting MATCH-MAP hits."
  (let* ((name (gethash "mail" row))
         (date (gethash "date" row))
         (obj (romacs-rpc-object
               "message" name
               "parent" (gethash "parent" row)
               "depth" (or (gethash "depth" row) 0)
               "name" (or (gethash "name" row) "")
               "from" (or (gethash "from" row) "")
               "date" date
               "date_iso" (romacs-mail-api-iso-date date)
               "tags" (or (gethash "tags" row) [])
               "subject" (or (gethash "subject" row) "")
               "subject_changed" (if (eq (gethash "subject_changed" row) t) t :false)
               "snippet" (or (gethash "snippet" row) ""))))
    (when (hash-table-p match-map)
      (let ((m (gethash name match-map)))
        (puthash "matched" (if m t :false) obj)
        (when (and (hash-table-p m) (stringp (gethash "snippet" m)))
          (puthash "match_snippet" (gethash "snippet" m) obj))))
    (romacs-mail-api-linked obj)))

(defun romacs-mail-api-format-message (msg max-chars data)
  "Format daemon MSG with decoded DATA as JSON, capping its body at MAX-CHARS."
  (let* ((full (replace-regexp-in-string "\r\n?" "\n" (plist-get data :text) t t))
         (len (length full))
         (truncated (> len max-chars))
         (body (if truncated (substring full 0 max-chars) full))
         (date (gethash "date" msg))
         (sig-status (plist-get data :sig-status))
         (sig-info (plist-get data :sig-info))
         (obj (romacs-rpc-object
               "message" (gethash "mail" msg)
               "date" date
               "date_iso" (romacs-mail-api-iso-date date)
               "from" (or (gethash "from" msg) "")
               "to" (or (gethash "to" msg) "")
               "cc" (or (gethash "cc" msg) "")
               "subject" (or (gethash "subject" msg) "")
               "tags" (or (gethash "tags" msg) [])
               "encrypted" (if (eq (gethash "encrypted" msg) t) t :false)
               "signed" (if (eq (gethash "signed" msg) t) t :false)
               "attachments" (or (gethash "attachments" msg) [])
               "body" body
               "body_length" len
               "body_truncated" (if truncated t :false))))
    (when (and sig-status (not (eq sig-status 'unknown)))
      (puthash "sig_status" (symbol-name sig-status) obj))
    (when (and (stringp sig-info) (not (string-empty-p sig-info)))
      (puthash "sig_info" sig-info obj))
    (romacs-mail-api-linked obj)))

(provide 'romacs-mail-api-query)
;;; romacs-mail-api-query.el ends here
