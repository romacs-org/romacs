;;; romacs-agent-mail-tests.el --- Tests for agent mail MCP tools -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Unit and real-daemon end-to-end ERT tests for `romacs-agent-mail':
;; structured query composition, tag presets, schema validation, chat row
;; renderers, live `romacs_context' integration, search/filter/hits/paging,
;; tree/messages reading, attachment extraction, contacts, bulk tagging with
;; dry_run, draft creation, dry_run send, allowlist refusal, and `+replied'
;; tagging on reply send.

;;; Code:

(require 'ert)
(require 'ert-x)
(require 'cl-lib)
(require 'json)
(require 'romacs-mcp)
(require 'romacs-agent-context)
(require 'romacs-agent-rows)
(require 'romacs-agent-mail)
(require 'romacs-agent-mail-rows)
(require 'romacs-test-socket)
(let ((load-path (cons (expand-file-name "mail" (file-name-directory (or load-file-name buffer-file-name))) load-path)))
  (require 'romacs-mail-daemon-test-support)
  (require 'romacs-mail-desktop-test-support))

(defvar romacs-mail-send--last-failed)
(defvar romacs-mail-program)
(defvar romacs-mail-root)
(defvar romacs-mail-ignore)
(defvar romacs-mail-readonly)
(defvar romacs-mail-accounts)
(defvar romacs-mail--conn)
(declare-function romacs-mail--error "romacs-mail" (kind message))
(declare-function romacs-mail--ready "romacs-mail" (conn))
(defvar romacs-mail--was-connected)
(defvar message-confirm-send)
(defvar message-kill-buffer-on-exit)
(declare-function romacs-mail-compose "romacs-mail-send" (&optional to subject other-headers continue switch-function yank-action send-actions return-action))
(declare-function message-goto-body "message" (&optional interactive))
(declare-function message-send "message" (&optional arg))
(declare-function message-send-and-exit "message" (&optional arg))
(declare-function romacs-mail-unsaved-dir "romacs-mail" ())
(declare-function romacs-mail-connect "romacs-mail" ())
(declare-function romacs-mail-connected-p "romacs-mail" ())
(declare-function romacs-mail-disconnect "romacs-mail" ())

;;; Helpers

(defun romacs-agent-mail-tests--wait (pred &optional timeout)
  "Pump process output and timers until PRED returns non-nil or TIMEOUT elapses."
  (let ((deadline (+ (float-time) (or timeout 5.0))))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (accept-process-output nil 0.02)
      (sleep-for 0.01)))
  (funcall pred))

(defun romacs-agent-mail-tests--call (name args)
  "Call MCP tool NAME with hash table ARGS, driving deferred polls to completion.
Returns (OK . PARSED-OR-ERROR-STRING)."
  (let* ((tool (alist-get name romacs-mcp-tools nil nil #'equal))
         (_ (unless tool (error "Unregistered tool %s" name)))
         (schema (plist-get tool :schema))
         (handler (plist-get tool :handler)))
    (romacs-mcp--arguments schema args)
    (condition-case err
        (let ((raw (funcall handler args)))
          (if (eq (car-safe raw) 'romacs-mcp--deferred)
              (let ((poll (nth 1 raw))
                    (cleanup (nth 3 raw))
                    (done nil)
                    (failed nil)
                    (deadline (+ (float-time) 10.0)))
                (unwind-protect
                    (progn
                      (while (and (not done) (< (float-time) deadline))
                        (condition-case perr
                            (setq done (funcall poll))
                          ((error quit)
                           (setq failed (error-message-string perr)
                                 done (list failed))))
                        (unless done
                          (accept-process-output nil 0.02)
                          (sleep-for 0.01)))
                      (cond
                       (failed (cons nil failed))
                       (done (cons t (car done)))
                       (t (cons nil "Deferred tool call timed out"))))
                  (when (functionp cleanup) (funcall cleanup))))
            (cons t raw)))
      ((error quit) (cons nil (error-message-string err))))))

(defun romacs-agent-mail-tests--write-msg (root rel-dir name content)
  "Write RFC 5322 CONTENT to ROOT/REL-DIR/NAME."
  (let ((dir (expand-file-name rel-dir root)))
    (make-directory dir t)
    (let ((path (expand-file-name name dir)))
      (with-temp-file path
        (set-buffer-multibyte nil)
        (insert content))
      path)))

(defun romacs-agent-mail-tests--seed-maildir (root)
  "Populate scratch Maildir ROOT with diverse test threads and attachments."
  (romacs-agent-mail-tests--write-msg
   root "Work/Inbox/cur" "1000.1:2,"
   (concat "Message-ID: <am-root-1@example.org>\r\n"
           "From: Alice Smith <alice@example.org>\r\n"
           "To: Me <me@example.org>\r\n"
           "Subject: Q4 Invoice Review\r\n"
           "Date: Thu, 03 Dec 2026 10:00:00 +0000\r\n"
           "MIME-Version: 1.0\r\n"
           "Content-Type: multipart/mixed; boundary=\"B1\"\r\n\r\n"
           "--B1\r\n"
           "Content-Type: text/plain; charset=utf-8\r\n\r\n"
           "Hi, please review the quarterly budget invoice attached.\r\n"
           "--B1\r\n"
           "Content-Type: text/plain; name=\"invoice.txt\"\r\n"
           "Content-Disposition: attachment; filename=\"invoice.txt\"\r\n\r\n"
           "INVOICE-42 TOTAL=1200EUR\r\n"
           "--B1--\r\n"))
  (romacs-agent-mail-tests--write-msg
   root "Work/Inbox/cur" "1001.2:2,S"
   (concat "Message-ID: <am-reply-1@example.org>\r\n"
           "In-Reply-To: <am-root-1@example.org>\r\n"
           "From: Bob Jones <bob@example.org>\r\n"
           "To: Alice Smith <alice@example.org>, Me <me@example.org>\r\n"
           "Subject: Re: Q4 Invoice Review\r\n"
           "Date: Thu, 03 Dec 2026 11:30:00 +0000\r\n\r\n"
           "> Hi, please review the quarterly budget invoice attached.\r\n\r\n"
           "Looks solid from finance; approved_marker_xyz.\r\n"))
  (romacs-agent-mail-tests--write-msg
   root "Personal/Inbox/cur" "1002.3:2,SF"
   (concat "Message-ID: <am-personal-1@example.net>\r\n"
           "From: Carol <carol@example.net>\r\n"
           "To: Home <home@example.net>\r\n"
           "Subject: Weekend Hike\r\n"
           "Date: Fri, 04 Dec 2026 12:00:00 +0000\r\n\r\n"
           "Are we still meeting Saturday morning at the trailhead?\r\n")))

(defun romacs-agent-mail-tests--indexed-form (body)
  "Return the form starting the agent mail daemon and running BODY once indexed."
  `(progn
     (setq daemon-proc
           (make-process :name "romacs-agent-mail-e2e-daemon"
                         :command (list prog "serve")
                         :connection-type 'pipe :noquery t :buffer nil))
     (should (romacs-agent-mail-tests--wait (lambda () (file-exists-p sock)) 5.0))
     (romacs-mail-connect)
     (should (romacs-agent-mail-tests--wait #'romacs-mail-connected-p 5.0))
     (should (romacs-agent-mail-tests--wait
              (lambda ()
                (let ((done nil))
                  (romacs-mail-request
                   "status" (romacs-mcp--object)
                   (lambda (res _err)
                     (when (and (hash-table-p res)
                                (eql (gethash "messages" (gethash "index" res)) 3)
                                (eq (gethash "indexing" (gethash "index" res)) :null))
                       (setq done t))))
                  (romacs-agent-mail-tests--wait (lambda () done) 0.3)))
              5.0))
     ,@body))

(defmacro romacs-agent-mail-tests--with-daemon (mail-root allow-rcpt &rest body)
  "Run BODY against a real `romacs-mail serve' daemon indexing MAIL-ROOT."
  (declare (indent 2) (debug t))
  `(romacs-mail-test-buffers--excursion
     (let* ((prog (romacs-mail-e2e--program))
            (tmp (romacs-test-socket-directory "rmail-agent-e2e-"))
            (run-dir (expand-file-name "run" tmp)) (data-dir (expand-file-name "data" tmp))
            (sock (expand-file-name "romacs/services/mail.sock" run-dir))
            (process-environment
             (append (list (concat "XDG_RUNTIME_DIR=" run-dir)
                           (concat "XDG_DATA_HOME=" data-dir)
                           (concat "ROMACS_MAIL_ALLOW_RCPT=" ,allow-rcpt))
                     process-environment))
            (romacs-mail-program prog) (romacs-mail-root ,mail-root)
            (romacs-mail-ignore '(".notmuch" "bin" "git")) (romacs-mail-readonly nil)
            (romacs-mail-accounts
             '(("Work" :address "me@example.org" :name "Me"
                :maildir "Work" :smtp "127.0.0.1:1")
               ("Personal" :address "home@example.net" :name "Home"
                :maildir "Personal")))
            (romacs-mail--conn nil)
            (romacs-agent-mail--free-slots nil) (daemon-proc nil))
       (make-directory run-dir t)
       (make-directory data-dir t)
       (unwind-protect
           ,(romacs-agent-mail-tests--indexed-form body)
         (romacs-mail-disconnect)
         (when (and daemon-proc (process-live-p daemon-proc))
           (delete-process daemon-proc))
         (delete-directory tmp t)))))

;;; What names mail

(defun romacs-agent-mail-tests--ok (name &rest args)
  "The answer of the tool NAME to ARGS, which must be one."
  (pcase-let ((`(,ok . ,answer) (romacs-agent-mail-tests--call name (apply #'romacs-mcp--object args))))
    (unless ok (ert-fail answer))
    answer))

(defun romacs-agent-mail-tests--tag (&rest args)
  "The answer of `mail_tag' to ARGS with the `seen' of a dry run of them."
  (apply #'romacs-agent-mail-tests--ok "mail_tag" "seen"
         (gethash "seen" (apply #'romacs-agent-mail-tests--ok "mail_tag" "dry_run" t args)) args))

(defun romacs-agent-mail-tests--error (name &rest args)
  "The error of the tool NAME for ARGS."
  (pcase-let ((`(,ok . ,answer) (romacs-agent-mail-tests--call name (apply #'romacs-mcp--object args))))
    (should-not ok)
    answer))

(ert-deftest romacs-agent-mail-show-one-reply-and-its-thread ()
  "A reply and its thread have the same name but need different views."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (let ((here (selected-window)) (original (window-buffer))
          (reply (romacs-mail-identity-tests--name "reply"))
          (start (romacs-mail-identity-tests--name "start")))
      (romacs-agent-mail-tests--ok "mail_tag" "message" reply "action" "mark_unread")
      (should (equal '("reply") (romacs-mail-identity-tests--tagged "unread")))
      (romacs-agent-mail-tests--ok "mail_read" "message" reply "show" :false)
      (romacs-agent-mail-tests--ok "mail_read" "message" reply "show" t "offset" 1)
      (let ((data (romacs-agent-mail-tests--ok "mail_read" "message" reply "show" t "filter" "absent")))
        (should (equal [] (gethash "messages" data))))
      (romacs-agent-mail-tests--ok "mail_read" "message" start "show" t "unread_only" t)
      (romacs-agent-mail-tests--error "mail_read" "message" reply "show" t "mode" "tree")
      (romacs-agent-mail-tests--error "mail_read" "message" "gone@example.org" "show" t)
      (should (one-window-p))
      (dolist (change '(split switch))
        (save-window-excursion
          (let* ((other (and (eq change 'switch) (split-window-below)))
                 (read (romacs-agent-mail--read (romacs-mcp--object "message" reply "show" t))))
            (unwind-protect
                (progn
                  (if other (select-window other) (split-window-below))
                  (should (romacs-mail-e2e--wait (nth 1 read)))
                  (should (equal (mapcar #'window-buffer (window-list)) (list original original))))
              (funcall (nth 3 read))))))
      (dolist (field '("message" "thread" "message"))
        (let* ((one (equal field "message"))
               (data (romacs-agent-mail-tests--ok "mail_read" field (if one "<reply@example.org>" reply)
                                                  "show" t "filter" "plans text"))
               (names (if one (list reply) (list start reply))))
          (should (equal names (mapcar (lambda (m) (gethash "message" m)) (gethash "messages" data))))
          (should (eq here (selected-window)))
          (should (eq original (window-buffer here)))
          (should-not (one-window-p))
          (with-current-buffer (window-buffer (next-window here))
            (should (derived-mode-p 'romacs-mail-show-mode))
            (should (romacs-mail-e2e--wait (lambda () romacs-mail-show--messages)))
            (should (equal names (mapcar #'romacs-mail-name romacs-mail-show--messages)))
            (should (string-search "Text." (buffer-string))))
          (should (equal '("reply") (romacs-mail-identity-tests--tagged "unread"))))))))

(ert-deftest romacs-agent-mail-show-while-decoding-other-mail ()
  "An agent reply arriving while a user unfolds encrypted mail gets its own view."
  (romacs-mail-identity-tests--with '(("101" "cipher" "Private" "Content-Type: application/pgp-encrypted")
                                     ("102" "other" "Other"))
    (romacs-agent-mail-tests--ok "mail_read" "message" "cipher@example.org" "show" t "decrypt" :false)
    (with-selected-window (next-window)
      (cl-letf (((symbol-function 'romacs-mail-show--decode-crypto)
                 (lambda (_)
                   (romacs-agent-mail-tests--ok "mail_read" "message" "other@example.org" "show" t)
                   (list :text "Secret"))))
        (romacs-mail-point-seen)
        (romacs-mail-show-toggle)
        (should (string-search "Secret" (buffer-string)))
        (with-current-buffer (window-buffer (next-window))
          (should (equal (romacs-mail-identity-tests--name "other") romacs-mail-show--message-id))
          (should (string-search "Text." (buffer-string))))))))

(ert-deftest romacs-agent-mail-show-after-a-failed-refresh ()
  "Signature details can refill the cache while the old body is still on screen."
  (romacs-mail-identity-tests--with '(("101" "signed" "Signed" "Content-Type: application/pgp-signature"))
    (let ((text "Old body") (calls 0))
      (cl-letf (((symbol-function 'romacs-mail-show--decode-crypto)
                 (lambda (_) (cl-incf calls) (list :text text))))
        (romacs-agent-mail-tests--ok "mail_read" "message" "signed@example.org" "show" t)
        (let ((view (window-buffer (next-window))))
          (with-current-buffer view
            (cl-letf (((symbol-function 'romacs-mail-view-request)
                       (lambda (_method _params reply)
                         (funcall reply nil (romacs-mail--error "io" "Temporarily unavailable")))))
              (romacs-mail-show-refresh))
            (setq text "Fresh body")
            (romacs-mail-point-seen)
            (romacs-mail-show-signature)
            (should (string-search "Old body" (buffer-string))))
          (romacs-agent-mail-tests--ok "mail_read" "message" "signed@example.org" "show" t)
          (should (= calls 3))
          (should (eq view (window-buffer (next-window))))
          (with-current-buffer view (should (string-search "Fresh body" (buffer-string)))))))))

(ert-deftest romacs-agent-mail-show-without-decrypt-keeps-private-bodies-folded ()
  "Share one decode per read, even after a failed attempt.  Keep sealed mail folded."
  (romacs-mail-identity-tests--with '(("101" "cipher" "Private" "Content-Type: application/pgp-encrypted"))
    (let ((name (romacs-mail-identity-tests--name "cipher")) (calls 0) decoded)
      (cl-letf (((symbol-function 'romacs-mail-show--decode-crypto)
                 (lambda (_) (cl-incf calls) decoded)))
        (dolist (result '(nil (:text "Secret" :html "<p>Secret</p>")))
          (setq calls 0 decoded result)
          (let* ((data (romacs-agent-mail-tests--ok "mail_read" "message" name "show" t "max_body_chars" 3))
                 (body (gethash "body" (aref (gethash "messages" data) 0))))
            (should (= calls 1))
            (should (equal body (if result "Sec" "")))
            (with-current-buffer (window-buffer (next-window))
              (if result
                  (progn
                    (should (string-search "Secret" (buffer-string)))
                    (should (text-property-any (point-min) (point-max) 'romacs-mail-html t)))
                (should-not (string-search "Secret" (buffer-string)))))))
        (setq calls 0)
        (romacs-agent-mail-tests--ok "mail_read" "message" name "show" t "decrypt" :false)
        (with-current-buffer (window-buffer (next-window))
          (should (equal name romacs-mail-show--message-id))
          (should-not (string-search "Secret" (buffer-string)))
          (romacs-mail-show-refresh)
          (should (romacs-mail-e2e--wait (lambda () (not (romacs-mail-view-asked-p "show")))))
          (should-not (string-search "Secret" (buffer-string))))
        (should (zerop calls))))))

(ert-deftest romacs-agent-mail-names-held-over-a-new-index-are-the-same-mail ()
  "What a search gave is used after the numbers went to other mail."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (let* ((thread (gethash "thread" (aref (gethash "threads" (romacs-agent-mail-tests--ok "mail_search" "subject" "plans")) 0)))
           (tree (gethash "rows" (romacs-agent-mail-tests--ok "mail_read" "thread" thread "mode" "tree")))
           (reply (gethash "message" (aref tree 1))))
      (should (equal (gethash "parent" (aref tree 1)) (gethash "message" (aref tree 0))))
      (rebuild romacs-mail-identity-tests--theirs romacs-mail-identity-tests--mine)
      (should (equal "Re: Plans" (gethash "subject" (aref (gethash "messages" (romacs-agent-mail-tests--ok "mail_read" "message" reply)) 0))))
      (romacs-agent-mail-tests--ok "mail_tag" "message" reply "action" "flag")
      (should (equal '("reply") (romacs-mail-identity-tests--tagged "flagged")))
      (romacs-agent-mail-tests--tag "thread" thread "action" "delete")
      (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "deleted"))))))

(ert-deftest romacs-agent-mail-names-no-mail-has-say-what-to-do ()
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (dolist (call '(("mail_read" "thread" "gone@example.org") ("mail_attachment" "message" "gone@example.org")
                    ("mail_tag" "thread" "gone@example.org" "action" "delete" "seen" "1.0000000000000001")
                    ("mail_tag" "message" "gone@example.org" "action" "delete" "dry_run" t)
                    ("mail_tag" "threads" ["gone@example.org" "<start@example.org>"] "action" "delete" "seen" "1.0000000000000001")))
      (should (string-match-p "no mail has the Message-ID <gone@example.org>" (apply #'romacs-agent-mail-tests--error call))))
    (dolist (call '(("mail_read" "thread" 1) ("mail_read" "message" 1) ("mail_attachment" "message" 1) ("mail_draft" "mode" "reply" "message" 1)
                    ("mail_tag" "thread" 1 "action" "delete") ("mail_tag" "threads" [1] "action" "delete")))
      (should (string-match-p "not a number, which may be other mail by now: search again"
                              (apply #'romacs-agent-mail-tests--error call))))
    ;; Nor by a query of the agent's own.
    (should (string-match-p "search again" (romacs-agent-mail-tests--error "mail_tag" "query" "thread:1" "action" "delete" "seen" "1.0000000000000001")))
    (should-not (romacs-mail-identity-tests--tagged "deleted"))))

(ert-deftest romacs-agent-mail-a-name-strangers-wrote-is-one-mail ()
  (romacs-mail-identity-tests--with '(("100" "a\" or id:\"private" "Odd") ("001" "private" "Private"))
    (let ((name (gethash "thread" (aref (gethash "threads" (romacs-agent-mail-tests--ok "mail_search" "subject" "odd")) 0))))
      (romacs-agent-mail-tests--tag "thread" name "action" "delete")
      (romacs-agent-mail-tests--ok "mail_tag" "message" name "action" "flag")
      (dolist (tag '("deleted" "flagged"))
        (should (equal '("a\" or id:\"private") (romacs-mail-identity-tests--tagged tag)))))))

(ert-deftest romacs-agent-mail-a-message-id-that-is-another-mail-s-name-is-its-own ()
  "Bare it is the other's name, in brackets the stranger's Message-ID."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (let* ((mine (romacs-mail-identity-tests--name "start")) (theirs (format "<%s>" mine)))
      (romacs-mail-e2e--write-msg root "Work/Inbox/cur" "300:2,S"
                                  (format "Message-ID: %s\r\nFrom: Eve <eve@example.net>\r\nSubject: Stranger\r\n\r\nText.\r\n" theirs))
      (index nil)
      (cl-flet ((subjects (&rest arguments)
                  (mapcar (lambda (m) (gethash "subject" m))
                          (gethash "messages" (apply #'romacs-agent-mail-tests--ok "mail_read" arguments)))))
        (dolist (field '("message" "message_id" "thread"))
          (should (member "Plans" (subjects field mine)))
          (should-not (member "Stranger" (subjects field mine)))
          (should (equal '("Stranger") (subjects field theirs)))))
      (romacs-agent-mail-tests--ok "mail_tag" "message" theirs "action" "delete")
      (should (equal (list mine) (romacs-mail-identity-tests--tagged "deleted")))
      (romacs-agent-mail-tests--ok "mail_tag" "message" mine "action" "flag")
      (should (equal '("start") (romacs-mail-identity-tests--tagged "flagged"))))))

(ert-deftest romacs-agent-mail-mails-of-one-message-id-are-told-apart ()
  "The bare Message-ID is an error with a name for each, and a name is one mail."
  (romacs-mail-identity-tests--with '(("100" "mine" "Mine"))
    (romacs-mail-identity-tests--forge root)
    (index nil)
    (dolist (call '(("mail_tag" "action" "delete") ("mail_read") ("mail_send" "mode" "reply" "body" "Hi" "dry_run" t)))
      (let ((why (apply #'romacs-agent-mail-tests--error (car call) "message" "mine@example.org" (cdr call))) (start 0) (names nil))
        (while (string-match "mine@example\\.org~[0-9a-f]\\{32\\}" why start)
          (cl-pushnew (match-string 0 why) names :test #'equal)
          (setq start (match-end 0)))
        (should (= 2 (length names)))))
    (should-not (romacs-mail-identity-tests--tagged "deleted"))
    (let ((rows (gethash "rows" (romacs-agent-mail-tests--ok "mail_read" "thread" "mine@example.org" "mode" "tree"))))
      (should (= 2 (length rows)))
      (seq-doseq (row rows)
        (let* ((name (gethash "message" row)) (from (gethash "from" row))
               (read (aref (gethash "messages" (romacs-agent-mail-tests--ok "mail_read" "message" name)) 0))
               (sent (romacs-agent-mail-tests--ok "mail_send" "mode" "reply" "message" name "body" "Hi" "dry_run" t))
               (tag (if (string-search "eve" from) "eves" "anns")))
          (should (equal from (gethash "from" read)))
          (should (string-search (cadr (mail-extract-address-components from)) (format "%s" (gethash "to" sent))))
          (romacs-agent-mail-tests--ok "mail_tag" "message" name "add" tag)
          (should (equal (list (cadr (mail-extract-address-components from))) (romacs-mail-identity-tests--senders-of tag))))))))

(ert-deftest romacs-agent-mail-nothing-chooses-no-mail ()
  "An argument with nothing in it is refused by name, alone or beside another."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (dolist (field '("query" "from" "to" "subject" "text" "folder" "account" "date" "tags" "exclude_tags" "thread" "threads" "message" "message_id"))
      (dolist (value (if (member field '("tags" "exclude_tags" "threads")) '("" " \n" [] [" "] ["inbox" ""]) '("" " \n")))
        (dolist (more '(nil ("unread" :false) ("dry_run" t)))
          (should (string-match-p (concat "\\`" field " ")
                                  (apply #'romacs-agent-mail-tests--error "mail_tag" "action" "delete" field value more))))))
    (should (string-prefix-p "threads " (romacs-agent-mail-tests--error "mail_tag" "action" "delete" "threads" ["start@example.org" "<>"])))
    ;; Of two that choose, one would be passed over.
    (romacs-agent-mail-tests--error "mail_tag" "action" "delete" "thread" "start@example.org" "from" "nobody")
    (romacs-agent-mail-tests--error "mail_tag" "action" "delete" "thread" "start@example.org" "message" "reply@example.org")
    ;; An empty phrase is in every subject.
    (romacs-agent-mail-tests--error "mail_tag" "action" "delete" "query" "\"\"")
    (romacs-agent-mail-tests--error "mail_tag" "action" "delete" "query" "from:\" \"")
    (should-not (romacs-mail-identity-tests--tagged "deleted"))
    (should (string-prefix-p "account " (romacs-agent-mail-tests--error "mail_sync" "account" " ")))
    (should (string-prefix-p "draft " (romacs-agent-mail-tests--error "mail_send" "draft" " " "to" "allowed@example.org" "dry_run" t)))
    (should (string-prefix-p "message " (romacs-agent-mail-tests--error "mail_send" "mode" "reply" "message" " " "thread" "start@example.org" "dry_run" t)))
    (romacs-agent-mail-tests--tag "action" "flag" "query" "subject:plans")
    (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "flagged")))))

(ert-deftest romacs-agent-mail-an-upgrade-is-no-broken-daemon ()
  "Each tool says what goes on, and that nothing was done."
  (romacs-mail-identity-tests--upgrading
    (dolist (call '(("mail_status") ("mail_search" "query" "plans") ("mail_read" "thread" "start@example.org")
                    ("mail_tag" "thread" "start@example.org" "action" "delete" "seen" "1.0000000000000001") ("mail_contacts" "query" "a")))
      (should (equal (concat romacs-mail--upgrading " (upgrading)") (apply #'romacs-agent-mail-tests--error call))))
    ;; Also the first question of all.
    (romacs-mail-disconnect)
    (should (string-search "being upgraded" (romacs-agent-mail-tests--error "mail_tag" "thread" "start@example.org" "action" "delete" "seen" "1.0000000000000001")))
    (go)
    (should (romacs-mail-e2e--wait #'romacs-mail-connected-p))
    (should-not (romacs-mail-identity-tests--tagged "deleted"))))

(ert-deftest romacs-agent-mail-a-target-is-one-that-was-given ()
  "Two, or one with nothing in it, are refused by name.  The view that is open
is read only when there is none."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (index romacs-mail-identity-tests--theirs)
    (romacs-mail-identity-tests--open "subject:private")
    (dolist (tool '(("mail_read") ("mail_read" "mode" "tree") ("mail_send" "mode" "reply" "body" "Hi" "dry_run" t)
                    ("mail_draft" "mode" "reply" "show" :false) ("mail_attachment") ("mail_tag" "action" "delete")))
      (dolist (target '(("message" "start@example.org" "message_id" "reply@example.org")
                        ("thread" "start@example.org" "message" "reply@example.org")
                        ("message" "") ("message_id" "<>") ("message" "start@example.org" "message_id" " ")))
        (unless (and (equal (car tool) "mail_attachment") (equal (car target) "thread"))
          (ert-info ((format "%S %S" tool target))
            (let ((why (apply #'romacs-agent-mail-tests--error (car tool) (append (cdr tool) target))))
              (should (string-match-p (if (member (nth 3 target) '(nil " ")) "nothing in it" "\\(message\\|thread\\).* one") why)))))))
    (should-not (romacs-mail-identity-tests--tagged "deleted"))
    (should (equal "Private" (gethash "subject" (aref (gethash "messages" (romacs-agent-mail-tests--ok "mail_read")) 0))))
    (should (equal "Plans" (gethash "subject" (aref (gethash "messages" (romacs-agent-mail-tests--ok
                                                                         "mail_read" "message" "start@example.org" "message_id" "<start@example.org>"))
                                                    0))))))

(ert-deftest romacs-agent-mail-a-tree-has-the-snippets-of-its-own-thread ()
  "Not those another request reads."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (let* ((send (symbol-function 'romacs-mail--dispatch-request))
           (others (lambda (result)
                     (run-hook-with-args
                      'romacs-mail-snippets-functions
                      (romacs-agent-rpc-object "thread" (1+ (gethash "thread" result))
                                               "snippets" (romacs-agent-rpc-object "start@example.org" "Wrong"))))))
      (cl-letf (((symbol-function 'romacs-mail--dispatch-request)
                 (lambda (conn method params callback &rest rest)
                   (apply send conn method params
                          (if (equal method "tree")
                              (lambda (result err) (funcall callback result err) (funcall others result))
                            callback)
                          rest))))
        (let ((rows (gethash "rows" (romacs-agent-mail-tests--ok "mail_read" "thread" "start@example.org" "mode" "tree"))))
          (should (equal '("Text." "Text.") (mapcar (lambda (row) (gethash "snippet" row)) rows))))))))

(ert-deftest romacs-agent-mail-a-dry-run-is-of-what-would-change ()
  "Deleted mail that is named is changed, and a dry run says so."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (romacs-agent-mail-tests--tag "thread" "start@example.org" "action" "delete")
    (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "deleted")))
    (let ((args '("thread" "start@example.org" "remove" ["deleted"])))
      (should (= 1 (gethash "matching_threads" (apply #'romacs-agent-mail-tests--ok "mail_tag" "dry_run" t args))))
      (should (= 2 (gethash "messages_changed" (apply #'romacs-agent-mail-tests--tag args)))))))

(ert-deftest romacs-agent-mail-a-dry-run-says-it-shows-the-first-of-more ()
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (index (cl-loop for n from 0 below 11
                    collect (let ((n (number-to-string n))) (list (concat "9" n) (concat "more" n) (concat "More " n)))))
    (let ((some (romacs-agent-mail-tests--ok "mail_tag" "action" "delete" "query" "subject:more" "dry_run" t))
          (all (romacs-agent-mail-tests--ok "mail_tag" "action" "delete" "query" "subject:plans" "dry_run" t)))
      (should (= 11 (gethash "matching_threads" some) (gethash "matching_messages" some)))
      (should (length= (gethash "preview" some) 10))
      (should (string-search "Only the newest 10 of 11 matching threads" (gethash "note" some)))
      (should (equal '(1 2) (list (gethash "matching_threads" all) (gethash "matching_messages" all))))
      (should-not (stringp (gethash "note" all))))))

(ert-deftest romacs-agent-mail-a-change-of-what-was-seen-is-of-no-late-mail ()
  "`seen' of a search's threads, one or several, and of a dry run."
  (romacs-mail-identity-tests--with (append romacs-mail-identity-tests--theirs romacs-mail-identity-tests--mine)
    (cl-flet ((tag (&rest args) (apply #'romacs-agent-mail-tests--ok "mail_tag" "add" ["kept"] args))
              (refused (&rest args)
                (should (string-search "nothing was changed" (apply #'romacs-agent-mail-tests--error "mail_tag" "add" ["kept"] args)))
                (should-not (romacs-mail-identity-tests--tagged "kept"))))
      (let* ((threads (append (gethash "threads" (romacs-agent-mail-tests--ok "mail_search" "query" "*")) nil))
             (names (vconcat (mapcar (lambda (thread) (gethash "thread" thread)) threads)))
             (seen (vconcat (mapcar (lambda (thread) (gethash "seen" thread)) threads)))
             (dry (gethash "seen" (tag "query" "subject:plans" "dry_run" t))))
        (should (= 2 (length threads)))
        (should (= 3 (gethash "messages_changed" (tag "threads" names "seen" seen))))
        (should (= 3 (gethash "messages_changed" (romacs-agent-mail-tests--ok "mail_tag" "remove" ["kept"] "threads" names "seen" seen))))
        ;; A thread's deleted mail is of what a change of the thread reaches.
        (romacs-agent-mail-tests--ok "mail_tag" "action" "delete" "message" "start@example.org")
        (let ((whole (gethash "seen" (tag "threads" names "dry_run" t))))
          (should (= 3 (gethash "messages_changed" (romacs-agent-mail-tests--ok "mail_tag" "add" ["whole"] "threads" names "seen" whole)))))
        (index '(("200" "late" "Re: Plans" "In-Reply-To: <reply@example.org>")))
        (refused "threads" names "seen" seen)
        (refused "query" "subject:plans" "seen" dry)
        (refused "threads" names "seen" "2 mails")
        ;; Not said, it is asked for; messages by name need none.
        (dolist (target `(("threads" ,names) ("thread" ,(aref names 0)) ("query" "subject:plans")))
          (should (string-search "pass its seen" (apply #'romacs-agent-mail-tests--error "mail_tag" "add" ["kept"] target)))
          (should-not (romacs-mail-identity-tests--tagged "kept")))
        (tag "messages" ["start@example.org" "reply@example.org"])
        (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "kept")))))))

(ert-deftest romacs-agent-mail-brackets-are-nothing-only-for-a-name ()
  (romacs-agent-mail--refuse-blank (romacs-mcp--object "subject" "<>" "text" "<") '("subject" "text" "message"))
  (should-error (romacs-agent-mail--refuse-blank (romacs-mcp--object "message" "<>") '("message")) :type 'user-error))

;;; Pure unit tests

(ert-deftest romacs-agent-mail-tools-registered-and-normalized ()
  (dolist (name '("mail_status" "mail_search" "mail_read" "mail_attachment"
                  "mail_contacts" "mail_tag" "mail_draft" "mail_send" "mail_sync"))
    (let ((tool (alist-get name romacs-mcp-tools nil nil #'equal)))
      (should tool)
      (should (hash-table-p (romacs-mcp--normalize-schema (plist-get tool :schema))))))
  (should (string-match-p "^mail:" (romacs-mcp--help (romacs-mcp--object)))))

(ert-deftest romacs-agent-mail-query-builder-and-actions ()
  (let ((romacs-mail-accounts '(("Work" :address "me@example.org" :maildir "Work")))
        (romacs-mail-root "~/Mail"))
    (should (equal (romacs-agent-mail--build-query (romacs-mcp--object)) "*"))
    (should (equal (romacs-agent-mail--build-query
                    (romacs-mcp--object "from" "Alice Smith" "tags" ["inbox" "work"]
                                        "exclude_tags" "sent" "unread" t "date" "7d.."))
                   "from:\"Alice Smith\" and date:7d.. and tag:inbox and tag:work and not tag:sent and tag:unread"))
    (should (equal (romacs-agent-mail--build-query
                    (romacs-mcp--object "account" "Work" "flagged" :false)
                    '("Work/Inbox" "Work/Sent" "Personal/Inbox"))
                   "(folder:Work/Inbox or folder:Work/Sent) and not tag:flagged"))
    (should (equal (romacs-agent-mail--action-tags (romacs-mcp--object "action" "archive" "add" "done"))
                   '(("archived" "done") . ("inbox" "unread"))))
    (should-error (romacs-agent-mail--action-tags (romacs-mcp--object)) :type 'user-error)
    (should-error (romacs-agent-mail--action-tags (romacs-mcp--object "action" "bogus")) :type 'user-error)))

(ert-deftest romacs-agent-mail-rows-renderers ()
  (let* ((romacs-agent-rows (make-hash-table :test #'equal)) ; The session's can have others.
         (_ (romacs-agent-mail-rows--define))
         (search-r (romacs-agent-rows-get "mail_search"))
         (send-r (romacs-agent-rows-get "mail_send")))
    (should search-r)
    (should (string-match-p "tag:inbox"
                            (funcall (plist-get search-r :row) (romacs-mcp--object "query" "tag:inbox"))))
    (should (string-match-p "3 threads"
                            (funcall (plist-get search-r :ended)
                                     (romacs-mcp--object "query" "tag:inbox")
                                     "{\"query\":\"tag:inbox\",\"total\":3}")))
    (should (string-match-p "dry-run send"
                            (funcall (plist-get send-r :ended)
                                     (romacs-mcp--object "to" "a@b.org")
                                     "{\"status\":\"dry_run\",\"to\":\"a@b.org\",\"subject\":\"Hi\"}")))))

;;; Real-daemon end-to-end tests

;; A tag change needs a filter that names some mail: an agent never means all.
(ert-deftest romacs-agent-mail-a-tag-change-names-its-mail ()
  (romacs-mail-test-buffers--excursion
    (let ((mail-root (make-temp-file "rmail-agent-root-" t)))
      (unwind-protect
          (cl-flet ((files () (sort (mapcar #'file-name-nondirectory (directory-files-recursively mail-root "")) #'string<)))
            (romacs-agent-mail-tests--seed-maildir mail-root)
            (let ((before (files)))
              (romacs-agent-mail-tests--with-daemon mail-root "allowed@example.org"
                (dolist (args '(("query" "*") ("query" " (*) ") ("query" "not not *") ("query" "tag:x or *")
                                ("query" "tag:x or\n*") ("query" "tag:x or\r*") ("query" "tag:x or\t*\n") ("text" "x or\n*")
                                ("query" "not date:2026-12-03..2026-11-30") ("query" "not thread:0")
                                ("query" "*\"x\"") ("query" "") ("query" "  ") ("text" "*") ("from" " ") ("tags" [])
                                ("tags" [""]) ("query" "" "include_excluded" t) ("from" " " "include_excluded" t)
                                ("query" "not id:\"<>\"") ("query" "not folder:") ("message_id" "<>") ("threads" [])
                                ("query" "\"\"")))
                  (dolist (dry '(nil t))
                    (ert-info ((format "%S" args))
                      ;; What is blank is not the current buffer's to say.
                      (should-not (car (with-syntax-table emacs-lisp-mode-syntax-table
                                         (romacs-agent-mail-tests--call
                                          "mail_tag" (apply #'romacs-mcp--object "action" "delete"
                                                            (append args (if dry '("dry_run" t) '("seen" "1.0000000000000001")))))))))))
                (should (equal before (files)))
                ;; Mail that is named, also by what it is not, and a `*' in quotes.
                (dolist (args '(("query" "not tag:x and subject:invoice*") ("query" "\"a * b\"") ("unread" :false)))
                  (ert-info ((format "%S" args))
                    (should (apply #'romacs-agent-mail-tests--tag "add" "kept" args)))))))
        (delete-directory mail-root t)))))

(ert-deftest romacs-agent-mail-e2e-status-search-read-attachment-contacts-tag ()
  (romacs-mail-test-buffers--excursion
    (let ((mail-root (make-temp-file "rmail-agent-root-" t)))
      (unwind-protect
          (progn
            (romacs-agent-mail-tests--seed-maildir mail-root)
            (romacs-agent-mail-tests--with-daemon mail-root "allowed@example.org"
              ;; 1. mail_status
              (pcase-let ((`(,ok . ,st) (romacs-agent-mail-tests--call "mail_status" (romacs-mcp--object))))
                (should ok)
                (should (eql (gethash "threads" (gethash "index" st)) 2))
                (should (= (length (gethash "accounts" st)) 2))
                (should (eq (gethash "can_send" (aref (gethash "accounts" st) 0)) t))
                (should (eq (gethash "can_send" (aref (gethash "accounts" st) 1)) :false))
                (should (member "Work/Inbox" (append (gethash "folders" st) nil))))

              ;; 2. mail_search with structured filters + has_attachment + hits
              (pcase-let ((`(,ok . ,sr)
                           (romacs-agent-mail-tests--call
                            "mail_search"
                            (romacs-mcp--object "account" "Work" "text" "budget" "has_attachment" t))))
                (should ok)
                (should (eql (gethash "total" sr) 1))
                (let* ((thr (aref (gethash "threads" sr) 0))
                       (tid (gethash "thread" thr)) (seen nil))
                  (should (equal (gethash "subject" thr) "Q4 Invoice Review"))
                  (should (eq (gethash "has_attachment" thr) t))
                  (should (equal "am-reply-1@example.org" (romacs-mail-message-id (gethash "message" (gethash "hit" thr)))))

                  ;; 3. mail_read in tree mode + filter + unread_only + snippets
                  (pcase-let ((`(,ok2 . ,tr)
                               (romacs-agent-mail-tests--call
                                "mail_read"
                                (romacs-mcp--object "thread" tid "mode" "tree" "filter" "approved_marker_xyz"))))
                    (should ok2)
                    (should (equal (gethash "mode" tr) "tree"))
                    (should (eql (gethash "total" tr) 1))
                    (let ((row0 (aref (gethash "rows" tr) 0)))
                      (should (string-match-p "Bob" (gethash "from" row0)))
                      (should (not (string-empty-p (gethash "snippet" row0))))))
                  (pcase-let ((`(,ok2u . ,tru)
                               (romacs-agent-mail-tests--call
                                "mail_read"
                                (romacs-mcp--object "thread" tid "mode" "tree" "unread_only" t))))
                    (should ok2u)
                    (should (eql (gethash "total" tru) 1))
                    (should (string-match-p "Alice" (gethash "from" (aref (gethash "rows" tru) 0)))))

                  ;; 4. mail_read in messages mode (read-only: does NOT mark read)
                  (pcase-let ((`(,ok3 . ,rd)
                               (romacs-agent-mail-tests--call
                                "mail_read" (romacs-mcp--object "thread" tid))))
                    (should ok3)
                    (should (eql (gethash "total" rd) 2))
                    (let* ((m0 (aref (gethash "messages" rd) 0))
                           (mid0 (gethash "message" m0)))
                      (should (member "unread" (append (gethash "tags" m0) nil)))
                      (should (= (length (gethash "attachments" m0)) 1))

                      ;; 5. mail_attachment by filename + save_to
                      (let ((dest (expand-file-name "saved-invoice.txt" mail-root)))
                        (pcase-let ((`(,ok4 . ,att)
                                     (romacs-agent-mail-tests--call
                                      "mail_attachment"
                                      (romacs-mcp--object "message" mid0 "name" "invoice.txt" "save_to" dest))))
                          (should ok4)
                          (should (equal (gethash "path" att) dest))
                          (should (string-match-p "INVOICE-42" (gethash "text" att)))
                          (should (eq (gethash "text_truncated" att) :false))
                          (should (file-readable-p dest))
                          (should (string-match-p "INVOICE-42"
                                                  (with-temp-buffer (insert-file-contents dest) (buffer-string))))))
                      (pcase-let ((`(,ok4t . ,attt)
                                   (romacs-agent-mail-tests--call
                                    "mail_attachment"
                                    (romacs-mcp--object "message" mid0 "name" "invoice.txt" "max_chars" 5))))
                        (should ok4t)
                        (should (= (length (gethash "text" attt)) 5))
                        (should (eq (gethash "text_truncated" attt) t)))))

                  ;; 6. mail_contacts
                  (pcase-let ((`(,ok5 . ,ct)
                               (romacs-agent-mail-tests--call
                                "mail_contacts" (romacs-mcp--object "query" "alice"))))
                    (should ok5)
                    (should (= (length (gethash "contacts" ct)) 1))
                    (should (equal (gethash "address" (aref (gethash "contacts" ct) 0)) "alice@example.org")))

                  ;; 7. mail_tag dry_run + actual archive
                  (pcase-let ((`(,ok6 . ,dry)
                               (romacs-agent-mail-tests--call
                                "mail_tag"
                                (romacs-mcp--object "thread" tid "action" "archive" "dry_run" t))))
                    (should ok6)
                    (should (eq (gethash "dry_run" dry) t))
                    (setq seen (gethash "seen" dry))
                    (should (eql (gethash "matching_threads" dry) 1)))
                  (pcase-let ((`(,ok7 . ,tg)
                               (romacs-agent-mail-tests--call
                                "mail_tag"
                                (romacs-mcp--object "thread" tid "action" "archive" "seen" seen))))
                    (should ok7)
                    (should (> (gethash "messages_changed" tg) 0)))
                  (pcase-let ((`(,ok8 . ,cnt)
                               (romacs-agent-mail-tests--call
                                "mail_search"
                                (romacs-mcp--object "tags" "archived" "count_only" t))))
                    (should ok8)
                    (should (eql (gethash "total" cnt) 1)))))))
        (delete-directory mail-root t)))))

;;; Where an attachment goes

(ert-deftest romacs-agent-mail-attachment-stays-in-the-chosen-directory-and-replaces-nothing ()
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory root
      :suffix "-rmail"
      (let* ((dir (file-name-as-directory (expand-file-name "in" root)))
             (part (expand-file-name "part" root))
             (victim (expand-file-name "victim" root))
             (save (lambda (name to)
                     (gethash "path" (romacs-agent-mail--attachment-result
                                      "id~0123456789abcdef0123456789abcdef" (romacs-mcp--object "part" 2 "name" name) part to :false 100))))
             (text (lambda (file) (with-temp-buffer (insert-file-contents file) (buffer-string)))))
        (make-directory dir)
        (write-region "sent" nil part nil 'silent)
        (write-region "mine" nil victim nil 'silent)
        (pcase-dolist (`(,name . ,leaf) '(("../victim" . "victim") ("/etc/hosts" . "hosts") ("~root" . "_root")
                                          ("/ssh:h:/f" . "f") (".." . "attachment")))
          (ert-info (name :prefix "Name: ")
            (should (equal (funcall save name dir) (concat dir leaf)))
            (should (equal (funcall text (concat dir leaf)) "sent"))))
        (should (equal (directory-files root nil "\\`[^.]") '("in" "part" "victim")))
        (should (equal (funcall text victim) "mine"))
        ;; Neither a file there already nor one named outright is replaced.
        (write-region "kept" nil (concat dir "victim") nil 'silent)
        (dolist (to (list dir (concat dir "victim")))
          (should (string-match-p "exists already"
                                  (cadr (should-error (funcall save "../victim" to) :type 'user-error)))))
        (should (equal (funcall text (concat dir "victim")) "kept"))
        ;; A new file named outright may be anywhere.
        (let ((new (expand-file-name "new/report" root)))
          (should (equal (funcall save "../victim" new) new))
          (should (equal (funcall text new) "sent")))))))

;;; What the agent hears of a send

(defvar romacs-agent-mail-tests--capabilities ["send" "sent_copy_error"]
  "What the daemon's hello says it serves.")

(defun romacs-agent-mail-tests--conn (&optional capabilities)
  "Return a connection whose daemon said CAPABILITIES, or none yet."
  (let ((conn (romacs-mail--conn-make)))
    (when capabilities
      (setf (romacs-mail--conn-hello conn) (romacs-mcp--object "capabilities" capabilities)))
    conn))

(defmacro romacs-agent-mail-tests--sending (result err &rest body)
  "Send a transient message the daemon answers with RESULT and ERR, then run BODY.
BODY sees `spool', its `buffer', and `answer', what the agent got."
  (declare (indent 2) (debug t))
  `(romacs-mail-test-buffers--excursion
     (let* ((dir (make-temp-file "rmail-agent-sent-" t))
            (process-environment (cons (concat "XDG_DATA_HOME=" (expand-file-name "data" dir))
                                       process-environment))
            (spool (expand-file-name "msg.eml" dir))
            (buffer (generate-new-buffer "agent draft"))
            (romacs-mail--conn (romacs-agent-mail-tests--conn romacs-agent-mail-tests--capabilities))
            (answer nil) (inhibit-message t))
       (unwind-protect
           (progn
             (with-temp-file spool (insert "Subject: s\n\nbody\n"))
             (cl-letf (((symbol-function 'romacs-mail-request)
                        (lambda (_method _params callback &rest _) (funcall callback ,result ,err))))
               (romacs-agent-mail--send-encoded
                (list :spool spool :from "me@example.org" :replied-id "<a@example.org>"
                      :summary (romacs-mcp--object "draft" "agent draft"))
                nil buffer nil
                (lambda (value) (push (cons 'sent value) answer))
                (lambda (why) (push (cons 'failed why) answer))))
             (should (= (length answer) 1))
             (setq answer (car answer))
             ,@body)
         (when (buffer-live-p buffer) (kill-buffer buffer))
         (delete-directory dir t)))))

(ert-deftest romacs-agent-mail-send-tells-of-a-missing-sent-copy ()
  (romacs-mail-test-buffers--excursion
    (cl-letf (((symbol-function 'romacs-mail-tag-message) #'ignore))
      (romacs-agent-mail-tests--sending
          (romacs-mcp--object "message_id" "<s@example.org>" "sent_copy_error" "No space") nil
        (should (eq (car answer) 'sent))
        (should (equal (gethash "status" (cdr answer)) "sent"))
        (should (equal (gethash "sent_copy_error" (cdr answer)) "No space"))
        (let ((file (gethash "message_file" (cdr answer))))
          (should (string-prefix-p (romacs-mail-unsaved-dir) file))
          (should (file-readable-p file)))
        (should-not (buffer-live-p buffer))))))

(ert-deftest romacs-agent-mail-sent-stays-sent-when-what-follows-fails ()
  (romacs-mail-test-buffers--excursion
    (dolist (failure '(error quit))
      (cl-letf (((symbol-function 'romacs-mail-tag-message)
                 (lambda (&rest _) (signal failure '("no tag")))))
        (romacs-agent-mail-tests--sending (romacs-mcp--object "message_id" "<s@example.org>") nil
          (should (eq (car answer) 'sent))
          (should-not (gethash "sent_copy_error" (cdr answer)))
          (should (file-exists-p spool))
          (should-not (buffer-live-p buffer)))))))

(ert-deftest romacs-agent-mail-send-tells-unconfirmed-from-failed ()
  (pcase-dolist (`(,kind ,unsure) '(("unconfirmed" t) ("disconnected" t) ("unavailable" nil) ("smtp" nil)))
    (romacs-agent-mail-tests--sending nil (romacs-mail--error kind "why")
      (should (eq (car answer) 'failed))
      (should (eq unsure (and (string-match-p "may have been sent" (cdr answer)) t)))
      (let ((kept (expand-file-name "msg.eml" (romacs-mail-unsaved-dir))))
        (should (eq unsure (and (string-match-p (regexp-quote kept) (cdr answer)) t)))
        (should (eq unsure (file-exists-p kept))))
      (should-not (file-exists-p spool))
      (should-not (buffer-live-p buffer)))))

;; A daemon from before the upgrade: its error may be of the Sent copy alone.
(ert-deftest romacs-agent-mail-send-doubts-the-errors-of-an-older-daemon ()
  (let ((romacs-agent-mail-tests--capabilities ["send"]))
    (pcase-dolist (`(,kind ,unsure) '(("io" t) ("smtp" t) ("unavailable" nil) ("withdrawn" nil)
                                      ("outdated" nil) ("upgrading" nil)))
      (romacs-agent-mail-tests--sending nil (romacs-mail--error kind "why")
        (should (eq unsure (and (string-match-p "may have been sent" (cdr answer)) t)))
        (should (eq unsure (file-exists-p (expand-file-name "msg.eml" (romacs-mail-unsaved-dir)))))
        (should-not (file-exists-p spool))
        (should-not (buffer-live-p buffer))))))

;; The daemon removed the file: there is a Sent copy, and no file to name.
(ert-deftest romacs-agent-mail-send-names-no-file-that-is-gone ()
  (romacs-agent-mail-tests--sending
      nil (progn (delete-file spool) (romacs-mail--error "disconnected" "why"))
    (should (string-suffix-p "check before sending again: why" (cdr answer)))))

(defmacro romacs-agent-mail-tests--with-clock (late &rest body)
  "Run BODY with the clock LATE seconds ahead: LATE is a variable BODY sets.
A timeout then passes when the test says so, however loaded the host is."
  (declare (indent 1) (debug t))
  `(let ((clock (symbol-function 'float-time)) (,late 0))
     (cl-letf (((symbol-function 'float-time)
                (lambda (&optional time) (+ ,late (funcall clock time)))))
       ,@body)))

(defun romacs-agent-mail-tests--late-send ()
  "Send to a daemon that has not answered at the timeout.
Return (TEXT CALLBACK SPOOL): what the agent got, how to answer now, and
the message's file."
  (let ((callback nil) (spool nil))
    (cl-letf (((symbol-function 'romacs-mail-request)
               (lambda (_method params done &optional admit)
                 (should (funcall admit))
                 (setq callback done spool (gethash "path" params)))))
      (romacs-agent-mail-tests--with-clock late
        (let ((deferred (romacs-agent-mail--send
                         (romacs-mcp--object "to" "a@example.org" "subject" "late one" "body" "b"))))
          (setq late 3600)
          (list (prog1 (cadr (should-error (funcall (nth 1 deferred)) :type 'user-error))
                  (funcall (nth 3 deferred)))
                callback spool))))))

(ert-deftest romacs-agent-mail-send-late-may-have-been-sent-and-is-tidied ()
  (romacs-mail-test-buffers--excursion
    (dolist (end '(sent uncopied unconfirmed refused))
      (let* ((dir (make-temp-file "rmail-agent-late-" t))
             (process-environment (append (list (concat "XDG_DATA_HOME=" (expand-file-name "data" dir))
                                                (concat "XDG_RUNTIME_DIR=" dir))
                                          process-environment))
             (romacs-mail-accounts '(("Work" :address "me@example.org" :smtp "smtp.example.org:587")))
             (romacs-mail--conn (romacs-agent-mail-tests--conn romacs-agent-mail-tests--capabilities))
             (before (buffer-list)) (inhibit-message t))
        (unwind-protect
            (pcase-let* ((`(,text ,callback ,spool) (romacs-agent-mail-tests--late-send))
                         (kept (expand-file-name (file-name-nondirectory spool) (romacs-mail-unsaved-dir))))
              (should (string-match-p "may have been sent, check before sending again" text))
              (should (file-exists-p spool))
              (pcase end
                ('sent (delete-file spool) (funcall callback (romacs-mcp--object "message_id" "<s@x>") nil))
                ('uncopied (funcall callback (romacs-mcp--object "message_id" "<s@x>" "sent_copy_error" "full") nil))
                ('unconfirmed (funcall callback nil (romacs-mail--error "disconnected" "gone")))
                ('refused (funcall callback nil (romacs-mail--error "refused" "no"))))
              (should-not (file-exists-p spool))
              (should (eq (file-exists-p kept) (and (memq end '(uncopied unconfirmed)) t)))
              (should-not (cl-some (lambda (buf)
                                     (with-current-buffer buf (derived-mode-p 'message-mode)))
                                   (cl-set-difference (buffer-list) before))))
          (delete-directory dir t))))))


;;; A request that retires before its send is written

(defun romacs-agent-mail-tests--settled (before dir)
  "Fail unless no buffer but BEFORE and no spool file below DIR is left."
  (romacs-agent-mail-tests--wait (lambda () (null (cl-set-difference (buffer-list) before))) 2)
  (should-not (cl-set-difference (buffer-list) before))
  (should-not (directory-files-recursively dir "\\.eml\\'")))

(defmacro romacs-agent-mail-tests--with-written (connected &rest body)
  "Run BODY with a daemon that is CONNECTED, or has yet to say hello.
BODY sees `written', the methods of the requests written, newest first,
`dir', where the spool is, and the buffers `before'."
  (declare (indent 1) (debug t))
  `(romacs-mail-test-buffers--excursion
     (let* ((dir (make-temp-file "rmail-agent-written-" t))
            (process-environment (cons (concat "XDG_RUNTIME_DIR=" dir) process-environment))
            (romacs-mail-accounts '(("Work" :address "me@example.org" :smtp "smtp.example.org:587")))
            (romacs-mail--conn (romacs-agent-mail-tests--conn (and ,connected ["send" "sent_copy_error"])))
            (romacs-mail--was-connected nil)
            (before (buffer-list)) (inhibit-message t) (written nil))
       (unwind-protect
           (cl-letf (((symbol-function 'romacs-mail-connect) (lambda () romacs-mail--conn))
                     ((symbol-function 'romacs-mail-connected-p)
                      (lambda () (and (romacs-mail--conn-hello romacs-mail--conn) t)))
                     ((symbol-function 'romacs-agent-rpc-send)
                      (lambda (_rpc message) (push (gethash "method" message) written))))
             ,@body)
         (dolist (buf (cl-set-difference (buffer-list) before))
           (let ((kill-buffer-query-functions nil)) (kill-buffer buf)))
         (delete-directory dir t)))))

(defun romacs-agent-mail-tests--hello (&rest capabilities)
  "The daemon says it has CAPABILITIES, and takes this client."
  (setf (romacs-mail--conn-hello romacs-mail--conn) (romacs-mcp--object "capabilities" (vconcat capabilities)))
  (romacs-mail--ready romacs-mail--conn))

(defun romacs-agent-mail-tests--retire (deferred how)
  "Retire the call DEFERRED by HOW, `timeout' or `cancel'; return what it said."
  (prog1 (when (eq how 'timeout)
           (cadr (should-error (funcall (nth 1 deferred)) :type 'user-error)))
    (funcall (nth 3 deferred))))

(defconst romacs-agent-mail-tests--message
  '("to" "a@example.org" "subject" "s" "body" "b") "What the sends below are given.")

(ert-deftest romacs-agent-mail-retired-writes-stay-off-the-socket ()
  (dolist (how '(nil timeout cancel))
    (romacs-agent-mail-tests--with-written nil
      (romacs-agent-mail-tests--with-clock late
        (let ((tag (romacs-agent-mail--tag (romacs-mcp--object "message" "one@example.org" "action" "archive")))
              (sync (romacs-agent-mail--sync (romacs-mcp--object "account" "Work")))
              (draft (romacs-agent-mail--draft (romacs-mcp--object "mode" "reply" "thread" "one@example.org"))))
          (when (eq how 'timeout) (setq late 3600))
          (when how
            (romacs-agent-mail-tests--retire tag how)
            (romacs-agent-mail-tests--retire sync how)
            (romacs-agent-mail-tests--retire draft how))
          (romacs-agent-mail-tests--hello)
          (should (equal written (if how '("configure") '("show" "sync" "tag" "configure")))))))))

;; The daemon starts, and says hello after the agent gave up.
(ert-deftest romacs-agent-mail-send-retired-before-the-hello-sends-nothing ()
  (dolist (how '(nil timeout cancel))
    (romacs-agent-mail-tests--with-written nil
      (romacs-agent-mail-tests--with-clock late
        (let ((deferred (romacs-agent-mail--send
                         (apply #'romacs-mcp--object romacs-agent-mail-tests--message)))
              (text nil))
          (should-not written)
          (when (eq how 'timeout) (setq late 3600))
          (when how (setq text (romacs-agent-mail-tests--retire deferred how)))
          (romacs-agent-mail-tests--hello "send")
          (if (null how) (should (equal written '("send" "configure")))
            (should (equal written '("configure")))
            (when text
              (should (string-match-p "was not sent" text))
              (should-not (string-match-p "may have been" text)))
            (romacs-agent-mail-tests--settled before dir)))))))

;; The user's own draft: the agent gives up on it, and then sends it again.
(ert-deftest romacs-agent-mail-send-retired-before-the-hello-frees-the-draft ()
  (dolist (how '(timeout cancel))
    (ert-info ((format "Retired by %s" how))
      (romacs-agent-mail-tests--with-written nil
        (romacs-agent-mail-tests--with-clock late
          (save-window-excursion
            (romacs-mail-compose "a@example.org" "s")
            (let* ((draft (current-buffer))
                   (marks (lambda () (buffer-local-value 'message-sent-message-via draft)))
                   (send (lambda ()
                           (romacs-agent-mail--send
                            (romacs-mcp--object "draft" (buffer-name draft)))))
                   (first (funcall send)))
              (should (memq 'message-sent-message-via desktop-locals-to-save))
              (should (funcall marks))
              (when (eq how 'timeout) (setq late 3600))
              (romacs-agent-mail-tests--retire first how)
              ;; What a restart saves now says it was not sent.
              (should-not (funcall marks))
              (should (romacs-agent-mail-tests--drafts))
              (funcall send)
              (cl-letf (((symbol-function 'run-at-time) (lambda (_time _repeat fn &rest args) (apply fn args))))
                (romacs-agent-mail-tests--hello "send"))
              ;; The first call's failure has come, and leaves the second's mark.
              (should (equal written '("send" "configure")))
              (should (equal (funcall marks) '(mail)))
              (should-error (funcall send) :type 'user-error))))))))

;; A reply first fetches its original, which can come after the agent gave up.
(ert-deftest romacs-agent-mail-send-retired-in-the-fetch-sends-nothing ()
  (dolist (how '(nil timeout cancel))
    (romacs-agent-mail-tests--with-written t
      (let ((build (symbol-function 'romacs-agent-mail--build-compose)))
        (romacs-agent-mail-tests--with-clock late
          (cl-letf (((symbol-function 'romacs-agent-mail--build-compose)
                     (lambda (_mode arguments _orig) (funcall build "compose" arguments nil))))
            (let ((deferred (romacs-agent-mail--send
                             (apply #'romacs-mcp--object "mode" "reply" "message" "five@example.org"
                                    romacs-agent-mail-tests--message)))
                  (text nil))
              (when (eq how 'timeout) (setq late 3600))
              (when how (setq text (romacs-agent-mail-tests--retire deferred how)))
              (funcall (cdr (gethash 1 (romacs-mail--conn-pending romacs-mail--conn)))
                       (romacs-mcp--object "messages" (vector (romacs-mcp--object "name" "five@example.org"))) nil)
              (if (null how) (should (equal written '("send" "show")))
                (should (equal written '("show")))
                (when text (should (string-match-p "was not sent" text)))
                (romacs-agent-mail-tests--settled before dir)))))))))

;; Signing waits inside the call, before MCP can retire it as deferred.
(ert-deftest romacs-agent-mail-send-unwanted-while-encoding-sends-nothing ()
  (romacs-mail-test-buffers--excursion
    (dolist (how '(nil cancel withdraw close timeout))
      (let* ((peer (make-pipe-process :name "agent-mail-peer" :noquery t))
             (romacs-mcp--generation 7) (romacs-mcp--peers (list peer))
             (romacs-mcp--active nil) (romacs-mcp--queue nil) (romacs-mcp--deferred nil)
             (romacs-mcp--deferred-index (make-hash-table :test #'equal))
             (romacs-mcp--deferred-timer nil) (romacs-mcp--deferred-alarm nil)
             (romacs-mcp-peer-close-functions nil)
             (encode (symbol-function 'romacs-agent-mail--encode-to-spool)))
        (process-put peer 'legacy 'ready)
        (unwind-protect
            (romacs-agent-mail-tests--with-written t
              (romacs-agent-mail-tests--with-clock late
                (cl-letf (((symbol-function 'romacs-agent-mail--encode-to-spool)
                           (lambda (buf)
                             (prog1 (funcall encode buf)
                               (pcase how
                                 ('cancel (romacs-mcp--cancel peer 1))
                                 ;; Another call's withdrawal is not this one's.
                                 ('nil (romacs-mcp--withdraw peer 9 2))
                                 ('withdraw (romacs-mcp--withdraw peer 9 1))
                                 ('close (romacs-mcp--close peer))
                                 ('timeout (setq late 3600)))))))
                  (romacs-mcp--run
                   (list :peer peer :generation 7 :error nil :cancelled nil :held nil :quit nil
                         :message (romacs-mcp--object
                                   "jsonrpc" "2.0" "id" 1 "method" "tools/call"
                                   "params" (romacs-mcp--object
                                             "name" "mail_send" "arguments"
                                             (apply #'romacs-mcp--object romacs-agent-mail-tests--message)))))
                  (if (null how) (should (equal written '("send")))
                    (should-not written)
                    (romacs-agent-mail-tests--settled before dir)))))
          (dolist (timer (list romacs-mcp--deferred-timer romacs-mcp--deferred-alarm))
            (when (timerp timer) (cancel-timer timer)))
          (when (process-live-p peer) (delete-process peer)))))))

;;; One draft, one message

(defmacro romacs-agent-mail-tests--with-draft (&rest body)
  "Run BODY with a `draft' of the user's and a daemon that has yet to answer.
BODY sees `sent', the callbacks of the sends asked for, newest first, and
`send', which has the agent send the draft, with more arguments if given."
  (declare (indent 0) (debug t))
  `(romacs-agent-mail-tests--with-written t
     (let* ((sent nil) (draft nil)
            (message-confirm-send nil) (message-kill-buffer-on-exit nil)
            (send (lambda (&rest more)
                    (romacs-agent-mail--send
                     (apply #'romacs-mcp--object "draft" (buffer-name draft) more)))))
       (cl-letf (((symbol-function 'romacs-layer-notify) #'ignore)
                 ((symbol-function 'romacs-mail-request)
                  (lambda (method _params callback &optional admit)
                    (when (and (equal method "send") (or (null admit) (funcall admit)))
                      (push callback sent)))))
         (save-window-excursion
           (romacs-mail-compose "a@example.org" "s")
           (setq draft (current-buffer))
           (message-goto-body)
           (insert "body")
           ,@body)))))

(defun romacs-agent-mail-tests--drafts ()
  "The names of the drafts the agent is told of."
  (mapcar (lambda (draft) (gethash "draft" draft)) (romacs-agent-mail--list-drafts)))

(ert-deftest romacs-agent-mail-send-sends-a-draft-once ()
  (pcase-dolist (`(,first ,second) '((agent agent) (user agent) (agent user)))
    (ert-info ((format "%s, then %s" first second))
      (romacs-agent-mail-tests--with-draft
        (should (equal (romacs-agent-mail-tests--drafts) (list (buffer-name draft))))
        ;; A dry run sends nothing, so it neither claims the draft nor minds a claim.
        (funcall send "dry_run" t)
        (if (eq first 'agent) (funcall send) (message-send-and-exit))
        (should (= (length sent) 1))
        (should-not (romacs-agent-mail-tests--drafts))
        (funcall send "dry_run" t)
        (if (eq second 'agent)
            (should (string-match-p "sent already" (cadr (should-error (funcall send) :type 'user-error))))
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (user-error "%s" prompt))))
            (with-current-buffer draft
              (should (string-match-p "resend" (cadr (should-error (message-send) :type 'user-error)))))))
        (should (= (length sent) 1))))))

;; Signing waits inside the user's own send, and the agent's can come then.
(ert-deftest romacs-agent-mail-send-refuses-a-draft-the-user-is-sending ()
  (dolist (fails '(nil error quit))
    (ert-info ((format "Encoding: %s" (or fails "done")))
      (romacs-agent-mail-tests--with-draft
        (let ((encode (symbol-function 'message-encode-message-body)) (refused nil))
          (cl-letf (((symbol-function 'message-encode-message-body)
                     (lambda ()
                       (unless refused
                         (setq refused (condition-case err (progn (funcall send) 'sent)
                                         (user-error (cadr err)))))
                       (when fails (signal fails '("no key")))
                       (funcall encode))))
            (should (eq fails (condition-case err (progn (message-send) nil) ((error quit) (car err))))))
          (should (string-match-p "sent already" refused))
          (should (= (length sent) (if fails 0 1)))
          ;; One that did not go can go again.
          (should (eq (and fails t) (and (romacs-agent-mail-tests--drafts) t))))))))

(ert-deftest romacs-agent-mail-send-sends-all-of-a-narrowed-draft ()
  (romacs-agent-mail-tests--with-draft
    (goto-char (point-max))
    (insert "\nand the rest")
    (message-goto-body)
    (narrow-to-region (point-min) (line-end-position))
    (let* ((encoded nil)
           (encode (symbol-function 'romacs-agent-mail--encode-to-spool)))
      (cl-letf (((symbol-function 'romacs-agent-mail--encode-to-spool)
                 (lambda (buf) (setq encoded (funcall encode buf)))))
        (funcall send))
      (should (string-match-p "and the rest" (with-temp-buffer
                                               (insert-file-contents (plist-get encoded :spool))
                                               (buffer-string))))
      (should (buffer-narrowed-p)))))

(ert-deftest romacs-agent-mail-send-frees-a-draft-whatever-the-cleanup ()
  (romacs-agent-mail-tests--with-draft
    (funcall send)
    (cl-letf (((symbol-function 'delete-file) (lambda (&rest _) (signal 'quit nil))))
      (condition-case nil (funcall (car sent) nil (romacs-mail--error "smtp" "why")) (quit nil)))
    (should (romacs-agent-mail-tests--drafts))))

(ert-deftest romacs-agent-mail-send-frees-a-draft-that-did-not-go ()
  (pcase-dolist (`(,kind ,free) '(("smtp" t) ("withdrawn" t) ("unavailable" t) ("unconfirmed" nil) ("disconnected" nil)))
    (ert-info (kind :prefix "Error: ")
      (romacs-agent-mail-tests--with-draft
        (funcall send)
        (funcall (car sent) nil (romacs-mail--error kind "why"))
        (should (buffer-live-p draft))
        (should (eq free (and (romacs-agent-mail-tests--drafts) t)))
        (if free (funcall send) (should-error (funcall send) :type 'user-error))
        (should (= (length sent) (if free 2 1))))))
  ;; The user sent it too, as Message asked: that send may be under way.
  (romacs-agent-mail-tests--with-draft
    (funcall send)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t)))
      (with-current-buffer draft (message-send)))
    (funcall (cadr sent) nil (romacs-mail--error "smtp" "why"))
    (should-error (funcall send) :type 'user-error)
    (should (= (length sent) 2))))

(ert-deftest romacs-agent-mail-unanswered-stays-in-doubt-when-the-user-s-retry-is-refused ()
  (romacs-agent-mail-tests--with-draft
    (let ((romacs-mail-send--last-failed nil))
      (funcall send)
      (funcall (car sent) nil (romacs-mail--error "disconnected" "gone"))
      (cl-letf (((symbol-function 'y-or-n-p) #'always))
        (with-current-buffer draft (message-send)))
      (funcall (car sent) nil (romacs-mail--error "unavailable" "why"))
      (dolist (buffer (list draft (plist-get romacs-mail-send--last-failed :buffer)))
        (should (string-search "Maybe sent" (buffer-local-value 'header-line-format buffer)))
        (should (memq 'mail (buffer-local-value 'message-sent-message-via buffer)))))))

(ert-deftest romacs-agent-mail-send-frees-a-draft-it-could-not-encode ()
  (romacs-agent-mail-tests--with-draft
    (dolist (failure '(error quit))
      (cl-letf (((symbol-function 'message-send-mail) (lambda (&rest _) (signal failure '("no key")))))
        (should (eq failure (condition-case err (funcall send) ((error quit) (car err))))))
      (should (romacs-agent-mail-tests--drafts)))
    (funcall send)
    (should (= (length sent) 1))
    ;; A failed dry run leaves another send's claim alone.
    (cl-letf (((symbol-function 'message-send-mail) (lambda (&rest _) (error "No key"))))
      (should-error (funcall send "dry_run" t)))
    (should-not (romacs-agent-mail-tests--drafts))))

(ert-deftest romacs-agent-mail-sent-keeps-a-draft-edited-meanwhile ()
  (dolist (edited '(nil t))
    (romacs-agent-mail-tests--with-draft
      (funcall send)
      (with-current-buffer draft
        ;; Fontifying is no edit.
        (with-silent-modifications (put-text-property (point-min) (point-max) 'face 'bold))
        (when edited (goto-char (point-max)) (insert "an afterthought")))
      (funcall (car sent) (romacs-mcp--object "message_id" "<s@example.org>") nil)
      (should (eq edited (buffer-live-p draft)))
      (when edited
        (should (string-suffix-p "an afterthought" (with-current-buffer draft (buffer-string))))
        ;; What was sent stays sent.
        (should-error (funcall send) :type 'user-error)))))

(ert-deftest romacs-agent-mail-e2e-draft-send-dry-run-and-allowlist ()
  (romacs-mail-test-buffers--excursion
    (let ((mail-root (make-temp-file "rmail-agent-send-" t)))
      (unwind-protect
          (progn
            (romacs-agent-mail-tests--seed-maildir mail-root)
            (let ((attach-file (expand-file-name "note.txt" mail-root)))
              (with-temp-file attach-file (insert "attachment body"))
              (romacs-agent-mail-tests--with-daemon mail-root "allowed@example.org"
                ;; 1. Draft a reply to Alice's thread with an attachment (without showing window)
                (pcase-let ((`(,ok . ,sr)
                             (romacs-agent-mail-tests--call
                              "mail_search" (romacs-mcp--object "from" "alice"))))
                  (should ok)
                  (let ((tid (gethash "thread" (aref (gethash "threads" sr) 0))))
                    (pcase-let ((`(,ok2 . ,dr)
                                 (romacs-agent-mail-tests--call
                                  "mail_draft"
                                  (romacs-mcp--object "mode" "reply" "thread" tid
                                                      "body" "Thanks, approved."
                                                      "attachments" attach-file
                                                      "show" :false))))
                      (should ok2)
                      (let ((draft-name (gethash "draft" dr)))
                        (should (buffer-live-p (get-buffer draft-name)))
                        (should (string-match-p "me@example\\.org" (gethash "from" dr)))
                        (should (string-match-p "Q4 Invoice Review" (gethash "subject" dr)))
                        (should (equal (gethash "attachments" dr) (vector attach-file)))

                        ;; 2. Dry-run send validates MIME, reports recipient_policy, keeps draft alive
                        (pcase-let ((`(,ok3 . ,dry)
                                     (romacs-agent-mail-tests--call
                                      "mail_send" (romacs-mcp--object "draft" draft-name "dry_run" t))))
                          (should ok3)
                          (should (equal (gethash "status" dry) "dry_run"))
                          (should (> (gethash "size_bytes" dry) 100))
                          (let ((pol (gethash "recipient_policy" dry)))
                            (should (eq (gethash "allowlist_active" pol) t))
                            (should (eq (gethash "allowed" pol) :false))
                            (should (> (length (gethash "refused" pol)) 0)))
                          (should (buffer-live-p (get-buffer draft-name))))

                        ;; 2b. Draft lifecycle: list, get, update (preserving attachments & clearing Cc), discard
                        (pcase-let ((`(,okl . ,ls)
                                     (romacs-agent-mail-tests--call
                                      "mail_draft" (romacs-mcp--object "action" "list"))))
                          (should okl)
                          (should (>= (length (gethash "drafts" ls)) 1)))
                        (pcase-let ((`(,oku . ,upd)
                                     (romacs-agent-mail-tests--call
                                      "mail_draft" (romacs-mcp--object "action" "update" "draft" draft-name
                                                                       "subject" "Updated Subject"
                                                                       "body" "Edited body only."
                                                                       "cc" []))))
                          (should oku)
                          (should (equal (gethash "subject" upd) "Updated Subject"))
                          (should (eq (gethash "cc" upd) :null))
                          (should (equal (gethash "attachments" upd) (vector attach-file))))

                        ;; 3. Actual send to disallowed recipient fails cleanly via daemon allowlist
                        (pcase-let ((`(,ok4 . ,err)
                                     (romacs-agent-mail-tests--call
                                      "mail_send" (romacs-mcp--object "draft" draft-name))))
                          (should-not ok4)
                          (should (string-match-p "refused" err))
                          (should (buffer-live-p (get-buffer draft-name))))
                        (pcase-let ((`(,okd . ,disc)
                                     (romacs-agent-mail-tests--call
                                      "mail_draft" (romacs-mcp--object "action" "discard" "draft" draft-name))))
                          (should okd)
                          (should (equal (gethash "status" disc) "discarded"))
                          (should-not (buffer-live-p (get-buffer draft-name))))))

                  ;; 3b. Forward multipart message keeps clean headers and includes plain body
                  (pcase-let ((`(,okr . ,rd)
                               (romacs-agent-mail-tests--call "mail_read" (romacs-mcp--object "thread" tid))))
                    (should okr)
                    (let ((mid0 (gethash "message" (aref (gethash "messages" rd) 0))))
                      (pcase-let ((`(,okf . ,fwd)
                                   (romacs-agent-mail-tests--call
                                    "mail_send"
                                    (romacs-mcp--object "mode" "forward" "message" mid0
                                                        "to" "allowed@example.org"
                                                        "body" "FYI invoice."
                                                        "dry_run" t))))
                        (should okf)
                        (should (equal (gethash "from" fwd) "Me <me@example.org>"))
                        (should (equal (gethash "to" fwd) "allowed@example.org"))
                        (should (eq (gethash "cc" fwd) :null))
                        (should (string-match-p "quarterly budget invoice" (gethash "body" fwd)))
                        (should-not (string-match-p "<#multipart" (gethash "body" fwd)))
                        (should (eq (gethash "allowed" (gethash "recipient_policy" fwd)) t)))))))

                ;; 4. Direct compose send dry-run + account without SMTP rejected + sync noop
                (pcase-let ((`(,ok5 . ,dry2)
                             (romacs-agent-mail-tests--call
                              "mail_send"
                              (romacs-mcp--object "from" "Work"
                                                  "to" ["allowed@example.org"]
                                                  "subject" "Hello"
                                                  "body" "Testing direct send."
                                                  "dry_run" t))))
                  (should ok5)
                  (should (equal (gethash "status" dry2) "dry_run"))
                  (should-not (gethash "draft" dry2))
                  (should (eq (gethash "allowed" (gethash "recipient_policy" dry2)) t)))
                (pcase-let ((`(,ok6 . ,err2)
                             (romacs-agent-mail-tests--call
                              "mail_send"
                              (romacs-mcp--object "from" "Personal"
                                                  "to" "allowed@example.org"
                                                  "subject" "No SMTP"
                                                  "body" "Should fail."
                                                  "dry_run" t))))
                  (should-not ok6)
                  (should (string-match-p "no SMTP" err2)))
                (pcase-let ((`(,oks . ,syn)
                             (romacs-agent-mail-tests--call "mail_sync" (romacs-mcp--object))))
                  (should oks)
                  (should (equal (gethash "status" syn) "noop"))))))
        (delete-directory mail-root t)))))

(ert-deftest romacs-agent-mail-test-merge-accounts-provider-defaults ()
  "Provider-backed accounts report `can_send' and `can_sync' via provider defaults."
  (let ((romacs-mail-root "/tmp/mail")
        (romacs-mail-accounts
         '(("Gmail" :address "u@gmail.com" :name "User" :provider gmail
            :maildir "Gmail" :pass "google/u"))))
    (let* ((merged (romacs-agent-mail--merge-accounts (make-hash-table :test #'equal)))
           (acct (aref merged 0)))
      (should (eq (gethash "can_send" acct) t))
      (should (eq (gethash "can_sync" acct) t)))))

(provide 'romacs-agent-mail-tests)
;;; romacs-agent-mail-tests.el ends here
