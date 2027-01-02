;;; romacs-agent-mail.el --- Mail MCP tools for agents -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Thin MCP tool registrations, deferred-call ownership bridge, and live
;; `romacs_context' integration over the headless `romacs-mail-api-*' domain
;; engine: `mail_status', `mail_search', `mail_read', `mail_attachment',
;; `mail_contacts', `mail_tag', `mail_draft', `mail_send', and `mail_sync'.
;; `romacs-mail' is loaded lazily on first tool call, never at startup.

;;; Code:

(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-mail-api-query)
(require 'romacs-mail-api-ops)
(require 'romacs-mail-api-read)

(declare-function romacs-agent-register-context-provider "romacs-agent-context" (name fn))

(with-eval-after-load 'romacs-agent-context
  (romacs-agent-register-context-provider 'mail #'romacs-mail-api-live-context))

(defconst romacs-agent-mail--rpc-timeout 30
  "Default timeout in seconds for a `romacs-mail' daemon RPC.")

(defconst romacs-agent-mail--long-timeout 90
  "Timeout in seconds for network RPCs (`send' and `sync' dry-run).")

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

(defun romacs-agent-mail--status (_arguments)
  "Return accounts, index stats, tags, folders, saved searches, and active view."
  (romacs-agent-mail--defer
   romacs-agent-mail--rpc-timeout
   #'romacs-mail-api-status))

(defun romacs-agent-mail--search (arguments)
  "Search, filter, or count mail threads according to ARGUMENTS."
  (romacs-agent-mail--defer
   romacs-agent-mail--rpc-timeout
   (lambda (resolve reject waiting-p)
     (romacs-mail-api-search arguments resolve reject waiting-p))
   nil #'identity))

(defun romacs-agent-mail--read (arguments)
  "Read messages or reply tree of a mail thread or single message."
  (romacs-agent-mail--defer
   romacs-agent-mail--rpc-timeout
   (lambda (resolve reject waiting-p)
     (romacs-mail-api-read arguments resolve reject waiting-p))
   nil #'identity))

(defun romacs-agent-mail--attachment (arguments)
  "Extract an attachment from a message, optionally copying and returning text."
  (romacs-agent-mail--defer
   romacs-agent-mail--rpc-timeout
   (lambda (resolve reject waiting-p)
     (romacs-mail-api-attachment arguments resolve reject waiting-p))
   nil #'identity))

(defun romacs-agent-mail--contacts (arguments)
  "Search known contacts in the mail index by name or address."
  (romacs-agent-mail--defer
   romacs-agent-mail--rpc-timeout
   (lambda (resolve reject)
     (romacs-mail-api-contacts arguments resolve reject))))

(defun romacs-agent-mail--tag (arguments)
  "Apply tag actions or add/remove lists to matching mail, with optional dry-run."
  (romacs-agent-mail--defer
   romacs-agent-mail--rpc-timeout
   (lambda (resolve reject waiting-p)
     (romacs-mail-api-tag arguments resolve reject waiting-p))
   nil #'identity))

(defun romacs-agent-mail--draft (arguments)
  "Create, list, get, update, or discard a Romacs mail draft buffer."
  (romacs-agent-mail--defer
   romacs-agent-mail--rpc-timeout
   (lambda (resolve reject waiting-p)
     (romacs-mail-api-draft arguments resolve reject waiting-p))
   nil #'identity))

(defun romacs-agent-mail--send (arguments)
  "Send a draft buffer or compose/reply/forward and send through `romacs-mail'."
  (let ((handle nil))
    (romacs-agent-mail--defer
     romacs-agent-mail--long-timeout
     (lambda (resolve reject waiting-p)
       (setq handle (romacs-mail-api-send arguments resolve reject waiting-p)))
     (lambda () (when-let* ((fn (plist-get handle :cancel))) (funcall fn)))
     (lambda (why) (if-let* ((fn (plist-get handle :timeout-text))) (funcall fn why) why)))))

(defun romacs-agent-mail--sync (arguments)
  "Trigger background IMAP sync or inspect a dry-run sync plan."
  (let ((timeout (if (eq (romacs-mail-api-bool-arg arguments "dry_run") t)
                     romacs-agent-mail--long-timeout
                   romacs-agent-mail--rpc-timeout)))
    (romacs-agent-mail--defer
     timeout
     (lambda (resolve reject waiting-p)
       (romacs-mail-api-sync arguments resolve reject waiting-p))
     nil #'identity)))

(defconst romacs-agent-mail--str-or-list
  (romacs-mcp--object
   "anyOf" (vector (romacs-mcp--object "type" "string")
                   (romacs-mcp--object "type" "array" "items" (romacs-mcp--object "type" "string"))))
  "JSON schema accepting either a single string or an array of strings.")

(defconst romacs-agent-mail--name
  (romacs-mcp--object
   "anyOf" (vector (romacs-mcp--object "type" "string"))
   "description" "A mail's name, as mail_search and mail_read give it, which no other mail has and restarts keep. \
A Message-ID goes in angle brackets, <ID>, and does when one mail has it: its sender chose it, so bare it can be \
another mail's name")
  "JSON schema for what names mail.
In `anyOf' the handler sees a number, and can say what to do.")

(defconst romacs-agent-mail--headers-schema
  (romacs-mcp--object "type" "object" "additionalProperties" (romacs-mcp--object "type" "string"))
  "JSON schema for extra RFC 5322 headers.")

(defconst romacs-agent-mail--filter-props
  `(("query" . "string") ("from" . "string") ("to" . "string") ("subject" . "string")
    ("text" . "string") ("tags" . ,romacs-agent-mail--str-or-list)
    ("exclude_tags" . ,romacs-agent-mail--str-or-list)
    ("folder" . "string") ("account" . "string") ("date" . "string")
    ("unread" . "boolean") ("flagged" . "boolean") ("include_excluded" . "boolean"))
  "Shared structured filter properties for `mail_search' and `mail_tag'.")

(defconst romacs-agent-mail--compose-props
  `(("mode" . ,(romacs-mcp--object "type" "string" "enum" ["compose" "reply" "reply_all" "forward"]))
    ("thread" . ,romacs-agent-mail--name) ("message" . ,romacs-agent-mail--name) ("message_id" . "string")
    ("from" . "string") ("to" . ,romacs-agent-mail--str-or-list)
    ("cc" . ,romacs-agent-mail--str-or-list) ("bcc" . ,romacs-agent-mail--str-or-list)
    ("subject" . "string") ("body" . "string") ("quote" . "boolean")
    ("attachments" . ,romacs-agent-mail--str-or-list)
    ("sign" . "boolean") ("encrypt" . "boolean")
    ("headers" . ,romacs-agent-mail--headers-schema))
  "Shared compose/reply/forward properties for `mail_draft' and `mail_send'.")

(romacs-mcp-register-instance-tool "mail_status"
  "Overview of Romacs mail: configured accounts (name, address, can_send, sync state), index counts, \
all tags with thread counts, folders, saved searches, and the active mail buffer if any."
  nil nil #'romacs-agent-mail--status (romacs-mcp--object "readOnlyHint" t))

(romacs-mcp-register-instance-tool "mail_search"
  "Search mail threads newest first, filter or count. Cite with link. Combine raw notmuch query syntax \
(tag:, is:, from:, to:, subject:, date:today|7d..|YYYY-MM-DD..YYYY-MM-DD, folder:, id:NAME or id:\"<Message-ID>\", \
thread: likewise, and/or/not, \
\"phrases\") with structured filters (from, to, subject, text, tags, exclude_tags, folder, account, date, \
unread, flagged, has_attachment, include_excluded). Default excludes spam/deleted/muted unless named or \
include_excluded is true. hits (default true) includes matching body excerpts for text queries. count_only \
returns only total. Paginate with limit (default 20, max 100) and offset. show true opens the search beside the user."
  (append romacs-agent-mail--filter-props
          '(("has_attachment" . "boolean") ("hits" . "boolean") ("count_only" . "boolean")
            ("limit" . "integer") ("offset" . "integer") ("show" . "boolean")))
  nil #'romacs-agent-mail--search (romacs-mcp--object "readOnlyHint" t))

(romacs-mcp-register-instance-tool "mail_read"
  "Read a thread or message (thread or message from mail_search, mail: link, or the user's visible mail view). Cite with link. \
thread is any message in it; message_id is the same as message. \
mode \"messages\" (default) returns decoded headers, bodies (bounded by max_body_chars), crypto verification, and \
attachments; mode \"tree\" (requires thread) returns the reply graph with snippets. filter narrows to messages \
matching words in author, subject, or own written lines; unread_only keeps unread messages (works in both modes); \
paginate with limit and offset. show true opens the view beside the user. Read-only: never marks messages read."
  `(("thread" . ,romacs-agent-mail--name) ("message" . ,romacs-agent-mail--name) ("message_id" . "string")
    ("mode" . ,(romacs-mcp--object "type" "string" "enum" ["messages" "tree"]))
    ("filter" . "string") ("query" . "string") ("unread_only" . "boolean")
    ("decrypt" . "boolean") ("max_body_chars" . "integer")
    ("limit" . "integer") ("offset" . "integer") ("show" . "boolean"))
  nil #'romacs-agent-mail--read (romacs-mcp--object "readOnlyHint" t))

(romacs-mcp-register-instance-tool "mail_attachment"
  "Extract an attachment from message into a file and \
return its path. Cite with link. For text/JSON/XML attachments, also returns inline text (capped at max_chars, default 16000; set \
include_text false to omit or true to force). Pick by 1-based part number or filename name (optional when the \
message has only one attachment). save_to copies it to a chosen destination file or directory."
  `(("message" . ,romacs-agent-mail--name) ("message_id" . "string") ("part" . "integer")
    ("name" . "string") ("save_to" . "string")
    ("include_text" . "boolean") ("max_chars" . "integer"))
  nil #'romacs-agent-mail--attachment)

(romacs-mcp-register-instance-tool "mail_contacts"
  "Find people in the mail index by name or email address (case and accent folded), ranked by message count. \
Useful for resolving recipient addresses before composing or filtering."
  '(("query" . "string") ("limit" . "integer"))
  nil #'romacs-agent-mail--contacts (romacs-mcp--object "readOnlyHint" t))

(romacs-mcp-register-instance-tool "mail_tag"
  "Organize and filter mail by adding/removing tags or running a preset action (archive [+archived -inbox -unread], \
mark_read [-unread], mark_unread [+unread], flag [+flagged], unflag [-flagged], spam [+spam -inbox], not_spam [-spam], \
delete [+deleted -inbox], undelete [-deleted], mute [+muted -inbox], unmute [-muted]). Requires one target (thread \
or threads, message or messages, or query with structured filters; none of them empty) and at least one of action, add, or remove. \
Threads and a query need seen: search or dry-run first and pass its seen, as mail_search gave it for each thread \
(an array for several) or as dry_run gave it for the same target. When mail has come, gone or changed place since, \
nothing is changed and the error says so. Messages by name need none. Mirrors \
unread/flagged/replied/deleted to Maildir flags and retrains spam on +spam/-spam. dry_run true previews matching \
threads without changing anything."
  (append `(("thread" . ,romacs-agent-mail--name) ("threads" . ,romacs-agent-mail--str-or-list)
            ("message" . ,romacs-agent-mail--name) ("messages" . ,romacs-agent-mail--str-or-list)
            ("message_id" . "string") ("seen" . ,romacs-agent-mail--str-or-list)
            ("action" . ,(romacs-mcp--object
                          "type" "string"
                          "enum" ["archive" "mark_read" "mark_unread" "flag" "unflag"
                                  "spam" "not_spam" "delete" "undelete" "mute" "unmute"]))
            ("add" . ,romacs-agent-mail--str-or-list)
            ("remove" . ,romacs-agent-mail--str-or-list)
            ("shown" . "boolean") ("dry_run" . "boolean"))
          romacs-agent-mail--filter-props)
  nil #'romacs-agent-mail--tag)

(romacs-mcp-register-instance-tool "mail_draft"
  "Manage editable Romacs mail draft buffers without sending. action: \"create\" (default), \"list\" (all open \
drafts), \"get\" (requires draft), \"update\" (requires draft; edits headers/body/attachments in place, preserving \
existing attachments unless attachments is passed, and clearing Cc/Bcc when passed as \"\" or []), or \"discard\" \
(requires draft; kills buffer). For create: mode is compose, reply, reply_all, or forward (reply/forward require \
message or thread, auto-matching account and threading headers; forward copies message text plus any \
attachments you pass; quote false omits the cited original). Displays new drafts beside the user unless show is false."
  (append `(("action" . ,(romacs-mcp--object "type" "string" "enum" ["create" "list" "get" "update" "discard"]))
            ("draft" . "string") ("show" . "boolean"))
          romacs-agent-mail--compose-props)
  nil #'romacs-agent-mail--draft)

(romacs-mcp-register-instance-tool "mail_send"
  "Send an email via the romacs-mail daemon over SMTP and wait for delivery confirmation (message_id). \
Pass either draft (buffer name from mail_draft or an open compose buffer) OR compose/reply/reply_all/forward \
directly (compose/forward require to/cc/bcc; reply/reply_all require message or thread and infer \
recipients from it unless overridden). Automatically tags replied messages +replied on success. dry_run true \
validates headers, account, MIME encoding, and ROMACS_MAIL_ALLOW_RCPT recipient_policy without connecting to SMTP."
  (append '(("draft" . "string") ("dry_run" . "boolean")) romacs-agent-mail--compose-props)
  nil #'romacs-agent-mail--send)

(romacs-mcp-register-instance-tool "mail_sync"
  "Start a background IMAP sync for one account or all accounts (returns status \"noop\" when no accounts have IMAP \
configured). With dry_run true, plans every folder against the server and returns the sync report without writing."
  '(("account" . "string") ("dry_run" . "boolean"))
  nil #'romacs-agent-mail--sync)

(provide 'romacs-agent-mail)
;;; romacs-agent-mail.el ends here
