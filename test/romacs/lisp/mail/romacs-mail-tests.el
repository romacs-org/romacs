;;; romacs-mail-tests.el --- Tests for built-in Romacs mail UI -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Unit and integration tests for `romacs-mail*.el': pure account expansion,
;; defaults, SQLite list paging via `romacs-rows-sql', GNU message reply/forward,
;; CRLF/cached crypto decoding, reconnect resilience, and async spool send.

;;; Code:

(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-test-support))

(declare-function sqlite-open "sqlite.c")
(declare-function sqlite-execute "sqlite.c")
(declare-function sqlite-close "sqlite.c")

(defvar hl-line-overlay)
(defvar shr-inhibit-images)

;;; Pure account expansion tests

(ert-deftest romacs-mail-account-expansion-defaults-and-tls ()
  (let* ((entry '("Work" :address "me@example.org" :name "Me"
                  :imap "imap.example.org" :smtp "smtp.example.org:587"
                  :maildir "~/Mail/Work" :sync two-way))
         (wire (romacs-mail--expand-account entry "~/Mail"))
         (smtp (gethash "smtp" wire))
         (imap (gethash "imap" wire)))
    (should (equal (gethash "name" wire) "Work"))
    (should (equal (gethash "address" wire) "me@example.org"))
    (should (equal (gethash "display" wire) "Me"))
    (should (equal (gethash "maildir" wire) "Work"))
    (should (equal (gethash "sent" wire) "Sent"))
    (should (equal (gethash "host" smtp) "smtp.example.org"))
    (should (eql (gethash "port" smtp) 587))
    (should (equal (gethash "tls" smtp) "starttls"))
    (should (equal (gethash "user" smtp) "me@example.org"))
    (should (eq (gethash "pass" smtp) :null))
    (should (equal (gethash "host" imap) "imap.example.org"))
    (should (eql (gethash "port" imap) 993))
    (should (equal (gethash "tls" imap) "tls"))
    (should (equal (gethash "user" imap) "me@example.org"))
    (should (eq (gethash "pass" imap) :null))
    (should (equal (gethash "sync" imap) "two-way"))
    (should (equal (gethash "folders" imap) [["*" :null]]))
    (should (equal (gethash "idle" imap) "INBOX"))))

(ert-deftest romacs-mail-account-expansion-gmail-and-folders ()
  (let* ((gmail (romacs-mail--expand-account
                 '("Gmail" :address "u@example.com" :name "User"
                   :provider gmail :pass "mail/gmail")
                 "~/Mail"))
         (g-imap (gethash "imap" gmail))
         (g-smtp (gethash "smtp" gmail))
         (domain (romacs-mail--expand-account
                  '("Domain" :address "u@example.org" :name "User"
                    :imap "imap.example.org:993" :smtp "smtp.example.org"
                    :sync pull :folders ("INBOX" ("Sent" . pull-push)))
                  "~/Mail"))
         (d-imap (gethash "imap" domain))
         (archive (romacs-mail--expand-account
                   '("Archive" :address "old@example.org")
                   "~/Mail")))
    (should (equal (gethash "maildir" gmail) "Gmail"))
    (should (equal (gethash "sent" gmail) "[Gmail]/Sent Mail"))
    (should (equal (gethash "host" g-imap) "imap.gmail.com"))
    (should (eql (gethash "port" g-imap) 993))
    (should (equal (gethash "tls" g-imap) "tls"))
    (should (equal (gethash "pass" g-imap) "mail/gmail"))
    (should (equal (gethash "host" g-smtp) "smtp.gmail.com"))
    (should (eql (gethash "port" g-smtp) 465))
    (should (equal (gethash "tls" g-smtp) "tls"))
    (should (equal (gethash "sync" d-imap) "pull"))
    (should (equal (gethash "folders" d-imap) [["INBOX" :null] ["Sent" "pull-push"]]))
    (should (eq (gethash "imap" archive) :null))
    (should (eq (gethash "smtp" archive) :null))))

(ert-deftest romacs-mail-account-replaces-by-name ()
  (romacs-mail-test-buffers--excursion
    (let ((romacs-mail-accounts nil)
          (romacs-mail--conn nil))
      (romacs-mail-account "Work" :address "a@example.org" :name "A")
      (romacs-mail-account "Home" :address "b@example.org" :name "B")
      (romacs-mail-account "Work" :address "a2@example.org" :name "A2")
      (should (= (length romacs-mail-accounts) 2))
      (should (equal (mapcar #'car romacs-mail-accounts) '("Work" "Home")))
      (should (equal (plist-get (cdr (assoc "Work" romacs-mail-accounts)) :address)
                     "a2@example.org")))))

;;; Pure formatting, date context, and GNU message reply/forward tests

(ert-deftest romacs-mail-date-context-and-formatting ()
  (let* ((now 1764936000)
         (ctx (romacs-mail-date-context now)))
    (should (equal (romacs-mail-relative-date now ctx)
                   (format-time-string "%H:%M" (seconds-to-time now))))
    (should (equal (romacs-mail-relative-date (- now 86400) ctx) "Yesterday"))
    (should (equal (romacs-mail-relative-date (- now (* 400 86400)) ctx)
                   (format-time-string "%Y-%m-%d" (seconds-to-time (- now (* 400 86400))))))
    (should (eq (romacs-mail-tag-face "inbox") 'romacs-mail-tag-inbox))
    (should (eq (romacs-mail-tag-face "custom-x") (romacs-mail-tag-face "custom-x")))
    (should (eq (lookup-key romacs-mail-home-mode-map "?") #'romacs-mail-home-help))
    (should (eq (lookup-key romacs-mail-search-mode-map "?") #'romacs-mail-search-help))
    (should (eq (lookup-key romacs-mail-show-mode-map "?") #'romacs-mail-show-help))))

(ert-deftest romacs-mail-reply-and-forward-via-message-el ()
  (romacs-mail-test-buffers--excursion
    (let* ((tmp (make-temp-file "rmail-rf-" t)) (eml (expand-file-name "orig.eml" tmp))
           (body-file (expand-file-name "big.txt" tmp))
           (romacs-mail-accounts '(("Work" :address "work@example.org" :name "Work User")
                                   ("Home" :address "home@example.net" :name "Home User"))))
      (unwind-protect
          (with-temp-file body-file
            (insert "Body from body_file with quote."))
          (with-temp-file eml
            (insert "Delivered-To: alias@example.org\r\n"
                    "Delivered-To: home@example.net\r\n"
                    "From: \"Doe, Alice\" <alice@example.com>\r\n"
                    "Reply-To: reply@example.com\r\n"
                    "To: Home User <home@example.net>, \"Smith, Bob\" <bob@example.com>\r\n"
                    "Cc: Carol <carol@example.com>\r\n"
                    "Subject: =?UTF-8?Q?Caf=C3=A9_Notes?=\r\n"
                    "Message-ID: <msg-1@example.com>\r\n"
                    "References: <root@example.com>\r\n\r\n"
                    "Raw undecoded body.\r\n"))
          (let ((msg (romacs-agent-rpc-object
                      "id" 42 "path" eml "body" :null "body_file" body-file
                      "encrypted" :false "signed" :false)))
            ;; Wide reply: picks Home account (2nd Delivered-To), obeys Reply-To,
            ;; keeps quoted comma name, decodes RFC 2047, cites body_file.
            (romacs-mail-reply msg t)
            (let ((reply-buf (current-buffer)))
              (unwind-protect
                  (progn
                    (should (eq message-send-mail-function #'romacs-mail-send-it))
                    (should (string-match-p "home@example\\.net" (message-fetch-field "from")))
                    (should (string-match-p "reply@example\\.com" (message-fetch-field "to")))
                    (should (string-match-p "bob@example\\.com" (or (message-fetch-field "cc") "")))
                    (should-not (string-match-p "home@example\\.net" (or (message-fetch-field "cc") "")))
                    (should (string-match-p "Café Notes" (message-fetch-field "subject")))
                    (should (string-match-p "Body from body_file with quote\\." (buffer-string))))
                (let ((kill-buffer-query-functions nil)) (kill-buffer reply-buf))))
            ;; Forward: decodes RFC 2047 subject and includes body_file text (never :null).
            (romacs-mail-forward msg)
            (let ((fwd-buf (current-buffer)))
              (unwind-protect
                  (progn
                    (should (string-match-p "Café Notes" (message-fetch-field "subject")))
                    (should (string-match-p "Body from body_file with quote\\." (buffer-string)))
                    (should-not (string-match-p ":null" (buffer-string))))
                (let ((kill-buffer-query-functions nil)) (kill-buffer fwd-buf)))))
        (delete-directory tmp t)))))

;; Marking mail read renames its file, also while its body is being decoded.
(ert-deftest romacs-mail-an-answer-has-the-headers-of-its-file-or-is-none ()
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory dir :suffix "-romacs-mail"
      (let* ((path (file-name-concat dir "a:2,"))
             (msg (romacs-agent-rpc-object "mail" "x@example.org" "message_id" "x@example.org" "from" "Ann <ann@example.org>"
                                           "to" "me@example.org" "subject" "S" "body" "Text." "path" path))
             (decode (symbol-function 'romacs-mail-show-resolve-body)))
        (with-temp-file path
          (insert "Message-ID: <x@example.org>\nFrom: Ann <ann@example.org>\nReply-To: list@example.org\nSubject: S\n\nText.\n"))
        (cl-letf (((symbol-function 'romacs-mail-show-resolve-body)
                   (lambda (m) (prog1 (funcall decode m) (rename-file path (concat path "S"))))))
          (romacs-mail-reply msg)
          (unwind-protect (should (equal (message-fetch-field "To") "list@example.org"))
            (let ((kill-buffer-query-functions nil)) (set-buffer-modified-p nil) (kill-buffer))))
        (let ((buffers (buffer-list)))
          (should-error (romacs-mail-reply msg) :type 'user-error)
          (should-error (romacs-mail-forward msg) :type 'user-error)
          (should (equal buffers (buffer-list))))))))

;; Decoded headers are shorter than those of the file.
(ert-deftest romacs-mail-an-answer-has-nothing-of-the-file-s-own-body ()
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory dir :suffix "-romacs-mail"
      (dolist (file '(("Decoded." . "Content-Type: multipart/mixed; boundary=\"RAW\"\n\n--RAW\nContent-Type: text/plain\n\nRAW text of it.\n--RAW--\n")
                      ("Decoded." . "Content-Type: text/plain\nContent-Transfer-Encoding: base64\n\nUkFX\n")
                      ("" . "Content-Type: application/pdf\nContent-Transfer-Encoding: base64\nContent-Disposition: attachment; filename=\"RAW.pdf\"\n\nUkFX\n")
                      ("" . "\n")))
        (let* ((path (file-name-concat dir "a:2,S"))
               (msg (romacs-agent-rpc-object "message_id" "x@example.org" "from" "Άννα <ann@example.org>" "to" "me@example.org"
                                             "subject" "Γεια" "body" (car file) "path" path)))
          (write-region (concat "Message-ID: <x@example.org>\nFrom: =?UTF-8?B?zobOvc69zrE=?= <ann@example.org>\n"
                                "To: me@example.org\nSubject: =?UTF-8?B?zpPOtc65zrE=?=\n" (cdr file))
                        nil path nil 'silent)
          (dolist (answer '(romacs-mail-reply romacs-mail-forward))
            (ert-info ((format "%s %S" answer file))
              (funcall answer msg)
              (unwind-protect
                  (progn
                    (should (string-search "Γεια" (message-fetch-field "Subject")))
                    (should (string-search "Άννα" (buffer-string)))
                    (goto-char (point-min))
                    (search-forward mail-header-separator)
                    (should (eq (string-search "Decoded." (car file))
                                (and (search-forward "Decoded." nil t) 0)))
                    (should-not (string-match-p "RAW\\|UkFX\\|Content-T" (buffer-string))))
                (let ((kill-buffer-query-functions nil)) (set-buffer-modified-p nil) (kill-buffer))))))))))

(ert-deftest romacs-mail-an-answer-that-fails-holds-up-no-other ()
  (romacs-mail-test-buffers--excursion
    (let* ((conn (romacs-mail--conn-make))
           (process (make-pipe-process :name "romacs-mail-test" :buffer nil :noquery t))
           (debug-on-error nil)
           said got)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-mail--notify) (lambda (text &rest _) (push text said))))
            (process-put process 'romacs-mail-conn conn)
            (puthash 1 (cons "part" (lambda (&rest _) (user-error "No file"))) (romacs-mail--conn-pending conn))
            (puthash 2 (cons "part" (lambda (result _err) (setq got result))) (romacs-mail--conn-pending conn))
            (romacs-mail--filter process '("{\"id\":1,\"result\":1}" "{\"id\":2,\"result\":2}"))
            (should (equal got 2))
            (should (equal said '("No file"))))
        (delete-process process)))))

(ert-deftest romacs-mail-split-from-reads-what-the-daemon-writes ()
  "The daemon quotes no name, and joins several senders with commas."
  (pcase-dolist (`(,from ,name ,address)
                 '(("Ann <ann@example.org>" "Ann" "ann@example.org")
                   ("Doe, Ann <ann@example.org>" "Doe, Ann" "ann@example.org")
                   ("\"Doe, Ann\" <ann@example.org>" "Doe, Ann" "ann@example.org")
                   ("Ann \"Bo\" Doe <ann@example.org>" "Ann \"Bo\" Doe" "ann@example.org")
                   ("Ann <ann@example.org>, Bo <bo@example.org>" "Ann" "ann@example.org")
                   ("Άννα <ann@example.org>" "Άννα" "ann@example.org")
                   ("<ann@example.org>" nil "ann@example.org")
                   ("ann@example.org" "ann@example.org" nil)
                   ("Ann <>" "Ann" nil)
                   ("" nil nil)
                   (nil nil nil)))
    (ert-info ((format "%S" from))
      (should (equal (cons name address) (romacs-mail-split-from from))))))

(ert-deftest romacs-mail-defaults-bind-cx-m-and-agent ()
  (romacs-mail-test-buffers--excursion
    (let ((was romacs-defaults-mode)
          (orig-key (lookup-key ctl-x-map "m")))
      (mapc #'custom-reevaluate-setting romacs-defaults--session-options)
      (unwind-protect
          (progn
            (define-key ctl-x-map "m" 'compose-mail)
            (romacs-defaults-mode 1)
            (should (eq (lookup-key ctl-x-map "m") #'romacs-mail))
            (should (eq read-mail-command 'romacs-mail))
            (should (eq mail-user-agent 'romacs-mail-user-agent))
            (romacs-defaults-mode -1)
            (should (eq (lookup-key ctl-x-map "m") 'compose-mail)))
        (define-key ctl-x-map "m" orig-key)
        (when was (romacs-defaults-mode 1))))))

;;; Crypto CRLF, HTML rendering, EPG badge status, and caching tests

(ert-deftest romacs-mail-show-crypto-crlf-cache-and-sig-badge ()
  (require 'mm-decode)
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-file eml :suffix ".eml" :text "Content-Type: text/html\r\n\r\n<p>Hello <b>crypto</b></p>\r\n"
      (let ((dissect (symbol-function 'mm-dissect-buffer)) (calls 0) mime
            (msg (romacs-agent-rpc-object "id" 99 "from" "Alice <alice@example.org>" "to" "me@example.org"
                                          "subject" "Signed" "date" 1764900100 "tags" ["inbox"] "path" eml
                                          "body" "" "body_file" :null "encrypted" :false "signed" t "attachments" [])))
        (cl-letf (((symbol-function 'mm-dissect-buffer)
                   (lambda (force)
                     (cl-incf calls)
                     (setq mime (buffer-string))
                     (list (propertize "multipart/signed" 'gnus-info "Good signature") (funcall dissect force)))))
          (with-temp-buffer
            (romacs-mail-show-mode)
            (setq romacs-mail-show--thread-id 9 romacs-mail-show--messages (list msg)
                  romacs-mail-show--expanded (romacs-mail-show--initial-expanded (list msg)))
            (let ((inhibit-eol-conversion t)) (romacs-mail-show--render))
            (should (equal mime "Content-Type: text/html\n\n<p>Hello <b>crypto</b></p>\n"))
            (should (= calls 1))
            (should (string-match-p "Hello crypto" (buffer-string)))
            (should-not (string-match-p "<b>" (buffer-string)))
            (should (string-match-p "signed" (buffer-string)))
            (should-not (string-match-p "Signature:" (buffer-string)))
            (let ((pos (text-property-not-all (point-min) (point-max) 'help-echo nil)))
              (should pos)
              (should (string-match-p "Good signature" (get-text-property pos 'help-echo))))
            (romacs-mail-show-toggle)
            (romacs-mail-show-toggle)
            (should (= calls 1)))))))
  (should (eq (romacs-mail-show--sig-face 'unknown) 'romacs-mail-muted))
  (should (eq (romacs-mail-show--sig-face 'good) 'success))
  (should (eq (romacs-mail-show--sig-face 'bad) 'error))
  (should (eq (romacs-mail-show--classify-sig t "Good") 'bad))
  (should (eq (romacs-mail-show--classify-sig nil "Bad signature") 'bad))
  (should (eq (romacs-mail-show--classify-sig nil "Good signature") 'good))
  (should (eq (romacs-mail-show--classify-sig nil nil) 'unknown)))

(ert-deftest romacs-mail-show-crypto-normalizes-only-on-read ()
  (require 'mml2015)
  (require 'epg)
  (let* ((body (unibyte-string 255 128 0 13 65 10 66 13))
         (start "-----BEGIN PGP SIGNED MESSAGE-----\nHash: SHA256\n\n")
         (end "-----BEGIN PGP SIGNATURE-----\n\nabc\n-----END PGP SIGNATURE-----\n")
         (wire (concat start body "\r\n" end)) inserted input coding verified)
    (ert-with-temp-file eml :suffix ".eml" :coding 'no-conversion :text wire
      (let ((after-insert-file-functions (list (lambda (_) (setq inserted (buffer-string)) nil)))
            (mm-security-handle (list (copy-sequence "multipart/signed"))))
        (cl-letf (((symbol-function 'epg-verify-string) (lambda (_ bytes) (setq input bytes) "one\r\ntwo"))
                  ((symbol-function 'mm-dissect-buffer)
                   (lambda (_)
                     (setq coding buffer-file-coding-system)
                     (mml2015-epg-clear-verify)
                     (setq verified (buffer-string)) nil)))
          (romacs-mail-show--decode-crypto eml))))
    (should (equal (encode-coding-string inserted 'no-conversion) (concat start body "\n" end)))
    (should (equal input (concat start body "\n" end)))
    (should (eq coding 'no-conversion))
    (should (equal verified "one\r\ntwo"))))

;;; Integration tests

(ert-deftest romacs-mail-home-starts-on-first-search-updates-in-place-and-guards-visibility ()
  (romacs-mail-tests--with-daemon #'romacs-mail-tests--default-handler
    (save-window-excursion
      (romacs-mail)
      (should (romacs-mail-tests--wait
               (lambda ()
                 (and (romacs-mail-connected-p)
                      (cl-some (lambda (r) (equal (car r) "configure")) fake-requests)
                      (with-current-buffer romacs-mail-home-buffer-name
                        (eql (gethash "tag:inbox" romacs-mail-home--counts) 2))))))
      (with-current-buffer romacs-mail-home-buffer-name
        ;; Point starts on the first saved search (Inbox).
        (should (equal (romacs-page-selected-name) (romacs-mail-home--name "tag:inbox")))
        (should (string-match-p "3 threads" (buffer-string)))
        ;; An idle account has no working mark; one that syncs has.
        (cl-flet ((mark () (let ((at (romacs-page--find '(accounts "Work")))) (text-property-not-all at (romacs-page--end at) 'romacs-film nil))))
          (should-not (mark))
          (fake-send-event
           "status"
           (romacs-agent-rpc-object
            "accounts" (vector (romacs-agent-rpc-object "name" "Work" "state" "syncing" "error" :null "last" 1764900300))
            "index" (romacs-agent-rpc-object "messages" 6 "threads" 3 "indexing" :null)))
          (should (romacs-mail-tests--wait
                   (lambda () (string-match-p "syncing" (buffer-string)))))
          (let ((tick (buffer-modified-tick)))
            (should (mark))
            ;; The same status again writes nothing.
            (fake-send-event
             "status"
             (romacs-agent-rpc-object
              "accounts" (vector (romacs-agent-rpc-object "name" "Work" "state" "syncing" "error" :null "last" 1764900300))
              "index" (romacs-agent-rpc-object "messages" 6 "threads" 3 "indexing" :null)))
            (accept-process-output nil 0.05)
            (should (= (buffer-modified-tick) tick))))
        ;; Hide home buffer and send `changed': must NOT fire count RPCs while hidden.
        (let ((other (get-buffer-create "*scratch*"))
              (before-counts (cl-count-if (lambda (r) (equal (car r) "count")) fake-requests)))
          (set-window-buffer (selected-window) other)
          (fake-send-event "changed" (romacs-agent-rpc-object "threads" [1]))
          (accept-process-output nil 0.05)
          (should (= (cl-count-if (lambda (r) (equal (car r) "count")) fake-requests)
                     before-counts)))))))

(ert-deftest romacs-mail-search-pages-sqlite-tags-events-and-reconnect ()
  (romacs-mail-tests--with-daemon #'romacs-mail-tests--default-handler
    (save-window-excursion
      (romacs-mail-search "tag:inbox")
      (let ((buf (get-buffer "*romacs-mail-search: tag:inbox*")))
        (should buf)
        (should (romacs-mail-tests--wait
                 (lambda ()
                   (with-current-buffer buf
                     (and romacs-mail-search--source
                          (= (length (romacs-list-shown-rows)) 2))))))
        (with-current-buffer buf
          (should (= (plist-get (romacs-list-row) :id) 1))
          (should (string-match-p "Alpha Subject" (buffer-string)))
          (should (string-match-p "(2)" (buffer-string)))
          ;; Archive key sends `-inbox -unread +archived' on the row's messages, by name.
          (call-interactively #'romacs-mail-archive)
          (should (romacs-mail-tests--wait
                   (lambda ()
                     (cl-some (lambda (r)
                                (and (equal (car r) "tag")
                                     (equal (gethash "change" (cadr r)) "id:\"<m1@example.org>\"")
                                     (equal (gethash "add" (cadr r)) ["archived"])
                                     (equal (gethash "remove" (cadr r)) ["inbox" "unread"])))
                              fake-requests))))
          ;; Mutate fixture DB and push `changed' event -> row list updates.
          (let ((wdb (sqlite-open fake-db)))
            (unwind-protect
                (sqlite-execute wdb "update threads set tags = 'archived', unread = 0 where id = 1")
              (sqlite-close wdb)))
          (fake-send-event "changed" (romacs-agent-rpc-object "threads" [1]))
          (should (romacs-mail-tests--wait
                   (lambda ()
                     (with-current-buffer buf
                       (romacs-list-rows-redraw)
                       (= (length (romacs-list-shown-rows)) 1)))))
          (should (= (plist-get (romacs-list-row) :id) 2))
          ;; Push `arrived' event -> icon-prefixed toast fired.
          (fake-send-event "arrived" (romacs-agent-rpc-object "account" "Work" "folder" "Inbox" "count" 3 "threads" [9]))
          (should (romacs-mail-tests--wait
                   (lambda () (cl-some (lambda (x) (string-match-p "3 new in Inbox" (car x))) fake-toasts))))
          ;; Simulate unexpected daemon drop: SQLite stays open for live search buffer,
          ;; and reconnect timer fires and re-searches cleanly.
          (let ((search-count-before (cl-count-if (lambda (r) (equal (car r) "search")) fake-requests)))
            (romacs-agent-rpc-close fake-peer)
            (should (romacs-mail-tests--wait (lambda () romacs-mail--reconnect-timer)))
            ;; Live search buffer can still redraw from its SQLite handle without error.
            (romacs-list-rows-redraw)
            (should (= (length (romacs-list-shown-rows)) 1))
            ;; Fire reconnect timer -> reconnects and refreshes open search buffer.
            (timer-event-handler romacs-mail--reconnect-timer)
            (should (romacs-mail-tests--wait
                     (lambda ()
                       (and (romacs-mail-connected-p)
                            (> (cl-count-if (lambda (r) (equal (car r) "search")) fake-requests)
                               search-count-before)))))))))))

(ert-deftest romacs-mail-show-collapse-unread-changed-and-part ()
  (romacs-mail-test-buffers--excursion
    (let* ((tmp-dir (make-temp-file "rmail-show" t))
           (body-file (expand-file-name "big.txt" tmp-dir))
           (att-file (expand-file-name "doc.txt" tmp-dir))
           (flagged nil))
      (unwind-protect
          (progn
            (with-temp-file body-file (insert "Loaded from body_file successfully."))
            (with-temp-file att-file (insert "Attachment content."))
            (romacs-mail-tests--with-daemon
                (lambda (method params id)
                  (pcase method
                    ("show"
                     (romacs-agent-rpc-result
                      id (romacs-agent-rpc-object
                          "messages"
                          (vector
                           (romacs-agent-rpc-object
                            "id" 10 "thread" 1 "mail" "m10@example.org" "message_id" "m10@example.org" "date" 1764900100
                            "from" "Alice <alice@example.org>" "to" "me@example.org" "cc" ""
                            "subject" "Thread Topic" "tags" (if flagged ["inbox" "flagged"] ["inbox"]) "path" ""
                            "body" "First collapsed body." "body_file" :null
                            "encrypted" :false "signed" :false "attachments" [])
                           (romacs-agent-rpc-object
                            "id" 11 "thread" 1 "mail" "m11@example.org" "message_id" "m11@example.org" "date" 1764900200
                            "from" "Bob <bob@example.org>" "to" "me@example.org" "cc" ""
                            "subject" "Re: Thread Topic" "tags" ["inbox" "unread"] "path" ""
                            "body" :null "body_file" body-file
                            "encrypted" :false "signed" :false
                            "attachments" (vector (romacs-agent-rpc-object
                                                   "part" 2 "name" "doc.txt"
                                                   "type" "text/plain" "size" 19)))))))
                    ("part"
                     (romacs-agent-rpc-result id (romacs-agent-rpc-object "path" att-file)))
                    (_ (romacs-mail-tests--default-handler method params id))))
              (save-window-excursion
                (let ((romacs-mail-thread-view 'flat))
                  (romacs-mail-show "m10@example.org"))
                (let ((buf (get-buffer "*romacs-mail-thread: m10@example.org*")))
                  (should (romacs-mail-tests--wait
                           (lambda ()
                             (with-current-buffer buf
                               (= (length romacs-mail-show--messages) 2)))))
                  ;; Unread removed automatically on open.
                  (should (romacs-mail-tests--wait
                           (lambda ()
                             (cl-some (lambda (r)
                                        (and (equal (car r) "tag")
                                             (equal (gethash "query" (cadr r)) "id:\"<m11@example.org>\"")
                                             (equal (gethash "remove" (cadr r)) ["unread"])))
                                      fake-requests))))
                  (with-current-buffer buf
                    ;; Msg 10 (read, non-last) is collapsed; msg 11 (unread, last) expanded with body_file.
                    (should-not (string-match-p "First collapsed body" (buffer-string)))
                    (should (string-match-p "Loaded from body_file successfully" (buffer-string)))
                    ;; `changed' event refreshes tags on the open thread buffer!
                    (setq flagged t)
                    (fake-send-event "changed" (romacs-agent-rpc-object "threads" [1]))
                    (should (romacs-mail-tests--wait
                             (lambda ()
                               (with-current-buffer buf
                                 (string-match-p "flagged" (buffer-string))))))
                    ;; Toggle msg 10 expands it.
                    (goto-char (point-min))
                    (romacs-mail-point-seen)
                    (romacs-mail-show-toggle)
                    (should (string-match-p "First collapsed body" (buffer-string)))
                    ;; RET on attachment asks `part' and visits returned path.
                    (let ((pos (text-property-not-all (point-min) (point-max) 'romacs-mail-attachment nil)))
                      (should pos)
                      (goto-char pos)
                      (romacs-mail-point-seen)
                      (romacs-mail-show-open-or-toggle)
                      (should (romacs-mail-tests--wait
                               (lambda () (get-file-buffer att-file))))
                      (kill-buffer (get-file-buffer att-file))))))))
        (delete-directory tmp-dir t)))))

;; The sender chooses an attachment's name, the reader where it goes.
;; The prompt reads a leading ~ and any $ as more than a name.
(defconst romacs-mail-tests--attachment-names
  '(("a b.txt" . "a b.txt") ("../victim" . "victim") ("sub/../../victim" . "victim")
    ("/etc/victim" . "victim") ("/ssh:h:/f" . "f") ("~" . "_") ("~x" . "_x") ("a~" . "a~") ("$HOME" . "_HOME")
    ("${HOME}" . "_{HOME}") ("a\nb\e[31m\177" . "a_b_[31m_") ("Re: x: y.pdf" . "Re_ x_ y.pdf") ("ssh:h:f" . "ssh_h_f")
    ;; What reorders or breaks the line can hide the real extension.
    ("a\u202egnp.exe" . "a_gnp.exe") ("\u202a\u202b\u202c\u202d\u2066\u2067\u2068\u2069" . "________")
    ("\u200e\u200f\u061c\u2028\u2029" . "_____") ("\u05d0\u200d\u0639.txt" . "\u05d0\u200d\u0639.txt")
    ("" . "attachment") ("." . "attachment") (".." . "attachment") ("x/.." . "attachment") ("x/" . "attachment"))
  "Names a sender may give, with the file each is saved as in a directory.")

(ert-deftest romacs-mail-attachment-file-stays-in-its-directory ()
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory dir :suffix "-rmail"
      (pcase-dolist (`(,name . ,leaf) romacs-mail-tests--attachment-names)
        (ert-info (name :prefix "Name: ")
          (dolist (dest (list dir (directory-file-name dir)))
            (should (equal (romacs-mail-attachment-file name dest) (concat dir leaf))))
          ;; A file the reader names is that file.
          (should (equal (romacs-mail-attachment-file name (concat dir "mine")) (concat dir "mine")))
          (should (equal (romacs-mail-attachment-file name "/") (concat "/" leaf)))
          (should-not (file-remote-p (romacs-mail-attachment-file name "/"))))))))

(ert-deftest romacs-mail-attachment-file-is-no-directory ()
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory root :suffix "-rmail"
      (let ((dir (concat root "in/")) (elsewhere (concat root "elsewhere")))
        (make-directory dir)
        (make-directory elsewhere)
        (make-symbolic-link elsewhere (concat dir "link"))
        (make-directory (concat dir "sub"))
        (dolist (name '("link" "sub"))
          ;; The directory, or what the prompt offered, unchanged.
          (dolist (dest (list dir (concat dir name)))
            (should-error (romacs-mail-attachment-file name dest) :type 'user-error))
          ;; A slash says the directory is meant.
          (should (equal (romacs-mail-attachment-file name (concat dir name "/")) (concat dir name "/" name))))))))

(ert-deftest romacs-mail-save-attachment-offers-the-name-it-saves ()
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory dir :suffix "-rmail"
      (pcase-dolist (`(,name . ,leaf) romacs-mail-tests--attachment-names)
        (ert-info (name :prefix "Name: ")
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt _table &optional _pred _match initial &rest _)
                       (if (consp initial) (car initial) initial)))
                    (default-directory dir) (use-dialog-box nil))
            (should (equal (expand-file-name
                            (read-file-name "Save to: " nil nil nil (romacs-mail-attachment-name name)))
                           (concat dir leaf)))))))))

(ert-deftest romacs-mail-save-attachment-tells-parts-of-one-name-apart ()
  "The part asked for is the one chosen, and a name that looks numbered is its own."
  (romacs-mail-test-buffers--excursion
    (let* ((msg (romacs-agent-rpc-object
                 "id" 1 "mail" "m1@example.org" "attachments"
                 (vconcat (seq-map-indexed (lambda (name i) (romacs-agent-rpc-object "name" name "part" (+ i 2)))
                                           '("a.png" "a.png" "a.png (2)")))))
           (offered nil) (asked nil) (names nil))
      (cl-letf (((symbol-function 'romacs-mail--with-message) (lambda (fn &rest _) (funcall fn msg)))
                ((symbol-function 'read-file-name)
                 (lambda (_prompt &optional _dir _default _match initial &rest _) (push initial names) "/nowhere/a"))
                ((symbol-function 'romacs-mail-request)
                 (lambda (_method params &rest _) (push (gethash "part" params) asked))))
        (dotimes (i 3)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt table &rest _)
                       (setq offered (all-completions "" table))
                       (nth i offered))))
            (romacs-mail-save-attachment))))
      (should (equal offered (delete-dups (copy-sequence offered))))
      (should (equal (reverse asked) '(2 3 4)))
      (should (equal (reverse names) '("a.png" "a.png" "a.png (2)"))))))

(ert-deftest romacs-mail-save-attachment-takes-any-answer-of-the-prompt ()
  "Its name in another case is the attachment, and no name is none."
  (romacs-mail-test-buffers--excursion
    (let ((msg (romacs-agent-rpc-object
                "id" 1 "mail" "m1@example.org" "attachments"
                (vector (romacs-agent-rpc-object "name" "a.png" "part" 2) (romacs-agent-rpc-object "name" "b.png" "part" 3))))
          (noninteractive nil) (completion-ignore-case nil))
      (cl-letf (((symbol-function 'romacs-mail--with-message) (lambda (fn &rest _) (funcall fn msg)))
                ((symbol-function 'read-file-name)
                 (lambda (_prompt &optional _dir _default _match initial &rest _) (throw 'saved initial))))
        (pcase-dolist (`(,typed . ,saved) '(("b.png" . "b.png") ("B.PNG" . "b.png") ("" . none)))
          (ert-info ((format "%S" typed))
            (should (equal saved (condition-case nil
                                     (catch 'saved
                                       (execute-kbd-macro (vconcat [?\M-x] "romacs-mail-save-attachment\r" typed "\r")))
                                   (user-error 'none))))))))))

(ert-deftest romacs-mail-save-attachment-stays-in-the-chosen-directory ()
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory root :suffix "-rmail"
      (let* ((dir (file-name-as-directory (expand-file-name "in" root)))
             (part (expand-file-name "part" root)) (victim (expand-file-name "victim" root))
             (inhibit-message t) (offered nil))
        (make-directory dir)
        (write-region "sent" nil part nil 'silent)
        (write-region "mine" nil victim nil 'silent)
        (cl-letf (((symbol-function 'romacs-mail--with-message)
                   (lambda (fn)
                     (funcall fn (romacs-agent-rpc-object
                                  "id" 1 "attachments"
                                  (vector (romacs-agent-rpc-object "name" "../victim" "part" 2))))))
                  ((symbol-function 'read-file-name)
                   (lambda (_prompt &optional _dir _default _match initial &rest _)
                     (setq offered initial)
                     dir))
                  ((symbol-function 'romacs-mail-request)
                   (lambda (_method _params callback &rest _)
                     (funcall callback (romacs-agent-rpc-object "path" part) nil))))
          (romacs-mail-save-attachment))
        (should (equal offered "victim"))
        (should (equal (with-temp-buffer (insert-file-contents victim) (buffer-string)) "mine"))
        (should (equal (with-temp-buffer (insert-file-contents (concat dir "victim")) (buffer-string)) "sent"))))))

(defun romacs-mail-tests--draft-failure (draft)
  "Return what the header line of DRAFT says of its failure, or nil."
  (let ((header (buffer-local-value 'header-line-format draft)))
    (should (string-match-p "C-c C-c" header))
    (and (string-match "Send failed: [^ ]+\\|Maybe sent" header) (match-string-no-properties 0 header))))

(ert-deftest romacs-mail-send-captures-pre-encode-draft-and-resends ()
  (let ((send-replies nil))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (if (equal method "send")
              (progn
                (push (list id params) send-replies)
                nil)
            (romacs-mail-tests--default-handler method params id)))
      (save-window-excursion
        (romacs-mail-connect)
        (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
        ;; 1. Full message-send-and-exit with a simulated signing hook:
        ;; failure reopens pre-encoding draft without MIME/signed wire noise.
        (romacs-mail-compose "dest@example.org" "Signed Draft")
        (message-goto-body)
        (insert "Original editable body.")
        (let ((message-confirm-send nil)
              (message-bogus-addresses nil))
          (add-hook 'message-send-hook
                    (lambda ()
                      (save-excursion
                        (message-goto-body)
                        (insert "SIMULATED-SIGNED-MARKER\n")))
                    0 t)
          (message-send-and-exit))
        (should (equal (caar fake-toasts) "Sending..."))
        (should (romacs-mail-tests--wait (lambda () send-replies)))
        (let* ((req (pop send-replies))
               (req-id (car req))
               (spool (gethash "path" (cadr req)))
               (draft nil))
          (should (file-readable-p spool))
          (let ((wire (with-temp-buffer (insert-file-contents spool) (buffer-string))))
            (should (string-match-p "SIMULATED-SIGNED-MARKER" wire))
            (should-not (string-match-p (regexp-quote mail-header-separator) wire)))
          ;; Fail the send -> reopens clean pre-encoding draft (no SIMULATED-SIGNED-MARKER!).
          (romacs-agent-rpc-send
           fake-peer
           (romacs-agent-rpc-error req-id -32000 "smtp" "550 Rejected"))
          (should (romacs-mail-tests--wait (lambda () (plist-get romacs-mail-send--last-failed :buffer))))
          (should (member '("Send failed · draft kept" . error) fake-toasts))
          (setq draft (plist-get romacs-mail-send--last-failed :buffer))
          (should (string-prefix-p "*romacs-mail-failed-draft*" (buffer-name draft)))
          (with-current-buffer draft
            (should (derived-mode-p 'message-mode))
            (should (string-match-p "Send failed: 550 Rejected" (or header-line-format "")))
            (should (string-match-p "Original editable body\\." (buffer-string)))
            (should-not (string-match-p "SIMULATED-SIGNED-MARKER" (buffer-string))))
          ;; 2. That draft goes again, and fails for a reason of its own: the newer draft
          ;; names it, whole, and the older one still says why it did not go.
          (let ((first draft)
                (message-confirm-send nil)
                (message-kill-buffer-on-exit nil))
            (with-current-buffer first (message-send-and-exit))
            (should (romacs-mail-tests--wait (lambda () send-replies)))
            (let ((again (pop send-replies)))
              (setq spool (gethash "path" (cadr again)))
              (romacs-agent-rpc-send
               fake-peer (romacs-agent-rpc-error (car again) -32000 "smtp" "451 Full 90% %b")))
            (should (romacs-mail-tests--wait
                     (lambda () (plist-get romacs-mail-send--last-failed :buffer))))
            (should (equal (romacs-mail-tests--draft-failure first) "Send failed: 550"))
            (setq draft (plist-get romacs-mail-send--last-failed :buffer)))
          (let* ((shown "Send failed: 451 Full 90%% %%b")
                 (header (buffer-local-value 'header-line-format draft))
                 (at (string-search shown header)))
            (should at)
            (dotimes (i (length shown))
              (should (eq (get-text-property (+ at i) 'face header) 'error))
              (should (equal (get-text-property (+ at i) 'help-echo header) "451 Full 90% %b"))))
          ;; 3. Plain `romacs-mail-resend' retries the exact spooled wire file and toasts Sent.
          (romacs-mail-resend)
          (should (equal (romacs-mail-tests--draft-failure draft) "Send failed: 451"))
          (should-error (romacs-mail-resend) :type 'user-error)
          (should (romacs-mail-tests--wait (lambda () send-replies)))
          (let* ((retry (pop send-replies))
                 (retry-id (car retry))
                 (retry-path (gethash "path" (cadr retry))))
            (should (equal retry-path spool))
            (romacs-agent-rpc-send
             fake-peer
             (romacs-agent-rpc-result retry-id (romacs-agent-rpc-object "message_id" "<sent-1@example.org>")))
            (should (romacs-mail-tests--wait
                     (lambda () (cl-some (lambda (x) (string-match-p "Sent" (car x))) fake-toasts))))
            (should-not (romacs-mail-tests--draft-failure draft))))))))

;; One send can run inside another, as while a signature is awaited.
(ert-deftest romacs-mail-send-keeps-each-draft-its-own ()
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory dir :suffix "-rmail"
      (let ((process-environment (cons (concat "XDG_RUNTIME_DIR=" dir) process-environment))
            (romacs-mail-accounts '(("Work" :address "me@example.org" :smtp "smtp.example.org:587")))
            (message-confirm-send nil) (message-kill-buffer-on-exit nil)
            (inhibit-message t) (drafts nil))
        (cl-letf (((symbol-function 'romacs-mail-send--dispatch-spool)
                   (lambda (_spool _from draft &rest _) (push draft drafts))))
          (let* ((compose (lambda (body)
                            (romacs-mail-compose "a@example.org" "s")
                            (message-goto-body)
                            (insert body)
                            (current-buffer)))
                 (inner (funcall compose "inner text"))
                 (outer (funcall compose "outer text")))
            (with-current-buffer outer
              (add-hook 'message-send-hook
                        (lambda ()
                          (with-current-buffer inner (message-send))
                          (goto-char (point-max))
                          (insert "ENCODED"))
                        0 t)
              (message-send))
            (should (= (length drafts) 2))
            (cl-loop for draft in drafts
                     for body in '("outer text" "inner text")
                     do (should (string-suffix-p body (string-trim-right draft))))
            (mapc #'kill-buffer (list inner outer))))))))

;; A package can send without `message-send', and look at the mark after.
(ert-deftest romacs-mail-message-marks-each-send-once ()
  (romacs-mail-test-buffers--excursion
    (dolist (send (list #'message-send-mail (lambda () (message-send-via-mail nil))))
      (with-temp-buffer
        (insert "From: me@example.org\nTo: a@example.org\nSubject: s\n" mail-header-separator "\nbody\n")
        (message-mode)
        (cl-letf (((symbol-function 'message--send-mail-maybe-partially) #'ignore))
          (funcall send))
        (should (equal message-sent-message-via '(mail)))))))

;; A failed message can go again from its file or from its reopened draft.
(ert-deftest romacs-mail-send-retries-a-failed-message-once ()
  (romacs-mail-test-buffers--excursion
    (dolist (retry '(resend draft agent))
      (pcase-dolist (`(,kind ,refused) '(("smtp" nil) ("smtp" t) ("unconfirmed" nil) ("unconfirmed" t)))
        (ert-info ((format "%s after %s, refused: %s" retry kind refused))
          (ert-with-temp-directory dir :suffix "-rmail"
            (let* ((process-environment (cons (concat "XDG_RUNTIME_DIR=" dir) process-environment))
                   (romacs-mail-accounts '(("Work" :address "me@example.org" :smtp "smtp.example.org:587")))
                   (romacs-mail--conn (romacs-mail--conn-make)) (romacs-mail-send--last-failed nil)
                   (message-confirm-send nil) (message-kill-buffer-on-exit nil)
                   (inhibit-message t) (sent nil) (asked 0) (answer nil))
              (setf (romacs-mail--conn-hello romacs-mail--conn)
                    (romacs-agent-rpc-object "capabilities" ["send" "sent_copy_error"]))
              (cl-letf (((symbol-function 'romacs-layer-notify) #'ignore)
                        ((symbol-function 'y-or-n-p) (lambda (_) (cl-incf asked) answer))
                        ((symbol-function 'romacs-mail-request)
                         (lambda (_method params callback &optional admit)
                           (when (or (null admit) (funcall admit))
                             (push (cons (gethash "path" params) callback) sent)))))
                (romacs-mail-compose "a@example.org" "s")
                (message-send-and-exit)
                (funcall (cdar sent) nil (romacs-mail--error kind "why"))
                (let* ((noninteractive nil) (draft (plist-get romacs-mail-send--last-failed :buffer))
                       (unsure (equal kind "unconfirmed"))
                       (failure (if unsure "Maybe sent" "Send failed: why")))
                  (should (buffer-live-p draft))
                  (should (equal (romacs-mail-tests--draft-failure draft) failure))
                  (pcase retry
                    ('resend
                     (when unsure
                       (should-error (romacs-mail-resend) :type 'user-error)
                       (should (= (length sent) 1)))
                     (setq answer t)
                     (romacs-mail-resend)
                     (should (equal (caar sent) (caadr sent)))
                     (should (= asked (if unsure 2 0)))
                     ;; Its draft is that message, so another send of it asks.
                     (should (memq 'mail (buffer-local-value 'message-sent-message-via draft))))
                    ('draft
                     (setq answer t)
                     (let ((encode (symbol-function 'message-encode-message-body)))
                       (cl-letf (((symbol-function 'message-encode-message-body)
                                  (lambda ()
                                    ;; Signing waits, and the file can be asked for then.
                                    (setq answer nil)
                                    (should-error (romacs-mail-resend) :type 'user-error)
                                    (funcall encode))))
                         (with-current-buffer draft (message-send))))
                     (should (= asked (if unsure 2 1))))
                    ('agent
                     (let ((send (lambda ()
                                   (romacs-agent-mail--send
                                    (romacs-agent-rpc-object "draft" (buffer-name draft))))))
                       (if (not unsure)
                           (progn
                             ;; Nothing goes to no one, and why it did not go before still holds.
                             (with-current-buffer draft (message-replace-header "To" ""))
                             (should-error (funcall send) :type 'user-error)
                             (should (= (length sent) 1))
                             (should (equal (romacs-mail-tests--draft-failure draft) failure))
                             (with-current-buffer draft (message-replace-header "To" "a@example.org"))
                             (funcall send))
                         ;; It cannot be asked, so the user is left to.
                         (should-error (funcall send) :type 'user-error)
                         (should (= (length sent) 1))
                         (setq answer t)
                         (with-current-buffer draft (message-send))))))
                  (should (= (length sent) 2))
                  (should-error (romacs-mail-resend) :type 'user-error)
                  (should (= (length sent) 2))
                  ;; Only the answer that it went takes back that it did not.
                  (should (equal (romacs-mail-tests--draft-failure draft) failure))
                  ;; An agent's draft goes once sent, but not with what was written since.
                  (with-current-buffer draft (goto-char (point-max)) (insert "more"))
                  (if refused (funcall (cdar sent) nil (romacs-mail--error "unavailable" "gone"))
                    (funcall (cdar sent) (romacs-agent-rpc-object "message_id" "<1@example.org>") nil))
                  (should (equal (romacs-mail-tests--draft-failure draft) (and refused failure))))))))))))

;; What is asked can wait, and the message can go again meanwhile.
(ert-deftest romacs-mail-resend-sends-nothing-gone-while-it-asked ()
  (romacs-mail-test-buffers--excursion
    (let ((sent nil) (inhibit-message t)
          (romacs-mail-send--last-failed
           (list :spool (locate-library "romacs-mail") :from "me@example.org" :unconfirmed "why")))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (setq romacs-mail-send--last-failed nil) t))
                ((symbol-function 'romacs-mail-send--dispatch-spool) (lambda (&rest args) (push args sent))))
        (should-error (romacs-mail-resend) :type 'user-error)
        (should-not sent)))))

(ert-deftest romacs-mail-send-ties-each-draft-to-its-own-failure ()
  (romacs-mail-test-buffers--excursion
    (let* ((romacs-mail-send--last-failed nil) (inhibit-message t) (drafts nil)
           (fail (lambda (spool)
                   (romacs-mail-send--failed (list :spool spool :from "me@example.org" :draft spool)
                                             (romacs-mail--error "unavailable" "why")))))
      (cl-letf (((symbol-function 'romacs-layer-notify) #'ignore)
                ((symbol-function 'romacs-mail-send--reopen-draft)
                 (lambda (text &rest _)
                   ;; The second message fails while the first one's draft opens.
                   (when (equal text "first") (funcall fail "second"))
                   (let ((buf (generate-new-buffer text)))
                     (with-current-buffer buf (message-mode))
                     (push (cons text buf) drafts)
                     buf))))
        (funcall fail "first"))
      (unwind-protect
          (progn
            (should (equal (plist-get romacs-mail-send--last-failed :spool) "second"))
            (should (eq (plist-get romacs-mail-send--last-failed :buffer)
                        (alist-get "second" drafts nil nil #'equal)))
            (romacs-mail-send-forget-failed (alist-get "first" drafts nil nil #'equal))
            (should romacs-mail-send--last-failed))
        (mapc (lambda (draft) (kill-buffer (cdr draft))) drafts)))))

;; The server took the message: only its Sent copy failed.
(ert-deftest romacs-mail-send-offers-no-resend-of-accepted-mail ()
  (romacs-mail-tests--with-daemon
      (lambda (method params id)
        (if (equal method "send")
            (romacs-agent-rpc-result
             id (romacs-agent-rpc-object "message_id" "<sent-1@example.org>"
                                         "sent_copy_error" "Not a directory"))
          (romacs-mail-tests--default-handler method params id)))
    (let* ((spool (romacs-mail-send--spool-path))
           (kept (expand-file-name (file-name-nondirectory spool) (romacs-mail-unsaved-dir)))
           (inhibit-message t))
      (with-temp-file spool (insert "Subject: s\n\nbody\n"))
      ;; As when this is the retry of an earlier failure.
      (setq romacs-mail-send--last-failed (list :spool spool :from "me@example.org"))
      (save-window-excursion
        (romacs-mail-send--dispatch-spool spool "me@example.org" "draft")
        (should (romacs-mail-tests--wait (lambda () (eq (cdar fake-toasts) 'warning))))
        (should (string-prefix-p "Sent, but no copy" (caar fake-toasts)))
        (should-not (cl-some (lambda (toast) (eq (cdr toast) 'error)) fake-toasts))
        (should-not (cl-some (lambda (b) (and (romacs-mail-test-buffers--ours-p b)
                                              (string-prefix-p "*romacs-mail-failed-draft*" (buffer-name b))))
                             (buffer-list)))
        (should-error (romacs-mail-resend) :type 'user-error)
        (with-current-buffer (messages-buffer)
          (should (save-excursion (goto-char (point-max)) (search-backward kept nil t))))
        ;; The outbox goes with the login; the only copy does not.
        (should (string-prefix-p (getenv "XDG_DATA_HOME") kept))
        (should-not (file-exists-p spool))
        (should (equal (with-temp-buffer (insert-file-contents kept) (buffer-string))
                       "Subject: s\n\nbody\n"))
        (should (= (file-modes (romacs-mail-unsaved-dir)) #o700))))))

(ert-deftest romacs-mail-send-names-the-outbox-when-it-cannot-move-the-message ()
  (romacs-mail-test-buffers--excursion
    (let* ((dir (make-temp-file "rmail-unsaved-" t)) (spool (expand-file-name "msg.eml" dir))
           (blocked (expand-file-name "file" dir))
           (process-environment (cons (concat "XDG_DATA_HOME=" blocked) process-environment)))
      (unwind-protect
          (progn
            (dolist (file (list spool blocked)) (with-temp-file file (insert "x")))
            (should (equal (romacs-mail-send-keep-unsaved spool "no space") spool))
            (should (file-exists-p spool)))
        (delete-directory dir t)))))

;; No answer is no refusal: the message may be with its reader.
(ert-deftest romacs-mail-send-without-an-answer-may-have-been-sent ()
  (dolist (how '(unconfirmed closed old-daemon))
    (let ((romacs-mail-tests--capabilities
           (if (eq how 'old-daemon) ["client" "seen" "send" "configure"] romacs-mail-tests--capabilities)))
      (romacs-mail-tests--with-daemon
          (lambda (method params id)
            (cond ((not (equal method "send")) (romacs-mail-tests--default-handler method params id))
                  ((eq how 'closed) (romacs-agent-rpc-close fake-peer) nil)
                  ;; It took the mail, and could not write the Sent copy.
                  ((eq how 'old-daemon) (romacs-agent-rpc-error id -32000 "io" "I/O error: No space"))
                  (t (romacs-agent-rpc-error id -32002 "unconfirmed" "no answer to the message"))))
        (let ((spool (romacs-mail-send--spool-path)) (inhibit-message t))
          (with-temp-file spool (insert "Subject: s\n\nbody\n"))
          (save-window-excursion
            (romacs-mail-send--dispatch-spool spool "me@example.org" "To: a@example.org\n\ndraft")
            (should (romacs-mail-tests--wait (lambda () (plist-get romacs-mail-send--last-failed :buffer))))
            (should (equal (car fake-toasts) '("May have been sent · draft kept" . error)))
            (with-current-buffer (plist-get romacs-mail-send--last-failed :buffer)
              (should (string-prefix-p "*romacs-mail-failed-draft*" (buffer-name)))
              (should (string-match-p "Maybe sent" header-line-format))
              (should-not (string-match-p "Send failed" header-line-format))
              (should (string-match-p "draft" (buffer-string))))
            (should (file-exists-p spool))))))))

;; Defect: the draft of a second try, refused at once, tells of that one alone and
;; goes again unasked, while the first may be with its reader.
(ert-deftest romacs-mail-send-unanswered-stays-in-doubt-when-a-retry-is-refused ()
  (dolist (retry '(resend reopened killed composed))
    (let ((answers '("unconfirmed" "unavailable" "smtp" nil "smtp")) (asked 0)
          (message-confirm-send nil) (message-kill-buffer-on-exit nil) (inhibit-message t))
      (romacs-mail-tests--with-daemon
          (lambda (method params id)
            (if (not (equal method "send")) (romacs-mail-tests--default-handler method params id)
              (if-let* ((kind (pop answers))) (romacs-agent-rpc-error id -32002 kind "why")
                (romacs-agent-rpc-result id (romacs-agent-rpc-object "message_id" "<1@example.org>")))))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (cl-incf asked))))
          (save-window-excursion
            (romacs-mail-compose "a@example.org" "s")
            (let ((composed (current-buffer)) (draft nil))
              (cl-flet ((try ()
                          (pcase retry
                            ('resend (romacs-mail-resend))
                            ;; It is gone when the answer comes.
                            ('killed (let ((message-kill-buffer-on-exit t))
                                       (with-current-buffer draft (message-send-and-exit))
                                       (should-not (buffer-live-p draft))))
                            (_ (with-current-buffer (if (eq retry 'composed) composed draft) (message-send)))))
                        (failure ()
                          (should (romacs-mail-tests--wait
                                   (lambda () (not (memq (plist-get romacs-mail-send--last-failed :buffer) (list nil draft))))))
                          (setq draft (plist-get romacs-mail-send--last-failed :buffer))
                          (romacs-mail-tests--draft-failure draft)))
                (message-send)
                (should (equal (failure) "Maybe sent"))
                (dotimes (tried 2)
                  (try)
                  (should (= asked (1+ tried)))
                  (should (equal (failure) "Maybe sent"))
                  (should (equal (caar fake-toasts) "May have been sent · draft kept"))
                  (should-error (romacs-agent-mail--send (romacs-agent-rpc-object "draft" (buffer-name draft)))
                                :type 'user-error))
                (try)
                (should (= asked 3))
                (should (romacs-mail-tests--wait (lambda () (string-suffix-p "Sent" (caar fake-toasts)))))
                (unless (eq retry 'killed)
                  (should-not (romacs-mail-tests--draft-failure (if (eq retry 'composed) composed draft))))
                ;; It went, so another try that is refused leaves no doubt.
                (when (memq retry '(reopened composed))
                  (try)
                  (should (equal (failure) "Send failed: why")))))))))))

;; Signing waits, and what the daemon says of an earlier send then only the draft is told.
(ert-deftest romacs-mail-send-takes-an-answer-that-comes-as-it-encodes ()
  (romacs-mail-test-buffers--excursion
    (pcase-dolist (`(,before ,meanwhile ,says) '((nil "unconfirmed" "Maybe sent") ("unconfirmed" nil "Send failed: why")))
      (ert-with-temp-directory dir :suffix "-rmail"
        (let* ((process-environment (cons (concat "XDG_RUNTIME_DIR=" dir) process-environment))
               (romacs-mail--conn (romacs-mail--conn-make)) (romacs-mail-send--last-failed nil)
               (message-confirm-send nil) (inhibit-message t) (sent nil)
               (encode (symbol-function 'message-encode-message-body)))
          (setf (romacs-mail--conn-hello romacs-mail--conn)
                (romacs-agent-rpc-object "capabilities" ["send" "sent_copy_error"]))
          (cl-letf (((symbol-function 'romacs-layer-notify) #'ignore) ((symbol-function 'y-or-n-p) #'always)
                    ((symbol-function 'romacs-mail-request) (lambda (_method _params callback) (push callback sent))))
            (cl-flet ((answer (kind)
                        (if kind (funcall (car sent) nil (romacs-mail--error kind "why"))
                          (funcall (car sent) (romacs-agent-rpc-object "message_id" "<1@example.org>") nil))))
              (romacs-mail-compose "a@example.org" "s" '(("From" . "me@example.org")))
              (let ((draft (current-buffer)))
                (message-send)
                (when before
                  (answer before)
                  (with-current-buffer draft (message-send)))
                (cl-letf (((symbol-function 'message-encode-message-body)
                           (lambda () (save-current-buffer (answer meanwhile)) (funcall encode)))
                          (message-kill-buffer-on-exit t))
                  (with-current-buffer draft (message-send-and-exit)))
                (should-not (buffer-live-p draft))
                (answer "unavailable")
                (should (equal (romacs-mail-tests--draft-failure (plist-get romacs-mail-send--last-failed :buffer))
                               says))
                ;; Killed before it is spooled, as while an odd address is asked about, a draft goes nowhere.
                (romacs-mail-compose "a@example.org" "s" '(("From" . "me@example.org")))
                (let ((killed (current-buffer)) (kill-buffer-query-functions nil) (count (length sent)))
                  (cl-letf (((symbol-function 'message-cleanup-headers)
                             (lambda () (with-current-buffer killed (set-buffer-modified-p nil)) (kill-buffer killed))))
                    (should-error (message-send)))
                  (should (= count (length sent)))
                  (should (= count (length (directory-files-recursively dir "\\.eml\\'")))))))))))))

(ert-deftest romacs-mail-send-says-nothing-is-done-before-the-daemon-does ()
  (romacs-mail-test-buffers--excursion
    (cl-letf (((symbol-function 'romacs-mail-send--dispatch-spool) #'ignore)
              ((symbol-function 'romacs-mail-send--write-spool) #'ignore)
              (message-confirm-send nil) (from (with-current-buffer (messages-buffer) (point-max))))
      (romacs-mail-compose "a@example.org" "s" '(("From" . "me@example.org")))
      (message-send)
      (should-not (string-search "done" (with-current-buffer (messages-buffer) (buffer-substring from (point-max)))))
      (kill-buffer))))

;; A request that never left has not been done.
(ert-deftest romacs-mail-disconnect-tells-pending-from-queued ()
  (let* ((conn (romacs-mail--conn-make)) (kinds nil)
         (hear (lambda (name)
                 (lambda (_result err)
                   (push (cons name (and (romacs-mail-send-unconfirmed err) t)) kinds)))))
    (puthash 1 (cons "send" (funcall hear 'pending)) (romacs-mail--conn-pending conn))
    (push (list "send" nil (funcall hear 'queued)) (romacs-mail--conn-queued conn))
    (romacs-mail--teardown conn nil)
    (should (equal (reverse kinds) '((pending . t) (queued))))))

(defun romacs-mail-tests--filter-status (thread)
  "What the filter prompt of the tree of THREAD would show."
  (with-temp-buffer
    (let ((mb (current-buffer)))
      (with-current-buffer (romacs-mail-tree--find-buffer thread)
        (let ((romacs-mail-tree--reader mb)) (romacs-mail-tree--tell-reader)))
      (string-trim (substring-no-properties
                    (overlay-get romacs-mail-find--status 'before-string))))))

;; A failed filter is not one without matches, nor one still asked.
(ert-deftest romacs-mail-tree-failed-filter-says-so-and-is-asked-again ()
  (let* ((romacs-mail-tests--capabilities
          (vconcat romacs-mail-tests--capabilities ["tree" "filter"]))
         (rows (romacs-mail-tests--tree-rows))
         (all (length rows))
         (fail t) (asked 0))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("tree" (romacs-agent-rpc-result id (romacs-agent-rpc-object "rows" (vconcat rows))))
            ("filter"
             (setq asked (1+ asked))
             (if fail (romacs-agent-rpc-error id -32000 "db" "disk I/O error")
               (romacs-agent-rpc-result id (romacs-agent-rpc-object "matches" []))))
            (_ (romacs-mail-tests--default-handler method params id))))
      (save-window-excursion
        (romacs-mail-connect)
        (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
        (romacs-mail-tree "m1@example.org")
        (should (romacs-mail-tests--wait (lambda () (= (length romacs-mail-tree--visible) all))))
        (romacs-mail-tree-filter "nowhere")
        (should (romacs-mail-tests--wait (lambda () (eq (romacs-mail-tree--answer) 'failed))))
        (should (equal (car fake-toasts) '("Filter failed: disk I/O error" . error)))
        (should (equal (romacs-mail-tests--filter-status "m1@example.org") "failed"))
        (should (string-match-p "nowhere failed" (romacs-mail-tree--header-filter)))
        (should (= (length romacs-mail-tree--visible) all))
        ;; A tag for what is shown must not go to the whole thread.
        (cl-letf* ((tagged nil)
                   ((symbol-function 'romacs-mail-tag-named)
                    (lambda (query &rest _) (push query tagged))))
          (should-error (romacs-mail-tag-all '(("x"))) :type 'user-error)
          (should-not tagged)
          (romacs-mail-toggle-flag)
          (should (= (length tagged) 1))
          (should (string-prefix-p "id:" (car tagged))))
        ;; Rows fetched again change none of that.
        (romacs-mail-tree--redisplay 'keep)
        (should (= (length romacs-mail-tree--visible) all))
        ;; The same words ask again, and an answer of none is one.
        (setq fail nil)
        (romacs-mail-tree-filter "nowhere")
        (should (equal (romacs-mail-tests--filter-status "m1@example.org") "..."))
        ;; Every row still shows, and none is known to match.
        (should (= (length romacs-mail-tree--visible) all))
        (cl-letf (((symbol-function 'romacs-mail-tag-query) (lambda (&rest _) (ert-fail "tagged"))))
          (should-error (romacs-mail-tag-all '(("x"))) :type 'user-error))
        (should (romacs-mail-tests--wait #'romacs-mail-tree--found))
        (should (= asked 2))
        (should (= (length romacs-mail-tree--visible) 0))
        (should-not (romacs-mail-tree--all))
        (romacs-mail-tree-filter nil)
        (should (equal (romacs-mail-tree--all) (romacs-mail-names-terms (mapcar #'romacs-mail-name romacs-mail-tree--rows))))
        (romacs-mail-tree-filter "nowhere")
        (should (romacs-mail-tests--wait #'romacs-mail-tree--found))
        (should (string-match-p "0 matches\\|no match" (downcase (romacs-mail-tests--filter-status "m1@example.org"))))))))

(defmacro romacs-mail-tests--with-filtered-tree (on-filter &rest body)
  "Run BODY in the tree of the fixture's thread, ON-FILTER answering `filter'."
  (declare (indent 1) (debug t))
  `(let ((romacs-mail-tests--capabilities (vconcat romacs-mail-tests--capabilities ["tree" "filter"]))
         (rows (romacs-mail-tests--tree-rows)))
     (romacs-mail-tests--with-daemon
         (lambda (method params id)
           (pcase method
             ("tree" (romacs-agent-rpc-result id (romacs-agent-rpc-object "rows" rows)))
             ("filter" (funcall ,on-filter id))
             (_ (romacs-mail-tests--default-handler method params id))))
       (save-window-excursion
         (romacs-mail-connect)
         (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
         (romacs-mail-tree "m1@example.org")
         (should (romacs-mail-tests--wait (lambda () romacs-mail-tree--source)))
         ,@body))))

;; The filter that failed is gone, with what is said of it.
(ert-deftest romacs-mail-tree-a-cleared-filter-has-not-failed ()
  (romacs-mail-tests--with-filtered-tree (lambda (id) (romacs-agent-rpc-error id -32000 "db" "disk I/O error"))
    (romacs-mail-tree-filter "nowhere")
    (should (romacs-mail-tests--wait (lambda () (string-search "failed" (romacs-mail-tree--header-filter)))))
    (romacs-mail-tree-clear-filter)
    (should (equal (romacs-mail-tests--filter-status "m1@example.org") ""))))

;; Nothing was asked: the rows that show are the answer, whoever connects since.
(ert-deftest romacs-mail-tree-a-filter-of-no-daemon-is-not-waited-for ()
  (romacs-mail-tests--with-filtered-tree #'ignore
    (romacs-mail-disconnect)
    (romacs-mail-tree-filter "side")
    (should (equal (romacs-mail-tests--filter-status "m1@example.org") "2 matches"))
    (romacs-mail-connect)
    (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
    (should (equal (romacs-mail-tests--filter-status "m1@example.org") "2 matches"))
    (should (string-search "id:" (romacs-mail-tree--all)))))

(ert-deftest romacs-mail-search-asks-again-why-threads-matched-after-an-error ()
  (let ((romacs-mail-tests--capabilities (vconcat romacs-mail-tests--capabilities ["hits"]))
        (fail t) (asked 0))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (if (equal method "hits")
              (progn (setq asked (1+ asked))
                     (if fail (romacs-agent-rpc-error id -32000 "db" "disk I/O error")
                       (romacs-agent-rpc-result id (romacs-agent-rpc-object "hits" []))))
            (romacs-mail-tests--default-handler method params id)))
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (with-temp-buffer
        (setq romacs-mail-search--terms '("word")
              romacs-mail-search--hits (make-hash-table :test #'eql))
        (let ((buf (current-buffer)) (hits romacs-mail-search--hits) (rows [[1]]))
          (romacs-mail-search--want-hits buf "word" hits rows)
          (romacs-mail-search--want-hits buf "word" hits rows)
          (should (romacs-mail-tests--wait (lambda () (null (gethash 1 hits)))))
          (should (= asked 1))
          (setq fail nil)
          (romacs-mail-search--want-hits buf "word" hits rows)
          (should (romacs-mail-tests--wait (lambda () (eq (gethash 1 hits) 'none))))
          (romacs-mail-search--want-hits buf "word" hits rows)
          (should (= asked 2)))))))

(ert-deftest romacs-mail-show-refits-its-own-windows-alone ()
  (romacs-mail-test-buffers--excursion
    (should-not (seq-some (lambda (f) (and (symbolp f) (string-prefix-p "romacs-mail" (symbol-name f))))
                          (default-value 'window-size-change-functions)))
    (let ((drawn 0) (width 80))
      (cl-letf (((symbol-function 'romacs-mail-show--render)
                 (lambda (&rest _) (setq drawn (1+ drawn) romacs-mail-show--last-width width)))
                ((symbol-function 'romacs-mail-show--window-width) (lambda () width)))
        (with-temp-buffer
          (romacs-mail-show-mode)
          (setq romacs-mail-show--messages (list (make-hash-table)) romacs-mail-show--last-width 80)
          (set-window-buffer nil (current-buffer))
          (run-hook-with-args 'window-size-change-functions (selected-window))
          (should (= drawn 0))
          (setq width 60)
          (dotimes (_ 2) (run-hook-with-args 'window-size-change-functions (selected-window)))
          (should (= drawn 1))
          ;; A narrower window left: the size of this one is the same.
          (setq width 80)
          (run-hooks 'romacs-window-left-hook)
          (should (= drawn 2)))))))

;; Defect: each of two windows has the message cut to itself, the last one winning.
(ert-deftest romacs-mail-show-is-cut-to-its-narrowest-window ()
  (romacs-mail-test-buffers--excursion
    (delete-other-windows)
    (with-temp-buffer
      (set-window-buffer nil (current-buffer))
      (let* ((narrow (split-window nil 30 t)) (wide (next-window narrow)))
        (when (< (window-body-width wide) (window-body-width narrow)) (cl-rotatef wide narrow))
        (dolist (window (list wide narrow))
          (with-selected-window window
            (should (= (romacs-mail-show--window-width) (max 20 (- (window-max-chars-per-line narrow) 4))))))))))

;; Defect: a hidden frame's window was left out, and showing it again refits nothing.
(ert-deftest romacs-mail-show-is-cut-to-a-hidden-frames-window-too ()
  (romacs-mail-test-buffers--excursion
    (with-temp-buffer
      (let* ((buffer (current-buffer)) (frame (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 40) (height . 10)))))
        (unwind-protect
            (progn
              (set-window-buffer nil buffer)
              (set-window-buffer (frame-selected-window frame) buffer)
              (make-frame-invisible frame t)
              (should (= (romacs-mail-show--window-width)
                         (- (window-max-chars-per-line (frame-selected-window frame)) 4))))
          (delete-frame frame))))))

(ert-deftest romacs-mail-test-materialized-search-refreshes-on-changed ()
  "Materialized search buffers re-run `search' with `replace' on `changed'."
  (let ((search-calls nil))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("search"
             (push (list (gethash "query" params) (gethash "replace" params)) search-calls)
             (romacs-agent-rpc-result
              id (romacs-agent-rpc-object
                  "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" :null "args" [] "search" 42)))
            (_ (romacs-mail-tests--default-handler method params id))))
      (save-window-excursion
        (romacs-mail-search "from:alice")
        (should (romacs-mail-tests--wait (lambda () (= (length search-calls) 1))))
        (should (equal (car search-calls) '("from:alice" nil)))
        (let ((buf (get-buffer "*romacs-mail-search: from:alice*")))
          (should (romacs-mail-tests--wait
                   (lambda () (with-current-buffer buf (eql (cdr romacs-mail-search--slot) 42))))))
        (fake-send-event "changed" (romacs-agent-rpc-object "threads" [1]))
        (should (romacs-mail-tests--wait (lambda () (= (length search-calls) 2))))
        (should (equal (car search-calls) '("from:alice" 42)))
        (with-current-buffer (get-buffer "*romacs-mail-search: from:alice*")
          (should (romacs-mail-tests--wait (lambda () (null (romacs-mail-search-state-asked romacs-mail-search--state)))))
          ;; Why a changed thread matched is asked anew; the others' stay.
          (setq romacs-mail-search--hits (make-hash-table :test #'eql))
          (puthash 1 'none romacs-mail-search--hits)
          (puthash 2 'none romacs-mail-search--hits)
          ;; A search typed and not yet answered is not asked again.
          (romacs-mail-search--become (romacs-mail-search-state-asking romacs-mail-search--state '("from:alice and" nil t) romacs-mail--conn))
          (romacs-mail-search--on-changed (romacs-agent-rpc-object "threads" [1]))
          (should-not (gethash 1 romacs-mail-search--hits))
          (should (eq (gethash 2 romacs-mail-search--hits) 'none))
          (should-not (romacs-mail-tests--wait (lambda () (= (length search-calls) 3)) 0.3))
          ;; ...until the asked one is answered: then once more.
          (romacs-mail-search--run "from:alice")
          (romacs-mail-search--on-changed (romacs-agent-rpc-object "threads" [1]))
          (should (romacs-mail-tests--wait (lambda () (= (length search-calls) 4))))
          (should-not (romacs-mail-tests--wait (lambda () (= (length search-calls) 5)) 0.3)))))))

(ert-deftest romacs-mail-autostart-schedules-on-startup-and-late-account ()
  (romacs-mail-tests--with-daemon #'romacs-mail-tests--default-handler
    (let ((romacs-mail-autostart t)
          (romacs-mail--autostart-timer nil)
          (noninteractive nil))
      ;; 1. Disabled when romacs-mail-autostart is nil or accounts are empty.
      (let ((romacs-mail-autostart nil))
        (romacs-mail--schedule-autostart)
        (should-not romacs-mail--autostart-timer))
      (let ((romacs-mail-accounts nil))
        (romacs-mail--schedule-autostart)
        (should-not romacs-mail--autostart-timer))
      ;; 2. Startup hook schedules idle timer; firing it connects without opening SQLite.
      (should (memq #'romacs-mail--schedule-autostart emacs-startup-hook))
      (romacs-mail--schedule-autostart)
      (should romacs-mail--autostart-timer)
      (timer-event-handler romacs-mail--autostart-timer)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (should-not (romacs-mail--conn-db romacs-mail--conn))
      ;; 3. Calling `romacs-mail-account' after startup schedules autostart when disconnected.
      (romacs-mail-disconnect)
      (let ((after-init-time (current-time)))
        (romacs-mail-account "Extra" :address "extra@example.org" :name "Extra")
        (should romacs-mail--autostart-timer)
        (timer-event-handler romacs-mail--autostart-timer)
        (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
        (should-not (romacs-mail--conn-db romacs-mail--conn))))))

(ert-deftest romacs-mail-ui-review-r1-contracts ()
  "Verify B1, B2/H1/H2, L1/L2, T1/T2 and X1 UI review contracts."
  (romacs-mail-test-buffers--excursion
    ;; L1: query tags + state tags hidden, remaining user tags sorted whole with +N overflow.
    (should (equal (romacs-mail-find-query-tags "tag:inbox and tag:work") '("inbox" "work")))
    (let* ((hidden (romacs-mail-search--hidden-tags "tag:inbox"))
           (tags-str (substring-no-properties
                      (romacs-mail-format-tags-bounded
                       '("inbox" "unread" "flagged" "replied" "zeta" "alpha" "beta") hidden 16))))
      (should-not (string-match-p "inbox\\|unread\\|flagged\\|replied" tags-str))
      (should (string-match-p "• alpha" tags-str))
      ;; No room for zeta: beta gives way so the rest is counted, never lost.
      (should (string-match-p " alpha +\\+2\\'" tags-str)))
    ;; Too narrow for a chip: a count, else nothing.
    (should (equal (substring-no-properties (romacs-mail-format-tags-bounded '("alpha" "beta") nil 6)) "+2"))
    (should (equal (romacs-mail-format-tags-bounded '("alpha" "beta") nil 1) ""))
    ;; Round 2 #3: narrow thread header drops whole key+label pairs (no bare "r").
    (let ((hdr (with-temp-buffer
                 (romacs-mail-show-mode)
                 (substring-no-properties
                  (romacs-mail-show--header-line
                   "[PATCH] Emacs hermes chat: open the command menu with /" 70)))))
      (should-not (string-match-p "· r\\'" hdr))
      ;; U4: a long subject gives up its end, with `…', so hints still show.
      (should (string-match-p "…   RET open or fold" hdr)))
    ;; One state glyph after a space, a compact date, authors truncated with
    ;; …, subject anchored via :align-to.
    (let* ((row (romacs-mail-search--format-row
                 '(7 1764900300 "🎉 Huge celebration subject line that is quite long"
                     "TikTok For Business Marketing" 3 1 "inbox unread flagged replied work" 1 "m7@example.org")
                 7 '("inbox" "unread" "flagged" "replied" "attachment") 90 nil))
           (state (aref row 1))
           (authors (substring-no-properties (aref row 3)))
           (subj (aref row 4))
           (meta (aref row 6)))
      (should (= (string-width state) 5))
      (should (equal (substring state 0 1) " "))
      (should (<= (string-width (aref row 2)) 6))
      (should (<= (string-width authors) 23))
      (should (string-suffix-p "…" authors))
      (should (equal (list (aref row 0) (plist-get meta :thread)) '(7 "m7@example.org")))
      (should (string-match-p "• work\\'" (substring-no-properties subj)))
      (let ((disp-pos (text-property-not-all 0 (length subj) 'display nil subj)))
        (should disp-pos)
        (should (equal (get-text-property disp-pos 'display subj)
                       `(space :align-to ,romacs-mail-search--subject-col)))))
    ;; While the index is built its line says how far, with a mark; what is selected stays after.
    (let ((romacs-mail--conn
           (romacs-mail--conn-make
            :status
            (romacs-agent-rpc-object
             "accounts" (vector (romacs-agent-rpc-object "name" "Work" "state" "idle" "error" :null "last" 1764900000))
             "index" (romacs-agent-rpc-object "messages" 0 "threads" 0
                                              "indexing" (romacs-agent-rpc-object "done" 50 "total" 200))))))
      (with-temp-buffer
        (romacs-mail-home-mode)
        (romacs-mail-home--draw)
        (should (member '(search summary "indexing 50/200 files" nil) (romacs-page-items)))
        (let ((at (romacs-page--find '(search summary))))
          (should (get-text-property at 'romacs-film)))
        (setf (romacs-mail--conn-status romacs-mail--conn)
              (romacs-agent-rpc-object
               "accounts" (vector (romacs-agent-rpc-object "name" "Work" "state" "idle" "error" :null "last" 1764900000))
               "index" (romacs-agent-rpc-object "messages" 10 "threads" 5 "indexing" :null)))
        (cl-letf (((symbol-function 'romacs-mail-home--fetch-counts) #'ignore))
          (romacs-mail-home--update-status))
        (should (equal (romacs-page-selected-name) (romacs-mail-home--name "tag:inbox")))
        (should (member '(search summary "5 threads · 10 messages" nil) (romacs-page-items)))))
    ;; T1/T2: collapsed message is 1 line with no rule line, narrow header never wraps, att count 1 omitted.
    (with-temp-buffer
      (romacs-mail-show-mode)
      (let* ((m1 (romacs-agent-rpc-object
                  "id" 1 "mail" "m1@example.org" "message_id" "m1@example.org" "from" "Very Long Sender Display Name <verylong@example.org>"
                  "to" "me@example.org" "subject" "Narrow" "date" 1764900100
                  "tags" ["inbox" "urgent" "review"] "path" "" "body" "one" "body_file" :null
                  "encrypted" :false "signed" :false
                  "attachments" (vector (romacs-agent-rpc-object "part" 1 "name" "a.pdf" "type" "application/pdf" "size" 10))))
             (m2 (romacs-agent-rpc-object
                  "id" 2 "mail" "m2@example.org" "message_id" "m2@example.org" "from" "Bob <bob@example.org>" "to" "me@example.org"
                  "subject" "Re: Narrow" "date" 1764900200 "tags" ["inbox"]
                  "path" "" "body" "two" "body_file" :null
                  "encrypted" :false "signed" :false "attachments" [])))
        (setq romacs-mail-show--messages (list m1 m2)
              romacs-mail-show--expanded (romacs-mail-show--initial-expanded (list m1 m2)))
        (let ((hdr (romacs-mail-show--build-header-line m1 nil nil nil 36)))
          (should (<= (string-width (string-trim-right hdr "\n")) 36))
          (should (string-match-p "…" hdr))
          (should-not (string-match-p " 1\\b" hdr)))
        (romacs-mail-show--render)
        (should-not (string-match-p "────" (buffer-string)))
        ;; Collapsed m1 occupies strictly line 1; expanded m2 starts on line 2 with ▾ + open strip.
        (goto-char (point-min))
        (should (equal (get-text-property (point) 'romacs-mail-message-id) "m1@example.org"))
        (should (string-match-p "▸" (buffer-substring-no-properties (pos-bol) (pos-eol))))
        (forward-line 1)
        (should (equal (get-text-property (point) 'romacs-mail-message-id) "m2@example.org"))
        (should (string-match-p "▾" (buffer-substring-no-properties (pos-bol) (pos-eol))))
        (should (memq 'romacs-mail-header-strip-open
                      (let ((f (get-text-property (point) 'face))) (if (listp f) f (list f)))))))
    ;; B1: reentrant `changed' during EPG decode is deferred; all messages render intact.
    (let* ((tmp (make-temp-file "rmail-b1-" t)) (eml (expand-file-name "signed.eml" tmp))
           (deferred-called nil))
      (unwind-protect
          (progn
            (with-temp-file eml (insert "From: a@example.org\n\nBody\n"))
            (with-temp-buffer
              (romacs-mail-show-mode)
              (let* ((romacs-mail--conn 'fake)
                     (m1 (romacs-agent-rpc-object
                          "id" 1 "mail" "m1@example.org" "message_id" "m1@example.org" "from" "Alice <a@example.org>" "to" "me@example.org"
                          "subject" "Reentry" "date" 1764900100 "tags" ["inbox"]
                          "path" "" "body" "First" "body_file" :null
                          "encrypted" :false "signed" :false "attachments" []))
                     (m2 (romacs-agent-rpc-object
                          "id" 2 "mail" "m2@example.org" "message_id" "m2@example.org" "from" "Bob <b@example.org>" "to" "me@example.org"
                          "subject" "Re: Reentry" "date" 1764900200 "tags" ["inbox"]
                          "path" eml "body" "Second" "body_file" :null
                          "encrypted" :false "signed" t "attachments" [])))
                (setq romacs-mail-show--thread-id "m1@example.org" romacs-mail-show--number 77
                      romacs-mail-show--messages (list m1 m2)
                      romacs-mail-show--expanded (romacs-mail-show--initial-expanded (list m1 m2)))
                (cl-letf (((symbol-function 'romacs-mail-show--decode-crypto)
                           (lambda (_path)
                             ;; Simulate `changed' event firing mid-EPG accept-process-output.
                             (romacs-mail-show--on-changed (romacs-agent-rpc-object "threads" [77]))
                             (list :text "Signed body" :sig-status 'good :sig-info "Good sig")))
                          ((symbol-function 'romacs-mail-view-request)
                           (lambda (_method params callback)
                             (push (gethash "thread" params) deferred-called)
                             ;; Its answer comes while a body is still being decoded.
                             (funcall callback (romacs-agent-rpc-object "messages" (vector m1 m2)) nil))))
                  (should (romacs-mail-show--render))
                  ;; Both messages rendered cleanly without truncation!
                  (should (string-match-p "Alice" (buffer-string)))
                  (should (string-match-p "Bob" (buffer-string)))
                  (should (string-match-p "Signed body" (buffer-string)))
                  ;; The answer that came meanwhile was not drawn over: it is asked for again.
                  (let ((asked ["m1@example.org" "m2@example.org"]))
                    (should (equal deferred-called (list asked)))
                    (accept-process-output nil 0.05)
                    (should (equal deferred-called (list asked asked))))))))
        (delete-directory tmp t)))
    ;; X1: send failure toast leads with outcome cleanly.
    (should (equal (romacs-mail-message-send-error
                    "recipients refused by ROMACS_MAIL_ALLOW_RCPT: blocked@example.invalid")
                   "Send failed: blocked@example.invalid refused (allowlist)"))
    (should (equal (romacs-mail-message-send-error "550 Relay denied")
                   "Send failed: 550 Relay denied"))))

;;; Thread tree

(defun romacs-mail-tests--answer-filter (rows params id)
  "The reply ID to a `filter' request with PARAMS, by the text of ROWS."
  (let ((match (romacs-mail-tree--matcher (string-join (gethash "words" params) " ") nil)))
    (romacs-agent-rpc-result
     id (romacs-agent-rpc-object
         "matches" (vconcat (mapcar (lambda (row) (romacs-agent-rpc-object "mail" (gethash "mail" row)))
                                    (seq-filter match rows)))))))

(defun romacs-mail-tests--number (name)
  "The N of NAME, \"mN@example.org\"."
  (string-to-number (substring name 1)))

(defun romacs-mail-tests--by-id (rows)
  "ROWS by id."
  (let ((by-id (make-hash-table)))
    (seq-doseq (row rows) (puthash (gethash "id" row) row by-id))
    by-id))

(defun romacs-mail-tests--graphs (rows)
  "The graph text of each of ROWS, every node a ring."
  (mapcar (lambda (place) (substring-no-properties (romacs-mail-tree--fallback place 'ring)))
          (romacs-mail-tree--topology rows)))

(defun romacs-mail-tests--shown (rows &optional collapsed filter only)
  "(IDS GRAPHS CONTEXT-IDS) of ROWS shown under COLLAPSED, FILTER and ONLY."
  (pcase-let ((`(,shown . ,context)
               (romacs-mail-tree--shown rows (romacs-mail-tests--by-id rows) collapsed
                                        (romacs-mail-tree--matcher filter only))))
    (list (mapcar (lambda (r) (gethash "id" r)) shown)
          (romacs-mail-tests--graphs shown)
          (sort (hash-table-keys context) #'<))))

(ert-deftest romacs-mail-lists-follow-point-with-one-row-highlight ()
  (romacs-mail-test-buffers--excursion
    (dolist (mode '(romacs-mail-tree-mode romacs-mail-search-mode))
      (with-temp-buffer
        (funcall mode)
        (let ((inhibit-read-only t))
          (insert (propertize "first\nsecond\n" 'romacs-list-id 1)))
        (goto-char (point-min))
        (run-hooks 'romacs-list-highlight-hook)
        (should-not (bound-and-true-p hl-line-mode))
        (should (= (overlay-start (car romacs-mail-find--marks)) (point)))
        (forward-line)
        (run-hooks 'romacs-list-highlight-hook)
        (should (= (overlay-start (car romacs-mail-find--marks)) (point)))))))

(ert-deftest romacs-mail-tree-rows-navigation-and-summary ()
  (let* ((rows (romacs-mail-tests--tree-rows))
         (collapsed (make-hash-table)))
    (should (equal (romacs-mail-tests--shown rows)
                   '((1 2 4 3 5) ("○ " "├─○ " "│ ↳○ " "╰─○ " "  ↳○ ") nil)))
    (puthash 2 t collapsed)
    (should (equal (car (romacs-mail-tests--shown rows collapsed)) '(1 2 3 5)))
    ;; A filter keeps its matches' ancestors as context, and the graph
    ;; is drawn for what shows: no rail to a sibling that is gone, and a
    ;; single reply shows its spine under its parent.
    (should (equal (romacs-mail-tests--shown rows nil "deeper")
                   '((1 2 4) ("○ " "↳○ " "↳○ ") (1 2))))
    (should (equal (romacs-mail-tests--shown rows nil nil "Bo <bo@example.org>")
                   '((1 2 3 5) ("○ " "├─○ " "╰─○ " "  ↳○ ") (1 3))))
    (should (equal (romacs-mail-tests--shown rows nil "tag:project")
                   '((1 3) ("○ " "↳○ ") (1))))
    (should (equal (car (romacs-mail-tests--shown rows nil "SIDE tag:unread")) '(1 3)))
    ;; A chain of single replies is one spine: depth costs no lanes.
    (let ((deep (vconcat
                 (list (romacs-mail-tests--tree-row 1 nil 0 "A <a@x>" nil "r0" "T" t)
                       (romacs-mail-tests--tree-row 2 1 1 "B <b@x>" nil "r1" "T" nil)
                       (romacs-mail-tests--tree-row 3 2 2 "C <c@x>" nil "r2" "T" nil)
                       (romacs-mail-tests--tree-row 4 3 3 "D <d@x>" nil "r3" "T" nil)
                       (romacs-mail-tests--tree-row 5 4 4 "E <e@x>" nil "r4" "T" nil)
                       (romacs-mail-tests--tree-row 6 1 1 "F <f@x>" nil "r5" "T" nil)))))
      (should (equal (romacs-mail-tests--graphs deep)
                     '("○ " "├─○ " "│ ↳○ " "│ ↳○ " "│ ↳○ " "╰─○ "))))
    ;; A match deep in a long thread shows, however few rows were drawn.
    (let* ((long (vconcat (cl-loop for i from 1 to 300
                                   collect (romacs-mail-tests--tree-row
                                            i (and (> i 1) 1) (if (> i 1) 1 0) "Ann <ann@example.org>"
                                            nil (if (= i 250) "needle" "hay") "T" (= i 1))))))
      (should (equal (car (romacs-mail-tests--shown long nil "needle")) '(1 250))))
    (should (= (romacs-mail-tree--descendants rows 0) 4))
    (should (= (romacs-mail-tree--descendants rows 1) 1))
    (should (= (romacs-mail-tree--find-unread rows 0 1) 2))
    (should (= (romacs-mail-tree--find-unread rows 2 1) 3))
    (should-not (romacs-mail-tree--find-unread rows 3 1))
    (should (= (romacs-mail-tree--find-unread rows 4 -1) 3))
    (should (= (romacs-mail-tree--sibling rows 1 1) 3))
    (should (= (romacs-mail-tree--sibling rows 3 -1) 1))
    (should-not (romacs-mail-tree--sibling rows 2 1))
    (should (= (romacs-mail-tree--parent-index rows 2) 1))
    (should (= (romacs-mail-tree--parent-index rows 4) 3))
    (should-not (romacs-mail-tree--parent-index rows 0))
    (let* ((sum (romacs-mail-tree--summary rows))
           (parts (romacs-mail-tree--summary-parts sum)))
      (should (= (plist-get sum :count) 5))
      (should (= (plist-get sum :unread) 2))
      (should (equal (plist-get sum :authors) '("Ann" "Bo" "Cy")))
      (should (= (plist-get sum :others) 0))
      (should (equal (seq-take parts 2) '("2 unread" "5 messages")))
      (should (string-prefix-p "Ann, Bo, Cy" (caddr parts))))
    (should (equal (substring-no-properties
                    (cadr (romacs-mail-tree--summary-parts (romacs-mail-tree--summary (vector (aref rows 0))))))
                   "1 message"))))

(ert-deftest romacs-mail-tree-formats-only-the-rows-shown ()
  "Opened on a message far down, and when some of its snippets come."
  (romacs-mail-test-buffers--excursion
    (let ((rows (vconcat (cl-loop for i from 1 to 600
                                  collect (romacs-mail-tests--tree-row
                                           i (and (> i 1) 1) (if (= i 1) 0 1) "Ann <a@x>" (if (= i 590) '("inbox" "unread") '("inbox"))
                                           (format "Row %d" i) "Topic" nil))))
          (made nil))
      (with-temp-buffer
        (romacs-mail-tree-mode)
        (cl-letf* ((format-row (symbol-function 'romacs-mail-tree--format-row))
                   ((symbol-function 'romacs-mail-tree--format-row)
                    (lambda (row &rest more) (push (gethash "id" row) made) (apply format-row row more))))
          (set-window-buffer nil (current-buffer))
          (romacs-mail-name-rows (romacs-agent-rpc-object "rows" rows))
          (romacs-mail-tree--apply rows t)
          (should (equal (romacs-mail-tree--id-at-point) "m590@example.org"))
          (should (< (length made) 200))
          (cl-flet ((update (text)
                      (setq made nil)
                      (romacs-mail-tree--on-snippets
                       (romacs-agent-rpc-object "thread" 7 "snippets" (romacs-agent-rpc-object "m589@example.org" text "m3@example.org" "far away")))
                      (romacs-list-rows--freshen t)
                      (sort made #'string<)))
            (should (equal (update "come late") '("m3@example.org" "m589@example.org")))
            (should-not (update "come late"))
            (should (equal (update "edited") '("m589@example.org"))))
          (should (string-search "edited" (buffer-string)))
          (romacs-mail-tree--goto "m3@example.org" t)
          (should (string-search "far away" (buffer-string))))))))

(ert-deftest romacs-mail-search-shown-again-dates-its-rows-by-now ()
  "The same rows answered again: only those whose date moved on are written."
  (romacs-mail-test-buffers--excursion
    (let* ((db (sqlite-open)) (start 1798000000.0) (now start) (made nil)
           (clock (symbol-function 'float-time))
           (format-row (symbol-function 'romacs-mail-search--format-row))
           (reply (romacs-agent-rpc-object "from" "threads" "mail" "name" "mails" "json_array(name)" "where" "" "args" [] "terms" []))
           (dates (lambda () (mapcar (lambda (row) (substring-no-properties (aref (plist-get row :cells) 2)))
                                     (romacs-list-shown-rows)))))
      (unwind-protect
          (with-temp-buffer
            (sqlite-execute db "create table threads (id integer primary key, newest integer, subject text, authors text, total integer, unread integer, tags text, attach integer, name text)")
            (cl-loop for ago in (list 30 7200 (- (* 7 86400) 60) (* 30 86400) (* 40 86400)) for id from 1
                     do (sqlite-execute db "insert into threads values (?, ?, 'Topic', 'Ann', 1, 0, 'inbox', 0, ?)"
                                        (list id (truncate (- start ago)) (format "m%d@example.org" id))))
            (romacs-mail-search-mode)
            (cl-letf (((symbol-function 'float-time) (lambda (&optional time) (if time (funcall clock time) now)))
                      ((symbol-function 'romacs-mail-index-db) (lambda () db))
                      ((symbol-function 'romacs-mail-request)
                       (lambda (method _params then &rest _) (when (equal method "search") (funcall then reply nil))))
                      ((symbol-function 'romacs-mail-search--format-row)
                       (lambda (raw &rest more) (push (car raw) made) (apply format-row raw more))))
              (save-window-excursion
                (set-window-buffer nil (current-buffer))
                (romacs-mail-search--become (romacs-mail-search-state-new :base "*"))
                (romacs-mail-search-refresh)
                (let ((old (nthcdr 3 (funcall dates))))
                  (should (equal (take 3 (funcall dates)) '("now" "2h" "6d")))
                  (setq made nil)
                  (romacs-mail-search-refresh)
                  (romacs-list-rows--freshen t)
                  (should-not made)
                  ;; Narrowed to end where a row starts, all rows are still looked at.
                  (narrow-to-region (point-min) (pos-bol 2))
                  (should-not (romacs-mail-search--aged))
                  (should (= (count-lines (point-min) (point-max)) 2)) ; the field and a row
                  (widen)
                  (cl-incf now 90)
                  (romacs-mail-search-refresh)
                  (romacs-list-rows--freshen t)
                  (should (equal (sort made #'<) '(1 3)))
                  (should (equal (take 2 (funcall dates)) '("2m" "2h")))
                  (should-not (equal (nth 2 (funcall dates)) "6d"))
                  (should (equal (nthcdr 3 (funcall dates)) old))))))
        (sqlite-close db)))))

;; Agents read each view by its own function: a mode without one is no mail view to them.
(ert-deftest romacs-mail-every-view-tells-agents-what-it-shows ()
  (let ((romacs-mail-tests--capabilities (vconcat romacs-mail-tests--capabilities ["tree"]))
        (rows (romacs-mail-tests--tree-rows))
        (says (lambda (&rest keys)
                (let ((context (romacs-mail-view-context (current-buffer))))
                  (mapcar (lambda (key) (plist-get context key)) (cons :kind keys))))))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("tree" (romacs-agent-rpc-result id (romacs-agent-rpc-object "rows" rows)))
            ("show" (romacs-agent-rpc-result id (romacs-agent-rpc-object "messages" rows)))
            (_ (romacs-mail-tests--default-handler method params id))))
      (save-window-excursion
        (romacs-mail)
        (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
        (should (equal (funcall says) '("home")))
        (romacs-mail-search "tag:inbox")
        (should (romacs-mail-tests--wait (lambda () romacs-mail-search--source)))
        (should (equal (funcall says :query :thread) '("search" "tag:inbox" "m1@example.org")))
        (romacs-mail-show-flat "m1@example.org")
        (should (romacs-mail-tests--wait (lambda () romacs-mail-show--messages)))
        (goto-char (point-max))
        (should (equal (funcall says :thread :message) '("show" "m1@example.org" "m5@example.org")))
        (romacs-mail-tree "m1@example.org")
        (should (romacs-mail-tests--wait (lambda () romacs-mail-tree--source)))
        (goto-char (point-min))
        ;; Also while its rows wait for others, when no command has a row.
        (dolist (romacs-list-pending '(nil t))
          (should (equal (funcall says :message :subject) '("tree" "m1@example.org" "Topic"))))
        (romacs-mail-compose "a@example.org" "Hi")
        (should (equal (funcall says :subject) '("compose" "Hi")))
        (romacs-mail-compose-minor-mode -1)
        (should-not (romacs-mail-view-context (current-buffer)))))))

(ert-deftest romacs-mail-tree-topology-lanes-and-path ()
  "Forks take a lane right of their parent's, whose rail runs down to its
last reply; a selected row lights the rails and branches up to its root."
  (let* ((rows (romacs-mail-tests--tree-rows))
         (places (romacs-mail-tree--topology rows))
         (field (lambda (f) (mapcar f places))))
    (should (equal (funcall field #'romacs-mail-tree-place-lane) '(0 1 1 1 1)))
    (should (equal (funcall field #'romacs-mail-tree-place-parent) '(nil 0 1 0 1)))
    (should (equal (funcall field #'romacs-mail-tree-place-cont) '(nil t nil nil nil)))
    (should (equal (funcall field #'romacs-mail-tree-place-child) '(t t nil t nil)))
    (should (equal (funcall field #'romacs-mail-tree-place-rails) '(0 0 1 0 0)))
    ;; Message 5's path: up from 3, up from the root.
    (let ((path (romacs-mail-tree--path places 4 0)))
      (should (equal path '((0 . 3) (3 . 4))))
      (should (equal (mapcar (lambda (i) (romacs-mail-tree--lit places path i)) '(0 1 2 3 4))
                     '((1) (1) (1) (2 . t) (0 . t)))))
    ;; With 5 the first row on screen, what is above it is not gone through.
    (should (equal (romacs-mail-tree--path places 4 4) '((3 . 4))))
    (should-not (romacs-mail-tree--path places 0 0))
    ;; Lanes up to 16px apart, closer for a graph too deep for a quarter of the room,
    ;; always accounting for horizontal stretch padding within the budget.
    (should (= (romacs-mail-tree--step places 800) 16))
    (let* ((s8 (romacs-mail-tree--step (vector (romacs-mail-tree--place :lane 7)) 192))
           (w8 (plist-get (cdr (romacs-mail-tree--spec (romacs-mail-tree--place :lane 7) s8 'ring)) :width))
           (s32 (romacs-mail-tree--step (vector (romacs-mail-tree--place :lane 31)) 192))
           (w32 (plist-get (cdr (romacs-mail-tree--spec (romacs-mail-tree--place :lane 31) s32 'ring)) :width)))
      (should (<= w8 (romacs-mail-tree--graph-budget 192)))
      (should (= s32 3))
      (should (<= w32 (romacs-mail-tree--graph-budget 192))))
    (should (= (romacs-mail-tree--step (vector (romacs-mail-tree--place :lane 20)) 800) 9))
    (should-not (romacs-mail-tree--step (vector (romacs-mail-tree--place :lane 60)) 400))
    ;; Narrow 32-col split (77px left after fixed cols): graph stays within
    ;; budget and every lane's node center remains strictly inside stretch width;
    ;; an impossible lane count returns nil so the preview survives.
    (let* ((cap (romacs-mail-tree--graph-budget 77))
           (s6 (romacs-mail-tree--step (vector (romacs-mail-tree--place :lane 6)) 77))
           (spec6 (romacs-mail-tree--spec (romacs-mail-tree--place :lane 6) s6 'ring))
           (w6 (plist-get (cdr spec6) :width))
           (s10 (romacs-mail-tree--step (vector (romacs-mail-tree--place :lane 10)) 77))
           (spec10 (romacs-mail-tree--spec (romacs-mail-tree--place :lane 10) s10 'ring))
           (w10 (plist-get (cdr spec10) :width)))
      (should (<= w6 cap))
      (should (< (+ (* 6.5 s6) (* 0.36 s6)) w6))
      (should (<= w10 cap))
      (should (< (+ (* 10.5 s10) (* 0.36 s10)) w10))
      (should-not (romacs-mail-tree--step (vector (romacs-mail-tree--place :lane 15)) 77))
      (should (equal (romacs-mail-tree--graph-cell (romacs-mail-tree--place :lane 15) nil 'ring) ""))))
  ;; Every reply forking, ten deep: one lane each, never a depth count.
  (let* ((rows (vconcat (cl-loop for d from 0 to 10
                                 append (list (romacs-mail-tests--tree-row (* 2 d) nil d "A <a@x>" nil "r" "T" nil)
                                              (romacs-mail-tests--tree-row (1+ (* 2 d)) nil (1+ d) "B <b@x>" nil "s" "T" nil)))))
         (graphs (romacs-mail-tests--graphs rows)))
    (should-not (seq-some (lambda (g) (string-match-p "[+0-9]" g)) graphs))
    (should (= (seq-max (mapcar #'romacs-mail-tree-place-lane (romacs-mail-tree--topology rows))) 10))))

(ert-deftest romacs-mail-compact-dates ()
  (let ((now (float-time (encode-time 0 0 12 15 6 2026))))
    (should (equal (romacs-mail-compact-date (- now 30) now) "now"))
    (should (equal (romacs-mail-compact-date (- now 720) now) "12m"))
    (should (equal (romacs-mail-compact-date (- now (* 3 3600)) now) "3h"))
    (should (equal (romacs-mail-compact-date (- now (* 2 86400)) now) "2d"))
    (should (equal (romacs-mail-compact-date (float-time (encode-time 0 0 9 24 3 2026)) now) "Mar 24"))
    (should (equal (romacs-mail-compact-date (float-time (encode-time 0 0 9 24 3 2024)) now) "2024"))
    (should (<= (apply #'max (mapcar (lambda (d) (length (romacs-mail-compact-date d now)))
                                     (list (- now 3000) (- now 90000) (- now 9e6) 1e9)))
                6))))

(ert-deftest romacs-mail-tree-format-row-subject-only-where-it-changes ()
  (romacs-mail-test-buffers--excursion
    (let* ((rows (romacs-mail-tests--tree-rows))
           (places (romacs-mail-tree--topology rows))
           (ctx (list :now 1764990000 :common '("inbox") :root 1 :room 80 :step 12))
           (root (romacs-mail-tree--format-row (aref rows 0) ctx (aref places 0)))
           (reply (romacs-mail-tree--format-row (aref rows 2) ctx (aref places 2)))
           (side (romacs-mail-tree--format-row (aref rows 3) (plist-put (copy-sequence ctx) :terms '("side")) (aref places 3) '(1 . 0)))
           (context (romacs-mail-tree--format-row (aref rows 1) ctx (aref places 1) nil t))
           (narrow (romacs-mail-tree--format-row (aref rows 2) (plist-put (copy-sequence ctx) :narrow t) nil)))
      (should (= (aref root 0) 1))
      ;; The root's subject is the header's: not repeated on its row.
      (should (equal (substring-no-properties (aref root 4)) "○ Start here."))
      (should (equal (substring-no-properties (aref root 3)) "Ann"))
      ;; Combined body cell anchors the reply graph at a fixed pixel column,
      ;; and pixel-fitting trims a wide-glyph or enlarged author in the tree buffer.
      (let* ((body (aref root 5))
             (anchor (seq-find (lambda (i) (eq (car-safe (get-text-property i 'display body)) 'space))
                               (number-sequence 0 (1- (length body))))))
        (should anchor)
        (should (equal (get-text-property anchor 'display body)
                       `(space :align-to ,romacs-mail-tree--graph-col))))
      (let ((seen-buf nil) (seen-x-limit nil)
            (wide-row (romacs-mail-tests--tree-row 99 nil 0 "GitHub — Actions Long <a@x>" nil "hi" "T" nil)))
        ;; "now" date (3 chars) right-aligns in a 6-col Date cell (+3 pad spaces).
        (puthash "date" 1764989990 wide-row)
        (cl-letf (((symbol-function 'work-buffer--prepare-pixelwise)
                   (lambda (str &optional buf) (setq seen-buf buf) (insert str)))
                  ((symbol-function 'buffer-text-pixel-size)
                   (lambda (&optional _buf _win x-limit &rest _)
                     (setq seen-x-limit x-limit)
                     ;; Simulate 22px em-dash, 16px enlarged author glyphs, and 11px spaces/ASCII prefix.
                     (let ((s (buffer-string)))
                       (cons (cl-loop for i below (length s)
                                      for ch = (aref s i)
                                      for face = (get-text-property i 'face s)
                                      sum (cond ((eql ch ?—) 22)
                                                ((and face (not (eq face 'romacs-mail-date))) 16)
                                                (t 11)))
                             20)))))
          (let* ((px-ctx (list :now 1764990000 :common '("inbox") :root 1 :room 80 :step 12 :char-px 11 :terms '("GitHub")))
                 (res (romacs-mail-tree--format-row wide-row px-ctx (aref places 0))) (auth (aref res 3))
                 (romacs-list-rows--source (romacs-rows-sequence (list res) :id 0))
                 (romacs-list-rows--printed (romacs-list-rows--spec romacs-mail-tree--columns 120))
                 (line (romacs-list-rows--line res))
                 (anchor-pos (seq-find (lambda (i) (equal (get-text-property i 'display line)
                                                          `(space :align-to (,(* 11 romacs-mail-tree--graph-col)))))
                                       (number-sequence 0 (1- (length line)))))
                 (before-anchor (substring line 0 anchor-pos)))
            (should (eq seen-buf (current-buffer)))
            (should (and (integerp seen-x-limit) (>= seen-x-limit 10000)))
            (should (string-suffix-p "…" auth))
            (should (<= (+ (romacs-mail-find-pixel-width before-anchor) 11)
                        (* romacs-mail-tree--graph-col 11)))
            (should (memq 'romacs-mail-match (ensure-list (get-text-property 0 'face auth)))))))
      ;; A flagged context row keeps its dot even in a split too small for the graph.
      (let* ((cramped-ctx (list :now 1764990000 :common '("inbox") :root 1 :room 7 :step nil :narrow t))
             (flagged-unread (romacs-mail-tests--tree-row 88 1 1 "Bo <bo@x>" '("inbox" "unread" "flagged") "hi" "T" nil))
             (ctx-unread (romacs-mail-tree--format-row flagged-unread cramped-ctx (aref places 2) nil t)))
        (should (string-match-p (concat (romacs-mail-glyph 'unread)) (aref ctx-unread 1))))
      (should (string-match-p "\\`│ ↳● Deeper\\.\\'" (aref reply 4)))
      ;; On a window system the graph is drawn: rails, an unread dot.
      (should (equal (get-text-property 0 'display (aref reply 4))
                     '(tree :width 34 :step 12 :lane 1 :parent 1 :cont nil :child nil :rails 1 :node filled
                            :rail-face romacs-mail-rail :active-face romacs-mail-tree-active
                            :node-face romacs-mail-unread-mark)))
      (should (eq (get-text-property 0 'romacs-mail-graph (aref reply 4)) t))
      (should (= (romacs-mail-tree--graph-width (aref reply 4) 8) 5))
      (should (memq 'bold (get-text-property (1- (length (aref reply 4))) 'face (aref reply 4))))
      (should (equal (string-search (romacs-mail-glyph 'unread) (aref reply 1)) 1))
      ;; Tags not on every message chip at the right edge; state/common tags do not.
      (should (string-match-p "\\`╰─● ▸ 1 Side topic · Side\\. +• project\\'" (substring-no-properties (aref side 4))))
      ;; The chips sit at the window's right edge, whatever the graph's width.
      (let* ((cell (aref side 4))
             (pad (seq-find (lambda (i) (eq (car-safe (get-text-property i 'display cell)) 'space))
                            (number-sequence 0 (1- (length cell)))))
             (chips (substring cell (next-single-property-change pad 'display cell))))
        (should (equal (get-text-property pad 'display cell) `(space :align-to (- right ,(1+ (string-width chips))))))
        (should (string-match-p "\\`• project\\'" (string-trim-left chips))))
      (should-not (string-match-p "inbox\\|unread" (substring-no-properties (aref side 4))))
      (let ((at (string-search "Side topic" (aref side 4))))
        (should (memq 'romacs-mail-match (ensure-list (get-text-property at 'face (aref side 4))))))
      (should (eq (get-text-property (- (length (aref context 4)) 1) 'face (aref context 4)) 'romacs-mail-context))
      ;; Narrow: first name without redundant initial chip; fixed state slots.
      (should (equal (substring-no-properties (aref narrow 3)) "Ann"))
      (should (= (string-width (aref narrow 1)) 7))
      ;; The Thread cell fits itself to its room: the list never cuts it.
      (let ((cell (romacs-mail-tree--thread-cell "○ " nil (make-string 200 ?x) nil 40)))
        (should (= (string-width cell) 40))
        (should (string-suffix-p "…" cell)))
      (should-not (nth 2 (car (last romacs-mail-tree--columns))))
      (should (= (string-width (aref narrow 1)) (nth 2 (car romacs-mail-tree--columns))))
      (should (= (string-width (aref reply 1)) 7))
      (should (= (string-width (aref context 1)) 7))
      ;; Same sender, same colour, wherever it shows.
      (should (equal (romacs-mail-author-face "Ann <ann@example.org>")
                     (romacs-mail-author-face "Ann <ann@example.org>")))
      (should (memq (romacs-mail-author-face "Ann <ann@example.org>") (append romacs-mail-author-faces nil))))))

(ert-deftest romacs-mail-tag-chips-keep-their-order ()
  "Whole chips while they fit, the next cut with `…', the rest counted:
the same order at every width."
  (let ((chips (substring-no-properties
                (romacs-mail-format-tags-bounded '("a-very-long-list-tag-name" "short") nil 20))))
    (should (string-match-p "\\`• a-very.*… +\\+1\\'" chips))
    (should (<= (string-width chips) 20)))
  (let ((chips (substring-no-properties
                (romacs-mail-format-tags-bounded '("a-long-tag-name" "alpha") nil 16))))
    (should (string-match-p "\\`• a-lo.*… +\\+1\\'" chips))
    (should-not (string-match-p "alpha" chips))
    (should (<= (string-width chips) 16)))
  (let ((chips (substring-no-properties
                (romacs-mail-format-tags-bounded '("b-long-tag-name" "c-long-tag-name" "alpha") nil 22))))
    (should (string-match-p "\\`• alpha +• b-.*… +\\+1\\'" chips))
    (should (<= (string-width chips) 22)))
  ;; Wide enough: all of them, in order.
  (let ((chips (substring-no-properties
                (romacs-mail-format-tags-bounded '("a-very-long-list-tag-name" "short") '("inbox") 40))))
    (should (string-match-p "a-very-long-lis….* short\\'" chips))))

(ert-deftest romacs-mail-pane-strip-leaves-the-sender-to-the-header-line ()
  "Show strip displays bold sender name with muted address and compact date;
header line carries subject and hints without a redundant avatar letter."
  (romacs-mail-test-buffers--excursion
    (let ((msg (make-hash-table :test #'equal)))
      (puthash "id" 7 msg)
      (puthash "from" "Grace Ito <grace@example.org>" msg)
      (puthash "date" (- (float-time) (* 3 86400)) msg)
      (with-temp-buffer
        (setq-local romacs-mail-show--message-id "m7@example.org")
        (let ((strip (substring-no-properties (romacs-mail-show--build-header-line msg t nil nil 80))))
          (should (string-match-p "Grace Ito" strip))
          (should (string-match-p "grace@example.org" strip))
          (should (string-match-p "[A-Z][a-z]+ [0-9]+, .*[0-9][0-9]:[0-9][0-9]" strip))))
      (with-temp-buffer
        (let ((strip (substring-no-properties (romacs-mail-show--build-header-line msg t nil nil 80))))
          (should (string-match-p "Grace Ito" strip))))
      ;; S9: an older message in a narrow 24-col pane (with badges or flat-thread expanded) never wraps,
      ;; and a bad-signature warning takes priority over date/attachments so it survives.
      (puthash "date" (float-time (encode-time 0 32 14 27 11 2024)) msg)
      (puthash "encrypted" t msg)
      (puthash "signed" t msg)
      (puthash "attachments" [1 2] msg)
      (with-temp-buffer
        (setq-local romacs-mail-show--message-id "m7@example.org")
        (let ((strip (string-trim-right (substring-no-properties
                                         (romacs-mail-show--build-header-line msg t 'good nil 24)) "\n"))
              (bad (string-trim-right (substring-no-properties
                                       (romacs-mail-show--build-header-line msg t 'bad nil 24)) "\n")))
          (should (<= (string-width strip) 24))
          (should (<= (string-width bad) 24))
          (should (string-match-p "bad sig" bad))))
      (with-temp-buffer
        (let ((strip (string-trim-right (substring-no-properties
                                         (romacs-mail-show--build-header-line msg t 'good nil 24)) "\n"))
              (bad (string-trim-right (substring-no-properties
                                       (romacs-mail-show--build-header-line msg t 'bad nil 24)) "\n")))
          (should (<= (string-width strip) 24))
          (should (<= (string-width bad) 24))
          (should (string-match-p "bad sig" bad)))))
    ;; A long subject in a narrow pane's header line still fits it.
    (let ((hdr (romacs-mail-show--header-line
                "Re: Benchmarks for the boundary cache" 40)))
      (should (<= (string-width hdr) 40))
      (should (string-match-p "Benchmarks" hdr)))))

(ert-deftest romacs-mail-mode-menu-uses-compose-actions ()
  (romacs-mail-test-buffers--excursion
    (require 'romacs-mode-menu)
    (with-temp-buffer
      (message-mode)
      (romacs-mail-compose-minor-mode 1)
      (let (menu)
        (cl-letf (((symbol-function 'keymap-popup) (lambda (map) (setq menu map))))
          (romacs-mode-menu)
          (should (eq menu romacs-mail-compose-minor-mode-map)))))))

(defun romacs-mail-tests--draft-header-steps ()
  "Check what a narrower window drops from the header line of a reply to all.
In turn: attach, the subject, the kind's icon and name, and the words.  Of a
draft not sent what happened comes in place of the subject and kind: only the
detail goes, and then the keys.  No icon is read as part of a key."
  (pcase-dolist (`(,icon ,failed . ,parts)
                 '(("@" nil "attach" "ELPA submission" "Reply all" "discard")
                   ("" nil "attach" "ELPA submission" "Reply all" "discard")
                   ("@" "Send failed: refused" "attach" "refused" "discard" "Send failed")
                   ("@" "Maybe sent · check first" "attach" "check first" "discard" "Maybe sent")))
    (cl-letf* (((symbol-function 'romacs-mail-icon) (lambda (&rest _) icon))
               (draft (if failed (save-window-excursion (romacs-mail-send--reopen-draft (buffer-string) nil failed)) (current-buffer)))
               (forms (with-current-buffer draft
                        (cl-loop for line = (if failed header-line-format (romacs-mail-send--header-line))
                                 then (get-text-property 0 'romacs-header-narrower line)
                                 while line collect (substring-no-properties line)))))
      (when failed
        (with-current-buffer draft (set-buffer-modified-p nil))
        (kill-buffer draft))
      (should (equal (delete-dups (cl-loop for form in forms
                                            collect (cl-loop for part in parts when (string-search part form) collect part)))
                     (append (cl-maplist #'identity parts) (unless failed '(nil)))))
      (dolist (form forms)
        (should-not (string-search "…" form))
        (should-not (string-match-p "@ *C-c" form)))
      (dolist (form (if failed (butlast forms) forms))
        (should (string-match-p "C-c C-c.*C-c C-k" form)))
      ;; What a pane of 40 columns has beside the tab of a draft with changes.
      (should (<= (string-width (string-trim (car (last forms)))) 16)))))

(ert-deftest romacs-mail-compose-ui-coherence ()
  "Reply buffers get Romacs Mail chrome, folded threading headers and nested quotes,
clean Cc, and point on a dedicated blank reply line."
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-file eml :suffix "-romacs-mail"
      :text "Message-ID: <m18@example.org>\nFrom: Eli Zaretskii <eliz@gnu.org>\nTo: emacs-devel@gnu.org\nCc: Alice <a@example.org>, Bob <b@example.org>\nSubject: ELPA submission\n\n"
      (let ((romacs-mail-accounts '(("Work" :address "me@example.org" :name "Me"))))
        (let ((msg (romacs-agent-rpc-object
                    "id" 18 "mail" "m18@example.org" "message_id" "m18@example.org" "path" eml
                    "body" "Hello.\n> q1\n> q2\n> q3\n> q4\n> q5\nEnd.\n"
                    "body_file" :null "encrypted" :false "signed" :false)))
          (romacs-mail-reply msg t)
          (let ((buf (current-buffer)))
            (unwind-protect
                (progn
                  (should (bound-and-true-p romacs-mail-compose-minor-mode))
                  (should-not (buffer-modified-p))
                  (should (string-match-p "Reply all" (substring-no-properties (romacs-mail-send--header-line))))
                  (should (string-match-p "C-c C-c" (substring-no-properties (romacs-mail-send--header-line))))
                  (romacs-mail-tests--draft-header-steps)
                  (should (string-match-p "C-c \\? keys"
                                          (substring-no-properties
                                           (romacs-key-hints romacs-mail-send--header-hints 'romacs-mail-muted))))
                  ;; Printable ASCII keys (including `h') must self-insert, never open the popup.
                  (dolist (ch (number-sequence 32 126))
                    (should (eq (key-binding (char-to-string ch)) #'self-insert-command)))
                  (should (eq (key-binding (kbd "C-c ?")) #'romacs-mail-compose-minor-mode-map-popup))
                  (should (overlayp romacs-mail-send--sep-overlay))
                  (should (overlayp romacs-mail-send--folded-headers))
                  (should-not romacs-mail-send--folded-quotes)
                  (should-not (string-match-p ",  " (or (message-fetch-field "cc") "")))
                  ;; Point opens on a dedicated empty reply line, not on a quote marker.
                  (should (looking-at-p "^$"))
                  ;; Toggle unfolds/refolds threading headers and folds/unfolds nested quotes on demand.
                  (romacs-mail-send-toggle-headers)
                  (should-not romacs-mail-send--folded-headers)
                  (romacs-mail-send-toggle-headers)
                  (should (overlayp romacs-mail-send--folded-headers))
                  (romacs-mail-send-toggle-quotes)
                  (should romacs-mail-send--folded-quotes)
                  (romacs-mail-send-toggle-quotes)
                  (should-not romacs-mail-send--folded-quotes))
              (let ((kill-buffer-query-functions nil)) (kill-buffer buf)))))))))

(ert-deftest romacs-mail-author-palette-keeps-a-view-apart ()
  (let* ((msg (lambda (from date)
                (let ((m (make-hash-table :test #'equal)))
                  (puthash "from" from m) (puthash "date" date m) m)))
         (names '("alice" "bob" "carol" "dave" "erin" "frank" "grace" "heidi"))
         (msgs (cl-loop for n in names for d from 1
                        collect (funcall msg (format "%s <%s@example.org>" (capitalize n) n) d)))
         (palette (romacs-mail-author-palette (reverse msgs))))
    ;; Eight authors, eight colours; a sender is keyed by address.
    (should (= (length (delete-dups (hash-table-values palette))) 8))
    (let ((romacs-mail-author-palette palette))
      (should (eq (romacs-mail-author-face "A. <Alice@example.org>")
                  (gethash "alice@example.org" palette))))
    ;; A later author never moves an earlier one's colour.
    (let ((fewer (romacs-mail-author-palette (butlast msgs))))
      (dolist (n (butlast names))
        (let ((key (format "%s@example.org" n)))
          (should (eq (gethash key fewer) (gethash key palette))))))
    ;; With no palette, an author has the face they prefer.
    (should (eq (romacs-mail-author-face "x@example.org")
                (romacs-mail-author-face "X <x@example.org>")))))

(ert-deftest romacs-mail-show-folds-long-quotes ()
  (romacs-mail-test-buffers--excursion
    (should (equal (romacs-mail-show--body-blocks "Hi\r\n> a\r\n> b\nok")
                   '((text . "Hi") (quote "> a" "> b") (text . "ok"))))
    (should (equal (romacs-mail-show--body-blocks "> l1\n>> l2\n>>> d1\n>>> d2\n> l1b")
                   '((quote "> l1" ">> l2") (deep-quote ">>> d1" ">>> d2") (quote "> l1b"))))
    ;; Level-1 and level-2 quotes stay inline with distinct faces and depth-coded rails.
    (let ((shallow "Ann writes:\n> 1\n> 2\n> 3\n> 4\n> 5\n>> a\n>> b\n>> c\n>> d\n>> e\nMine."))
      (with-temp-buffer
        (romacs-mail-show--insert-body shallow 7)
        (should-not (string-match-p "quoted lines" (buffer-string)))
        (should (string-match-p "> 5" (buffer-string)))
        (should (string-match-p ">> e" (buffer-string)))
        (goto-char (point-min))
        (search-forward "> 1")
        (should (eq (get-text-property (1- (point)) 'face) 'romacs-mail-quoted))
        (should (eq (get-text-property (- (point) 3) 'face) 'romacs-mail-quote-rail-1))
        (should (equal (substring-no-properties (get-text-property (- (point) 3) 'display)) "│"))
        (search-forward ">> a")
        (should (eq (get-text-property (1- (point)) 'face) 'romacs-mail-quoted-deep))
        (should (eq (get-text-property (- (point) 4) 'face) 'romacs-mail-quote-rail-1))
        (should (eq (get-text-property (- (point) 3) 'face) 'romacs-mail-quote-rail-2))))
    ;; Only depth >= `romacs-mail-show-fold-depth' (3+) folds when longer than `romacs-mail-show-fold-lines'.
    (let ((body "Ann writes:\n> ctx\n>>> 1\n>>> 2\n>>> 3\n>>> 4\n>>> 5\nMine.\n>>> short"))
      (with-temp-buffer
        (romacs-mail-show--insert-body body 7)
        (should (string-match-p "> ctx" (buffer-string)))
        (should (string-match-p "▸ 5 quoted lines" (buffer-string)))
        (should-not (string-match-p ">>> 3" (buffer-string)))
        (should (string-match-p ">>> short" (buffer-string)))
        ;; TAB lands on the fold line, whatever face it is drawn in.
        (goto-char (point-min))
        (romacs-mail-show-next-button)
        (should (looking-at-p "▸ 5 quoted lines"))
        (should (equal (get-text-property (text-property-not-all (point-min) (point-max) 'romacs-mail-fold nil)
                                          'romacs-mail-fold)
                       '(7 . 0))))
      ;; Open, it keeps a line that folds it again, and its lines fold it too.
      (with-temp-buffer
        (setq-local romacs-mail-show--open-folds (make-hash-table :test #'equal))
        (puthash '(7 . 0) t romacs-mail-show--open-folds)
        (romacs-mail-show--insert-body body 7)
        (should (string-match-p "▾ 5 quoted lines\n>>> 1" (buffer-string)))
        (goto-char (point-min))
        (search-forward ">>> 3")
        (should (eq (get-text-property (1- (point)) 'face) 'romacs-mail-quoted-3))
        (should (equal (get-text-property (1- (point)) 'romacs-mail-fold) '(7 . 0)))))))

(ert-deftest romacs-mail-keys-follow-notmuch ()
  (pcase-dolist (`(,map . ,keys)
                 `((,romacs-mail-search-mode-map
                    ("RET" . romacs-mail-search-show-thread) ("*" . romacs-mail-tag-all)
                    ("=" . romacs-mail-search-refresh) ("u" . romacs-mail-search-refresh)
                    ("/" . romacs-mail-search-filter) ("l" . romacs-mail-search-filter)
                    ("L" . romacs-mail-search-clear-filter) ("t" . romacs-mail-search-filter-by-tag)
                    ("k" . romacs-mail-tag-jump) ("j" . romacs-mail-jump) ("z" . romacs-mail-search-tree)
                    ("G" . romacs-mail-sync) ("m" . romacs-mail-compose) ("S" . romacs-mail-search-save)
                    ("+" . romacs-mail-add-tag) ("-" . romacs-mail-remove-tag) ("a" . romacs-mail-archive))
                   (,romacs-mail-show-mode-map
                    ("a" . romacs-mail-show-archive-then-next) ("x" . romacs-mail-show-archive-then-next-or-exit)
                    ("A" . romacs-mail-show-archive-thread) ("X" . romacs-mail-show-archive-thread-then-exit)
                    ("+" . romacs-mail-add-tag) ("-" . romacs-mail-remove-tag) ("V" . romacs-mail-view-raw)
                    ("w" . romacs-mail-save-attachment) ("|" . romacs-mail-pipe-message)
                    ("r" . romacs-mail-show-reply) ("R" . romacs-mail-show-reply-all) ("f" . romacs-mail-show-forward)
                    ("H" . romacs-mail-html-open) ("T" . romacs-mail-show-toggle-view) ("TAB" . romacs-mail-show-next-button))
                   (,romacs-mail-tree-mode-map
                    ("RET" . romacs-mail-tree-show-message)
                    ("SPC" . scroll-up-command) ("DEL" . scroll-down-command)
                    ("n" . romacs-mail-tree-next-matching) ("N" . romacs-list-next)
                    ("/" . romacs-mail-tree-filter) ("l" . romacs-mail-tree-filter)
                    ("L" . romacs-mail-tree-clear-filter) ("t" . romacs-mail-tree-filter-by-tag)
                    ("*" . romacs-mail-tag-all) ("T" . romacs-mail-tree-toggle-view)
                    ("TAB" . romacs-mail-tree-toggle-subtree) ("}" . romacs-mail-tree-next-unread)
                    ("s" . romacs-mail-search) ("j" . romacs-mail-jump) ("q" . quit-window))
                   (,romacs-mail-home-mode-map
                    ("s" . romacs-mail-search) ("G" . romacs-mail-sync) ("U" . romacs-mail-sync)
                    ("=" . romacs-mail-home-refresh) ("j" . romacs-mail-jump) ("m" . romacs-mail-compose))))
    (pcase-dolist (`(,key . ,command) keys)
      (should (equal (list key (keymap-lookup map key)) (list key command)))))
  (should (commandp (keymap-lookup romacs-mail-tree-mode-map "c"))))

(ert-deftest romacs-mail-home-saved-search-keys-sit-under-jump ()
  (romacs-mail-test-buffers--excursion
    (let ((romacs-mail-saved-searches '((:name "Sent" :query "tag:sent" :key "s"))) (romacs-mail--conn nil))
      (with-temp-buffer
        (romacs-mail-home-mode)
        (romacs-mail-home--draw)
        (should (eq (key-binding "s") #'romacs-mail-search))
        (should (string-match-p "^s new search · j saved search · m compose .* · [?] keys$"
                                (substring-no-properties (romacs-key-hints romacs-mail-home--hints))))
        (should (string-match-p "^Sent +j s" (buffer-string)))))
    (let* ((opened nil)
           (romacs-mail-saved-searches '((:name "Bad" :query "tag:x" :key "ab")
                                         (:name "Inbox" :query "tag:inbox" :key "i")
                                         (:name "Under" :query "tag:y" :key "i u")
                                         (:name "Sent" :query "tag:sent" :key "s")))
           (menu (romacs-mail--saved-search-menu (lambda (query) (setq opened query)))))
      (call-interactively (keymap-lookup menu "s"))
      (should (equal opened "tag:sent"))
      (should (string-suffix-p "Sent" (keymap-popup-command-description menu (keymap-lookup menu "s")))))))

(ert-deftest romacs-mail-tree-opens-on-ret-without-auto-showing ()
  (let ((rows (romacs-mail-tests--tree-rows)))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("tree" (romacs-agent-rpc-result id (romacs-agent-rpc-object "thread" 7 "rows" rows)))
            ("filter" (romacs-mail-tests--answer-filter rows params id))
            ("show"
             (let ((mid (romacs-mail-tests--number (gethash "message" params))))
               (romacs-agent-rpc-result
                id (romacs-agent-rpc-object
                    "messages"
                    (vector (romacs-agent-rpc-object
                             "id" mid "mail" (format "m%d@example.org" mid) "message_id" (format "m%d@example.org" mid) "date" 1764900000
                             "from" "Ann <ann@example.org>" "to" "me@example.org" "cc" ""
                             "subject" (pcase mid (3 "Side topic") (5 "") (_ "Topic")) "tags" ["inbox" "unread"] "path" ""
                             "body" (format "Body of %d.\n> ctx\n>>> q1\n>>> q2\n>>> q3\n>>> q4\n>>> q5" mid)
                             "body_file" :null "encrypted" :false "signed" :false "attachments" []))))))
            (_ (romacs-mail-tests--default-handler method params id))))
      (save-window-excursion
        (delete-other-windows)
        (let ((tree (romacs-mail-show "m1@example.org")))
          (should (eq (current-buffer) tree))
          (should (derived-mode-p 'romacs-mail-tree-mode))
          ;; Opening the tree does not split a window, create a viewer, fetch a
          ;; message or mark anything read.
          (should (one-window-p))
          (should-not (get-buffer "*romacs-mail-message: m1@example.org*"))
          (should (romacs-mail-tests--wait (lambda () (equal (romacs-mail-tree--id-at-point) "m4@example.org"))))
          (romacs-mail-tests--wait (lambda () nil) 0.15)
          (should-not (assoc "show" fake-requests))
          (should (romacs-mail-tree--unread-p (gethash "m4@example.org" romacs-mail-tree--by-id)))
          ;; Moving in the tree never opens or fetches a message.
          (romacs-mail-tree-next-unread)
          (romacs-mail-point-seen)
          (should (equal (romacs-mail-tree--id-at-point) "m3@example.org"))
          (romacs-mail-tree-previous-unread)
          (romacs-mail-point-seen)
          (should (equal (romacs-mail-tree--id-at-point) "m4@example.org"))
          (should-not (assoc "show" fake-requests))
          (should-not (get-buffer "*romacs-mail-message: m1@example.org*"))
          ;; RET opens the message in the same window and marks it read.
          (romacs-mail-tree-show-message)
          (let ((viewer (buffer-local-value 'romacs-mail-tree--viewer tree)))
            (should (one-window-p))
            (should (eq (current-buffer) viewer))
            (should (derived-mode-p 'romacs-mail-show-mode))
            (should (romacs-mail-tests--wait
                     (lambda () (with-current-buffer viewer
                                  (string-match-p "Body of 4\\." (buffer-string))))))
            (should (string-match-p "▸ 5 quoted lines" (buffer-string)))
            (should (string-match-p "Tags: " (buffer-string)))
            (should (romacs-mail-tests--wait
                     (lambda ()
                       (cl-some (lambda (r)
                                  (and (equal (car r) "tag")
                                       (equal (gethash "query" (cadr r)) "id:\"<m4@example.org>\"")
                                       (equal (gethash "remove" (cadr r)) ["unread"])))
                                fake-requests))))
            ;; Stepping with n in the viewer moves the hidden tree, loads the next message,
            ;; and updates the viewer's buffer name (including blank subjects -> (no subject)).
            (should (string-suffix-p " · Topic*" (buffer-name viewer)))
            (romacs-mail-show-next)
            (should (romacs-mail-tests--wait
                     (lambda () (with-current-buffer viewer
                                  (string-match-p "Body of 3\\." (buffer-string))))))
            (should (string-suffix-p " · Side topic*" (buffer-name viewer)))
            (romacs-mail-show-next)
            (should (romacs-mail-tests--wait
                     (lambda () (with-current-buffer viewer
                                  (string-match-p "Body of 5\\." (buffer-string))))))
            (should (string-suffix-p " · (no subject)*" (buffer-name viewer)))
            (romacs-mail-show-previous)
            (should (romacs-mail-tests--wait
                     (lambda () (with-current-buffer viewer
                                  (string-match-p "Body of 3\\." (buffer-string))))))
            (should (string-suffix-p " · Side topic*" (buffer-name viewer)))
            (romacs-mail-show-quit)
            (should (eq (current-buffer) tree))
            (should (equal (romacs-mail-tree--id-at-point) "m3@example.org"))
            ;; S10: resizing one window showing the tree keeps every window on its own row.
            (save-window-excursion
              (let ((left (selected-window))
                    (right (split-window-right)))
                (set-window-buffer right tree)
                (select-window left)
                (romacs-mail-tree--goto "m4@example.org" t)
                (romacs-mail-point-seen)
                (select-window right)
                (romacs-mail-tree--goto "m5@example.org" t)
                (romacs-mail-point-seen)
                (setq romacs-mail-tree--fitted nil)
                (romacs-mail-tree--fit)
                (should (equal (save-excursion (goto-char (window-point left)) (romacs-mail-tree--id-at-point)) "m4@example.org"))
                (should (equal (save-excursion (goto-char (window-point right)) (romacs-mail-tree--id-at-point)) "m5@example.org"))))
            ;; S10 on a 200-row thread with romacs-list-rows-limit = 100: both windows keep their rows.
            (let ((romacs-list-rows-limit 100)
                  (big (vconcat (cl-loop for i from 1 to 200
                                         collect (romacs-mail-tests--tree-row i (and (> i 1) (1- i)) (if (= i 1) 0 1)
                                                                              "Ann <a@x>" '("inbox") (format "Row %d" i) "Big" nil)))))
              (with-temp-buffer
                (romacs-mail-tree-mode)
                (setq romacs-mail-tree--rows big
                      romacs-mail-tree--by-id (let ((h (make-hash-table :test #'eql)))
                                                (seq-doseq (r big) (puthash (gethash "id" r) r h)) h))
                (save-window-excursion
                  (delete-other-windows)
                  (let ((left (selected-window))
                        (right (split-window-right)))
                    (set-window-buffer left (current-buffer))
                    (set-window-buffer right (current-buffer))
                    (romacs-mail-tree--redisplay)
                    (select-window right)
                    (romacs-mail-tree--goto 80 t)
                    (romacs-mail-point-seen)
                    (forward-char 2)
                    (select-window left)
                    (romacs-mail-tree--goto 4 t)
                    (romacs-mail-point-seen)
                    (select-window right)
                    (setq romacs-mail-tree--fitted nil)
                    (romacs-mail-tree--fit)
                    (should (eql (save-excursion (goto-char (window-point left)) (romacs-mail-tree--id-at-point)) 4))
                    (should (eql (save-excursion (goto-char (window-point right)) (romacs-mail-tree--id-at-point)) 80))))))
            (romacs-mail-tree--goto "m3@example.org" t)
            (romacs-mail-point-seen)
            (romacs-mail-point-seen)
            ;; Both reads show immediately.  A failed or no-op tag emits
            ;; nothing, so even the first later change must reach the tree.
            (should-not (romacs-mail-tree--unread-p (gethash "m4@example.org" romacs-mail-tree--by-id)))
            (should-not (romacs-mail-tree--unread-p (gethash "m3@example.org" romacs-mail-tree--by-id)))
            (let ((trees (lambda () (cl-count "tree" fake-requests :key #'car :test #'equal)))
                  (event (romacs-agent-rpc-object "threads" [7])))
              (should (= (funcall trees) 1))
              (fake-send-event "changed" event)
              (should (romacs-mail-tests--wait (lambda () (= (funcall trees) 2))))
              (dotimes (_ 3) (romacs-mail-tree--on-changed event))
              (should (romacs-mail-tests--wait (lambda () (= (funcall trees) 3))))
              (romacs-mail-tests--wait (lambda () nil) 0.1)
              (should (= (funcall trees) 3))
              (should (equal (romacs-mail-tree--id-at-point) "m3@example.org")))
            (romacs-mail-tree-previous-sibling)
            (romacs-mail-point-seen)
            (should (equal (romacs-mail-tree--id-at-point) "m2@example.org"))
            (romacs-mail-tree-toggle-subtree)
            (should (equal (mapcar (lambda (r) (gethash "id" r)) romacs-mail-tree--visible) '("m1@example.org" "m2@example.org" "m3@example.org" "m5@example.org")))
            (should (equal (romacs-mail-tree--id-at-point) "m2@example.org"))
            ;; A refetch redraws in place with new row objects; the fold keeps its count.
            (let* ((trees (lambda () (cl-count "tree" fake-requests :key #'car :test #'equal)))
                   (before (funcall trees)))
              (romacs-mail-tree-refresh)
              (should (romacs-mail-tests--wait (lambda () (> (funcall trees) before))))
              (romacs-mail-tests--wait (lambda () nil) 0.1)
              (should (string-match-p "▸ 1 " (buffer-string)))
              (should (eq (aref romacs-mail-tree--visible 1) (gethash "m2@example.org" romacs-mail-tree--by-id)))
              (should (string-match-p "▸ 1 " (aref (funcall romacs-mail-tree--format 1) 4)))
              (should (equal (romacs-mail-tree--id-at-point) "m2@example.org")))
            (romacs-mail-tree-parent)
            (romacs-mail-point-seen)
            (should (equal (romacs-mail-tree--id-at-point) "m1@example.org"))
            (romacs-mail-tree-only-author)
            ;; Ann's reply under the folded message stays folded; its parent is context.
            (should (equal (mapcar (lambda (r) (gethash "id" r)) romacs-mail-tree--visible) '("m1@example.org" "m2@example.org")))
            (should (gethash "m2@example.org" romacs-mail-tree--context))
            (romacs-mail-tree-only-author)
            ;; The filter keeps context and moves point to a match; n skips context.
            (romacs-mail-tree--set-filter "side")
            (should (romacs-mail-tests--wait #'romacs-mail-tree--filter-ready-p))
            (should (equal (mapcar (lambda (r) (gethash "id" r)) romacs-mail-tree--visible) '("m1@example.org" "m3@example.org" "m5@example.org")))
            (should (equal (romacs-mail-tree--id-at-point) "m3@example.org"))
            (romacs-mail-tree-next-matching)
            (romacs-mail-point-seen)
            (should (equal (romacs-mail-tree--id-at-point) "m5@example.org"))
            (romacs-mail-tree-previous-matching)
            (romacs-mail-tree-previous-matching)
            (romacs-mail-point-seen)
            (should (equal (romacs-mail-tree--id-at-point) "m3@example.org"))
            (should (string-match-p "/ side" (romacs-mail-tree--header-line)))
            (romacs-mail-tree--set-filter nil)
            (should (= (length romacs-mail-tree--visible) 4))
            ;; Tags at point go to the message, `*' to all of the thread's.
            (romacs-mail-tree--goto "m3@example.org")
            (romacs-mail-point-seen)
            (romacs-mail-toggle-flag)
            (romacs-mail-tag-all '(("seen-all") . nil))
            (should (romacs-mail-tests--wait
                     (lambda ()
                       (and (cl-some (lambda (r) (and (equal (car r) "tag")
                                                      (equal (gethash "change" (cadr r)) "id:\"<m3@example.org>\"")
                                                      (equal (gethash "add" (cadr r)) ["flagged"])))
                                     fake-requests)
                            (cl-some (lambda (r) (and (equal (car r) "tag")
                                                      (equal (gethash "change" (cadr r)) (romacs-mail-names-terms (mapcar #'romacs-mail-name romacs-mail-tree--rows)))
                                                      (equal (gethash "add" (cadr r)) ["seen-all"])))
                                     fake-requests)))))
            ;; A killed viewer comes back on the next RET; a leaf has nothing to fold.
            (kill-buffer viewer)
            (romacs-mail-tree--goto "m5@example.org")
            (romacs-mail-point-seen)
            (should-error (romacs-mail-tree-toggle-subtree) :type 'user-error)
            (romacs-mail-tree-show-message)
            (setq viewer (with-current-buffer tree romacs-mail-tree--viewer))
            (should (buffer-live-p viewer))
            (should (eq (current-buffer) viewer))
            (should (romacs-mail-tests--wait
                     (lambda () (string-match-p "Body of 5\\." (buffer-string)))))
            ;; `x' on the last matching message archives it and quits back to the tree.
            (romacs-mail-show-archive-then-next-or-exit)
            (should (eq (current-buffer) tree))
            ;; `T' shows the thread flat in the same window.
            (romacs-mail-tree-toggle-view)
            (should (derived-mode-p 'romacs-mail-show-mode))
            (should (one-window-p))))))))

(ert-deftest romacs-mail-tree-search-reads-query-before-leaving ()
  "`s' in a tree reads and `j' picks first: \\[keyboard-quit] keeps the tree."
  (let ((rows (romacs-mail-tests--tree-rows)))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("tree" (romacs-agent-rpc-result id (romacs-agent-rpc-object "thread" 7 "rows" rows)))
            (_ (romacs-mail-tests--default-handler method params id))))
      (save-window-excursion
        (delete-other-windows)
        (let ((tree (romacs-mail-show "m1@example.org"))
              (searched nil))
          (should (one-window-p))
          (cl-letf (((symbol-function 'romacs-mail-read-query) (lambda (&rest _) (signal 'quit nil))))
            (should (condition-case nil (progn (call-interactively #'romacs-mail-search) nil) (quit t))))
          (should (eq (window-buffer (selected-window)) tree))
          (let ((menu nil))
            (cl-letf (((symbol-function 'keymap-popup) (lambda (map) (setq menu map))))
              (call-interactively #'romacs-mail-jump))
            (should (eq (window-buffer (selected-window)) tree))
            (cl-letf (((symbol-function 'romacs-mail-search) (lambda (q) (push q searched))))
              (call-interactively (keymap-lookup menu "i"))))
          (should (equal searched '("tag:inbox"))))))))

(ert-deftest romacs-mail-tree-acts-on-what-shows-and-what-is-selected ()
  "`*' tags only a filter's matches, a filter is worked out again when tags
change, and a message buffer acts on its stepped message before its body comes."
  (let ((rows (romacs-mail-tests--tree-rows)))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("tree" (romacs-agent-rpc-result id (romacs-agent-rpc-object "thread" 7 "rows" rows)))
            ("filter" (romacs-mail-tests--answer-filter rows params id))
            ("show"
             (let ((mid (romacs-mail-tests--number (gethash "message" params))))
               (romacs-agent-rpc-result
                id (romacs-agent-rpc-object
                    "messages"
                    (vector (romacs-agent-rpc-object
                             "id" mid "mail" (format "m%d@example.org" mid) "message_id" (format "m%d@example.org" mid) "date" 1764900000
                             "from" "Ann <ann@example.org>" "to" "me@example.org" "cc" ""
                             "subject" "Topic" "tags" ["inbox"] "path" ""
                             "body" (format "Body of %d." mid)
                             "body_file" :null "encrypted" :false "signed" :false "attachments" []))))))
            (_ (romacs-mail-tests--default-handler method params id))))
      (save-window-excursion
        (delete-other-windows)
        (let ((tree (romacs-mail-show "m1@example.org")))
          (should (romacs-mail-tests--wait (lambda () (equal (romacs-mail-tree--id-at-point) "m4@example.org"))))
          ;; C1: unfiltered, its messages; filtered, its matches only, not context rows.
          (should (equal (romacs-mail--all-shown (romacs-mail-tree--target)) (romacs-mail-names-terms (mapcar #'romacs-mail-name rows))))
          (romacs-mail-tree--set-filter "deeper")
          (should (romacs-mail-tests--wait #'romacs-mail-tree--filter-ready-p))
          (should (equal (romacs-mail--all-shown (romacs-mail-tree--target))
                         "id:\"<m4@example.org>\""))
          ;; C6: a refetch where the match lost its tag reclassifies it.
          (romacs-mail-tree--set-filter "tag:project")
          (should (equal (mapcar (lambda (r) (gethash "id" r)) romacs-mail-tree--visible) '("m1@example.org" "m3@example.org")))
          (setq rows (vconcat (mapcar (lambda (r)
                                        (let ((r (copy-hash-table r)))
                                          (when (equal (gethash "mail" r) "m3@example.org") (puthash "tags" ["inbox"] r))
                                          r))
                                      rows)))
          (fake-send-event "changed" (romacs-agent-rpc-object "threads" [7]))
          (should (romacs-mail-tests--wait (lambda () (= (length romacs-mail-tree--visible) 0))))
          (romacs-mail-tree--set-filter nil)
          (romacs-mail-tree--goto "m4@example.org")
          (romacs-mail-tree-show-message)
          (let ((viewer (current-buffer)))
            (should (romacs-mail-tests--wait
                     (lambda () (with-current-buffer viewer (string-match-p "Body of 4\\." (buffer-string))))))
            ;; C3: a step in the viewer retargets at once, before the body comes.
            (should (equal (plist-get (romacs-mail--target) :query) "id:\"<m4@example.org>\""))
            (romacs-mail-show-next)
            (should (string-match-p "Loading message\\.\\.\\." (buffer-string)))
            (should (equal (plist-get (romacs-mail--target) :query) "id:\"<m3@example.org>\""))
            (romacs-mail-show-next)
            (should (romacs-mail-tests--wait
                     (lambda () (with-current-buffer viewer (string-match-p "Body of 5\\." (buffer-string))))))
            (should (equal romacs-mail-show--message-id "m5@example.org"))
            ;; Return to the tree: point stays on 5 across resize and late snippets.
            (romacs-mail-show-quit)
            (should (eq (current-buffer) tree))
            (should (equal (romacs-mail-tree--id-at-point) "m5@example.org"))
            (let* ((win (get-buffer-window tree))
                   (was (with-current-buffer tree
                          (cl-letf (((symbol-function 'romacs-list-columns) (lambda (&rest _) 120)))
                            (romacs-mail-tree--fit)
                            (should (= (car romacs-mail-tree--fitted) 120))
                            romacs-mail-tree--format))))
              (should (romacs-mail-tree--narrow-p (window-body-width win)))
              (with-current-buffer tree (romacs-mail-tree--fit))
              (with-current-buffer tree
                (should-not (eq romacs-mail-tree--format was))
                (should (romacs-mail-tree--narrow-p (car romacs-mail-tree--fitted)))
                (should (eq romacs-list-rows-columns romacs-mail-tree--columns))
                (should (equal (save-excursion (goto-char (window-point win))
                                               (romacs-mail-tree--id-at-point))
                               "m5@example.org"))))
            ;; A refetch keeps late snippets and changes which tags are common.
            (fake-send-event "snippets" (romacs-agent-rpc-object
                                         "thread" 7 "snippets" (romacs-agent-rpc-object "m1@example.org" "Late snippet.")))
            (should (romacs-mail-tests--wait (lambda () (romacs-list-rows--freshen t) (string-search "Late snippet." (buffer-string)))))
            (should (equal (romacs-mail-tree--id-at-point) "m5@example.org"))
            (puthash "snippet" "" (aref rows 0))
            (seq-doseq (row rows) (puthash "tags" ["project"] row))
            (dolist (shared '(t nil))
              (unless shared (puthash "tags" [] (aref rows 0)))
              (let ((before romacs-mail-tree--rows))
                (fake-send-event "changed" (romacs-agent-rpc-object "threads" [7]))
                (should (romacs-mail-tests--wait (lambda () (not (eq before romacs-mail-tree--rows))))))
              (romacs-list-rows--freshen t)
              (should (eq shared (not (string-search "project" (buffer-string)))))
              (should (string-search "Late snippet." (buffer-string)))
              (should (equal (romacs-mail-tree--id-at-point) "m5@example.org")))))))))

(defun romacs-mail-tests--list-header ()
  "The header line over this list once its field is scrolled off, which says what
the list is of until then."
  (set-window-start nil (romacs-list-rows--from) t)
  (substring-no-properties (romacs-mail-search--header-line)))

(defun romacs-mail-tests--shown-p (filter)
  "Whether the selected window shows a list with that FILTER."
  (equal filter (with-current-buffer (window-buffer) (romacs-mail-search--filter))))

(ert-deftest romacs-mail-search-in-place-filter-and-clear ()
  "`/' and `l' filter a search buffer in place over its base query, show
the active filter in the header line, clear cleanly on empty or `L', and
restore on \\[keyboard-quit]."
  (should (equal (romacs-mail-find-combine-query "tag:emacs-devel" nil) "tag:emacs-devel"))
  (should (equal (romacs-mail-find-combine-query "tag:emacs-devel" "") "tag:emacs-devel"))
  (should (equal (romacs-mail-find-combine-query "tag:emacs-devel" "   ") "tag:emacs-devel"))
  (should (equal (romacs-mail-find-combine-query "tag:emacs-devel" "vibe")
                 "tag:emacs-devel vibe"))
  (should (equal (romacs-mail-find-combine-query "*" "vibe") "vibe"))
  (should (equal (romacs-mail-find-combine-query "*" "") "*"))
  ;; In brackets, but for plain terms.  What would end these is after one that closes nothing.
  (pcase-dolist (`(,part . ,after)
                 '(("a or b" . ")") ("a OR b" . ")") ("a or" . ")") ("a not" . ")") ("or a" . ")") ("not a" . ")") ("(a" . torn) ("a)" . torn) (")a(" . torn)
                   ("a) or (b" . torn) ("a) or ((b" . torn) ("\"a)\" or b" . ")") ("(a or b) c" . ")") ("from:(ann or bob)" . ")") ("\"a or b\"" . ")") ("from:\"a\"*or b" . ")")
                   ("a b") ("-a") ("oregon order") ("bud* -tag:a/b") ("from:ann@example.org date:2w..") ("φάρος")))
    (let ((whole (pcase after ('nil part) ('torn (concat ") " part)) (_ (concat "(" part after)))))
      (should (equal (romacs-mail-find-combine-query part "vibe") (concat whole " vibe")))
      (should (equal (romacs-mail-find-combine-query "vibe" part) (concat "vibe " whole)))))
  (let ((romacs-mail-tests--capabilities ["client" "seen" "search" "count" "tag" "status" "configure"]))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("search" (romacs-agent-rpc-result
                       id (apply #'romacs-agent-rpc-object
                                 "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" :null "args" [] "terms" []
                                 (and (gethash "limit" params) (list "total" 3)))))
            (_ (romacs-mail-tests--default-handler method params id))))
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (save-window-excursion
        (delete-other-windows)
        (romacs-mail-search "tag:emacs-devel")
        (let ((buf (get-buffer "*romacs-mail-search: tag:emacs-devel*")))
          (should (eq (current-buffer) buf))
          (should (romacs-mail-tests--wait (lambda () (equal (romacs-mail-search--query) "tag:emacs-devel"))))
          (should-not (romacs-mail-search-filtered-p))
          (should-not (string-match-p "clear filter" (romacs-mail-tests--list-header)))
          ;; Filter in place: stays in the same buffer, updates query, header line and `*' target.
          (romacs-mail-search-filter "vibe")
          (should (eq (current-buffer) buf))
          (should (romacs-mail-tests--wait
                   (lambda () (equal (romacs-mail-search--query) "tag:emacs-devel vibe"))))
          (should (romacs-mail-search-filtered-p))
          (should (equal (romacs-mail--all-shown (romacs-mail-search--target)) '("tag:emacs-devel vibe" . "1.0000000000000001")))
          (let ((hdr (romacs-mail-tests--list-header)))
            (should (string-search " tag:emacs-devel / vibe · L " hdr))
            (should (string-match-p "L clear filter" hdr)))
          ;; Re-filtering replaces the filter over the base query (never stacks parentheses).
          (romacs-mail-search-filter "local")
          (should (eq (current-buffer) buf))
          (should (romacs-mail-tests--wait
                   (lambda () (equal (romacs-mail-search--query) "tag:emacs-devel local"))))
          ;; Filter by tag in place; empty tag clears cleanly without broken `tag:' or `and ()'.
          (romacs-mail-search-filter-by-tag "patch")
          (should (romacs-mail-tests--wait
                   (lambda () (equal (romacs-mail-search--query) "tag:emacs-devel tag:patch"))))
          (romacs-mail-search-filter-by-tag "")
          (should (romacs-mail-tests--wait (lambda () (equal (romacs-mail-search--query) "tag:emacs-devel"))))
          (should-not (romacs-mail-search-filtered-p))
          ;; A filter typed and given up leaves the filter and selected thread there were (S23), and asks nothing.
          (romacs-mail-search-filter "vibe")
          (should (romacs-mail-tests--wait
                   (lambda () (equal (romacs-mail-search--query) "tag:emacs-devel vibe"))))
          (romacs-list-next 1)
          (romacs-mail-point-seen)
          (should (equal (plist-get (romacs-mail-search--current-meta) :thread) "m2@example.org"))
          (cl-letf (((symbol-function 'romacs-mail-read-query)
                     (lambda (_prompt initial on-change allow-empty &rest _)
                       (should (equal initial "vibe"))
                       (should allow-empty)
                       (funcall on-change "temp")
                       (should (romacs-mail-tests--wait (lambda () (romacs-mail-tests--shown-p "temp"))))
                       (should (equal (with-current-buffer (window-buffer) (romacs-mail-search--query)) "tag:emacs-devel temp"))
                       (setq fake-requests nil)
                       (signal 'quit nil))))
            (should (condition-case nil (progn (call-interactively #'romacs-mail-search-filter) nil) (quit t))))
          (should (eq (window-buffer) buf))
          (should (romacs-mail-search-state-settled-p romacs-mail-search--state))
          (accept-process-output nil 0.05)
          (should-not (assoc "search" fake-requests))
          (should (equal (romacs-mail-search--query) "tag:emacs-devel vibe"))
          (should (equal (plist-get (romacs-mail-search--current-meta) :thread) "m2@example.org"))
          ;; S22: `*` refuses bulk tagging while a legacy row-view filter is active.
          (setq romacs-list-rows--view (list :filter "stray" :cells '(1)))
          (should-error (romacs-mail-tag-all '(("flagged") . nil)) :type 'user-error)
          ;; `L' clears both the search filter and any stray row-view filter in one step.
          (romacs-mail-search-clear-filter)
          (should (romacs-mail-tests--wait (lambda () (equal (romacs-mail-search--query) "tag:emacs-devel"))))
          (should-not (romacs-mail-search-filtered-p))
          (should-not romacs-list-rows--view)
          (should-not (string-match-p "clear filter" (romacs-mail-tests--list-header))))))))

(ert-deftest romacs-mail-filter-races-errors-and-narrow-headers ()
  "Filter edge cases: `L' supersedes a pending filter, `g' refreshes a pending clear, narrow headers
keep filters and `L clear filter', `romacs-list-rows-filter' delegates to mail
filters, and a delayed tree refresh does not resurrect cleared match dimming."
  (let* ((rows (romacs-mail-tests--tree-rows))
         (hold nil) (held-replies nil)
         (romacs-mail-tests--capabilities ["client" "seen" "search" "count" "tag" "status" "configure" "tree"])
         (set-slot nil))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("search"
             (let ((q (gethash "query" params)))
               (if (string-match-p "bad\"" q)
                   (romacs-agent-rpc-error id -32602 "invalid-params" "unclosed quote")
                 (funcall set-slot (cond ((string-match-p "temp" q) 2)
                                         ((string-match-p "tag:patch" q) 3)
                                         (t 1)))
                 (let ((reply (romacs-agent-rpc-result
                               id (romacs-agent-rpc-object
                                   "from" "slot_threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" "search = ?"
                                   "args" [4] "search" 4 "terms" []))))
                   (if hold (progn (push reply held-replies) nil) reply)))))
            ("tree"
             (let ((reply (romacs-agent-rpc-result
                           id (if (gethash "query" params)
                                  (romacs-agent-rpc-object "thread" 7 "rows" rows "matches" [2 5] "terms" ["reply"])
                                (romacs-agent-rpc-object "thread" 7 "rows" rows)))))
               (if hold (progn (push reply held-replies) nil) reply)))
            (_ (romacs-mail-tests--default-handler method params id))))
      (let ((wdb (sqlite-open fake-db)))
        (sqlite-execute
         wdb "create table slot_threads (search integer not null, id integer not null, newest integer not null, subject text not null, authors text not null, total integer not null, unread integer not null, tags text not null, attach integer not null)")
        (sqlite-close wdb))
      (setq set-slot
            (lambda (row-id)
              (let ((wdb (sqlite-open fake-db)))
                (unwind-protect
                    (progn
                      (sqlite-execute wdb "delete from slot_threads where search = 4")
                      (sqlite-execute wdb "insert into slot_threads select 4, id, newest, subject, authors, total, unread, tags, attach from threads where id = ?" (list row-id)))
                  (sqlite-close wdb)))))
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (save-window-excursion
        (delete-other-windows)
        (romacs-mail-search "tag:emacs-devel-very-long-mailing-list-name")
        (should (romacs-mail-tests--wait (lambda () (eql (cdr romacs-mail-search--slot) 4))))
        ;; S8: `L' while the first `t' filter is pending supersedes it instead of saying "No filter active".
        (setq hold t held-replies nil)
        (romacs-mail-search-filter-by-tag "patch")
        (should (romacs-mail-tests--wait (lambda () held-replies)))
        (should (romacs-mail-search-filtered-p))
        (setq hold nil)
        (romacs-mail-search-clear-filter)
        (dolist (r (nreverse held-replies)) (romacs-agent-rpc-send fake-peer r))
        (should (romacs-mail-tests--wait
                 (lambda () (and (null (romacs-mail-search-state-asked romacs-mail-search--state))
                                 (null (romacs-mail-search--filter))
                                 (equal (romacs-mail-search--query) "tag:emacs-devel-very-long-mailing-list-name")))))
        (romacs-list-rows-redraw)
        (should (equal (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)) '(1)))
        ;; S6 (search): `M-x romacs-list-rows-filter' delegates to `romacs-mail-search-filter'.
        (cl-letf (((symbol-function 'romacs-mail-read-query) (lambda (&rest _) "vibe-very-long-filter-term-here")))
          (call-interactively #'romacs-list-rows-filter))
        (should (romacs-mail-tests--wait
                 (lambda () (equal (romacs-mail-search--filter) "vibe-very-long-filter-term-here"))))
        (should-not romacs-list-rows--view)
        ;; S2 (search): narrow window still shows both filter badge and `L clear filter'.
        (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 64)))
          (let ((hdr (romacs-mail-tests--list-header)))
            (should (<= (string-width hdr) 64))
            (should (string-match-p "/ vibe" hdr))
            (should (string-match-p "L clear filter" hdr))))
        ;; S5: `g' while `L' clear is in flight refreshes the pending clear, not the old filter.
        (setq hold t held-replies nil fake-requests nil)
        (romacs-mail-search-clear-filter)
        (should (equal (car (romacs-mail-search-state-asked romacs-mail-search--state)) "tag:emacs-devel-very-long-mailing-list-name"))
        (setq hold nil)
        (romacs-mail-search-refresh)
        (should (romacs-mail-tests--wait
                 (lambda () (and (null (romacs-mail-search-state-asked romacs-mail-search--state))
                                 (null (romacs-mail-search--filter))
                                 (equal (romacs-mail-search--query) "tag:emacs-devel-very-long-mailing-list-name")))))
        (should (equal (gethash "query" (cadr (car fake-requests)))
                       "tag:emacs-devel-very-long-mailing-list-name"))
        ;; S2 (tree with long subject + `/` + `O`) + S3 + S6 (tree).
        (puthash "subject" "A very long mailing list thread subject line that must truncate cleanly" (aref rows 0))
        (romacs-mail-show "m1@example.org" "reply or last")
        (should (romacs-mail-tests--wait (lambda () romacs-mail-tree--query-matches)))
        (cl-letf (((symbol-function 'romacs-mail-tree--read-filter)
                   (lambda () "very-long-filter-expression-for-narrow-tree")))
          (call-interactively #'romacs-list-rows-filter))
        (should (equal (romacs-mail-tree--filter) "very-long-filter-expression-for-narrow-tree"))
        (should-not romacs-list-rows--view)
        (romacs-mail-tree--narrow (romacs-mail-tree--filter) "Maximilian Alexander Featherstonehaugh <max@example.org>")
        (cl-letf (((symbol-function 'window-max-chars-per-line) (lambda (&rest _) 64)))
          (let ((hdr (substring-no-properties (romacs-mail-tree--header-line))))
            (should (<= (string-width hdr) 64))
            (should (string-match-p "/ " hdr))
            (should (string-match-p "L clear filter" hdr))))
        (romacs-mail-tree--narrow nil nil)
        (setq romacs-list-rows--view (list :filter "stray" :cells '(1)))
        (should (romacs-mail-tree--clearable-p))
        (should (string-match-p "/ stray" (substring-no-properties (romacs-mail-tree--header-line))))
        (setq hold t held-replies nil)
        (romacs-mail-tree-refresh)
        (should (romacs-mail-tests--wait (lambda () held-replies)))
        (romacs-mail-tree-clear-filter)
        (should-not (romacs-mail-tree--searching-p))
        (should-not (romacs-mail-tree--clearable-p))
        (should-not romacs-list-rows--view)
        ;; S19: clearing a legacy row-view filter leaves no hit/match glyph on rebuilt rows.
        (should-not (string-match-p (regexp-quote (romacs-mail-glyph 'hit))
                                    (substring-no-properties (aref (funcall romacs-mail-tree--format 0) 1))))
        (setq hold nil)
        (dolist (r (nreverse held-replies)) (romacs-agent-rpc-send fake-peer r))
        (romacs-mail-tests--wait (lambda () nil) 0.15)
        (should-not (romacs-mail-tree--searching-p))
        (should-not romacs-mail-tree--query-matches)
        (should (= (hash-table-count romacs-mail-tree--context) 0))))))

(ert-deftest romacs-mail-filter-pending-and-narrow-edge-cases ()
  "Regression checks for S9-S19: narrow splits, `%` escaping, pending filters
and queries before first/reopen replies, `C-g' with pending `t', failed reopen
refresh, and legacy row-view clearing."
  (let* ((rows (romacs-mail-tests--tree-rows))
         (hold nil) (held-replies nil) (fail-base nil)
         (fmt-hdr (lambda ()
                    (let ((noninteractive nil))
                      (when (derived-mode-p 'romacs-mail-search-mode) (romacs-mail-tests--list-header))
                      (substring-no-properties
                       (format-mode-line header-line-format nil (get-buffer-window (current-buffer)) (current-buffer))))))
         (romacs-mail-tests--capabilities ["client" "seen" "search" "count" "tag" "status" "configure" "tree" "filter"]))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("search"
             (let ((q (gethash "query" params)))
               (cond
                ((or (string-match-p "bad\"" q) (and fail-base (equal q fail-base)))
                 (romacs-agent-rpc-error id -32602 "invalid-params" "query failed"))
                (t
                 (let ((reply (romacs-agent-rpc-result
                               id (romacs-agent-rpc-object
                                   "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of
                                   "where" (cond ((string-match-p "temp" q) "id = 2")
                                                 ((string-match-p "tag:patch" q) "id = 3")
                                                 (t "id = 1"))
                                   "args" [] "search" 4 "terms" []))))
                   (if hold (progn (push reply held-replies) nil) reply))))))
            ("tree"
             (let ((reply (romacs-agent-rpc-result
                           id (if (gethash "query" params)
                                  (romacs-agent-rpc-object "thread" 7 "rows" rows "matches" [2 5] "terms" ["reply"])
                                (romacs-agent-rpc-object "thread" 7 "rows" rows)))))
               (if hold (progn (push reply held-replies) nil) reply)))
            ("filter"
             (let ((reply (romacs-agent-rpc-result
                           id (romacs-agent-rpc-object
                               "thread" 7
                               "matches" (vector (romacs-agent-rpc-object "id" 4 "mail" "m4@example.org" "message_id" "m4@example.org" "snippet" "build ok" "spans" [[0 5]]))))))
               (if hold (progn (push reply held-replies) nil) reply)))
            (_ (romacs-mail-tests--default-handler method params id))))
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (save-window-excursion
        (delete-other-windows)
        ;; S11: invalid `/` submitted before a new search's base reply retries base once;
        ;; if base also failed with no source, `g' falls back to `--base-query'.
        (setq hold t held-replies nil)
        (romacs-mail-search "tag:fresh")
        (should (romacs-mail-tests--wait (lambda () held-replies)))
        (setq hold nil)
        (romacs-mail-search-filter "bad\"")
        (dolist (r (nreverse held-replies)) (romacs-agent-rpc-send fake-peer r))
        (should (romacs-mail-tests--wait
                 (lambda () (and (null (romacs-mail-search-state-asked romacs-mail-search--state))
                                 romacs-mail-search--source
                                 (equal (romacs-mail-search--query) "tag:fresh")))))
        (should (equal (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)) '(1)))
        (setq fail-base "tag:fresh-fail")
        (romacs-mail-search "tag:fresh-fail")
        (should (romacs-mail-tests--wait (lambda () (null (romacs-mail-search-state-asked romacs-mail-search--state)))))
        (should-not romacs-mail-search--source)
        (setq fail-base nil)
        (romacs-mail-search-refresh)
        (should (romacs-mail-tests--wait (lambda () romacs-mail-search--source)))
        ;; S14 + S16 + S12 (no preview): pending first `t' keeps badge and `L clear filter'
        ;; even in a 29-col split while busy; opening `/` and quitting with `C-g' leaves `t' intact.
        (setq hold t held-replies nil fake-requests nil)
        (let ((romacs-mail-search--source nil))
          (romacs-mail-search-filter-by-tag "patch")
          (should (romacs-mail-tests--wait (lambda () held-replies)))
          (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 29)))
            (let ((hdr (funcall fmt-hdr)))
              (should (<= (string-width hdr) 29))
              (should (string-match-p "/" hdr))
              (should (string-match-p "L clear filter" hdr)))))
        (let ((hdr (funcall fmt-hdr)))
          (should (string-match-p "/ tag:patch" hdr))
          (should (string-match-p "L clear filter" hdr)))
        (cl-letf (((symbol-function 'romacs-mail-read-query)
                   (lambda (_p initial &rest _)
                     (should (equal initial "tag:patch"))
                     (signal 'quit nil))))
          (should (condition-case nil (progn (call-interactively #'romacs-mail-search-filter) nil) (quit t))))
        (should (= 1 (cl-count "search" fake-requests :key #'car :test #'equal)))
        (setq hold nil)
        (dolist (r (nreverse held-replies)) (romacs-agent-rpc-send fake-peer r))
        (should (romacs-mail-tests--wait
                 (lambda () (and (null (romacs-mail-search-state-asked romacs-mail-search--state))
                                 (equal (romacs-mail-search--filter) "tag:patch")))))
        (should (equal (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)) '(3)))
        ;; S12 (with preview): pending `t' -> `/` preview `"temp"` -> `C-g' leaves `"tag:patch"` pending.
        (romacs-mail-search-clear-filter)
        (should (romacs-mail-tests--wait (lambda () (null (romacs-mail-search--filter)))))
        (setq hold t held-replies nil)
        (romacs-mail-search-filter-by-tag "patch")
        (should (romacs-mail-tests--wait (lambda () held-replies)))
        (setq hold nil)
        (cl-letf (((symbol-function 'romacs-mail-read-query)
                   (lambda (_p _i on-change &rest _)
                     (funcall on-change "temp")
                     (should (romacs-mail-tests--wait (lambda () (romacs-mail-tests--shown-p "temp"))))
                     (signal 'quit nil))))
          (should (condition-case nil (progn (call-interactively #'romacs-mail-search-filter) nil) (quit t))))
        (should (equal (car (romacs-mail-search-state-asked romacs-mail-search--state)) "tag:fresh-fail tag:patch"))
        (dolist (r (nreverse held-replies)) (romacs-agent-rpc-send fake-peer r))
        (should (romacs-mail-tests--wait
                 (lambda () (and (null (romacs-mail-search-state-asked romacs-mail-search--state))
                                 (equal (romacs-mail-search--filter) "tag:patch")))))
        ;; S13: reopening named search while filtered; when base refresh fails, filter stays intact.
        (setq fail-base "tag:fresh-fail")
        (romacs-mail-search "tag:fresh-fail")
        (should (romacs-mail-tests--wait (lambda () (null (romacs-mail-search-state-asked romacs-mail-search--state)))))
        (setq fail-base nil)
        (should (equal (romacs-mail-search--filter) "tag:patch"))
        (should (romacs-mail-search-filtered-p))
        (let ((hdr (romacs-mail-tests--list-header)))
          (should (string-match-p "/ tag:patch" hdr))
          (should (string-match-p "L clear filter" hdr)))
        ;; S15: literal `%80b' in filter text is escaped so `format-mode-line' keeps width <= 80.
        (romacs-mail-search-filter "subject:\"Build uses %80b\"")
        (should (romacs-mail-tests--wait
                 (lambda () (equal (romacs-mail-search--filter) "subject:\"Build uses %80b\""))))
        (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 80)))
          (let ((hdr (funcall fmt-hdr)))
            (should (<= (string-width hdr) 80))
            (should (string-match-p "%80b" hdr))
            (should (string-match-p "L clear filter" hdr))))
        ;; S10 + S17: open tree from search; hold first reply, submit `/ build' (no crash on nil
        ;; context), verify badge renders, then `L' clears before first reply arrives.
        (puthash "subject" "Topic %80b very long mailing list thread subject" (aref rows 0))
        (setq hold t held-replies nil)
        (romacs-mail-show "m1@example.org" "reply or last")
        (should (romacs-mail-tests--wait (lambda () held-replies)))
        (romacs-mail-tree-filter "build")
        (let ((hdr (funcall fmt-hdr)))
          (should (string-match-p "/ build" hdr))
          (should (string-match-p "L clear filter" hdr)))
        (romacs-mail-tree-clear-filter)
        (setq hold nil)
        (dolist (r (nreverse held-replies)) (romacs-agent-rpc-send fake-peer r))
        (should (romacs-mail-tests--wait (lambda () (= (length romacs-mail-tree--visible) 5))))
        (should-not (romacs-mail-tree--searching-p))
        (should-not (romacs-mail-tree--clearable-p))
        (should-not romacs-mail-tree--query-matches)
        (should (= (hash-table-count romacs-mail-tree--context) 0))
        ;; S18: reopening an already-loaded tree from a search shows `L clear filter' while pending.
        (setq hold t held-replies nil)
        (romacs-mail-show "m1@example.org" "reply or last")
        (should (romacs-mail-tests--wait (lambda () held-replies)))
        (should (romacs-mail-tree--clearable-p))
        (should (string-match-p "L clear filter" (funcall fmt-hdr)))
        (romacs-mail-tree-clear-filter)
        (setq hold nil)
        (dolist (r (nreverse held-replies)) (romacs-agent-rpc-send fake-peer r))
        (romacs-mail-tests--wait (lambda () nil) 0.15)
        (should-not romacs-mail-tree--query-matches)
        ;; S24: reopening `/` while a daemon tree filter reply is pending shows `...' instead of stale count.
        (setq hold t held-replies nil)
        (romacs-mail-tree-filter "build")
        (should (romacs-mail-tests--wait (lambda () held-replies)))
        (with-temp-buffer
          (let ((mb (current-buffer)))
            (with-current-buffer (romacs-mail-tree--find-buffer "m1@example.org")
              (let ((romacs-mail-tree--reader mb))
                (romacs-mail-tree--tell-reader)))
            (should (equal (substring-no-properties (overlay-get romacs-mail-find--status 'before-string))
                           "...  "))))
        (setq hold nil)
        (dolist (r (nreverse held-replies)) (romacs-agent-rpc-send fake-peer r))
        (romacs-mail-tests--wait #'romacs-mail-tree--found)
        ;; S15 (tree) + S9: `%80b' in subject stays literal; 39-col `/` + `O` and 34-col `O` fit.
        (cl-letf (((symbol-function 'window-max-chars-per-line) (lambda (&rest _) 80)))
          (let ((hdr (funcall fmt-hdr)))
            (should (<= (string-width hdr) 80))
            (should (string-match-p "%80b" hdr))))
        (romacs-mail-tree--narrow "very-long-filter-expression" "Maximilian Alexander Featherstonehaugh <max@example.org>")
        (cl-letf (((symbol-function 'window-max-chars-per-line) (lambda (&rest _) 39)))
          (let ((hdr (funcall fmt-hdr)))
            (should (<= (string-width hdr) 39))
            (should (string-match-p "/" hdr))
            (should (string-match-p "only \\|@" hdr))
            (should (string-match-p "L clear filter" hdr))))
        (romacs-mail-tree--narrow nil (romacs-mail-tree--only))
        (cl-letf (((symbol-function 'window-max-chars-per-line) (lambda (&rest _) 34)))
          (let ((hdr (funcall fmt-hdr)))
            (should (<= (string-width hdr) 34))
            (should (string-match-p "only \\|@" hdr))
            (should (string-match-p "L clear filter" hdr))))))))

;;; Finding mail

;; Cut otherwise than the daemon cuts it, a query loses its next term to a
;; completion, or has people put inside a subject.
(ert-deftest romacs-mail-find-cuts-a-query-as-the-daemon-does ()
  "A completion replaces the whole term at point and no more, and is asked
what that says without its quotes."
  (romacs-mail-test-buffers--excursion
    (pcase-dolist (`(,query ,term ,asks)
                   '(("from:an|n\nto:bob" "from:ann" "an")
                     ("from:an|n\r\nto:bob" "from:ann" "an")
                     ("(x\n-From:an|n) or to:bob" "-From:ann" "an")
                     ("from:\"Ann Ex|ample\" tag:inbox" "from:\"Ann Example\"" "Ann Ex")
                     ("to:|\"Ann Example\" tag:inbox" "to:\"Ann Example\"" "")
                     ("to:\"Ann \\\"An|n\\\" (x)\" to:bob" "to:\"Ann \\\"Ann\\\" (x)\"" "Ann \"An")
                     ("subject:\"Ann's \\\"(from:an|n)\\\" update\" x" "subject:\"Ann's \\\"(from:ann)\\\" update\"" nil)
                     ;; No field of the daemon's: a word, then a phrase.
                     ("note:\"a from:an|n\" x" "\"a from:ann\"" nil)
                     ;; Before a term, nothing of it is replaced.
                     ("tag:inbox |to:bob" "" nil)))
      (with-temp-buffer
        (let* ((at (string-search "|" query)) (before (substring query 0 at)) (after (substring query (1+ at)))
               (table (romacs-mail-find--table)) (asked nil)
               (cut (completion-boundaries before table nil after)))
          (cl-letf (((symbol-function 'romacs-mail-request)
                     (lambda (_ params &rest _) (setq asked (gethash "text" params)))))
            (all-completions before table))
          (should (equal (list query (concat (substring before (car cut)) (substring after 0 (cdr cut))) asked)
                         (list query term asks))))))
    ;; What is offered reads back as one term.
    (should (equal (romacs-mail-find--candidates "tag:\"team" nil '("team(dev)" "teams") nil) '("tag:\"team(dev)\"" "tag:teams")))
    (should (equal (romacs-mail-find--candidates "folder:\"proj" nil nil '("Client \"Projects\""))
                   '("folder:\"Client \\\"Projects\\\"\"")))
    (should (equal (romacs-mail-find-query-tags "tag:\"team(dev)\" subject:\"a tag:x\" -tag:y\ntag:z") '("team(dev)" "z")))))

;; Red when a tag with a parenthesis is asked for as two terms.
(ert-deftest romacs-mail-tag-of-any-name-is-one-term ()
  "Wherever a tag is chosen: in a list, by command and on Mail's home."
  (let ((term "tag:\"team(dev)\"") (romacs-mail--tag-counts '(("team(dev)" . 2) ("plain" . 1))) (searched nil))
    (romacs-mail-tests--with-daemon #'romacs-mail-tests--default-handler
      (save-window-excursion
        (romacs-mail-search "tag:inbox")
        (romacs-mail-search-filter-by-tag "team(dev)")
        (should (equal (romacs-mail-search-state-query romacs-mail-search--state) (format "tag:inbox (%s)" term)))
        (cl-letf (((symbol-function 'romacs-mail-search) (lambda (query) (setq searched query))))
          (romacs-mail-search-by-tag "team(dev)"))
        (should (equal searched term))
        (should (equal (mapcar #'romacs-page-item-action (romacs-page-section-items (romacs-mail-home--tags)))
                       (list term "tag:plain")))))))

(ert-deftest romacs-mail-find-asks-again-for-people-not-found ()
  "The daemon finds nobody until it has read its address book: that is not
remembered past the text it was the answer for, people found are.  A failure is told once."
  (romacs-mail-test-buffers--excursion
    (with-temp-buffer
      (let ((table (romacs-mail-find--table)) (asked nil) (fields nil) (book nil) (told nil))
        (cl-letf (((symbol-function 'romacs-layer-notify) (lambda (text &rest _) (push text told)))
                  ((symbol-function 'romacs-mail-request)
                   (lambda (_ params answer)
                     (push (gethash "text" params) asked) (push (gethash "field" params) fields)
                     (if (eq book 'failed) (funcall answer nil (romacs-agent-rpc-object "message" "gone"))
                       (funcall answer (romacs-agent-rpc-object "addresses" (vconcat book)) nil)))))
          (cl-flet ((typed (query)
                      (erase-buffer) (insert query)
                      (dotimes (_ 3) (all-completions query table)) ; Drawn more than once, it asks once.
                      (prog1 (nreverse asked) (setq asked nil))))
            (should (equal (typed "from:ali") '("ali")))
            (setq book (list (romacs-agent-rpc-object "name" "Ann" "address" "ali@example.org")))
            (should (equal (typed "from:alic") '("alic")))
            (should (equal (typed "from:ali") '("ali")))
            (should (equal (all-completions "from:ali" table) '("from:ali@example.org")))
            ;; Whom one had mail from is not whom one wrote to.
            (should (equal (typed "-To:ali") '("ali")))
            (should (equal (typed "to:ali") nil))
            (should (equal fields '("to" "from" "from" "from")))
            (setq book 'failed)
            (should (equal (typed "to:bob") '("bob")))
            (should (equal (typed "to:bob ") nil))
            (should (equal (list (typed "to:bob") told) '(("bob") ("gone"))))))))))

;; Red when a style of the user's is tried too while Mail's own has no answer
;; yet: it asks the daemon again, for less than was typed.
(ert-deftest romacs-mail-find-asks-by-its-own-style-alone ()
  (romacs-mail-test-buffers--excursion
    (let* ((asked nil) (tried nil) (try (lambda (string &rest _) (push string tried) nil))
           (completion-styles-alist (cons (list 'romacs-mail-tests try try "") completion-styles-alist))
           (completion-styles '(romacs-mail-tests)))
      (cl-letf (((symbol-function 'romacs-mail-request) (lambda (_ params &rest _) (push (gethash "text" params) asked))))
        (with-temp-buffer
          (use-local-map (make-sparse-keymap))
          (local-set-key [f5] (lambda () (interactive) (romacs-mail-find-read-query "Query: " "to:an")))
          (switch-to-buffer (current-buffer))
          (minibuffer-with-setup-hook
              (lambda ()
                (local-set-key [f6] (lambda () (interactive)
                                      (completion-all-completions (minibuffer-contents) minibuffer-completion-table nil
                                                                  (- (point) (minibuffer-prompt-end))
                                                                  (completion--field-metadata (minibuffer-prompt-end))))))
            (execute-kbd-macro (kbd "<f5> <f6> RET")))))
      (should (equal (list asked tried) '(("an") nil))))))

(ert-deftest romacs-mail-find-completes-the-last-term ()
  (romacs-mail-test-buffers--excursion
    (should (equal (romacs-mail-find--term-at "from:ann tag:in" 15) '(9 . 15)))
    (should (equal (romacs-mail-find--term-at "subject:\"a b" 12) '(0 . 12)))
    ;; A quoted value ends at its closing quote, blanks inside it kept.
    (let ((table (romacs-mail-find--table)))
      (should (equal (completion-boundaries "is:unread folder:" table nil "\"Client Projects\" tag:inbox")
                     '(10 . 17)))
      (should (equal (completion-boundaries "folder:\"Client" table nil " Projects\" tag:inbox")
                     '(0 . 10)))
      (should (equal (completion-boundaries "from:ann" table nil " tag:inbox") '(0 . 0)))
      ;; So does one in parentheses, whose own stay.
      (should (equal (completion-boundaries "(from:bob or from:ali" table nil "ce) to:dan") '(13 . 2)))
      (should (equal (completion-boundaries "(folder:\"A (b" table nil ") c\") to:dan") '(1 . 4))))
    (should (equal (romacs-mail-find--people-text "from:stef") "stef"))
    ;; Before a letter is typed these are those with the most mail.
    (should (equal (romacs-mail-find--people-text "from:") ""))
    (should-not (romacs-mail-find--people-text "tag:"))
    (let ((people (list (romacs-agent-rpc-object "name" "Ann Example" "address" "ann@example.org"))))
      (should (equal (romacs-mail-find--candidates "-to:ann" people nil nil) '("-to:ann@example.org"))))
    ;; An address that does not read as a whole one says that it is; typed, that is no part of its text.
    (pcase-dolist (`(,address ,term) '(("root@localhost" "from:<root@localhost>")
                                       ("\"a b\"@example.org" "from:\"<\\\"a b\\\"@example.org>\"")
                                       ("a.b@mail.example.org" "from:a.b@mail.example.org")))
      (should (equal (romacs-mail-find--candidates "from:" (list (romacs-agent-rpc-object "address" address)) nil nil) (list term)))
      (should (equal (romacs-mail-find--people-text term) address)))
    (should (equal (romacs-mail-find--candidates "tag:bug" nil '("inbox" "emacs-bugs" "unread") nil)
                   '("tag:emacs-bugs")))
    (should (equal (romacs-mail-find--candidates "folder:εργα" nil nil '("INBOX" "Έργα/Νέα")) '("folder:Έργα/Νέα")))
    (should (equal (romacs-mail-find--candidates "folder:a" nil nil '("A(b)")) '("folder:\"A(b)\"")))
    (should (equal (romacs-mail-find--candidates "date:1" nil nil nil) '("date:1y..")))
    (should (equal (romacs-mail-find--candidates "fr" nil nil nil) '("from:")))
    (should-not (romacs-mail-find--candidates "subject:x" nil nil nil))
    ;; The table's own style shows people found by name, not by the typed text.
    (with-temp-buffer
      (let ((table (romacs-mail-find--table)))
        (setq romacs-mail-find--people (make-hash-table :test #'equal))
        (puthash '("from" . "stef") (vector (romacs-agent-rpc-object "name" "Stefan Ex" "address" "sx@example.org"))
                 romacs-mail-find--people)
        (let ((completion-styles '(romacs-mail-find--style)))
          (should (equal (completion-all-completions "tag:inbox from:stef" table nil 19)
                         (nconc (list "from:sx@example.org") 10))))
        ;; Names lead, padded so the addresses line up; the typed text is marked.
        (all-completions "from:stef" table nil)
        (let ((rows (funcall (completion-metadata-get (completion-metadata "from:stef" table nil)
                                                      'affixation-function)
                             '("from:sx@example.org"))))
          (should (equal (mapcar (lambda (r) (mapcar #'substring-no-properties r)) rows)
                         '(("from:sx@example.org" "Stefan Ex  " ""))))
          ;; Not in one with a background: the row's bar takes that of its start.
          (should (memq 'romacs-complete-match (ensure-list (get-text-property 0 'face (nth 1 (car rows))))))
          (should (memq 'completions-annotations (ensure-list (get-text-property 0 'face (caar rows))))))))
    (let ((hit (romacs-agent-rpc-object "snippet" "use dash here" "spans" [[4 8]])))
      (let ((text (romacs-mail-find-hit-text hit 'romacs-mail-snippet)))
        (should (equal text "use dash here"))
        (should (memq 'romacs-mail-match (ensure-list (get-text-property 5 'face text))))
        (should-not (memq 'romacs-mail-match (ensure-list (get-text-property 1 'face text))))))))

(ert-deftest romacs-mail-compose-completes-recipients ()
  "A person found by name replaces the entry at point, and only that one."
  (let ((romacs-mail-tests--capabilities (vconcat romacs-mail-tests--capabilities ["addresses"]))
        (message-signature nil))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (if (equal method "addresses")
              (romacs-agent-rpc-result
               id (romacs-agent-rpc-object
                   "addresses" (vector (romacs-agent-rpc-object
                                        "name" "Kamen, Jo" "address" "jk@example.org" "count" 3))))
            (romacs-mail-tests--default-handler method params id)))
      (save-window-excursion
        (romacs-mail-compose "\"Doe, Ann\" <ann@example.org>, kam, bob@example.org" "Hi")
        (goto-char (point-min))
        (search-forward "kam")
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt table _pred _match initial &rest _)
                     (should (equal initial "kam"))
                     (let (found)
                       (should (romacs-mail-tests--wait
                                (lambda () (setq found (all-completions initial table)))))
                       (car found)))))
          (call-interactively #'complete-symbol))
        (should (equal (message-fetch-field "to")
                       "\"Doe, Ann\" <ann@example.org>, \"Kamen, Jo\" <jk@example.org>, bob@example.org"))
        ;; Elsewhere the draft's ordinary completion is asked.
        (message-goto-subject)
        (should-not (romacs-mail-address-at-point))
        (message-goto-body)
        (should-not (romacs-mail-address-at-point))))))

;; Its query was what the list shows, which is nothing until then.
(ert-deftest romacs-mail-search-can-be-saved-and-edited-before-its-answer ()
  (romacs-mail-tests--with-daemon
      (lambda (method params id)
        (unless (equal method "search") (romacs-mail-tests--default-handler method params id)))
    (save-window-excursion
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (romacs-mail-search "from:ann")
      (let ((romacs-mail-saved-searches nil) (asked nil))
        (cl-letf (((get 'romacs-mail-saved-searches 'saved-value) nil)
                  ((symbol-function 'read-string) (lambda (_prompt &optional initial &rest _) (or initial "")))
                  ((symbol-function 'romacs-mail-search-read)
                   (lambda (_prompt initial) (setq asked initial) (signal 'quit nil))))
          (call-interactively #'romacs-mail-search-save)
          (should (equal romacs-mail-saved-searches '((:name "from:ann" :query "from:ann"))))
          (should (condition-case nil (progn (call-interactively #'romacs-mail-search-edit) nil) (quit t)))
          (should (equal asked "from:ann")))))))

(ert-deftest romacs-mail-search-live-hits-and-keep ()
  "A query typed shows its newest threads; rows show why they matched; RET keeps all.
Why a row matched before its thread changed is not why it does now."
  (let ((romacs-mail-tests--capabilities ["client" "seen" "search" "count" "tag" "status" "configure" "hits" "tree" "filter"])
        (snippet "the alpha plan") (hold nil) (held nil))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (let ((reply (pcase method
                         ("search" (romacs-agent-rpc-result
                                    id (apply #'romacs-agent-rpc-object
                                              "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" :null "args" [] "search" 4 "terms" ["alpha"]
                                              (and (gethash "limit" params) (list "total" 900)))))
                         ("hits" (romacs-agent-rpc-result
                                  id (romacs-agent-rpc-object
                                      "hits" (vector (romacs-agent-rpc-object "thread" 1 "message" 11
                                                                              "snippet" snippet "spans" [[4 9]])))))
                         (_ (romacs-mail-tests--default-handler method params id)))))
            (if (not (and hold (member method '("hits" "search")))) reply
              (push (cons method reply) held)
              nil)))
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (save-window-excursion
        (delete-other-windows)
        (let ((before (window-buffer (selected-window))) (preview nil))
          ;; Typing shows the newest threads in this window; C-g puts it back.
          (cl-letf (((symbol-function 'romacs-mail-read-query)
                     (lambda (_prompt _initial on-change &rest _)
                       (funcall on-change "alpha")
                       ;; What was there stays until there is an answer.
                       (should (eq (window-buffer) before))
                       (should (romacs-mail-tests--wait (lambda () (not (eq (window-buffer) before)))))
                       (setq preview (window-buffer))
                       (signal 'quit nil))))
            (should (condition-case nil (progn (romacs-mail-search-read "Mail search: ") nil) (quit t))))
          (should (eq (window-buffer (selected-window)) before))
          (should-not (buffer-live-p preview))
          (should (equal (gethash "limit" (cadr (assoc "search" fake-requests))) romacs-mail-search-live-limit))
          ;; RET keeps the list, renamed, and asks for all of it.  Another
          ;; query: what the first list asked may still come in.
          (setq fake-requests nil)
          (cl-letf (((symbol-function 'romacs-mail-read-query)
                     (lambda (_prompt _initial on-change &rest _) (funcall on-change "alpha plan") "alpha plan")))
            (romacs-mail-search (romacs-mail-search-read "Mail search: ")))
          (let ((buf (get-buffer "*romacs-mail-search: alpha plan*"))
                (asked (lambda () (cl-remove-if-not (lambda (r) (and (equal (car r) "hits")
                                                                     (equal (gethash "query" (cadr r)) "alpha plan")))
                                                    fake-requests))))
            (should (eq (window-buffer (selected-window)) buf))
            (should (romacs-mail-tests--wait
                     (lambda () (cl-some (lambda (r) (and (equal (car r) "search")
                                                          (not (gethash "limit" (cadr r)))))
                                         fake-requests))))
            (with-current-buffer buf
              (should (romacs-mail-tests--wait (lambda () (and romacs-mail-search--shown (not (romacs-mail-search-state-partial romacs-mail-search--state))))))
              (should (equal romacs-mail-search--terms '("alpha")))
              ;; The row's hit line is kept for drawing (its layout: the row test).
              (should (romacs-mail-tests--wait
                       (lambda () (hash-table-p (gethash 1 romacs-mail-search--hits)))))
              (should (equal (gethash "snippet" (gethash 1 romacs-mail-search--hits)) "the alpha plan"))
              ;; Only rows shown are asked about, each once.
              (should (= 1 (length (funcall asked))))
              (should (equal (sort (append (gethash "threads" (cadr (car (funcall asked)))) nil) #'<)
                             '(1 2 3)))
              (cl-flet ((next (method) (should (romacs-mail-tests--wait (lambda () (assoc method held)))))
                        (answer (method)
                          (romacs-agent-rpc-send fake-peer (cdr (assoc method held)))
                          (setq held (assoc-delete-all method held))
                          (romacs-mail-tests--wait #'ignore 0.1)
                          (romacs-list-rows-redraw)))
                (setq hold t)
                (fake-send-event "changed" (romacs-agent-rpc-object "threads" [1]))
                (next "search")
                (answer "search")
                (next "hits")
                (setq snippet "an alpha note")
                (fake-send-event "changed" (romacs-agent-rpc-object "threads" [1]))
                (next "search")
                ;; Late: what is said of the thread as it was.
                (answer "hits")
                (answer "search")
                (next "hits")
                (answer "hits")
                (should (equal (gethash "snippet" (gethash 1 romacs-mail-search--hits)) "an alpha note"))))))))))

(defun romacs-mail-tests--list-answered-p ()
  "Whether the selected window shows a search list that has rows and asks nothing."
  (with-current-buffer (window-buffer)
    (and (derived-mode-p 'romacs-mail-search-mode) (romacs-mail-search-state-shown romacs-mail-search--state)
         (not (romacs-mail-search-state-asked romacs-mail-search--state)))))

;; Red when a key acts on a thread that the search shown does not find, or a
;; list that only looks for changes refuses the next one.
(ert-deftest romacs-mail-search-deletes-only-what-its-query-finds ()
  "By keys, whatever comes when.  The daemon has one place for a list's rows."
  (let ((hold nil) (held nil) (tagged nil) (id-of (lambda (query) (cond ((string-search "two" query) 2) ((string-search "one" query) 1))))
        (place (lambda (file one)
                 (let ((db (sqlite-open file)))
                   (unwind-protect
                       (progn (sqlite-execute db "create table if not exists place (thread integer)")
                              (sqlite-execute db "delete from place")
                              (sqlite-execute db (if one "insert into place values (?)" "insert into place select id from threads") (and one (list one))))
                     (sqlite-close db))))))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("tag" (push (gethash "change" params) tagged) (romacs-mail-tests--default-handler method params id))
            ("search"
             (progn
               (funcall place fake-db (funcall id-of (gethash "query" params)))
               (let ((reply (romacs-agent-rpc-result
                             id (romacs-agent-rpc-object
                                 "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column
                                 "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "search" 4 "total" 3
                                 "where" "id in (select thread from place)" "args" []))))
                 (if hold (progn (push reply held) nil) reply))))
            (_ (romacs-mail-tests--default-handler method params id))))
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (save-window-excursion
        (delete-other-windows)
        (cl-labels ((idle () (should (romacs-mail-tests--wait #'romacs-mail-tests--list-answered-p))
                              (with-current-buffer (window-buffer) (romacs-list-rows--freshen t)))
                    (asked () (should (romacs-mail-tests--wait (lambda () held))))
                    (let-in () (setq hold nil)
                            (mapc (lambda (reply) (romacs-agent-rpc-send fake-peer reply)) (nreverse held))
                            (setq held nil)
                            (idle))
                    (press (key) "What KEY had tagged, or why nothing."
                           (setq tagged nil)
                           (run-hooks 'pre-command-hook)
                           (let ((said (condition-case err (progn (call-interactively (key-binding (kbd key))) nil) (user-error (cadr err)))))
                             (run-hooks 'post-command-hook)
                             (or said (progn (romacs-mail-tests--wait (lambda () tagged)) (car tagged)))))
                    (refused (key) (should (string-search "has no answer" (format "%s: %s" key (press key)))))
                    (takes (key id) (should (string-search (format "m%d@" id) (format "%s: %s" key (press key))))))
          ;; Taken with one letter more before the answer.
          (cl-letf (((symbol-function 'romacs-mail-read-query)
                     (lambda (_prompt _initial type &rest _)
                       (funcall type "subject:one")
                       (idle)
                       (setq hold t)
                       (funcall type "subject:onez")
                       "subject:onez")))
            (call-interactively #'romacs-mail-search))
          (should (= 1 (length (romacs-list-shown-rows))))
          (dolist (key '("d" "a" "RET" "z" "r" "+")) (refused key))
          (should-error (romacs-mail-stash-subject) :type 'user-error)
          (should-not (plist-get (funcall romacs-mail-context-function) :thread))
          (let-in)
          (takes "d" 1)
          ;; Narrowed to another, and back before that is answered.
          (idle)
          (setq hold t)
          (romacs-mail-search-filter "subject:two")
          (asked)
          (refused "d")
          (romacs-mail-search-clear-filter)
          (romacs-list-rows-redraw)
          (romacs-list-rows--freshen t)
          (takes "d" 1)
          (let-in)
          ;; Another daemon: in its place of that number may be another list's.
          (cl-flet ((others (&optional one) (funcall place fake-db (or one 2)) (romacs-list-rows-redraw) (romacs-list-rows--freshen t)))
            (setq hold t)
            (romacs-agent-rpc-close fake-peer)
            (should (romacs-mail-tests--wait (lambda () (not (romacs-mail-connected-p)))))
            (others)
            (should (equal (plist-get (romacs-mail-point) :thread) "m1@example.org"))
            (asked)
            (others)
            (takes "d" 1)
            ;; Asked and answered, but stopped before the list is drawn for it.
            (cl-letf (((symbol-function 'romacs-mail-desktop-show-rows) (lambda (&rest _) (signal 'sqlite-error '("disk I/O error")))))
              (condition-case nil (let-in) (sqlite-error nil)))
            (others)
            (takes "d" 1)
            ;; Then it is, and has its rows from there again.
            (revert-buffer)
            (idle)
            (takes "d" 1)
            (others)
            (should (equal (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)) '(2)))
            (others 1))
          ;; The same again after each change, while that is asked.
          (romacs-mail-search "*")
          (idle)
          (goto-char (point-min))
          (run-hooks 'post-command-hook)
          (setq hold t)
          (dotimes (n 3)
            (takes "a" (1+ n))
            (fake-send-event "changed" (romacs-agent-rpc-object "threads" (vector (1+ n))))
            (asked)))))))

;; Red when a filter refused or an answer not drawn ends the list it was for, or
;; a quick RET leaves the daemon one more search to keep.
(ert-deftest romacs-mail-search-goes-on-after-what-failed ()
  (let ((rejected "one m ) (") (places 0) (asked nil) (said nil))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (if (not (equal method "search")) (romacs-mail-tests--default-handler method params id)
            (let ((query (gethash "query" params)))
              (push (list query (gethash "limit" params)) asked)
              (if (equal rejected query)
                  (romacs-agent-rpc-parse (format "{\"id\":%s,\"error\":{\"code\":1,\"message\":\"nothing after it\"}}" id))
                (romacs-agent-rpc-result
                 id (romacs-agent-rpc-object
                     "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column
                     "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of
                     "search" (or (gethash "replace" params) (cl-incf places))
                     "total" (if (gethash "limit" params) 900 :null)
                     "where" "id = ?" "args" (vector (if (string-search "two" query) 2 1))))))))
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (save-window-excursion
        (cl-labels ((idle () (should (romacs-mail-tests--wait #'romacs-mail-tests--list-answered-p)))
                    (rows () (list (romacs-mail-search--query) (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)))))
          (cl-letf (((symbol-function 'romacs-mail--notify) (lambda (text &rest _) (push text said)))
                    ((symbol-function 'romacs-mail-read-query)
                     (lambda (_prompt _initial type &rest _)
                       (funcall type "one")
                       (idle)
                       (funcall type "one m")
                       "one m")))
            (call-interactively #'romacs-mail-search)
            (idle)
            (should (= places 1))
            ;; Narrowed by what is not whole: the list says so and stays, all of it.
            (romacs-mail-search--run "one m" nil t)
            (idle)
            (romacs-mail-search--run rejected "(" t)
            (idle)
            (setq asked nil)
            (romacs-mail-search-filter "(")
            (should (romacs-mail-tests--wait (lambda () (cdr asked))))
            (idle)
            (should (equal (nreverse asked) `((,rejected nil) ("one m" nil))))
            (should (equal said '("Search error: nothing after it")))
            (should (equal (rows) '("one m" (1))))
            (should-not (romacs-mail-search-filtered-p)))
          ;; Stopped, or not to be read, while an answer is drawn.
          (pcase-dolist (`(,signal . ,data) '((quit) (sqlite-error "disk I/O error")))
            (cl-letf (((symbol-function 'romacs-mail-desktop-show-rows) (lambda (&rest _) (signal signal data))))
              (romacs-mail-search-filter "two")
              (dotimes (_ 6) (condition-case nil (romacs-mail-tests--wait #'ignore 0.05) ((quit sqlite-error) nil))))
            (should-not (romacs-mail-search-state-asked romacs-mail-search--state))
            (should (equal (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)) '(1)))
            (should-error (romacs-mail-point) :type 'user-error)
            (if data (fake-send-event "changed" (romacs-agent-rpc-object "threads" [1])) (revert-buffer))
            (should (romacs-mail-tests--wait (lambda () (equal (rows) '("one m two" (2))))))
            (romacs-mail-search-clear-filter)
            (should (romacs-mail-tests--wait (lambda () (equal (rows) '("one m" (1))))))))))))

;; A list whose name, rows and count are of three queries shows somebody's mail
;; under another's name, and the next command acts on it.
(ert-deftest romacs-mail-search-shows-rows-and-a-count-only-for-the-query-they-answer ()
  "However the typing ends, and whatever comes late, RET's list has the rows of
its own query or none, and the count is of what stands typed."
  (let ((held nil) (hold nil) (asked nil) (initial nil))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (if (not (equal method "search")) (romacs-mail-tests--default-handler method params id)
            (let* ((query (gethash "query" params))
                   (reply (if (string-suffix-p "(" query)
                              (romacs-agent-rpc-parse (format "{\"id\":%s,\"error\":{\"code\":1,\"message\":\"nothing after it\"}}" id))
                            (romacs-agent-rpc-result
                             id (romacs-agent-rpc-object
                                 "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column
                                 "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "search" 4 "total" 1
                                 "where" "id = ?" "args" (vector (if (equal query "from:bob") 2 1)))))))
              (push query asked)
              (if (equal query hold) (progn (push reply held) nil) reply))))
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (save-window-excursion
        (delete-other-windows)
        (cl-labels ((count () (let ((at (buffer-local-value 'romacs-mail-find--status (current-buffer))))
                                (string-trim (substring-no-properties (concat (overlay-get at 'before-string) (overlay-get at 'after-string))))))
                    (typed-until (type text said)
                      (funcall type text)
                      (should (romacs-mail-tests--wait (lambda () (equal (count) said)))))
                    (idle () (romacs-mail-tests--wait (lambda () (not (romacs-mail-view-asked-p "search")))))
                    (search (typing)
                      (cl-letf (((symbol-function 'romacs-mail-read-query)
                                 (lambda (_prompt start type &rest _) (setq initial start) (funcall typing type))))
                        (call-interactively (if (derived-mode-p 'romacs-mail-search-mode) #'romacs-mail-search-edit
                                              #'romacs-mail-search))))
                    (rows () (list (romacs-mail-search--query) (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)))))
          ;; Typed back to the query whose rows show, with another still asked.
          (setq hold "from:bob")
          (search (lambda (type)
                    (typed-until type "from:alice" "1 thread")
                    (funcall type "from:bob")
                    (should (romacs-mail-tests--wait (lambda () held)))
                    "from:alice"))
          (mapc (lambda (reply) (romacs-agent-rpc-send fake-peer reply)) held)
          (should (idle))
          (should (equal (rows) '("from:alice" (1))))
          ;; Erased while that is asked, RET is of all mail.
          (setq held nil)
          (search (lambda (type)
                    (typed-until type "*" "1 thread")
                    (funcall type "from:bob")
                    (should (romacs-mail-tests--wait (lambda () held)))
                    (funcall type "")
                    ""))
          (mapc (lambda (reply) (romacs-agent-rpc-send fake-peer reply)) held)
          (should (idle))
          (should (equal (rows) '("*" (1))))
          (should (equal (car (romacs-mail-search--all)) "*"))
          ;; What stands typed has no answer but an error, also once mail changed.
          (search (lambda (type)
                    (typed-until type "subject:plan" "1 thread")
                    (typed-until type "subject:plan (" "nothing after it")
                    (fake-send-event "changed" (romacs-agent-rpc-object "threads" [1]))
                    (romacs-mail-tests--wait #'ignore 0.2)
                    (should (equal (count) "nothing after it"))
                    "subject:plan ("))
          ;; Kept, it has no rows, says why, and none come back.
          (should (equal (buffer-name) "*romacs-mail-search: subject:plan (*"))
          (should (romacs-mail-tests--wait (lambda () (string-search "nothing after it" (buffer-string)))))
          (setq asked nil)
          (fake-send-event "changed" (romacs-agent-rpc-object "threads" [1]))
          (romacs-list-rows-redraw)
          (romacs-mail-tests--wait #'ignore 0.2)
          (should (idle))
          (should (equal (rows) '(nil nil)))
          (should-not (member "subject:plan" asked))
          (should (string-search "nothing after it" (buffer-string)))
          ;; Nothing is asked, and its header shows nothing at work.
          (should-not (string-search (romacs-working-mark 4) (romacs-mail-search--header-line)))
          ;; Edited, it starts from what was typed.
          (search (lambda (_type) "from:alice"))
          (should (equal initial "subject:plan (")))))))

;; Red when a daemon that comes back is asked for the query before the one typed.
(ert-deftest romacs-mail-search-asks-what-is-typed-again-once-the-daemon-is-back ()
  (let ((held nil) (asked nil) (status nil))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (if (not (equal method "search")) (romacs-mail-tests--default-handler method params id)
            (push (list (gethash "query" params) (gethash "limit" params)) asked)
            (let ((reply (romacs-mail-tests--default-handler method params id)))
              (puthash "total" 3 (gethash "result" reply))
              (if held (progn (setq held 'yes) nil) reply))))
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (save-window-excursion
        (cl-letf (((symbol-function 'romacs-mail-find-status) (lambda (text &rest _) (setq status text)))
                  ((symbol-function 'romacs-mail-read-query)
                   (lambda (_prompt _initial type &rest _)
                     (funcall type "a")
                     (should (romacs-mail-tests--wait (lambda () (equal status "3 threads"))))
                     (setq held t)
                     (funcall type "ab")
                     (should (romacs-mail-tests--wait (lambda () (eq held 'yes))))
                     (setq held nil asked nil)
                     (romacs-agent-rpc-close fake-peer)
                     (should (romacs-mail-tests--wait (lambda () asked) 10))
                     (should (romacs-mail-tests--wait (lambda () (equal status "3 threads"))))
                     (signal 'quit nil))))
          (should (condition-case nil (progn (romacs-mail-search-read "Mail search: ") nil) (quit t))))
        (should (equal asked (list (list "ab" romacs-mail-search-live-limit))))))))

;; Red when the query under the prompts, another by now, is saved by the name read.
(ert-deftest romacs-mail-search-saves-the-query-its-name-was-read-for ()
  (romacs-mail-test-buffers--excursion
    (require 'romacs-option)
    (let ((romacs-mail-saved-searches nil) (saved nil) (names nil))
      (romacs-mail-tests--with-daemon #'romacs-mail-tests--default-handler
        (save-window-excursion
          (romacs-mail-search "tag:inbox")
          (should (romacs-mail-tests--wait (lambda () (romacs-list-shown-rows))))
          (cl-letf (((symbol-function 'romacs-option-save) (lambda (_ searches) (setq saved searches)))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &optional initial)
                       (push initial names)
                       (prog1 (if initial "In" "")
                         (when initial (romacs-mail-search-filter "tag:unread")
                               (should (romacs-mail-tests--wait (lambda () (not (romacs-mail-view-asked-p "search"))))))))))
            (call-interactively #'romacs-mail-search-save))
          (should (equal (list (last names) saved) '(("tag:inbox") ((:name "In" :query "tag:inbox"))))))))))

(ert-deftest romacs-mail-search-row-fits-its-hit-or-gives-room-back ()
  "A wide row shows the subject and the hit line; a narrow one the subject whole."
  (let ((raw (list 1 1764900000 "Which library for lists" "Ann" 12 0 "inbox" 0))
        (hit (romacs-agent-rpc-object "snippet" "settle the dash question" "spans" [[11 15]]
                                      "author" "Carl Kamensky <carl@example.org>")))
    (let ((wide (aref (romacs-mail-search--format-row raw 1 nil 140 nil hit) 4)))
      (should (string-match-p "Which library for lists (12)  settle the dash question" wide))
      ;; The row names who wrote the line, not who began the thread.
      (should (string-prefix-p "Carl Kamensky" wide)))
    ;; Narrow, the hit line stays: the count and tags go first.
    (let ((narrow (aref (romacs-mail-search--format-row raw 1 nil 70 nil hit) 4)))
      (should (string-match-p "dash" narrow))
      (should (string-prefix-p "Carl" narrow))
      (should-not (string-match-p "(12)" narrow)))
    ;; Narrower still, a line too short to read gives its room back.
    (let ((tiny (aref (romacs-mail-search--format-row raw 1 nil 45 nil hit) 4)))
      (should (string-match-p "Which" tiny))
      (should-not (string-match-p "dash" tiny))))
  ;; An excerpt is cut around its first match, wherever that is.
  (let* ((text (concat (make-string 50 ?x) " the dash word " (make-string 30 ?y)))
         (text (progn (add-face-text-property 55 59 'romacs-mail-match nil text) text))
         (cut (romacs-mail-find-excerpt text 24)))
    (should (= (string-width cut) 24))
    (should (string-prefix-p "…" cut))
    (should (string-match-p "dash" cut))
    (should (memq 'romacs-mail-match (ensure-list (get-text-property (string-search "dash" cut) 'face cut))))))

(ert-deftest romacs-mail-words-are-found-and-marked-whatever-their-accents ()
  "The filter finds a row, and its line and message are marked, at the
places the text has: an accent of its own and an ß fold to other lengths."
  (romacs-mail-test-buffers--excursion
    (let ((text "Straße: Ο Αντω\u0301νης, ΑΝΤΩΝΗΣ")
          (row (romacs-mail-tests--tree-row 1 0 0 "Ann <ann@example.org>" nil "" "Γεια σου Αντώνη" nil)))
      (should (funcall (romacs-mail-tree--matcher "αντωνη γειά" nil) row))
      (should-not (funcall (romacs-mail-tree--matcher "αντωνης" nil) row))
      (let ((marked (romacs-mail-highlight text '("αντώνης" "\u0301"))))
        (should (equal (seq-filter (lambda (i) (get-text-property i 'face marked)) (number-sequence 0 (1- (length text))))
                       (append (number-sequence 10 17) (number-sequence 20 26)))))
      (with-temp-buffer
        (insert "x" text)
        (narrow-to-region 2 (point-max))
        (cl-flet ((marked () (sort (mapcar (lambda (ov) (buffer-substring (overlay-start ov) (overlay-end ov)))
                                           (overlays-in (point-min) (point-max)))
                                   #'string<)))
          (romacs-mail-show-mark-terms '("αντωνης*" "*"))
          (should (equal (marked) '("ΑΝΤΩΝΗΣ" "Αντω\u0301νης")))
          (let ((romacs-mail-show--most-marks 1)) (romacs-mail-show-mark-terms '("ΑΝΤΩΝΗΣ")))
          (should (equal (marked) '("Αντω\u0301νης"))))))))

(ert-deftest romacs-mail-tree-from-a-search-and-filtered-by-the-daemon ()
  "A tree opened from a search dims what it does not match; a filter's
words go to the daemon and its lines replace the snippets."
  (let ((rows (romacs-mail-tests--tree-rows))
        (romacs-mail-tests--capabilities ["client" "seen" "search" "tag" "status" "configure" "tree" "filter" "hits" "show"]))
    (puthash "tags" ["inbox" "unread"] (aref rows 1))
    (puthash "tags" ["inbox"] (aref rows 2))
    (puthash "date" 1764900006 (aref rows 2))
    (puthash "tags" ["inbox" "Έργα"] (aref rows 3))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("tree" (romacs-agent-rpc-result
                     id (romacs-agent-rpc-object
                         "thread" 7 "rows" rows "terms" ["reply"]
                         "matches" (if (equal (gethash "query" params) "deeper") [2 3 4 5] [2 5]))))
            ("filter" (romacs-agent-rpc-result
                       id (romacs-agent-rpc-object
                           "thread" 7
                           "matches" (if (equal (gethash "words" params) ["dee"])
                                         (vector (romacs-agent-rpc-object "id" 4 "mail" "m4@example.org" "message_id" "m4@example.org" "snippet" "goes deeper" "spans" [[5 8]]))
                                       []))))
            ("show" (romacs-agent-rpc-result id (romacs-agent-rpc-object "messages" [])))
            (_ (romacs-mail-tests--default-handler method params id))))
      (save-window-excursion
        (delete-other-windows)
        (romacs-mail-show "m1@example.org" "reply or last")
        (should (romacs-mail-tests--wait (lambda () romacs-mail-tree--query-matches)))
        (should (equal (gethash "query" (cadr (assoc "tree" fake-requests))) "reply or last"))
        ;; The newest match wins even when an older match is unread.
        (should (= (length romacs-mail-tree--visible) 5))
        (should (equal (sort (hash-table-keys romacs-mail-tree--context) #'string<)
                       '("m1@example.org" "m3@example.org" "m4@example.org")))
        (should (equal (romacs-mail-tree--id-at-point) "m5@example.org"))
        (should-not romacs-mail-tree--viewer)
        ;; Pressing RET opens the message with the query's words marked.
        (let ((tree (current-buffer)))
          (romacs-mail-tree-show-message)
          (should (equal romacs-mail-show-terms '("reply")))
          (romacs-mail-show-quit)
          (should (eq (current-buffer) tree)))
        (romacs-mail-tree-previous-matching)
        (should (equal (romacs-mail-tree--id-at-point) "m2@example.org"))
        (cl-letf (((symbol-function 'window-max-chars-per-line) (lambda (&rest _) 80)))
          (should (string-match-p "reply or last · 2 marked" (romacs-mail-tree--header-line)))
          (should (string-match-p "L unmark" (substring-no-properties (romacs-mail-tree--header-line)))))
        (should (equal (romacs-mail-tree--marked-terms) '("reply")))
        ;; A filter asks the daemon and shows its line.
        (romacs-mail-tree--set-filter "dee")
        (should (romacs-mail-tests--wait (lambda () (equal (romacs-mail-tree--id-at-point) "m4@example.org"))))
        (should (equal (mapcar (lambda (r) (gethash "id" r)) romacs-mail-tree--visible) '("m1@example.org" "m2@example.org" "m4@example.org")))
        (should (string-match-p "goes deeper" (aref (funcall romacs-mail-tree--format 2) 4)))
        (should (equal (romacs-mail-tree--marked-terms) '("dee")))
        ;; A tag is one of the thread's, and shows the messages that have it.
        (cl-letf (((symbol-function 'completing-read) (lambda (_prompt tags &rest _) (car (member "Έργα" tags)))))
          (call-interactively #'romacs-mail-tree-filter-by-tag))
        (should (equal (romacs-mail-tree--filter) "tag:Έργα"))
        (should (equal (seq-remove (lambda (id) (gethash id romacs-mail-tree--context))
                                   (mapcar (lambda (r) (gethash "id" r)) romacs-mail-tree--visible))
                       '("m3@example.org")))
        (romacs-mail-tree-filter-by-tag "")
        (romacs-mail-tree-filter-by-tag "εργα")
        (should (equal (seq-remove (lambda (id) (gethash id romacs-mail-tree--context))
                                   (mapcar (lambda (r) (gethash "id" r)) romacs-mail-tree--visible))
                       '("m3@example.org")))
        ;; Empty tag filter clears cleanly without setting `tag:'.
        (romacs-mail-tree-filter-by-tag "")
        (should-not (romacs-mail-tree--filter))
        (should (= (length romacs-mail-tree--visible) 5))
        (should (gethash "m1@example.org" romacs-mail-tree--context))
        ;; `L' clears filter, only-author, and search-match dimming in one press.
        (romacs-mail-tree--narrow nil "Ann")
        (romacs-mail-tree-clear-filter)
        (should-not (romacs-mail-tree--searching-p))
        (should (= (length romacs-mail-tree--visible) 5))
        (should (= (hash-table-count romacs-mail-tree--context) 0))
        (should-not (string-match-p "L clear filter" (substring-no-properties (romacs-mail-tree--header-line))))
        ;; Reopen from search to check stepping over dim rows from the opened message.
        (romacs-mail-show "m1@example.org" "reply or last")
        (should (romacs-mail-tests--wait (lambda () romacs-mail-tree--query-matches)))
        ;; From the opened message, n and p step over the dim rows, as in the tree.
        (romacs-mail-tree--goto "m2@example.org")
        (romacs-mail-point-seen)
        (let ((tree (current-buffer)))
          (romacs-mail-tree-show-message)
          (romacs-mail-show-next)
          (should (equal romacs-mail-show--message-id "m5@example.org"))
          (should (equal (with-current-buffer tree (romacs-mail-tree--id-at-point)) "m5@example.org"))
          (romacs-mail-show-previous)
          (should (equal romacs-mail-show--message-id "m2@example.org"))
          (should (equal (with-current-buffer tree (romacs-mail-tree--id-at-point)) "m2@example.org"))
          (romacs-mail-show-quit)
          (should (eq (current-buffer) tree)))
        ;; Filtered, left and opened again from another search: as new.
        (romacs-mail-tree--set-filter "dee")
        (should (romacs-mail-tests--wait (lambda () (equal (romacs-mail-tree--id-at-point) "m4@example.org"))))
        (romacs-mail-tree--narrow (romacs-mail-tree--filter) "Ann" (romacs-mail-tree--answer))
        (setq romacs-mail-tree--collapsed (make-hash-table :test #'equal))
        (dotimes (id 10) (puthash (format "m%d@example.org" id) t romacs-mail-tree--collapsed))
        (let ((tree (current-buffer)))
          (setq fake-requests nil)
          (romacs-mail-show "m1@example.org" "deeper")
          (should (eq (current-buffer) tree))
          (should (romacs-mail-tests--wait (lambda () (assoc "tree" fake-requests))))
          (should (romacs-mail-tests--wait (lambda () romacs-mail-tree--query-matches)))
          ;; In reply order 1 2 4 3 5, m4 is newer than m5.
          (should (equal (romacs-mail-tree--id-at-point) "m4@example.org"))
          (should-not romacs-mail-tree--narrowing)
          (should (equal (romacs-mail-tree--marked-terms) '("reply")))
          (should (= (length romacs-mail-tree--visible) 5)))))))

(ert-deftest romacs-mail-search-same-rows-again-keep-the-row-at-point ()
  "A live list whole at its limit is kept on RET as it is; the same
search again, as for changed mail, keeps the row at point."
  (let ((romacs-mail-tests--capabilities ["client" "seen" "search" "count" "tag" "status" "configure"]))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("search" (romacs-agent-rpc-result
                       id (apply #'romacs-agent-rpc-object
                                 "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" :null "args" [] "search" 4 "terms" []
                                 (and (gethash "limit" params) (list "total" 3)))))
            (_ (romacs-mail-tests--default-handler method params id))))
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (save-window-excursion
        (delete-other-windows)
        (cl-letf (((symbol-function 'romacs-mail-read-query)
                   (lambda (_prompt _initial on-change &rest _)
                     (funcall on-change "subject")
                     (should (romacs-mail-tests--wait
                              (lambda () (with-current-buffer (window-buffer (selected-window))
                                           romacs-mail-search--source))))
                     "subject")))
          (romacs-mail-search (romacs-mail-search-read "Mail search: ")))
        (romacs-mail-tests--wait (lambda () nil) 0.2)
        ;; All three threads came with the live search: none asked again.
        (should (= 1 (cl-count "search" fake-requests :key #'car :test #'equal)))
        (should-not (romacs-mail-search-state-partial romacs-mail-search--state))
        (should (romacs-mail-tests--wait (lambda () (equal (plist-get (romacs-mail-search--current-meta) :thread) "m1@example.org"))))
        (romacs-list-next 1)
        (should (equal (plist-get (romacs-mail-search--current-meta) :thread) "m2@example.org"))
        (fake-send-event "changed" (romacs-agent-rpc-object "threads" [3]))
        (should (romacs-mail-tests--wait
                 (lambda () (= 2 (cl-count "search" fake-requests :key #'car :test #'equal)))))
        (romacs-mail-tests--wait (lambda () nil) 0.3)
        (should (equal (plist-get (romacs-mail-search--current-meta) :thread) "m2@example.org"))))))

;;; HTML email rendering in romacs-browser tests

(ert-deftest romacs-mail-html-policy-csp-and-hardening ()
  (romacs-mail-test-buffers--excursion
    (let ((romacs-mail-html-allow-scripts nil)
          (romacs-mail-html-allow-remote-media nil)
          (romacs-mail-html-block-forms t))
      (let* ((def (romacs-mail-html-policy))
             (rem (romacs-mail-html-policy t))
             (csp-def (romacs-mail-html-csp def))
             (csp-rem (romacs-mail-html-csp rem)))
        (should (equal def '(:allow-scripts nil :allow-remote-media nil :block-forms t)))
        (should (equal rem '(:allow-scripts nil :allow-remote-media t :block-forms t)))
        (should (string-match-p "default-src 'none'" csp-def))
        (should (string-match-p "object-src 'none'" csp-def))
        (should (string-match-p "frame-src 'none'" csp-def))
        (should (string-match-p "connect-src 'none'" csp-def))
        (should (string-match-p "base-uri 'none'" csp-def))
        (should (string-match-p "img-src data:;" csp-def))
        (should (string-match-p "style-src 'unsafe-inline' data:;" csp-def))
        (should (string-match-p "font-src data:;" csp-def))
        (should (string-match-p "media-src data:;" csp-def))
        (should (string-match-p "script-src 'none'" csp-def))
        (should (string-match-p "form-action 'none'" csp-def))
        (should (string-match-p "img-src data: https: http:" csp-rem))
        (should (string-match-p "style-src 'unsafe-inline' data: https: http:" csp-rem))
        (should (string-match-p "font-src data: https: http:" csp-rem))
        (should (string-match-p "media-src data: https: http:" csp-rem))
        (should (string-match-p "script-src 'none'" csp-rem)))
      (let ((csp-js-local (romacs-mail-html-csp '(:allow-scripts t :allow-remote-media nil :block-forms nil)))
            (csp-js-remote (romacs-mail-html-csp '(:allow-scripts t :allow-remote-media t :block-forms t))))
        (should (string-match-p "script-src 'unsafe-inline' data:\\'" csp-js-local))
        (should-not (string-match-p "form-action" csp-js-local))
        (should (string-match-p "script-src 'unsafe-inline' data: https: http:" csp-js-remote)))
      (let* ((hostile (concat "<!-- <head> --><html><HEAD>"
                              "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src *\">"
                              "<META content=\"0;url=https://evil.test\" HTTP-EQUIV='refresh'>"
                              "<meta\fhttp-equiv=refresh content=\"0;url=https://evil.test\">"
                              "<meta a\"b=\"x>\" http-equiv=refresh content=0>"
                              "<meta a\"b><meta x=foo=bar\"baz>"
                              "<meta http-equiv=\"&#114;efresh\" content=\"0\">"
                              "<me<base href=\"https://evil.test/\">ta http-equiv=refresh content=0>"
                              "<link rel=\"preconnect\" href=\"https://track.test/\">"
                              "<li<base>nk rel=dns-prefetch href=\"//track.test\">"
                              "<meta name=\"viewport\" content=\"width=device-width\">"
                              "<base href=\"https://evil.test/\">"
                              "<script type=\"text/javascript\">\nalert(1);\n</script>"
                              "</HEAD><body><p>Safe</p><basefont size=\"3\"></body></html>"))
             (hardened (romacs-mail-html-harden hostile (romacs-mail-html-policy)))
             (with-rem (romacs-mail-html-harden hostile (romacs-mail-html-policy t)))
             (with-js (romacs-mail-html-harden hostile '(:allow-scripts t :allow-remote-media nil :block-forms t)))
             (frag (romacs-mail-html-harden "<p>Hello</p><script>x()</script>" (romacs-mail-html-policy))))
        (should-not (string-match-p "evil\\.test" hardened))
        (should-not (string-match-p "track\\.test" hardened))
        (should-not (string-match-p "<link" hardened))
        (should-not (string-match-p "refresh" hardened))
        (should-not (string-match-p "<script" hardened))
        (should-not (string-match-p "alert(1)" hardened))
        (should-not (string-match-p "default-src \\*" hardened))
        (should-not (string-match-p "name=\"viewport\"" hardened))
        (should (string-match-p "<p>Safe</p>" hardened))
        ;; Only our three preamble <meta tags survive, and body stays intact.
        (let ((pos 0) (metas 0))
          (while (setq pos (string-search "<meta" (downcase hardened) pos))
            (setq metas (1+ metas) pos (+ pos 5)))
          (should (= metas 3)))
        (should (string-match-p "track\\.test" with-rem))
        (should (string-match-p "<basefont size=\"3\">" hardened))
        (should (string-prefix-p "<meta charset=\"utf-8\">" hardened))
        (should (< (string-search "Content-Security-Policy" hardened) (string-search "<!--" hardened)))
        (should (string-match-p "<meta name=\"referrer\" content=\"no-referrer\">" hardened))
        (should (string-match-p "alert(1)" with-js))
        ;; Tags within tags take a pass a level, and mail can nest thousands.
        (let ((nested (romacs-mail-html-harden (mapconcat #'identity (append (make-list 5000 "<me") (make-list 5000 "ta >")) "")
                                               (romacs-mail-html-policy))))
          (should (string-match-p "&lt;meta >" nested))
          (should (= 4 (length (split-string nested "<meta")))))
        (should (string-prefix-p "<!doctype html><html><head>" frag))
        (should (string-match-p "<body><p>Hello</p></body></html>\\'" frag)))
      ;; Plain-text preview via shr must inhibit remote image fetching.
      (require 'shr) ; Loaded later, it would take the place of the stub.
      (let ((inhibited nil))
        (cl-letf (((symbol-function 'shr-render-region)
                   (lambda (_beg _end &optional _buf) (setq inhibited shr-inhibit-images))))
          (romacs-mail-show--html-to-text "<img src=\"https://track.test/p.gif\">"))
        (should (eq inhibited t))))))

(ert-deftest romacs-mail-html-open-toggle-row-and-cleanup ()
  (let* ((romacs-mail-tests--capabilities
          ["client" "seen" "search" "count" "show" "part" "html" "tag" "send" "sync" "status" "configure"])
         (romacs-mail-html-display 'on-demand)
         (romacs-mail-html-window 'same)
         (opened-urls nil)
         (other-urls nil)
         (seq 0))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("show"
             (romacs-agent-rpc-result
              id (romacs-agent-rpc-object
                  "messages"
                  (vector
                   (romacs-agent-rpc-object
                    "id" 20 "mail" "m20@example.org" "message_id" "m20@example.org" "date" 1764900100
                    "from" "Alice <alice@example.org>" "to" "me@example.org" "cc" ""
                    "subject" "Plain Only" "tags" ["inbox"] "path" ""
                    "body" "Just text." "body_file" :null
                    "has_html" :false "encrypted" :false "signed" :false "attachments" [])
                   (romacs-agent-rpc-object
                    "id" 21 "mail" "m21@example.org" "message_id" "m21@example.org" "date" 1764900200
                    "from" "Bob <bob@example.org>" "to" "me@example.org" "cc" ""
                    "subject" "Rich Newsletter" "tags" ["inbox" "unread"] "path" ""
                    "body" "Plain fallback." "body_file" :null
                    "has_html" t "encrypted" :false "signed" :false "attachments" [])))))
            ("html"
             (setq seq (1+ seq))
             (let* ((dir (expand-file-name "romacs/mail/tmp" (getenv "XDG_RUNTIME_DIR")))
                    (file (expand-file-name (format "html-%s-%d.html" (gethash "message" params) seq) dir)))
               (make-directory dir t)
               (with-temp-file file (insert "<html><body>Newsletter</body></html>"))
               (romacs-agent-rpc-result id (romacs-agent-rpc-object "path" file))))
            (_ (romacs-mail-tests--default-handler method params id))))
      (cl-letf (((symbol-function 'romacs-browser-cef-runtime) (lambda () "/fake/cef"))
                ((symbol-function 'romacs-browser-open-url)
                 (lambda (url &optional new-buffer)
                   (push (cons url new-buffer) opened-urls)
                   (if new-buffer (generate-new-buffer "*web*") (current-buffer))))
                ((symbol-function 'romacs-browser-other-window)
                 (lambda (url)
                   (push url other-urls)
                   (generate-new-buffer "*web*"))))
        (save-window-excursion
          (let ((romacs-mail-thread-view 'flat))
            (romacs-mail-show "m20@example.org"))
          (let ((show-buf (get-buffer "*romacs-mail-thread: m20@example.org*")))
            (should (romacs-mail-tests--wait
                     (lambda ()
                       (with-current-buffer show-buf (= (length romacs-mail-show--messages) 2)))))
            (with-current-buffer show-buf
              ;; Plain message (20) has no HTML row and errors on H.
              (goto-char (point-min))
              (romacs-mail-point-seen)
              (should-error (romacs-mail-html-open) :type 'user-error)
              ;; TAB lands on the HTML row of message 21; it has mouse bindings and RET opens it.
              (romacs-mail-show-next-button)
              (romacs-mail-point-seen)
              (should (get-text-property (point) 'romacs-mail-html))
              (let ((km (get-text-property (point) 'keymap)))
                (should (keymapp km))
                (should (eq (keymap-lookup km "<mouse-1>") #'romacs-mail-html--click))
                (should (eq (keymap-lookup km "<mouse-2>") #'romacs-mail-html--click)))
              (should (string-match-p "HTML view" (buffer-substring-no-properties (pos-bol) (pos-eol))))
              (romacs-mail-show-open-or-toggle)
              (should (romacs-mail-tests--wait (lambda () (= (length opened-urls) 1))))
              (let* ((html-req (cl-find "html" fake-requests :key #'car :test #'equal))
                     (params (cadr html-req))
                     (html-buf (seq-find (lambda (b) (string-match-p "\\`\\*Mail HTML: .* · Rich Newsletter\\*\\'" (buffer-name b))) (buffer-list)))
                     (first-file (with-current-buffer html-buf romacs-mail-html--temp-file)))
                (should (equal (gethash "message" params) "m21@example.org"))
                (should (eq (gethash "allow_scripts" params) :false))
                (should (eq (gethash "allow_remote_media" params) :false))
                (should (eq (gethash "block_forms" params) t))
                (should (string-prefix-p "file://" (caar opened-urls)))
                (should html-buf)
                (should (buffer-local-value 'romacs-mail-html-view-mode html-buf))
                (should (file-exists-p first-file))
                ;; Toggle remote media flips allow_remote_media, reloads, and deletes old temp file.
                (with-current-buffer html-buf
                  (romacs-mail-html-toggle-remote-media))
                (should (romacs-mail-tests--wait (lambda () (= (length opened-urls) 2))))
                (let* ((toggle-req (car (cl-remove-if-not (lambda (r) (equal (car r) "html")) fake-requests)))
                       (tparams (cadr toggle-req))
                       (second-file (with-current-buffer html-buf romacs-mail-html--temp-file)))
                  (should (eq (gethash "allow_remote_media" tparams) t))
                  (should (eq (gethash "allow_scripts" tparams) :false))
                  (should (buffer-local-value 'romacs-mail-html--remote-media html-buf))
                  (should-not (file-exists-p first-file))
                  (should (file-exists-p second-file))
                  ;; Killing the browser buffer deletes its temp file.
                  (kill-buffer html-buf)
                  (should-not (file-exists-p second-file))))
              ;; Temp cleanup refuses to delete files outside the mail tmp dir.
              (let ((outside (make-temp-file "rmail-outside-" nil ".html")))
                (unwind-protect
                    (progn
                      (romacs-mail-html--delete-temp outside)
                      (should (file-exists-p outside)))
                  (ignore-errors (delete-file outside))))
              ;; Prefix arg C-u H allows remote media while keeping scripts disabled; window 'other works.
              (let ((romacs-mail-html-window 'other))
                (romacs-mail-html-open '(4)))
              (should (romacs-mail-tests--wait (lambda () (= (length other-urls) 1))))
              (let* ((pref-req (car (cl-remove-if-not (lambda (r) (equal (car r) "html")) fake-requests)))
                     (pparams (cadr pref-req)))
                (should (eq (gethash "allow_remote_media" pparams) t))
                (should (eq (gethash "allow_scripts" pparams) :false))))))))))

(ert-deftest romacs-mail-html-cleans-up-custom-daemon-files ()
  "Release custom daemon files on reload, kill and rejected replies."
  (let ((romacs-mail-tests--capabilities ["client" "seen" "html" "configure"])
        (romacs-mail-html-window 'same)
        (msg (romacs-agent-rpc-object "id" 30 "subject" "Custom" "has_html" t))
        files browser)
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (if (equal method "html")
              (let* ((dir (expand-file-name "custom" runtime))
                     (file (expand-file-name (format "html-30-123-%d.html" id) dir)))
                (make-directory dir t)
                (with-temp-file file (insert "rendered"))
                (push file files)
                (romacs-agent-rpc-result id (romacs-agent-rpc-object "path" file "tmp_dir" dir)))
            (romacs-mail-tests--default-handler method params id)))
      (cl-letf (((symbol-function 'romacs-browser-cef-runtime) (lambda () "/fake/cef"))
                ((symbol-function 'romacs-browser-open-url)
                 (lambda (_url &optional fresh)
                   (if fresh (setq browser (generate-new-buffer "*web*")) (current-buffer)))))
        (romacs-mail-html-open-message msg)
        (should (romacs-mail-tests--wait (lambda () browser)))
        (let ((first (car files)) (other (expand-file-name "custom/other.html" runtime)))
          (with-temp-file other (insert "unrelated"))
          (should (file-exists-p first))
          (with-current-buffer browser (romacs-mail-html-toggle-remote-media))
          (should (romacs-mail-tests--wait
                   (lambda () (buffer-local-value 'romacs-mail-html--remote-media browser))))
          (should-not (file-exists-p first))
          (should (file-exists-p (car files)))
          (kill-buffer browser)
          (should-not (file-exists-p (car files)))
          (romacs-mail-html-open-message msg nil nil (list :buffer (current-buffer) :window nil))
          (should (romacs-mail-tests--wait
                   (lambda () (and (= (length files) 3) (not (file-exists-p (car files)))))))
          (romacs-mail-html--delete-temp other (file-name-directory other))
          (should (file-exists-p other)))))))

(ert-deftest romacs-mail-html-browser-failure-releases-only-the-unopened-file ()
  "Discard failed opens and reloads without losing the previous document."
  (romacs-mail-test-buffers--excursion
    (let* ((romacs-mail-html-window 'same) (romacs-mail--conn nil)
           (msg (romacs-agent-rpc-object "id" 30 "subject" "Failure" "has_html" t))
           (dir (make-temp-file "rmail-failed" t)) (old (expand-file-name "html-30-123-1.html" dir))
           (new (expand-file-name "html-30-123-2.html" dir)) (browser (generate-new-buffer "*web*"))
           callback failure)
      (cl-letf (((symbol-function 'romacs-browser-cef-runtime) (lambda () "/fake/cef"))
                ((symbol-function 'romacs-mail-request)
                 (lambda (_method _params cb) (setq callback cb)))
                ((symbol-function 'romacs-browser-open-url)
                 (lambda (_url &optional _fresh)
                   (if failure (signal failure '("Browser stopped")) browser))))
        (unwind-protect
            (progn
              (with-temp-file old (insert "old"))
              (romacs-mail-html-open-message msg)
              (funcall callback (romacs-agent-rpc-object "path" old "tmp_dir" dir) nil)
              (dolist (action '(open reload))
                (dolist (reason '(error quit))
                  (with-temp-file new (insert "new"))
                  (if (eq action 'open)
                      (romacs-mail-html-open-message msg)
                    (with-current-buffer browser (romacs-mail-html-toggle-remote-media)))
                  (setq failure reason)
                  (should (eq reason
                              (condition-case err
                                  (funcall callback (romacs-agent-rpc-object "path" new "tmp_dir" dir) nil)
                                ((error quit) (car err)))))
                  (should-not (file-exists-p new))
                  (should (file-exists-p old))
                  (should (equal old (buffer-local-value 'romacs-mail-html--temp-file browser)))
                  (should-not (buffer-local-value 'romacs-mail-html--remote-media browser))))
              (kill-buffer browser)
              (should-not (file-exists-p old)))
          (when (buffer-live-p browser) (kill-buffer browser))
          (delete-directory dir t))))))

(ert-deftest romacs-mail-html-reload-owns-the-buffer-returned-after-page-close ()
  "A replacement browser owns the new document and its remote-media setting."
  (romacs-mail-test-buffers--excursion
    (require 'romacs-browser-mode)
    (let* ((romacs-mail-html-window 'same) (romacs-mail--conn nil)
           (msg (romacs-agent-rpc-object "id" 30 "subject" "Closed" "has_html" t))
           (dir (make-temp-file "rmail-closed" t)) (old (expand-file-name "html-30-123-1.html" dir))
           (new (expand-file-name "html-30-123-2.html" dir))
           (original (generate-new-buffer "*web*")) (replacement (generate-new-buffer "*web*"))
           (browsers (list original replacement))
           callback)
      (cl-letf (((symbol-function 'romacs-browser-cef-runtime) (lambda () "/fake/cef"))
                ((symbol-function 'romacs-mail-request)
                 (lambda (_method _params cb) (setq callback cb)))
                ((symbol-function 'romacs-browser-make-buffer) (lambda (_url) (pop browsers))))
        (unwind-protect
            (save-window-excursion
              (dolist (buf browsers) (with-current-buffer buf (romacs-browser-mode)))
              (with-temp-file old (insert "old"))
              (with-temp-file new (insert "new"))
              (romacs-mail-html-open-message msg)
              (funcall callback (romacs-agent-rpc-object "path" old "tmp_dir" dir) nil)
              (with-current-buffer original
                (should-not romacs-browser-page)
                (romacs-mail-html-toggle-remote-media))
              (funcall callback (romacs-agent-rpc-object "path" new "tmp_dir" dir) nil)
              (with-current-buffer replacement
                (should romacs-mail-html-view-mode)
                (should (eq romacs-mail-html--message msg))
                (should romacs-mail-html--remote-media)
                (should (equal romacs-mail-html--temp-file new)))
              (should-not (buffer-local-value 'romacs-mail-html--remote-media original))
              (kill-buffer original)
              (should-not (file-exists-p old))
              (should (file-exists-p new))
              (kill-buffer replacement)
              (should-not (file-exists-p new)))
          (dolist (buf (list original replacement))
            (when (buffer-live-p buf) (kill-buffer buf)))
          (delete-directory dir t))))))

(defun romacs-mail-tests--html-show-result (id)
  "Return a single HTML message for the show request for ID."
  (romacs-agent-rpc-object
   "messages"
   (vector (romacs-agent-rpc-object
            "id" id "mail" (format "m%d@example.org" id) "message_id" (format "m%d@example.org" id) "date" 1764900300
            "from" "Carol <carol@example.org>" "to" "me@example.org" "cc" ""
            "subject" "Visit" "tags" ["inbox"] "path" ""
            "body" "Fallback" "body_file" :null
            "has_html" t "encrypted" :false "signed" :false "attachments" []))))

(ert-deftest romacs-mail-html-revisiting-a-message-invalidates-its-first-open ()
  "Only the latest visit may open HTML, even with an intervening tag refresh."
  (romacs-mail-test-buffers--excursion
    (let* ((romacs-mail-html-display 'browser) (romacs-mail-html-window 'other)
           (romacs-mail--conn nil) (dir (make-temp-file "rmail-visits" t))
           (old (expand-file-name "html-1-1.html" dir)) (new (expand-file-name "html-1-2.html" dir))
           (viewer (generate-new-buffer " *mail visits*"))
           opened shows html)
      (cl-letf (((symbol-function 'romacs-mail-html--tmp-dir) (lambda () dir))
                ((symbol-function 'romacs-browser-cef-runtime) (lambda () "/fake/cef"))
                ((symbol-function 'romacs-browser-other-window)
                 (lambda (_) (car (push (generate-new-buffer "*web*") opened))))
                ((symbol-function 'romacs-mail-request)
                 (lambda (method _params callback)
                   (pcase method ("show" (push callback shows)) ("html" (push callback html))))))
        (unwind-protect
            (save-window-excursion
              (switch-to-buffer viewer)
              (with-temp-file old (insert "first"))
              (with-temp-file new (insert "second"))
              (romacs-mail-show-message-in viewer 10 1 nil)
              (funcall (pop shows) (romacs-mail-tests--html-show-result 1) nil)
              (romacs-mail-show-message-in viewer 10 2 nil)
              (romacs-mail-show-message-in viewer 10 1 nil)
              (funcall (pop html) (romacs-agent-rpc-object "path" old) nil)
              (should-not opened)
              (should-not (file-exists-p old))
              (funcall (cadr shows) (romacs-mail-tests--html-show-result 2) nil)
              (funcall (pop shows) (romacs-mail-tests--html-show-result 1) nil)
              (with-current-buffer viewer (romacs-mail-show-refresh))
              (funcall (pop shows) (romacs-mail-tests--html-show-result 1) nil)
              (funcall (pop html) (romacs-agent-rpc-object "path" new) nil)
              (should (= (length opened) 1))
              (should (equal new (buffer-local-value 'romacs-mail-html--temp-file (car opened)))))
          (mapc #'kill-buffer opened)
          (kill-buffer viewer)
          (delete-directory dir t))))))

(ert-deftest romacs-mail-html-auto-open-policy-and-refresh ()
  (let* ((romacs-mail-tests--capabilities
          ["client" "seen" "search" "count" "show" "part" "html" "tag" "send" "sync" "status" "configure"])
         (opened 0)
         (cef-available t))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("show"
             (romacs-agent-rpc-result
              id (romacs-agent-rpc-object
                  "messages"
                  (vector (romacs-agent-rpc-object
                           "id" 30 "thread" 8 "mail" "m30@example.org" "message_id" "m30@example.org" "date" 1764900300
                           "from" "Carol <carol@example.org>" "to" "me@example.org" "cc" ""
                           "subject" "Auto Open" "tags" ["inbox" "unread"] "path" ""
                           "body" "Fallback" "body_file" :null
                           "has_html" t "encrypted" :false "signed" :false "attachments" [])))))
            ("html"
             (let* ((dir (expand-file-name "romacs/mail/tmp" (getenv "XDG_RUNTIME_DIR")))
                    (file (expand-file-name "html-30-1.html" dir)))
               (make-directory dir t)
               (with-temp-file file (insert "<html><body>Auto</body></html>"))
               (romacs-agent-rpc-result id (romacs-agent-rpc-object "path" file))))
            (_ (romacs-mail-tests--default-handler method params id))))
      (cl-letf (((symbol-function 'romacs-browser-cef-runtime) (lambda () (and cef-available "/fake/cef")))
                ((symbol-function 'romacs-browser-open-url)
                 (lambda (_url &optional _new) (setq opened (1+ opened)) (generate-new-buffer "*web*"))))
        (save-window-excursion
          (let ((romacs-mail-thread-view 'flat)
                (romacs-mail-html-display 'browser))
            (romacs-mail-show "m30@example.org")
            (should (romacs-mail-tests--wait (lambda () (= opened 1))))
            ;; Live `changed' refresh must NOT re-open HTML automatically.
            (let ((show-before (cl-count "show" fake-requests :key #'car :test #'equal)))
              (fake-send-event "changed" (romacs-agent-rpc-object "threads" [8]))
              (should (romacs-mail-tests--wait
                       (lambda () (> (cl-count "show" fake-requests :key #'car :test #'equal) show-before))))
              (accept-process-output nil 0.05)
              (should (= opened 1)))
            ;; Without CEF runtime, auto-open stays in plain text without calling `html'.
            (setq cef-available nil)
            (let ((html-before (cl-count "html" fake-requests :key #'car :test #'equal)))
              (romacs-mail-show "m31@example.org")
              (should (romacs-mail-tests--wait
                       (lambda () (with-current-buffer (window-buffer) (= (length romacs-mail-show--messages) 1)))))
              (accept-process-output nil 0.05)
              (should (= (cl-count "html" fake-requests :key #'car :test #'equal) html-before))
              (should (= opened 1)))
            ;; With `on-demand', auto-open never fires even when CEF is present.
            (setq cef-available t)
            (let ((romacs-mail-html-display 'on-demand)
                  (html-before (cl-count "html" fake-requests :key #'car :test #'equal)))
              (romacs-mail-show "m32@example.org")
              (should (romacs-mail-tests--wait
                       (lambda () (with-current-buffer (window-buffer) (= (length romacs-mail-show--messages) 1)))))
              (accept-process-output nil 0.05)
              (should (= (cl-count "html" fake-requests :key #'car :test #'equal) html-before))
              (should (= opened 1)))))))))

(defun romacs-mail-tests--check-html-write-failure (failure)
  (ert-with-temp-directory runtime :suffix "-rmail"
    (let ((process-environment (cons (concat "XDG_RUNTIME_DIR=" runtime) process-environment)))
      (cl-letf (((symbol-function 'write-region)
                 (lambda (&rest _) (signal (car failure) (cdr failure)))))
        (should (equal (condition-case err
                           (romacs-mail-html--write-temp "<p>Secret</p>")
                         ((error quit) err))
                       failure)))
      (should-not (directory-files (romacs-mail-html--tmp-dir) nil directory-files-no-dot-files-regexp)))))

(ert-deftest romacs-mail-html-write-temp-cleans-up-on-error ()
  (romacs-mail-tests--check-html-write-failure '(error "Write failed")))

(ert-deftest romacs-mail-html-write-temp-cleans-up-on-quit ()
  (romacs-mail-tests--check-html-write-failure '(quit)))

(ert-deftest romacs-mail-html-crypto-local-hardening-and-permissions ()
  (romacs-mail-test-buffers--excursion
    (let* ((runtime (make-temp-file "rmail-chtml-" t)) (eml (expand-file-name "enc.eml" runtime))
           (process-environment (cons (concat "XDG_RUNTIME_DIR=" runtime) process-environment))
           (opened-urls nil)
           (rpc-called nil))
      (unwind-protect
          (progn
            (with-temp-file eml (insert "From: Alice <alice@example.org>\n\nencrypted"))
            (cl-letf (((symbol-function 'mm-dissect-buffer)
                       (lambda (&rest _)
                         (let ((b (generate-new-buffer " *html-part*"))
                               (ctl (propertize "multipart/encrypted" 'gnus-info "Good signature")))
                           (with-current-buffer b
                             (insert "<p>Secret</p><script>steal()</script><base href=\"https://x.test/\">"))
                           (list ctl (list b '("text/html") nil nil nil nil nil nil)))))
                      ((symbol-function 'mm-destroy-parts)
                       (lambda (h)
                         (when (and (listp h) (listp (cadr h)) (buffer-live-p (car (cadr h))))
                           (kill-buffer (car (cadr h))))))
                      ((symbol-function 'romacs-mail-request)
                       (lambda (&rest _) (setq rpc-called t)))
                      ((symbol-function 'romacs-browser-cef-runtime) (lambda () "/fake/cef"))
                      ((symbol-function 'romacs-browser-open-url)
                       (lambda (url &optional new-buffer)
                         (push url opened-urls)
                         (if new-buffer (generate-new-buffer "*web*") (current-buffer)))))
              (with-temp-buffer
                (romacs-mail-show-mode)
                (let ((romacs-mail--conn 'fake)
                      (msg (romacs-agent-rpc-object
                            "id" 77 "from" "Alice <alice@example.org>" "to" "me@example.org"
                            "subject" "PGP HTML" "date" 1764900100 "tags" ["inbox"]
                            "path" eml "body" "" "body_file" :null
                            "has_html" :false "encrypted" t "signed" t "attachments" [])))
                  (setq romacs-mail-show--thread-id 77
                        romacs-mail-show--messages (list msg)
                        romacs-mail-show--expanded (romacs-mail-show--initial-expanded (list msg)))
                  (romacs-mail-show--render)
                  (should (text-property-not-all (point-min) (point-max) 'romacs-mail-html nil))
                  (let ((buf (romacs-mail-html-open)))
                    (unwind-protect
                        (progn
                          (should-not rpc-called)
                          (should (= (length opened-urls) 1))
                          (should (buffer-live-p buf))
                          (let* ((file (buffer-local-value 'romacs-mail-html--temp-file buf))
                                 (content (with-temp-buffer (insert-file-contents file) (buffer-string))))
                            (should (= (logand (file-modes file) #o777) #o600))
                            (should (string-match-p "Secret" content))
                            (should-not (string-match-p "steal()" content))
                            (should-not (string-match-p "x\\.test" content))
                            (should (string-match-p "Content-Security-Policy" content))
                            (with-current-buffer buf
                              (romacs-mail-html-toggle-remote-media))
                            (let* ((file2 (buffer-local-value 'romacs-mail-html--temp-file buf))
                                   (content2 (with-temp-buffer (insert-file-contents file2) (buffer-string))))
                              (should-not (file-exists-p file))
                              (should (string-match-p "img-src data: https: http:" content2))
                              (kill-buffer buf)
                              (should-not (file-exists-p file2)))))
                      (when (buffer-live-p buf) (kill-buffer buf))))))))
        (delete-directory runtime t)))))

(ert-deftest romacs-mail-html-signed-exit-no-cef-and-stale-auto-open ()
  (romacs-mail-test-buffers--excursion
    ;; Signed-only (non-encrypted) HTML with has_html=t uses daemon RPC for CID inlining.
    (let ((signed-msg (romacs-agent-rpc-object "id" 50 "has_html" t "encrypted" :false "signed" t))
          (enc-msg (romacs-agent-rpc-object "id" 51 "has_html" :false "encrypted" t "signed" t)))
      (should-not (romacs-mail-html--use-local-p signed-msg "<p>signed</p>"))
      (should (romacs-mail-html--use-local-p enc-msg "<p>secret</p>")))
    ;; Without CEF, explicit open stays in plain text without requesting daemon or leaking temp files.
    (let ((rpc-called nil)
          (toasts nil))
      (cl-letf (((symbol-function 'romacs-browser-cef-runtime) (lambda () nil))
                ((symbol-function 'romacs-mail-request) (lambda (&rest _) (setq rpc-called t)))
                ((symbol-function 'romacs-layer-notify) (lambda (text &optional kind) (push (cons text kind) toasts))))
        (romacs-mail-html-open-message (romacs-agent-rpc-object "id" 52 "has_html" t "encrypted" :false))
        (should-not rpc-called)
        (should (cl-some (lambda (x) (string-match-p "plain-text" (car x))) toasts))))
    ;; kill-emacs-hook cleanup deletes temp files owned by live buffers; stale auto-open discards temp file.
    (let* ((runtime (make-temp-file "rmail-exit-" t))
           (process-environment (cons (concat "XDG_RUNTIME_DIR=" runtime) process-environment))
           (dir (expand-file-name "romacs/mail/tmp" runtime)))
      (unwind-protect
          (progn
            (make-directory dir t)
            (should (memq #'romacs-mail-html--cleanup-all kill-emacs-hook))
            (let ((f1 (expand-file-name "html-exit-1.html" dir))
                  (b (generate-new-buffer "*Mail HTML: Exit*")))
              (unwind-protect
                  (progn
                    (with-temp-file f1 (insert "<p>x</p>"))
                    (with-current-buffer b
                      (romacs-mail-html-view-mode 1)
                      (setq romacs-mail-html--temp-file f1))
                    (romacs-mail-html--cleanup-all)
                    (should-not (file-exists-p f1)))
                (when (buffer-live-p b) (kill-buffer b))))
            ;; Stale auto-open origin (nil window or switched window) deletes temp file and never opens.
            (let ((f2 (expand-file-name "html-stale-2.html" dir))
                  (f3 (expand-file-name "html-unread-3.html" dir)) (opened nil)
                  (show-buf (generate-new-buffer "*romacs-mail-thread: stale*")))
              (unwind-protect
                  (save-window-excursion
                    (with-temp-file f2 (insert "<p>stale</p>"))
                    (with-temp-file f3 (insert "<p>unread</p>"))
                    (with-current-buffer show-buf
                      (romacs-mail-show-mode)
                      (setq romacs-mail-show--thread-id 60 romacs-mail-show--message-id nil))
                    (cl-letf (((symbol-function 'romacs-browser-cef-runtime) (lambda () "/fake/cef"))
                              ((symbol-function 'romacs-browser-open-url)
                               (lambda (_url &optional _new) (setq opened (1+ (or opened 0))) (generate-new-buffer "*web*"))))
                      ;; Nil window is rejected even when buffer is live.
                      (should-not
                       (romacs-mail-html--display-file
                        f2 (romacs-agent-rpc-object "id" 60 "subject" "Stale")
                        (romacs-mail-html-policy) nil 'same
                        (list :buffer show-buf :window nil :valid-p (lambda () t))))
                      (should-not opened)
                      (should-not (file-exists-p f2))
                      ;; Unread read-tag `changed' asks for it again while same thread stays shown -> still opens.
                      (pop-to-buffer-same-window show-buf)
                      (let ((win (selected-window)))
                        (with-current-buffer show-buf (setf (alist-get "show" romacs-mail-view--asked) (list "show")))
                        (let ((b3 (romacs-mail-html--display-file
                                   f3 (romacs-agent-rpc-object "id" 60 "subject" "Unread")
                                   (romacs-mail-html-policy) nil 'same
                                   (list :buffer show-buf :window win
                                         :valid-p (lambda ()
                                                    (and (eql (buffer-local-value 'romacs-mail-show--thread-id show-buf) 60)
                                                         (eql (buffer-local-value 'romacs-mail-show--message-id show-buf) nil)))))))
                          (should (eql opened 1))
                          (when (buffer-live-p b3) (kill-buffer b3))
                          (should-not (file-exists-p f3))))))
                (when (buffer-live-p show-buf) (kill-buffer show-buf)))))
        (delete-directory runtime t)))))

(ert-deftest romacs-mail-search-single-message-opens-directly ()
  "Opening a one-message thread from search shows its body directly;
multi-message threads and explicit tree commands still open tree view."
  (let ((romacs-mail-thread-view 'tree))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (pcase method
            ("search"
             (let ((q (gethash "query" params)))
               (if (equal q "beta")
                   (romacs-agent-rpc-result
                    id (romacs-agent-rpc-object
                        "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" "id = ?" "args" [2] "terms" ["beta"]))
                 (romacs-mail-tests--default-handler method params id))))
            ("show"
             (romacs-agent-rpc-result
              id (romacs-agent-rpc-object
                  "messages"
                  (vector (romacs-agent-rpc-object
                           "id" 2 "thread" 2 "mail" "m2@example.org" "message_id" "m2@example.org" "date" 1764900200
                           "from" "Bob <bob@example.org>" "to" "me@example.org" "cc" ""
                           "subject" "Beta Subject" "tags" ["inbox" "unread"] "path" ""
                           "body" "Hello from Beta shop." "body_file" :null
                           "has_html" :false "encrypted" :false "signed" :false "attachments" [])))))
            ("tree"
             (romacs-agent-rpc-result
              id (romacs-agent-rpc-object
                  "rows" (vector (romacs-mail-tests--tree-row
                                  2 nil 0 "Bob <bob@example.org>" '("inbox") "Hello" "Beta Subject" nil)))))
            (_ (romacs-mail-tests--default-handler method params id))))
      (save-window-excursion
        (delete-other-windows)
        (romacs-mail-search "beta")
        (let ((search-buf (get-buffer "*romacs-mail-search: beta*")))
          (should (romacs-mail-tests--wait
                   (lambda ()
                     (with-current-buffer search-buf
                       (and romacs-mail-search--source
                            (equal (plist-get (romacs-mail-search--current-meta) :thread) "m2@example.org"))))))
          (should (eq (current-buffer) search-buf))
          (romacs-mail-search-show-thread)
          (should (derived-mode-p 'romacs-mail-show-mode))
          (should (romacs-mail-tests--wait
                   (lambda () (string-match-p "Hello from Beta shop\\." (buffer-string)))))
          (should (equal romacs-mail-show-terms '("beta")))
          (should (cl-some (lambda (ov) (overlay-get ov 'romacs-mail-term))
                           (overlays-in (point-min) (point-max))))
          (should (romacs-mail-tests--wait
                   (lambda ()
                     (cl-some (lambda (r)
                                (and (equal (car r) "tag")
                                     (equal (gethash "query" (cadr r)) "id:\"<m2@example.org>\"")
                                     (equal (gethash "remove" (cadr r)) ["unread"])))
                              fake-requests))))
          (romacs-mail-show-quit)
          (should (eq (current-buffer) search-buf)))
        (romacs-mail-search "tag:inbox")
        (let ((inbox-buf (get-buffer "*romacs-mail-search: tag:inbox*")))
          (should (romacs-mail-tests--wait
                   (lambda ()
                     (with-current-buffer inbox-buf
                       (and romacs-mail-search--source
                            (= (length (romacs-list-shown-rows)) 2))))))
          ;; Multi-message thread 1 still opens in tree view.
          (should (eq (current-buffer) inbox-buf))
          (should (equal (plist-get (romacs-mail-search--current-meta) :thread) "m1@example.org"))
          (romacs-mail-search-show-thread)
          (should (derived-mode-p 'romacs-mail-tree-mode))
          (quit-window)
          ;; Single-message thread 2 opens directly and clears stale search terms.
          (should (eq (current-buffer) inbox-buf))
          (romacs-list-next 1)
          (romacs-mail-point-seen)
          (should (equal (plist-get (romacs-mail-search--current-meta) :thread) "m2@example.org"))
          (romacs-mail-search-show-thread)
          (should (derived-mode-p 'romacs-mail-show-mode))
          (should (romacs-mail-tests--wait
                   (lambda () (string-match-p "Hello from Beta shop\\." (buffer-string)))))
          (should-not romacs-mail-show-terms)
          (should-not (cl-some (lambda (ov) (overlay-get ov 'romacs-mail-term))
                               (overlays-in (point-min) (point-max))))
          (romacs-mail-show-quit)
          ;; Explicit `z' still opens a single-message thread in tree view.
          (should (eq (current-buffer) inbox-buf))
          (romacs-mail-search-tree)
          (should (derived-mode-p 'romacs-mail-tree-mode)))))))

(ert-deftest romacs-mail-error-event-is-reported ()
  "A daemon `error' event reaches the user as an error notification."
  (romacs-mail-test-buffers--excursion
    (let (seen)
      (cl-letf (((symbol-function 'romacs-mail--notify)
                 (lambda (text &optional kind &rest _) (push (list text kind) seen))))
        (let ((params (make-hash-table :test 'equal)))
          (puthash "op" "spam-train" params) (puthash "message" "busy" params)
          (romacs-mail--handle-event "error" params)))
      (should (equal seen '(("Mail spam-train failed: busy" error)))))))

;; A daemon the session kept as its process would end with the session.
(ert-deftest romacs-mail-daemon-outlives-the-session-without-setsid ()
  (romacs-mail-test-buffers--excursion
    (let* ((dir (make-temp-file "mail-daemon-" t)) (program (expand-file-name "daemon" dir))
           (before (process-list))
           pid)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-mail--program) (lambda () program))
                    ((symbol-function 'executable-find) #'ignore))
            (with-temp-file program
              (insert "#!/bin/sh\ncd \"${0%/*}\"\necho \"$1 $$\" > new\nmv new started\nexec sleep 60\n"))
            (set-file-modes program #o700)
            (should (romacs-mail--spawn-daemon))
            (should (equal (process-list) before))
            (with-timeout (10 (ert-fail "The daemon did not start"))
              (while (not (file-exists-p (expand-file-name "started" dir))) (sleep-for 0.05)))
            (with-temp-buffer
              (insert-file-contents (expand-file-name "started" dir))
              (should (looking-at "serve \\([0-9]+\\)"))
              (setq pid (string-to-number (match-string 1)))))
        (when pid (signal-process pid 'TERM))
        (delete-directory dir t)))))

(provide 'romacs-mail-tests)
;;; romacs-mail-tests.el ends here
