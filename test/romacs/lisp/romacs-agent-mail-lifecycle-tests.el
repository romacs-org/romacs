;;; romacs-agent-mail-lifecycle-tests.el --- What the mail tools hold and let go -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a call of the mail tools takes, asks and leaves behind, also when it
;; fails, is withdrawn or outlives the daemon it asked.  No daemon runs and no
;; mail is sent: the tests answer what was asked.  They refuse a session in use
;; (`romacs-mail-test-buffers--excursion').

;;; Code:

(require 'ert)
(require 'ert-x)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state)
  (require 'romacs-mail-buffer-test-support "mail/romacs-mail-buffer-test-support"))
(require 'romacs-agent)
(require 'romacs-mail-bridge)
(require 'romacs-mail-search)
(require 'romacs-mail-send)

(defvar romacs-mcp--deferred)

(defvar romacs-agent-mail-lifecycle-tests--asked nil
  "What the daemon was asked, newest first, each (METHOD PARAMS REPLY).")

(defvar romacs-agent-mail-lifecycle-tests--drafts nil
  "The buffers that became drafts, newest first.")

(defun romacs-agent-mail-lifecycle-tests--ask (method params &optional reply admit)
  "Note that METHOD was asked with PARAMS for REPLY, unless ADMIT withdraws it."
  (if (and admit (not (funcall admit)))
      (funcall reply nil (romacs-mail--error "withdrawn" "Withdrawn"))
    (push (list method params reply) romacs-agent-mail-lifecycle-tests--asked)))

(defun romacs-agent-mail-lifecycle-tests--end-drafts ()
  "Kill the drafts of a test."
  (dolist (draft romacs-agent-mail-lifecycle-tests--drafts)
    (when (buffer-live-p draft)
      (with-current-buffer draft (set-buffer-modified-p nil))
      (let ((kill-buffer-query-functions nil)) (kill-buffer draft)))))

(defmacro romacs-agent-mail-lifecycle-tests--with (accounts &rest body)
  "Run BODY with the mail ACCOUNTS and nothing of the session that runs it.
Its files go to `dir', a directory of its own."
  (declare (indent 1) (debug t))
  `(romacs-mail-test-buffers--excursion
     (ert-with-temp-directory dir
       :suffix "-rmail"
       (with-temp-buffer ; Neutral: a draft has hooks of its own, and a test would bind those.
         (let* ((process-environment (cons (concat "XDG_RUNTIME_DIR=" dir) process-environment))
                (romacs-mail-accounts ,accounts) (romacs-mail-saved-searches nil)
                (romacs-mail--conn nil) (romacs-agent-mail--free-slots nil)
                (romacs-mcp--active nil) (romacs-mcp--deferred nil)
                (romacs-agent-mail-lifecycle-tests--asked nil) (romacs-agent-mail-lifecycle-tests--drafts nil)
                (message-auto-save-directory nil) (inhibit-message t) (message-generate-new-buffers 'unsent)
                (message-mode-hook (cons (lambda () (push (current-buffer) romacs-agent-mail-lifecycle-tests--drafts))
                                         message-mode-hook)))
           (cl-letf (((symbol-function 'romacs-mail-request) #'romacs-agent-mail-lifecycle-tests--ask))
             ,@body))))))

(defconst romacs-agent-mail-lifecycle-tests--work
  '(("Work" :address "me@example.org" :name "Me" :smtp "smtp.example.org:587"))
  "An account that sends.")

(defun romacs-agent-mail-lifecycle-tests--call (name &rest arguments)
  "MCP's answer of the tool NAME to ARGUMENTS: JSON, (error TEXT), or deferred."
  (let ((answer (romacs-mcp--call (romacs-mcp--object "name" name "arguments" (apply #'romacs-mcp--object arguments)) t)))
    (if (consp answer) answer
      (let ((text (gethash "text" (aref (gethash "content" answer) 0))))
        (if (eq t (gethash "isError" answer)) (list 'error text) (json-parse-string text))))))

(defun romacs-agent-mail-lifecycle-tests--refused (name &rest arguments)
  "What the tool NAME says against ARGUMENTS, for which nothing is asked."
  (let ((answer (apply #'romacs-agent-mail-lifecycle-tests--call name arguments)))
    (should (eq 'error (car-safe answer)))
    (should-not romacs-agent-mail-lifecycle-tests--asked)
    (cadr answer)))

(defun romacs-agent-mail-lifecycle-tests--draft (file)
  "A draft of the user's, saved, with text and FILE, made for it, attached."
  (write-region "plan" nil file nil 'silent)
  (romacs-mail-compose "a@example.org" "Plans")
  (message-goto-body)
  (insert "As agreed.\n")
  (mml-attach-file file "text/plain" nil "attachment")
  (set-buffer-modified-p nil)
  (current-buffer))

(defun romacs-agent-mail-lifecycle-tests--state (draft)
  "All of DRAFT that a call that fails must leave as it was."
  (with-current-buffer draft
    (list (buffer-string) (buffer-modified-p) message-sent-message-via
          (append (romacs-agent-mail--compose-attachments draft) nil))))

(ert-deftest romacs-agent-mail-lifecycle-a-draft-is-sent-as-it-is-or-not-at-all ()
  "Whoever names a draft and other recipients is told so.  The draft's own got it."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let* ((draft (romacs-agent-mail-lifecycle-tests--draft (expand-file-name "plan.txt" dir))) (name (buffer-name draft))
           (before (romacs-agent-mail-lifecycle-tests--state draft)))
      (dolist (more `(("to" "b@example.org") ("cc" ["b@example.org"]) ("body" "Another.") ("mode" "compose")
                      ("quote" :false) ("message" "a@example.org") ("headers" ,(romacs-mcp--object "X-Note" "1"))))
        (dolist (dry '(nil ("dry_run" t)))
          (ert-info ((format "%S %S" more dry))
            (let ((why (apply #'romacs-agent-mail-lifecycle-tests--refused "mail_send" "draft" name (append more dry))))
              (should (string-match-p (format "\\bdraft\\b.*\\b%s\\b" (car more)) why)))
            (should (equal before (romacs-agent-mail-lifecycle-tests--state draft))))))
      (should-not (directory-files-recursively dir "\\.eml\\'"))
      ;; What is null was not given.
      (let ((sent (romacs-agent-mail-lifecycle-tests--call
                   "mail_send" "draft" name "to" :null "dry_run" t "instance" (gethash "instance" (romacs-mcp-identity)))))
        (should (equal '("dry_run" "a@example.org") (list (gethash "status" sent) (gethash "to" sent))))))))

(ert-deftest romacs-agent-mail-lifecycle-a-provider-s-servers-count-everywhere ()
  "What `mail_status' says an account can do, sending and syncing do."
  (let ((reads '("Reads" :address "reads@example.org" :imap "imap.example.org"))
        (able (lambda ()
                (let ((call (romacs-agent-mail-lifecycle-tests--call "mail_status")))
                  (pcase-dolist (`(,_ ,_ ,reply) (nreverse (cl-shiftf romacs-agent-mail-lifecycle-tests--asked nil)))
                    (funcall reply (romacs-mcp--object) nil))
                  (mapcar (lambda (account) (list (gethash "can_send" account) (gethash "can_sync" account)))
                          (gethash "accounts" (car (funcall (nth 1 call)))))))))
    (romacs-agent-mail-lifecycle-tests--with (list reads '("Gmail" :address "me@gmail.com" :provider gmail))
      (should (equal '((:false t) (t t)) (funcall able)))
      (dolist (from '(nil ("from" "Gmail")))
        (let ((sent (apply #'romacs-agent-mail-lifecycle-tests--call "mail_send" "to" "a@example.org" "dry_run" t from)))
          (should (hash-table-p sent))
          (should (equal "me@gmail.com" (gethash "from" sent)))))
      (let ((sync (romacs-agent-mail-lifecycle-tests--call "mail_sync")))
        (should (equal '("sync") (mapcar #'car romacs-agent-mail-lifecycle-tests--asked)))
        (funcall (nth 2 (car romacs-agent-mail-lifecycle-tests--asked)) (romacs-mcp--object) nil)
        (should (equal ["Reads" "Gmail"] (gethash "syncable_accounts" (car (funcall (nth 1 sync))))))))
    ;; Said to have none, an account has none.
    (romacs-agent-mail-lifecycle-tests--with '(("Gmail" :address "me@gmail.com" :provider gmail :smtp nil :imap nil))
      (should (equal '((:false :false)) (funcall able)))
      (should (string-search "no SMTP" (romacs-agent-mail-lifecycle-tests--refused
                                        "mail_send" "to" "a@example.org" "dry_run" t)))
      (should (equal "noop" (gethash "status" (romacs-agent-mail-lifecycle-tests--call "mail_sync"))))
      (should-not romacs-agent-mail-lifecycle-tests--asked))))

(defmacro romacs-agent-mail-lifecycle-tests--with-index (&rest body)
  "Run BODY with real requests to daemons that index one thread.
In it (connect READY) is a connection to a new one, which takes requests if
READY, and `written' has the messages it was sent, newest first."
  (declare (indent 0) (debug t))
  `(romacs-mail-test-buffers--excursion
     (let ((index (sqlite-open)) (request (symbol-function 'romacs-mail-request)) (pipes nil) (written nil))
       (unwind-protect
           (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
             (let ((romacs-mail-reconnect-functions nil) (romacs-mail--was-connected t))
               (sqlite-execute index "CREATE TABLE found (id, newest, subject, authors, total, unread, tags, attach, mail, mails)")
               (sqlite-execute index "INSERT INTO found VALUES (1, 1, 's', 'a', 1, 0, '', 0, 'a@example.org', '[\"a@example.org\"]')")
               (cl-letf (((symbol-function 'romacs-mail-request) request)
                         ((symbol-function 'romacs-agent-rpc-send) (lambda (_rpc message) (push message written))))
                 (cl-flet ((connect (ready)
                             (push (make-pipe-process :name "mail-daemon" :buffer nil :noquery t :sentinel #'ignore) pipes)
                             (setq romacs-mail--conn
                                   (romacs-mail--conn-make :rpc (romacs-agent-rpc-make (car pipes))
                                                           :index-path dir :db index :ready ready))))
                   ,@body))))
         (mapc #'delete-process pipes)
         (sqlite-close index)))))

(defun romacs-agent-mail-lifecycle-tests--find (conn message slot)
  "Answer MESSAGE, a search written on CONN, with rows kept in SLOT."
  (romacs-mail--receive
   conn (romacs-mcp--object "id" (gethash "id" message)
                            "result" (romacs-mcp--object "search" slot "from" "found" "mail" "mail" "mails" "mails"
                                                         "total" 1 "terms" [] "seen" "1.0000000000000001"))))

(ert-deftest romacs-agent-mail-lifecycle-a-search-slot-is-its-daemon-s-own ()
  "A daemon is never asked to replace rows that another one kept."
  (romacs-agent-mail-lifecycle-tests--with-index
    (cl-flet ((replaced () (mapcar (lambda (message) (gethash "replace" (gethash "params" message)))
                                   (cl-remove "search" written :key (lambda (message) (gethash "method" message)) :test-not #'equal)))
              (search () (romacs-agent-mail-lifecycle-tests--call "mail_search" "query" "plans"))
              (preview () (romacs-agent-mail-lifecycle-tests--call "mail_tag" "query" "plans" "action" "flag" "dry_run" t)))
      (let ((old (connect t)) (new nil))
        (search)
        (romacs-agent-mail-lifecycle-tests--find old (car written) 7)
        (preview)
        ;; Its rows can be replaced while nobody reads them, by whatever searches next.
        (should (equal '(7 nil) (replaced)))
        (romacs-agent-mail-lifecycle-tests--find old (car written) 7)
        ;; One is free and one still asked for as the daemon goes.
        (search) (search)
        (should (equal '(nil 7 7 nil) (replaced)))
        (romacs-agent-mail-lifecycle-tests--find old (car written) 8)
        (setq romacs-mail--conn nil written nil)
        (romacs-mail--teardown old nil)
        (setq new (connect nil))
        (search) (preview)
        (should-not written)
        (romacs-mail--ready new)
        (should (equal '(nil nil) (replaced)))
        (romacs-agent-mail-lifecycle-tests--find new (car written) 1)
        (search)
        (should (equal '(1 nil nil) (replaced)))))))

(ert-deftest romacs-agent-mail-lifecycle-every-message-named-is-tagged ()
  "`message' beside `messages' is one more of them, and not passed over."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (dolist (dry '(nil t))
      (cl-flet ((change (&rest arguments)
                  (setq romacs-agent-mail-lifecycle-tests--asked nil)
                  (apply #'romacs-agent-mail-lifecycle-tests--call "mail_tag" "action" "flag" "dry_run" (or dry :false) arguments)
                  (gethash "change" (nth 1 (car romacs-agent-mail-lifecycle-tests--asked))))
                (these (&rest names) (mapconcat (lambda (name) (romacs-mail-term 'id name)) names " or ")))
        (dolist (one '(("message" "a@example.org") ("message_id" "<a@example.org>")
                       ("message" "a@example.org" "message_id" "<a@example.org>")))
          (dolist (many '(["b@example.org"] ["b@example.org" "<a@example.org>"]))
            (ert-info ((format "%S %S" one many))
              (should (string-prefix-p (if dry (format "(%s)" (these "a@example.org" "b@example.org"))
                                         (these "a@example.org" "b@example.org"))
                                       (apply #'change "messages" many one)))))))
      (setq romacs-agent-mail-lifecycle-tests--asked nil)
      (dolist (wrong '(("message" "a@example.org" "message_id" "c@example.org") ("message" 3) ("message" " ")))
        (ert-info ((format "%S" wrong))
          (should (string-match-p "nothing was changed\\|search again"
                                 (apply #'romacs-agent-mail-lifecycle-tests--refused "mail_tag" "action" "flag"
                                        "dry_run" (or dry :false) "messages" ["b@example.org"] wrong))))))))

(ert-deftest romacs-agent-mail-lifecycle-a-draft-that-fails-is-not-left ()
  "What was composed for a call that fails or is quit goes with it, and no
question is asked of whoever sits there."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let ((noninteractive nil) (message-auto-save-directory dir) (asked nil)
          (text '("to" "a@example.org" "subject" "Plans" "body" "As agreed.")))
      ;; SMELL(test-stub): the question a session with a user asks, which a batch run cannot answer.
      (cl-letf (((symbol-function 'kill-buffer--possibly-save) (lambda (&rest _) (setq asked t))))
        (dolist (tool '(("mail_draft" "show" :false) ("mail_send" "dry_run" t) ("mail_send")))
          (dolist (how '(header quit))
            (ert-info ((format "%S by %s" tool how))
              (setq romacs-agent-mail-lifecycle-tests--drafts nil)
              (cl-letf* ((quoting (symbol-function 'mml-quote-region))
                         ((symbol-function 'mml-quote-region)
                          (lambda (&rest args) (if (eq how 'quit) (signal 'quit nil) (apply quoting args)))))
                (apply #'romacs-agent-mail-lifecycle-tests--refused (car tool)
                       (append (cdr tool) text (and (eq how 'header) (list "headers" (romacs-mcp--object "Bad Name" "x"))))))
              (should romacs-agent-mail-lifecycle-tests--drafts)
              (should-not (cl-some #'buffer-live-p romacs-agent-mail-lifecycle-tests--drafts))
              (should-not asked))))
        (should (hash-table-p (apply #'romacs-agent-mail-lifecycle-tests--call "mail_send" "dry_run" t text)))
        (should-not (cl-some #'buffer-live-p romacs-agent-mail-lifecycle-tests--drafts))
        (should-not asked)))))

(ert-deftest romacs-agent-mail-lifecycle-a-draft-is-made-anew ()
  "Where `message' would go on in a draft of the same name, a call makes its
own.  It neither writes in the user's nor ends it."
  (pcase-dolist (`(,naming . ,name) '((standard . "*mail message*") (nil . "*mail to a@example.org*")))
    (ert-info (name :prefix "Name: ")
      (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
        (let* ((mine (let ((message-generate-new-buffers (lambda (&rest _) (generate-new-buffer-name name))))
                       (romacs-agent-mail-lifecycle-tests--draft (expand-file-name "plan.txt" dir))))
               (message-generate-new-buffers naming)
               (before (romacs-agent-mail-lifecycle-tests--state mine))
               (bad (list "headers" (romacs-mcp--object "Bad Name" "x"))))
          (dolist (tool `(("mail_draft" "show" :false) ("mail_send" "dry_run" t) ("mail_draft" "show" :false ,@bad) ("mail_send" ,@bad)))
            (ert-info ((format "%S" tool))
              (let ((answer (apply #'romacs-agent-mail-lifecycle-tests--call (car tool) "to" "a@example.org" "subject" "Other" (cdr tool))))
                (should (eq (hash-table-p answer) (not (member "headers" tool)))))
              (should (buffer-live-p mine))
              (should (equal before (romacs-agent-mail-lifecycle-tests--state mine))))))))))

(ert-deftest romacs-agent-mail-lifecycle-a-draft-whose-mode-fails-is-not-left ()
  "What a user's hook ends is gone too, before `message' said which buffer it is."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let* ((file (expand-file-name "mail" dir))
           (mail (romacs-mcp--object "mail" "a@example.org" "path" file "body" "As agreed." "tags" [] "attachments" []))
           (message-mode-hook (append message-mode-hook (list (lambda () (error "No such mode"))))))
      (write-region "From: a@example.org\nTo: me@example.org\nSubject: Plans\n\nAs agreed.\n" nil file nil 'silent)
      (dolist (mode '("compose" "reply" "reply_all" "forward"))
        (ert-info (mode :prefix "Mode: ")
          (setq romacs-agent-mail-lifecycle-tests--drafts nil)
          (should (equal '(error "No such mode")
                         (should-error (romacs-agent-mail--build-compose mode (romacs-mcp--object "to" "a@example.org") mail))))
          (should (length= romacs-agent-mail-lifecycle-tests--drafts 1))
          (should-not (cl-some #'buffer-live-p romacs-agent-mail-lifecycle-tests--drafts)))))))

(defun romacs-agent-mail-lifecycle-tests--side-hook ()
  "A hook function that writes a draft to side@example.org, but not for its own."
  (let ((inside nil))
    (lambda ()
      (unless inside
        (setq inside t)
        (romacs-mail-compose "side@example.org" "Side")
        (message-goto-body)
        (insert "Not saved.")
        (setq inside nil)))))

(defun romacs-agent-mail-lifecycle-tests--live (address)
  "The live drafts to ADDRESS as (TEXT MODIFIED UNDO), UNDO if it can be undone."
  (cl-loop for draft in romacs-agent-mail-lifecycle-tests--drafts
           for said = (and (buffer-live-p draft) (romacs-agent-mail--compose-summary draft))
           when (and said (equal address (gethash "to" said)))
           collect (list (gethash "body" said) (buffer-modified-p draft)
                         (and (buffer-local-value 'buffer-undo-list draft) t))))

(ert-deftest romacs-agent-mail-lifecycle-a-draft-of-a-hook-is-another ()
  "Where a hook of the user's writes a draft as one is made for a call, the
call goes on with its own.  The hook's is left to the user, as is one saved
that `message' would go on in for it."
  (pcase-dolist (`(,hook . ,naming) '((message-setup-hook . unsent) (message-setup-hook . standard) (message-setup-hook . nil)
                                      (message-header-setup-hook . unsent) (message-mode-hook . unsent) (message-mode-hook . standard)))
    (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
      (let* ((name (if (eq naming 'standard) "*mail message*<9>" "*mail to side@example.org*"))
             (saved (let ((message-generate-new-buffers (lambda (&rest _) (generate-new-buffer-name name))))
                      (romacs-agent-mail-lifecycle-tests--draft (expand-file-name "plan.txt" dir))))
             (before (romacs-agent-mail-lifecycle-tests--state saved))
             (message-generate-new-buffers naming) (bad (list "headers" (romacs-mcp--object "Bad Name" "x"))))
        (cl-progv (list hook) (list (append (symbol-value hook) (list (romacs-agent-mail-lifecycle-tests--side-hook))))
          (dolist (tool `(("mail_send" "dry_run" t) ("mail_send" ,@bad) ("mail_draft" "show" :false)))
            (ert-info ((format "%S %S %S" hook naming tool))
              (setq romacs-agent-mail-lifecycle-tests--drafts nil)
              (let ((answer (apply #'romacs-agent-mail-lifecycle-tests--call (car tool) "to" "original@example.org" "body" "Mine." (cdr tool)))
                    (sides (romacs-agent-mail-lifecycle-tests--live "side@example.org")))
                (unless (member "headers" tool) (should (equal "original@example.org" (gethash "to" answer))))
                (should sides)
                (dolist (side sides) (should (equal '("Not saved." t t) side)))
                (should (equal (and (equal "mail_draft" (car tool)) '("Mine.\n"))
                               (mapcar #'car (romacs-agent-mail-lifecycle-tests--live "original@example.org"))))
                (when (equal "mail_draft" (car tool))
                  (should (eq #'romacs-mail-send-it
                              (buffer-local-value 'message-send-mail-function (get-buffer (gethash "draft" answer))))))
                (romacs-agent-mail-lifecycle-tests--end-drafts))
              (should (buffer-live-p saved))
              (should (equal before (romacs-agent-mail-lifecycle-tests--state saved)))))
          (setq romacs-agent-mail-lifecycle-tests--drafts (list saved)))))))

(ert-deftest romacs-agent-mail-lifecycle-an-answer-goes-to-whom-it-answers ()
  "Also where a hook of the user's writes to another as the answer is made."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let* ((file (expand-file-name "mail" dir)) (message-setup-hook (list (romacs-agent-mail-lifecycle-tests--side-hook)))
           (mail (romacs-mcp--object "mail" "a@example.org" "path" file "body" "As agreed." "tags" [] "attachments" [])))
      (write-region "From: original@example.org\nTo: me@example.org\nSubject: Plans\n\nAs agreed.\n" nil file nil 'silent)
      (pcase-dolist (`(,mode ,to ,subject) '(("reply" "original@example.org" "Re: Plans") ("reply_all" "original@example.org" "Re: Plans")
                                             ("forward" :null "[original@example.org] Plans")))
        (ert-info (mode :prefix "Mode: ")
          (let ((said (romacs-agent-mail--compose-summary
                       (romacs-agent-mail--build-compose mode (romacs-mcp--object "body" "Mine.") mail))))
            (should (equal (list to subject) (list (gethash "to" said) (gethash "subject" said))))
            (should (equal '(("Not saved." t t)) (romacs-agent-mail-lifecycle-tests--live "side@example.org")))
            (romacs-agent-mail-lifecycle-tests--end-drafts)))))))

(defun romacs-agent-mail-lifecycle-tests--saved (dir)
  "A saved draft in DIR that `message' goes on in where it goes on in any.
It is not current: a hook with a value of its own there could not be bound."
  (let ((message-generate-new-buffers (lambda (&rest _) (generate-new-buffer-name "*mail message*<9>"))))
    (save-window-excursion (romacs-agent-mail-lifecycle-tests--draft (expand-file-name "plan.txt" dir)))))

(defun romacs-agent-mail-lifecycle-tests--stray (to value)
  "A function that goes to the buffer TO, does not come back, and says VALUE."
  (lambda (&rest _) (set-buffer to) value))

(defun romacs-agent-mail-lifecycle-tests--wire (&rest arguments)
  "The text the daemon is asked to send as `mail_send' is called with ARGUMENTS.
It is asked for nothing else, and says that it went."
  (setq romacs-agent-mail-lifecycle-tests--asked nil)
  (let ((call (apply #'romacs-agent-mail-lifecycle-tests--call "mail_send" arguments)))
    (should (equal '("send") (mapcar #'car romacs-agent-mail-lifecycle-tests--asked)))
    (pcase-let ((`(,_ ,params ,reply) (pop romacs-agent-mail-lifecycle-tests--asked)))
      (should (equal "me@example.org" (gethash "from" params)))
      (prog1 (with-temp-buffer (insert-file-contents (gethash "path" params)) (buffer-string))
        (delete-file (gethash "path" params))
        (funcall reply (romacs-mcp--object "message_id" "<sent@example.org>") nil)
        (should (equal "sent" (gethash "status" (car (funcall (nth 1 call))))))))))

(defconst romacs-agent-mail-lifecycle-tests--mail '("to" "original@example.org" "subject" "Mine" "body" "My words.")
  "What a mail is composed of.")

(ert-deftest romacs-agent-mail-lifecycle-a-draft-of-an-option-is-another ()
  "What a user has `message' call for a text can go elsewhere, as a hook can."
  (pcase-dolist (`(,option ,value . ,modes) '((message-default-headers "X-Note: 1\n" "compose" "reply") (message-signature "Me." "compose" "forward")
                                              (message-alternative-emails nil "reply" "reply_all") (message-cite-function nil "reply" "reply_all")
                                              (message-citation-line-function nil "reply") (message-user-organization "Us" "compose")
                                              (x-note "1" "compose") (message-signature-setup-hook nil "compose")))
    (dolist (mode modes)
      (ert-info ((format "%s %s" option mode))
        (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
          (let* ((saved (romacs-agent-mail-lifecycle-tests--saved dir)) (before (romacs-agent-mail-lifecycle-tests--state saved))
                 (file (expand-file-name "mail" dir))
                 (mail (romacs-mcp--object "mail" "a@example.org" "path" file "body" "As agreed." "tags" [] "attachments" []))
                 (stray (romacs-agent-mail-lifecycle-tests--stray saved value)) (message-generate-headers-first t)
                 (message-required-mail-headers `(Organization ,@(when (eq option 'x-note) `((X-Note . ,stray))) ,@message-required-mail-headers)))
            (write-region "From: original@example.org\nTo: me@example.org\nSubject: Plans\n\nAs agreed.\n" nil file nil 'silent)
            (cl-progv (list option) (list stray)
              (let ((said (romacs-agent-mail--compose-summary
                           (romacs-agent-mail--build-compose
                            mode (if (equal mode "compose") (romacs-mcp--object "to" "original@example.org") (romacs-mcp--object)) mail))))
                (should (equal (if (equal mode "forward") :null "original@example.org") (gethash "to" said)))))
            (should (equal before (romacs-agent-mail-lifecycle-tests--state saved)))))))))

(ert-deftest romacs-agent-mail-lifecycle-a-draft-sent-by-hand-is-that-one ()
  "Also where a hook goes to another as it is sent."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let* ((saved (romacs-agent-mail-lifecycle-tests--saved dir)) (before (romacs-agent-mail-lifecycle-tests--state saved))
           (draft (romacs-agent-mail--build-compose "compose" (romacs-mcp--object "to" "original@example.org" "body" "My words."))) (sent nil))
      (with-current-buffer draft
        (add-hook 'message-send-hook (romacs-agent-mail-lifecycle-tests--stray saved nil) nil t)
        (setq-local message-send-mail-function (lambda () (push (buffer-string) sent)))
        (message-send))
      (should (length= sent 1))
      (should (string-search "\nMy words.\n" (car sent)))
      (should (equal before (romacs-agent-mail-lifecycle-tests--state saved))))))

(ert-deftest romacs-agent-mail-lifecycle-a-text-from-a-form-is-the-draft-s ()
  "A signature that is a form to evaluate, and what makes an answer's subject,
can go elsewhere too.  So can the mode of a draft that comes back unsent."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let* ((saved (romacs-agent-mail-lifecycle-tests--saved dir)) (before (romacs-agent-mail-lifecycle-tests--state saved))
           (file (expand-file-name "mail" dir)))
      (let* ((message-signature `(progn (set-buffer ,saved) "Me, signed."))
             (draft (romacs-agent-mail--build-compose "compose" (romacs-mcp--object "to" "original@example.org"))))
        (should (string-suffix-p "-- \nMe, signed.\n" (with-current-buffer draft (buffer-string)))))
      (write-region "From: original@example.org\nTo: me@example.org\nSubject: Plans\n\nAs agreed.\n" nil file nil 'silent)
      (let* ((message-simplify-subject-functions (list (lambda (subject) (set-buffer saved) subject)))
             (message-indent-citation-function (romacs-agent-mail-lifecycle-tests--stray saved nil))
             (said (romacs-agent-mail--compose-summary
                    (romacs-agent-mail--build-compose "reply" (romacs-mcp--object) (romacs-mcp--object "mail" "o@example.org" "path" file "tags" [])))))
        (should (equal '("original@example.org" "Re: Plans") (list (gethash "to" said) (gethash "subject" said))))
        (should (string-search "original@example.org writes:" (gethash "body" said))))
      (let* ((message-mode-hook (append message-mode-hook (list (romacs-agent-mail-lifecycle-tests--stray saved nil))))
             (mml-mode-hook (romacs-agent-mail-lifecycle-tests--stray saved nil))
             (back (romacs-mail-send--reopen-draft (concat "To: b@example.org\n" mail-header-separator "\nUnsent.") nil "Refused" "Refused")))
        (should (string-suffix-p "Unsent." (with-current-buffer back (buffer-string)))))
      (should (equal before (romacs-agent-mail-lifecycle-tests--state saved))))))

(ert-deftest romacs-agent-mail-lifecycle-a-draft-sent-by-hand-is-noted-in-itself ()
  "What is kept of it for a retry and a restart is, whatever hook runs before."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let ((saved (romacs-agent-mail-lifecycle-tests--saved dir))
          (draft (romacs-agent-mail--build-compose "compose" (romacs-mcp--object "to" "original@example.org" "body" "My words."))))
      (with-current-buffer draft
        (dolist (hook '(message-send-hook message-sent-hook))
          (add-hook hook (romacs-agent-mail-lifecycle-tests--stray saved nil) -95 t))
        (setq-local message-send-mail-function #'always)
        (message-send)
        (should (eq draft (car message-romacs-mail-pending-draft)))
        (should (string-search "My words." (cdr message-romacs-mail-pending-draft)))
        (should (local-variable-p 'warm-restart-text-elsewhere)))
      (with-current-buffer saved
        (should-not message-romacs-mail-pending-draft)
        (should-not (local-variable-p 'warm-restart-text-elsewhere))))))

(ert-deftest romacs-agent-mail-lifecycle-the-last-hook-changes-no-way ()
  "What `message-header-hook' leaves is held to what a mail must be."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let ((message-header-hook (list (lambda () (goto-char (point-min)) (insert "X-Message-SMTP-Method: smtp localhost 1\n")))))
      (should-not (string-search "SMTP-Method" (apply #'romacs-agent-mail-lifecycle-tests--wire romacs-agent-mail-lifecycle-tests--mail))))
    (let ((message-header-hook (list (lambda () (message-remove-header "To")))))
      (dolist (dry '(t :false))
        (should (string-search "no recipients" (apply #'romacs-agent-mail-lifecycle-tests--refused "mail_send" "dry_run" dry
                                                      romacs-agent-mail-lifecycle-tests--mail)))))
    (should-not (directory-files-recursively dir "\\.eml\\'"))))

(ert-deftest romacs-agent-mail-lifecycle-what-is-sent-is-what-was-composed ()
  "A hook that goes to another draft as a mail is encoded, or writes one, has
neither that sent nor this one twice, and a dry run asks the daemon nothing."
  (pcase-dolist (`(,hook ,how) '((message-send-hook stray) (message-send-hook side) (message-mode-hook side)))
    (ert-info ((format "%s %s" hook how))
      (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
        (let* ((saved (romacs-agent-mail-lifecycle-tests--saved dir)) (before (romacs-agent-mail-lifecycle-tests--state saved))
               (message-generate-new-buffers 'standard))
          (cl-progv (list hook) (list (append (symbol-value hook)
                                              (list (if (eq how 'side) (romacs-agent-mail-lifecycle-tests--side-hook)
                                                      (romacs-agent-mail-lifecycle-tests--stray saved nil)))))
            (let ((dry (apply #'romacs-agent-mail-lifecycle-tests--call "mail_send" "dry_run" t romacs-agent-mail-lifecycle-tests--mail)))
              (should-not romacs-agent-mail-lifecycle-tests--asked)
              (should (equal '("dry_run" "original@example.org") (list (gethash "status" dry) (gethash "to" dry)))))
            (let ((wire (apply #'romacs-agent-mail-lifecycle-tests--wire romacs-agent-mail-lifecycle-tests--mail)))
              (should (string-match-p "^To: original@example\\.org$" wire))
              (should (string-search "\nMy words.\n" wire))
              (should-not (string-match-p "side@example\\|As agreed\\|Not saved" wire))))
          (should (equal before (romacs-agent-mail-lifecycle-tests--state saved))))))))

(ert-deftest romacs-agent-mail-lifecycle-only-the-daemon-sends ()
  "No header or option has a mail sent another way, on a dry run least of all."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let* ((method "X-Message-SMTP-Method") (server "smtp localhost 1") (sent nil) (draft (romacs-agent-mail-lifecycle-tests--saved dir))
           (before (romacs-agent-mail-lifecycle-tests--state draft)))
      ;; Nor is one left in a draft for the user to send so.
      (dolist (name (list method (downcase method)))
        (dolist (tool `(("mail_send" "dry_run" t ,@romacs-agent-mail-lifecycle-tests--mail) ("mail_draft" "show" :false ,@romacs-agent-mail-lifecycle-tests--mail)
                        ("mail_draft" "action" "update" "draft" ,(buffer-name draft))))
          (should (string-search name (apply #'romacs-agent-mail-lifecycle-tests--refused (car tool) "headers" (romacs-mcp--object name server) (cdr tool))))))
      (should (equal before (romacs-agent-mail-lifecycle-tests--state draft)))
      (dolist (way '(header server function))
        (ert-info ((symbol-name way) :prefix "Way: ")
          (let ((message-server-alist (and (eq way 'server) `(("me@example.org" . ,server))))
                (message-send-mail-real-function (and (eq way 'function) (lambda () (push (buffer-string) sent))))
                (name (buffer-name draft)))
            (when (eq way 'header) (with-current-buffer draft (message-add-header (concat method ": " server))))
            (should (equal "dry_run" (gethash "status" (romacs-agent-mail-lifecycle-tests--call "mail_send" "draft" name "dry_run" t))))
            (should-not romacs-agent-mail-lifecycle-tests--asked)
            (should-not (string-search method (romacs-agent-mail-lifecycle-tests--wire "draft" name)))
            (should-not sent)
            (setq draft (romacs-agent-mail-lifecycle-tests--saved dir))))))))

(ert-deftest romacs-agent-mail-lifecycle-encoding-is-not-sending ()
  "What is to be done once a mail went is not done for one encoded.  One that
a hook left without recipients is refused."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let* ((went 0) (message-sent-hook (list (lambda () (cl-incf went)))) (message-send-actions (list (lambda () (cl-incf went)))))
      (should (hash-table-p (apply #'romacs-agent-mail-lifecycle-tests--call "mail_send" "dry_run" t romacs-agent-mail-lifecycle-tests--mail)))
      (should (zerop went)))
    (dolist (how '(removed blank))
      (let ((message-send-hook (list (lambda ()
                                       (save-excursion
                                         (save-restriction
                                           (message-narrow-to-headers)
                                           (message-remove-header "To")
                                           (when (eq how 'blank) (goto-char (point-max)) (insert "To: \n"))))))))
        (dolist (dry '(("dry_run" t) nil))
          (ert-info ((format "%s %S" how dry))
            (should (string-search "no recipients" (apply #'romacs-agent-mail-lifecycle-tests--refused "mail_send"
                                                          (append dry romacs-agent-mail-lifecycle-tests--mail))))))))
    (should-not (cl-some #'buffer-live-p romacs-agent-mail-lifecycle-tests--drafts))
    (should-not (directory-files-recursively dir "\\.eml\\'"))))

(ert-deftest romacs-agent-mail-lifecycle-a-mail-is-encrypted-to-its-own-recipients ()
  "To them all, whatever draft a hook goes to, but not where a Bcc would show
or a part asks for it that is not all of it."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let* ((saved (romacs-agent-mail-lifecycle-tests--saved dir)) (keyed nil)
           (key (lambda (how) (lambda (&rest _) (push (list how (message-options-get 'message-sender) (message-options-get 'message-recipients)) keyed)
                                (goto-char (point-min)) (insert "Content-Type: text/x-keyed\n\n"))))
           (mml-encrypt-alist `(("pgpmime" ,(funcall key 'encrypt) list))) (mml-sign-alist `(("pgpmime" ,(funcall key 'sign) list)))
           (message-send-hook (list (romacs-agent-mail-lifecycle-tests--stray saved nil))))
      (pcase-dolist (`(,how . ,more) '((encrypt "encrypt" t "cc" "b@example.org") (sign "sign" t "bcc" "b@example.org")))
        (setq keyed nil)
        (should (string-search "text/x-keyed" (apply #'romacs-agent-mail-lifecycle-tests--wire (append more romacs-agent-mail-lifecycle-tests--mail))))
        (should (equal `((,how "me@example.org" "original@example.org, b@example.org")) keyed)))
      (setq keyed nil romacs-agent-mail-lifecycle-tests--asked nil)
      (should (string-search "Bcc" (apply #'romacs-agent-mail-lifecycle-tests--refused "mail_send" "encrypt" t "bcc" "b@example.org"
                                          romacs-agent-mail-lifecycle-tests--mail)))
      (with-current-buffer saved (goto-char (point-max)) (insert "<#secure method=pgpmime mode=encrypt>\n"))
      (dolist (dry '(t :false))
        (should (string-search "<#secure" (romacs-agent-mail-lifecycle-tests--refused "mail_send" "draft" (buffer-name saved) "dry_run" dry))))
      (should-not keyed))))

(ert-deftest romacs-agent-mail-lifecycle-a-mail-is-sent-whole ()
  "With its files, in one piece however large, and as `message' encodes it."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let ((plan (expand-file-name "plan.txt" dir)) (message-send-mail-partially-limit 10))
      (write-region "The plan.\n" nil plan nil 'silent)
      (let ((wire (romacs-agent-mail-lifecycle-tests--wire "to" "original@example.org" "bcc" "b@example.org" "subject" "Σχέδια" "body" "Καλημέρα."
                                                           "headers" (romacs-mcp--object "X-Note" "1") "attachments" (vector plan))))
        (dolist (part '("^To: original@example\\.org$" "^Bcc: b@example\\.org$" "^Subject: =\\?utf-8\\?" "^X-Note: 1$" "^Message-ID: <" "^Date: "
                        "^Content-Type: multipart/mixed" "filename=\"?plan\\.txt" "^Content-Type: text/plain"))
          (should (string-match-p part wire)))
        (should-not (string-match-p "message/partial\\|<#part\\|--text follows\\|[^[:ascii:]]" wire))))))

(ert-deftest romacs-agent-mail-lifecycle-an-edit-that-fails-changes-nothing ()
  "A draft is updated whole or left as the user has it."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let* ((plan (expand-file-name "plan.txt" dir)) (draft (romacs-agent-mail-lifecycle-tests--draft plan))
           (edit (list "action" "update" "draft" (buffer-name draft) "to" "b@example.org" "subject" "Other" "body" "Another.")))
      (dolist (modified '(nil t))
        (with-current-buffer draft (set-buffer-modified-p modified))
        (let ((before (romacs-agent-mail-lifecycle-tests--state draft)))
          (apply #'romacs-agent-mail-lifecycle-tests--refused "mail_draft" "headers" (romacs-mcp--object "Bad Name" "x") edit)
          (should (equal before (romacs-agent-mail-lifecycle-tests--state draft)))
          (cl-letf (((symbol-function 'mml-quote-region) (lambda (&rest _) (signal 'quit nil))))
            (apply #'romacs-agent-mail-lifecycle-tests--refused "mail_draft" edit))
          (should (equal before (romacs-agent-mail-lifecycle-tests--state draft)))))
      (let ((after (apply #'romacs-agent-mail-lifecycle-tests--call "mail_draft" edit)))
        (should (equal (list "b@example.org" "Other" (vector plan))
                       (mapcar (lambda (key) (gethash key after)) '("to" "subject" "attachments"))))))))

(ert-deftest romacs-agent-mail-lifecycle-a-draft-that-is-read-keeps-its-place ()
  "Whoever writes a draft finds the cursor where it was, whatever is asked of it."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let* ((draft (romacs-agent-mail-lifecycle-tests--draft (expand-file-name "plan.txt" dir))) (name (buffer-name draft))
           (at (with-current-buffer draft (message-goto-body) (forward-char 3) (point))))
      (dolist (tool `(("mail_status") ("mail_draft" "action" "list") ("mail_draft" "action" "get" "draft" ,name)
                      ("mail_send" "draft" ,name "dry_run" t)))
        (ert-info ((format "%S" tool))
          (should-not (eq 'error (car-safe (apply #'romacs-agent-mail-lifecycle-tests--call tool))))
          (pcase-dolist (`(,_ ,_ ,reply) (cl-shiftf romacs-agent-mail-lifecycle-tests--asked nil))
            (funcall reply (romacs-mcp--object) nil))
          (should (= at (with-current-buffer draft (point)))))))))

(defun romacs-agent-mail-lifecycle-tests--reply (method result)
  "Answer the last request, of METHOD, with RESULT."
  (let ((last (pop romacs-agent-mail-lifecycle-tests--asked)))
    (should (equal method (car last)))
    (funcall (nth 2 last) result nil)))

(ert-deftest romacs-agent-mail-lifecycle-a-search-given-up-opens-no-view ()
  "The answer to a call that was withdrawn, or came too late, shows nothing."
  (dolist (end '(wanted withdrawn late))
    (ert-info ((symbol-name end) :prefix "Call: ")
      (romacs-agent-mail-lifecycle-tests--with-index
        (let ((shown nil) (daemon (connect t)))
          (cl-letf (((symbol-function 'romacs-mail-search) (lambda (query) (push query shown)))
                    ((symbol-function 'romacs-display-buffer-beside) #'ignore))
            (let ((call (let ((romacs-agent-mail--rpc-timeout (if (eq end 'late) 0 30)))
                          (romacs-agent-mail-lifecycle-tests--call "mail_search" "query" "plans" "show" t))))
              (when (eq end 'withdrawn) (funcall (nth 4 call)))
              (romacs-agent-mail-lifecycle-tests--find daemon (car written) 7)
              (should (equal shown (and (eq end 'wanted) '("plans")))))))))))

(ert-deftest romacs-agent-mail-lifecycle-an-attachment-given-up-is-not-saved ()
  "Withdrawn before its message comes a call asks for no part.  Withdrawn
before the part comes it writes no file."
  (dolist (end '(wanted no-message no-part late))
    (ert-info ((symbol-name end) :prefix "Call: ")
      (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
        (let* ((part (expand-file-name "part" dir)) (saved (expand-file-name "saved/plan.txt" dir))
               (call (let ((romacs-agent-mail--rpc-timeout (if (eq end 'late) 0 30)))
                       (romacs-agent-mail-lifecycle-tests--call "mail_attachment" "message" "a@example.org" "save_to" saved))))
          (write-region "plan" nil part nil 'silent)
          (when (eq end 'no-message) (funcall (nth 4 call)))
          (romacs-agent-mail-lifecycle-tests--reply
           "show" (romacs-mcp--object "messages" (vector (romacs-mcp--object
                                                          "mail" "a@example.org" "digest" "d" "attachments"
                                                          (vector (romacs-mcp--object "part" 2 "name" "plan.txt" "type" "text/plain"))))))
          (if (memq end '(no-message late)) (should-not romacs-agent-mail-lifecycle-tests--asked)
            (when (eq end 'no-part) (funcall (nth 4 call)))
            (romacs-agent-mail-lifecycle-tests--reply "part" (romacs-mcp--object "path" part)))
          (should (eq (eq end 'wanted) (file-exists-p (file-name-directory saved))))
          (when (eq end 'wanted) (should (equal saved (gethash "path" (car (funcall (nth 1 call))))))))))))

(ert-deftest romacs-agent-mail-lifecycle-an-attachment-given-up-meanwhile-is-not-saved ()
  "A file call can wait, on another machine say, and the call end in it."
  (dolist (slow '(file-directory-p make-directory))
    (ert-info ((symbol-name slow) :prefix "Ends in: ")
      (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
        (let* ((part (expand-file-name "part" dir)) (saved (expand-file-name "saved/plan.txt" dir))
               (call (romacs-agent-mail-lifecycle-tests--call "mail_attachment" "message" "a@example.org" "save_to" saved))
               (file-name-handler-alist
                (cons (cons "/saved\\(?:/\\|\\'\\)"
                            (lambda (operation &rest arguments)
                              (when (eq operation slow) (funcall (nth 4 call)))
                              (let ((file-name-handler-alist nil)) (apply operation arguments))))
                      file-name-handler-alist)))
          (write-region "plan" nil part nil 'silent)
          (romacs-agent-mail-lifecycle-tests--reply
           "show" (romacs-mcp--object "messages" (vector (romacs-mcp--object
                                                          "mail" "a@example.org" "digest" "d" "attachments"
                                                          (vector (romacs-mcp--object "part" 2 "name" "plan.txt" "type" "text/plain"))))))
          (romacs-agent-mail-lifecycle-tests--reply "part" (romacs-mcp--object "path" part))
          (should-not (file-exists-p saved))
          ;; Too late rather than withdrawn, it is not said to be where it was not saved.
          (should-not (romacs-agent-mail--attachment-result "a@example.org" (romacs-mcp--object "part" 2) part saved nil 9 #'ignore))
          (when (eq slow 'file-directory-p) (should-not (file-exists-p (file-name-directory saved)))))))))

(ert-deftest romacs-agent-mail-lifecycle-an-account-has-the-folders-of-now ()
  "Mail that made a new folder since the folders were read is found by its account."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (dolist (arguments '(("mail_search") ("mail_tag" "action" "flag" "dry_run" t)))
      (let ((romacs-mail--folders '("Work/Inbox")) (romacs-mail--tags-asked 1) (romacs-mail--tags-read 1) (romacs-mail--tags-old 0)
            (romacs-mail-changed-functions '(romacs-mail--tags-changed)))
        (cl-flet ((ask () (apply #'romacs-agent-mail-lifecycle-tests--call (car arguments) "account" "Work" (cdr arguments)))
                  (asked () (pcase-let ((`(,method ,params) (pop romacs-agent-mail-lifecycle-tests--asked)))
                              (should (equal "search" method))
                              (or (gethash "query" params) (gethash "change" params)))))
          (ask)
          (should (string-search "folder:Work/Inbox" (asked)))
          (romacs-mail--handle-event "changed" (romacs-mcp--object))
          (ask)
          (should (equal '("tags") (mapcar #'car romacs-agent-mail-lifecycle-tests--asked)))
          (funcall (nth 2 (pop romacs-agent-mail-lifecycle-tests--asked))
                   (romacs-mcp--object "folders" ["Work/Inbox" "Work/New"]) nil)
          (should (string-search "folder:Work/Inbox or folder:Work/New" (asked))))))))

(ert-deftest romacs-agent-mail-lifecycle-folders-being-read-are-not-known-yet ()
  "Until the session's own reading of new folders ends, the old are not used:
not when mail changed meanwhile, nor when an earlier reading ends first."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (dolist (arguments '(("mail_search") ("mail_tag" "action" "flag" "dry_run" t)))
      (let ((romacs-mail--folders '("Work/Inbox")) (romacs-mail--tag-counts nil) (romacs-mail--tags-asked 1) (romacs-mail--tags-read 1) (romacs-mail--tags-old 0)
            (romacs-mail-tags-functions nil) (romacs-mail-changed-functions '(romacs-mail--tags-changed)) (tool nil))
        (cl-flet ((asks () (apply #'romacs-agent-mail-lifecycle-tests--call (car arguments) "account" "Work" (cdr arguments))
                    (pcase-let ((`(,method ,_ ,reply) (pop romacs-agent-mail-lifecycle-tests--asked))) (setq tool reply) method))
                  (changed () (romacs-mail--handle-event "changed" (romacs-mcp--object)))
                  (reading () (romacs-mail-known-tags) (nth 2 (pop romacs-agent-mail-lifecycle-tests--asked)))
                  (read-by (reply &rest folders) (funcall reply (romacs-mcp--object "tags" [] "folders" (vconcat folders)) nil)))
          (ert-info ((car arguments) :prefix "Tool: ")
            (changed)
            (let ((first (reading)))
              (should (equal "tags" (asks)))
              ;; It is read once, however often one looks.
              (should-not (reading))
              (changed)
              (let ((second (reading)))
                (read-by first "Work/Inbox")
                (should (equal "tags" (asks)))
                (read-by second "Work/Inbox" "Work/New")))
            (should (equal "search" (asks)))
            (should (equal '("Work/Inbox" "Work/New") (romacs-mail-known-folders)))
            (changed)
            (let ((last (reading)))
              (changed)
              (read-by last "Work/Inbox")
              (should (equal "tags" (asks)))
              ;; The tool's reading can be the session's too: then that one fails.
              (funcall (or (reading) tool) nil (romacs-mail--error "closed" "Closed"))
              (should (equal "tags" (asks)))
              (funcall tool nil (romacs-mail--error "closed" "Closed"))
              (should (reading)))))))))

(ert-deftest romacs-agent-mail-lifecycle-folders-read-earlier-do-not-replace-later-ones ()
  "Of two readings the later one's answer stays, whichever comes first.  One
that mail changed under is still shown, but not taken to be all."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (dolist (changed '(nil t))
      (let* ((romacs-mail--folders '("Work/Inbox")) (romacs-mail--tag-counts nil) (romacs-mail--tags-asked 0) (romacs-mail--tags-read 0) (romacs-mail--tags-old 0)
             (told 0) (romacs-mail-tags-functions (list (lambda () (cl-incf told))))
             (reading (lambda () (romacs-mail-tags-refresh) (nth 2 (pop romacs-agent-mail-lifecycle-tests--asked))))
             (answer (lambda (tag &rest folders)
                       (romacs-mcp--object "tags" (vector (romacs-mcp--object "tag" tag "threads" 1)) "folders" (vconcat folders))))
             (known (lambda () (list (mapcar #'car romacs-mail--tag-counts) romacs-mail--folders (romacs-mail-known-folders) told)))
             (first (funcall reading)) (second (funcall reading)) (new '("Work/Inbox" "Work/New")))
        (ert-info ((format "%S" changed) :prefix "Changed: ")
          (when changed (romacs-mail--tags-changed nil))
          (funcall second (apply answer "new" new) nil)
          (should (equal (list '("new") new (unless changed new) 1) (funcall known)))
          (funcall first (funcall answer "old" "Work/Inbox") nil)
          (should (equal (list '("new") new (unless changed new) 1) (funcall known))))))))

(ert-deftest romacs-agent-mail-lifecycle-the-folders-are-those-of-the-latest-reading ()
  "Of two readings the later one's answer stays, whichever comes first, also
where it is that there are none.  One that mail changed under is still shown,
but not taken to be all, whatever became of the other."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (dolist (new '(("Work/Inbox" "Work/New") nil))
      (dolist (changed '(nil t))
        (dolist (order '((second first) (first second) (failed second)))
          (let* ((romacs-mail--folders '("Work/Inbox")) (romacs-mail--tag-counts nil)
                 (romacs-mail--tags-asked 0) (romacs-mail--tags-read 0) (romacs-mail--tags-old 0)
                 (told 0) (romacs-mail-tags-functions (list (lambda () (cl-incf told))))
                 (reading (lambda () (romacs-mail-tags-refresh) (nth 2 (pop romacs-agent-mail-lifecycle-tests--asked))))
                 (answer (lambda (tag folders)
                           (romacs-mcp--object "tags" (vector (romacs-mcp--object "tag" tag "threads" 1)) "folders" (vconcat folders))))
                 (known (lambda () (list (mapcar #'car romacs-mail--tag-counts) romacs-mail--folders (romacs-mail-known-folders))))
                 (first (funcall reading)) (second (funcall reading)))
            (ert-info ((format "%S, changed %S, %S" new changed order) :prefix "Newer: ")
              (when changed (romacs-mail--tags-changed nil))
              (dolist (which order)
                (pcase which
                  ('second (funcall second (funcall answer "new" new) nil))
                  ('failed (funcall first nil (romacs-mail--error "closed" "Closed")))
                  (_ (funcall first (funcall answer "old" '("Work/Old")) nil)
                     (when (eq which (car order))
                       (should (equal (list '("old") '("Work/Old") (unless changed '("Work/Old"))) (funcall known)))))))
              (should (equal (list '("new") new (unless changed new)) (funcall known)))
              (should (= told (if (eq 'first (car order)) 2 1)))
              ;; What was read before mail changed is read anew, and only then.
              (romacs-mail-known-tags)
              (should (equal (and changed '("tags")) (mapcar #'car romacs-agent-mail-lifecycle-tests--asked)))
              (setq romacs-agent-mail-lifecycle-tests--asked nil))))))))

(ert-deftest romacs-agent-mail-lifecycle-a-read-keeps-to-its-size ()
  "Once the bodies of one answer are as long as they may be, the next is empty."
  (romacs-agent-mail-lifecycle-tests--with romacs-agent-mail-lifecycle-tests--work
    (let* ((long (make-string romacs-agent-mail--total-body-budget ?x))
           (call (romacs-agent-mail-lifecycle-tests--call "mail_read" "thread" "a@example.org" "max_body_chars" (* 2 (length long)))))
      (funcall (nth 2 (pop romacs-agent-mail-lifecycle-tests--asked))
               (romacs-mcp--object "messages" (vconcat (mapcar (lambda (body) (romacs-mcp--object "mail" "a@example.org" "body" body))
                                                               (list long "Second." "Third."))))
               nil)
      (let ((answer (car (funcall (nth 1 call)))))
        (should (equal '(3 :null) (list (gethash "total" answer) (gethash "next_offset" answer))))
        (should (equal `((,(length long) ,(length long) :false) (0 7 t) (0 6 t))
                       (mapcar (lambda (message) (list (length (gethash "body" message)) (gethash "body_length" message)
                                                       (gethash "body_truncated" message)))
                               (gethash "messages" answer))))))))

(provide 'romacs-agent-mail-lifecycle-tests)
;;; romacs-agent-mail-lifecycle-tests.el ends here
