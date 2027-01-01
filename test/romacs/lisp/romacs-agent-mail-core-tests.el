;;; romacs-agent-mail-core-tests.el --- What the mail tools answer and promise -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Which mail one answer holds, what the mail tools tell a client of
;; themselves, and what one gets through MCP's own dispatch.  No daemon runs:
;; each test plays its part.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state)
  (require 'romacs-mail-buffer-test-support "mail/romacs-mail-buffer-test-support"))
(require 'romacs-agent)
(require 'romacs-mail)
(require 'romacs-mail-bridge)

(defvar romacs-mcp--deferred)

(defconst romacs-agent-mail-core-tests--tools
  (let ((filters '("query" "from" "to" "subject" "text" "tags:list" "exclude_tags:list" "folder" "account" "date"
                   "unread:boolean" "flagged:boolean" "include_excluded:boolean"))
        (draft '("mode:compose|reply|reply_all|forward" "thread" "message" "message_id" "from" "to:list" "cc:list" "bcc:list"
                 "subject" "body" "quote:boolean" "attachments:list" "sign:boolean" "encrypt:boolean" "headers:object")))
    `(("mail_attachment" nil "message" "message_id" "part:integer" "name" "save_to" "include_text:boolean" "max_chars:integer")
      ("mail_contacts" t "query" "limit:integer")
      ("mail_draft" nil "action:create|list|get|update|discard" "draft" "show:boolean" ,@draft)
      ("mail_read" t "thread" "message" "message_id" "mode:messages|tree" "filter" "query" "unread_only:boolean"
       "decrypt:boolean" "max_body_chars:integer" "limit:integer" "offset:integer" "show:boolean")
      ("mail_search" t ,@filters "has_attachment:boolean" "hits:boolean" "count_only:boolean" "limit:integer" "offset:integer"
       "show:boolean")
      ("mail_send" nil "draft" "dry_run:boolean" ,@draft)
      ("mail_status" t)
      ("mail_sync" nil "account" "dry_run:boolean")
      ("mail_tag" nil "thread" "threads:list" "message" "messages:list" "message_id" "seen:list"
       "action:archive|mark_read|mark_unread|flag|unflag|spam|not_spam|delete|undelete|mute|unmute"
       "add:list" "remove:list" "shown:boolean" "dry_run:boolean" ,@filters)))
  "The mail tools as a client is told of them: (NAME READ-ONLY ARGUMENT...).
An ARGUMENT that is no string has its type or choices after a colon.")

(defun romacs-agent-mail-core-tests--table (&rest pairs)
  "The JSON object of PAIRS."
  (apply #'romacs-mcp--object pairs))

(defmacro romacs-agent-mail-core-tests--with-daemon (daemon &rest body)
  "Run BODY with DAEMON, a function of METHOD, PARAMS and REPLY, asked for mail.
A session in use is refused: its own requests would come here, and those of
the test to what it has on a failed call."
  (declare (indent 1) (debug t))
  `(romacs-mail-test-buffers--excursion
     (let ((romacs-mail-accounts '(("Work" :address "me@example.org" :smtp "smtp.example.org:587")))
           (romacs-mail-saved-searches nil) (romacs-mail--conn nil)
           (romacs-mcp--active nil) (romacs-mcp--deferred nil)
           (timer-list nil) (timer-idle-list nil))
       (cl-letf (((symbol-function 'romacs-mail-request)
                  (lambda (method params &optional reply _admit) (funcall ,daemon method params reply)))
                 ((symbol-function 'romacs-mail-view-context) #'ignore))
         ,@body))))

(defun romacs-agent-mail-core-tests--dispatch (name &rest arguments)
  "What MCP's dispatch makes of the tool NAME with ARGUMENTS, for a new client."
  (romacs-mcp--call (romacs-mcp--object "name" name "arguments" (apply #'romacs-mcp--object arguments)) t))

(defun romacs-agent-mail-core-tests--text (envelope)
  "The text of ENVELOPE, a tool's answer."
  (gethash "text" (aref (gethash "content" envelope) 0)))

(defun romacs-agent-mail-core-tests--answer (name &rest arguments)
  "The JSON a client reads of the tool NAME with ARGUMENTS, answered at once."
  (let ((envelope (apply #'romacs-agent-mail-core-tests--dispatch name arguments)))
    (should (eq :false (gethash "isError" envelope)))
    (json-parse-string (romacs-agent-mail-core-tests--text envelope))))

;;; Which mail

(ert-deftest romacs-agent-mail-core-pages-count-what-was-kept ()
  "Rows are kept first and paged then, and no table is not an empty one."
  (let* ((rows (mapcar (lambda (row) (romacs-mcp--object "mail" (car row) "tags" (cdr row)))
                       '(("a" . ["unread"]) ("b" . ["inbox"]) ("c" . ["inbox" "unread"]) ("d" . ["unread"]) ("e" . []))))
         (names (lambda (&rest names)
                  (let ((table (make-hash-table :test #'equal)))
                    (dolist (name names table) (puthash name t table)))))
         (page (lambda (&rest how)
                 (pcase-let ((`(,page . ,rest) (apply #'romacs-agent-mail-core-page rows how)))
                   (cons (mapcar (lambda (row) (gethash "mail" row)) page) rest)))))
    (pcase-dolist (`(,named ,unread ,offset ,limit ,expected)
                   `((nil nil 0 2 (("a" "b") 5 2))
                     (nil nil 3 2 (("d" "e") 5 :null))
                     (nil nil 9 2 (nil 5 :null))
                     (nil t 1 1 (("c") 3 2))
                     (,(funcall names "b" "c" "d") nil 1 1 (("c") 3 2))
                     (,(funcall names "b" "c" "d") t 0 9 (("c" "d") 2 :null))
                     (,(funcall names) nil 0 9 (nil 0 :null))))
      (ert-info ((format "unread %s from %d" unread offset))
        (should (equal expected (funcall page named unread offset limit)))))))

(ert-deftest romacs-agent-mail-core-a-query-marks-a-tree-and-a-filter-cuts-it ()
  "Rows a query does not match stay, marked so.  Those without a filter's words go."
  (romacs-agent-mail-core-tests--with-daemon
      (lambda (method _params reply)
        (funcall reply
                 (pcase method
                   ("tree" (romacs-mcp--object
                            "thread" 7 "matches" [2]
                            "rows" (vconcat (mapcar (lambda (id) (romacs-mcp--object "id" id "mail" (format "m%d@example.org" id)
                                                                                    "parent" (if (= id 1) :null 1)
                                                                                    "snippet" "Text." "tags" []))
                                                    '(1 2 3)))))
                   ("filter" (romacs-mcp--object "matches" (vector (romacs-mcp--object "mail" "m3@example.org" "snippet" "Found.")))))
                 nil))
    (let* ((read (lambda (&rest more)
                   (apply #'romacs-agent-mail-core-tests--answer "mail_read"
                          "thread" "m1@example.org" "mode" "tree" more)))
           (rows (lambda (answer &rest fields)
                   (mapcar (lambda (row) (mapcar (lambda (field) (gethash field row)) fields)) (gethash "rows" answer))))
           (marked (funcall read "query" "subject:plans" "limit" 2))
           (cut (funcall read "query" "subject:plans" "filter" "found")))
      (should (equal '(("m1@example.org" :false) ("m2@example.org" t)) (funcall rows marked "message" "matched")))
      (should (equal '(3 2) (list (gethash "total" marked) (gethash "next_offset" marked))))
      (should (equal '(("m3@example.org" t "Found.")) (funcall rows cut "message" "matched" "match_snippet")))
      (should (equal '(1 :null) (list (gethash "total" cut) (gethash "next_offset" cut)))))))

(ert-deftest romacs-agent-mail-core-each-mode-holds-a-page-to-its-own-limit ()
  "A page has as many mails as its mode allows, and the next goes on after it."
  (romacs-agent-mail-core-tests--with-daemon
      (lambda (method _params reply)
        (let ((mails (vconcat (mapcar (lambda (id) (romacs-mcp--object "id" id "mail" (format "m%d@example.org" id)
                                                                       "parent" :null "snippet" "Text." "body" "Text." "tags" []))
                                      (number-sequence 1 250)))))
          (funcall reply (romacs-mcp--object "thread" 7 (if (equal method "tree") "rows" "messages") mails) nil)))
    (pcase-dolist (`(,mode ,rows ,given ,limit)
                   '(("tree" "rows" nil 50) ("tree" "rows" 0 1) ("tree" "rows" 101 101) ("tree" "rows" 201 200)
                     ("messages" "messages" nil 20) ("messages" "messages" 0 1)
                     ("messages" "messages" 101 100) ("messages" "messages" 201 100)))
      (ert-info ((format "%s, limit %s" mode given))
        (cl-flet ((page (offset)
                    (let ((answer (apply #'romacs-agent-mail-core-tests--answer "mail_read" "thread" "m1@example.org"
                                         "mode" mode "offset" offset (and given (list "limit" given)))))
                      (list (gethash "limit" answer) (gethash "total" answer) (gethash "next_offset" answer)
                            (mapcar (lambda (row) (gethash "message" row)) (gethash rows answer)))))
                  (names (from to) (mapcar (lambda (id) (format "m%d@example.org" id)) (number-sequence from to))))
          (should (equal (list limit 250 limit (names 1 limit)) (page 0)))
          (let ((end (min 250 (* 2 limit))))
            (should (equal (list limit 250 (if (= end 250) :null end) (names (1+ limit) end)) (page limit)))))))))

;;; What a client is told

(defun romacs-agent-mail-core-tests--argument (name schema)
  "The argument NAME of SCHEMA as `romacs-agent-mail-core-tests--tools' has it."
  (let ((type (cond ((gethash "enum" schema) (string-join (gethash "enum" schema) "|"))
                    ((length= (gethash "anyOf" schema) 2) "list")
                    ((gethash "anyOf" schema) (gethash "type" (aref (gethash "anyOf" schema) 0)))
                    (t (gethash "type" schema)))))
    (if (equal type "string") name (concat name ":" type))))

(ert-deftest romacs-agent-mail-core-tools-are-described ()
  "A client is told each mail tool once, all it takes, and whether it only reads."
  ;; Clients of the session that runs this are not told that its tools changed.
  (let* ((romacs-mcp--peers nil) (romacs-mcp--catalog-cache nil) (romacs-mcp-full-access t)
         (tools (append (romacs-mcp--tool-list) nil)) (names (mapcar (lambda (tool) (gethash "name" tool)) tools))
         (mail (cl-remove-if-not (lambda (tool) (string-prefix-p "mail_" (gethash "name" tool))) tools)))
    (should (equal names (seq-uniq names)))
    (should (equal (mapcar #'car romacs-agent-mail-core-tests--tools) (mapcar (lambda (tool) (gethash "name" tool)) mail)))
    (cl-loop
     for tool in mail for (name read-only . arguments) in romacs-agent-mail-core-tests--tools
     for schema = (gethash "inputSchema" tool) for notes = (gethash "annotations" tool)
     do (ert-info (name :prefix "Tool: ")
          (should (equal '("object" :false []) (mapcar (lambda (key) (gethash key schema)) '("type" "additionalProperties" "required"))))
          (should (equal (cons "instance" arguments)
                         (cl-loop for key being the hash-keys of (gethash "properties" schema) using (hash-values value)
                                  collect (romacs-agent-mail-core-tests--argument key value))))
          (should (eq read-only (and notes (gethash "readOnlyHint" notes))))))))

(ert-deftest romacs-agent-mail-core-calls-wait-as-long-as-their-work-takes ()
  "A call that reaches a mail server gets longer, and one meant for another
Romacs asks for nothing."
  (let ((asked 0))
    (romacs-agent-mail-core-tests--with-daemon (lambda (&rest _) (cl-incf asked) nil)
      (pcase-dolist (`(,seconds ,name . ,arguments)
                     '((30 "mail_status") (30 "mail_search" "query" "*") (30 "mail_read" "thread" "a@example.org")
                       (30 "mail_attachment" "message" "a@example.org") (30 "mail_contacts")
                       (30 "mail_tag" "message" "a@example.org" "action" "flag")
                       (30 "mail_draft" "mode" "reply" "message" "a@example.org")
                       (90 "mail_send" "mode" "reply" "message" "a@example.org")
                       (30 "mail_sync" "account" "Work") (90 "mail_sync" "account" "Work" "dry_run" t)))
        (ert-info ((format "%s %S" name arguments))
          (setq asked 0)
          (let ((refused (apply #'romacs-agent-mail-core-tests--dispatch name "instance" "another" arguments)))
            (should (eq t (gethash "isError" refused)))
            (should (string-prefix-p "Romacs instance mismatch" (romacs-agent-mail-core-tests--text refused)))
            (should (zerop asked)))
          (let* ((from (float-time))
                 (call (apply #'romacs-agent-mail-core-tests--dispatch name arguments))
                 (to (float-time)))
            (should (eq 'romacs-mcp--deferred (car call)))
            (funcall (nth 4 call))
            (should (> asked 0))
            (should (<= (+ from seconds) (nth 2 call) (+ to seconds)))))))))

(ert-deftest romacs-agent-mail-core-answers-keep-json-s-nothings-apart ()
  "What the daemon leaves out reaches a client as null, false or an empty
array, and what it refuses as an error with its kind."
  (romacs-agent-mail-core-tests--with-daemon (lambda (_method _params reply) (funcall reply (romacs-mcp--object) nil))
    (let* ((status (romacs-agent-mail-core-tests--answer "mail_status"))
           (account (aref (gethash "accounts" status) 0)))
      (should (equal '(:null [] [] [] :null)
                     (mapcar (lambda (key) (gethash key status)) '("index" "tags" "folders" "saved_searches" "view"))))
      (should (equal '(t :false "idle" :null)
                     (mapcar (lambda (key) (gethash key account)) '("can_send" "can_sync" "state" "error")))))
    (should (equal [] (gethash "contacts" (romacs-agent-mail-core-tests--answer "mail_contacts" "query" "nobody")))))
  (romacs-agent-mail-core-tests--with-daemon
      (lambda (_method _params reply) (funcall reply nil (romacs-mail--error "query" "No such term")))
    (let ((refused (romacs-agent-mail-core-tests--dispatch "mail_search" "query" "nope:")))
      (should (equal '(t "complete" "No such term (query)")
                     (list (gethash "isError" refused) (gethash "resultType" refused)
                           (romacs-agent-mail-core-tests--text refused)))))))

(provide 'romacs-agent-mail-core-tests)
;;; romacs-agent-mail-core-tests.el ends here
