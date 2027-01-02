;;; romacs-mail-api-compose.el --- Non-interactive compose, draft, and spool encoding -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Compose, reply, reply-all, forward, draft inspection/locking, recipient
;; allowlist policy, and non-interactive MIME/MML spool encoding for the
;; headless mail API, reusing `romacs-mail-send'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-rpc)
(require 'romacs-mail-api-core)
(require 'romacs-mail-api-query)

(declare-function romacs-mail-account-from "romacs-mail" (entry))
(declare-function romacs-mail-account-get "romacs-mail-bridge" (plist key &optional fallback))
(declare-function romacs-mail-compose "romacs-mail-send" (&optional to subject other-headers continue switch-function yank-action send-actions return-action))
(declare-function romacs-mail-reply "romacs-mail-send" (msg &optional all))
(declare-function romacs-mail-compose-forward "romacs-mail-send" (msg paths))
(declare-function romacs-mail-send-extract-from "romacs-mail-send" (buf))
(declare-function romacs-mail-send-spool-buffer "romacs-mail-send" (buf))
(declare-function romacs-mail-send-forget-failed "romacs-mail-send" (&optional buffer))
(declare-function romacs-mail-send-context "romacs-mail-send" (&optional buf))
(declare-function romacs-mail-address-sender "romacs-mail-address" (buffer))
(declare-function message-call-here "message" (function &rest arguments))
(declare-function message-run-hook "message" (hook))
(declare-function message-buffer-name "message" (type &optional to group))
(declare-function message-send-mail "message" (&optional _ send-function))
(declare-function message-fix-before-sending "message" ())
(declare-function mml-secure-is-encrypted-p "mml-sec" (&optional tag-present))
(declare-function message-goto-body "message" (&optional interactive))
(declare-function message-fetch-field "message" (header &optional not-all))
(declare-function message-replace-header "message" (header new-value &optional after force))
(declare-function message-remove-header "message" (header &optional is-regexp first reverse))
(declare-function message-narrow-to-headers "message" ())
(declare-function mml-attach-file "mml" (file &optional type description disposition))
(declare-function mml-quote-region "mml" (beg end))
(declare-function mml-read-tag "mml" ())
(declare-function mml-secure-message-sign-pgpmime "mml-sec" ())
(declare-function mml-secure-message-encrypt-pgpmime "mml-sec" (&optional dontsign))
(declare-function mm-default-file-type "mm-encode" (file))
(declare-function mail-header-parse-addresses "mail-parse" (string &optional noerror))

(defvar mail-header-separator)
(defvar mml-syntax-table)
(defvar message-generate-new-buffers)
(defvar message-mail-user-agent)
(defvar message-sent-message-via)
(defvar message-options)

(defvar romacs-mail-api--forward-paths nil
  "Attachment paths fetched for the message being forwarded.")

(defun romacs-mail-api--default-account ()
  "Return the first account that can send, else the first account."
  (require 'romacs-mail-bridge)
  (or (cl-find-if (lambda (e) (romacs-mail-account-get (cdr e) :smtp)) romacs-mail-accounts)
      (car romacs-mail-accounts)))

(defun romacs-mail-api--resolve-from (from-spec)
  "Resolve optional FROM-SPEC (account name or address) to an RFC 5322 From string."
  (cond
   ((or (null from-spec) (string-empty-p (string-trim from-spec)))
    (when-let* ((acc (romacs-mail-api--default-account)))
      (romacs-mail-account-from acc)))
   ((when-let* ((acc (romacs-mail-api-find-account from-spec romacs-mail-accounts)))
      (if (string-match-p "<[^>]+>" from-spec)
          (string-trim from-spec)
        (romacs-mail-account-from acc))))
   (t (user-error "Unknown sender account or address: %s" from-spec))))

(defun romacs-mail-api--join-addrs (arguments name)
  "Return comma-separated recipient string from ARGUMENTS field NAME, or nil."
  (when-let* ((items (romacs-mail-api-string-list arguments name)))
    (string-join items ", ")))

(defun romacs-mail-api--validate-attachments (paths)
  "Expand and validate every file path in PATHS is a readable regular file."
  (mapcar (lambda (path)
            (let ((abs (expand-file-name path)))
              (unless (and (file-regular-p abs) (file-readable-p abs))
                (user-error "Attachment file is not readable: %s" path))
              abs))
          paths))

(defun romacs-mail-api--header-value (value)
  "Flatten newlines in header VALUE so it cannot split the header block."
  (and value (replace-regexp-in-string "[\r\n]+[ \t]*" " " value)))

(defun romacs-mail-api--replace-or-remove-header (arguments key header)
  "Update HEADER from ARGUMENTS KEY: set value when nonempty, remove when empty."
  (let ((raw (gethash key arguments :absent)))
    (unless (eq raw :absent)
      (let ((joined (romacs-mail-api--join-addrs arguments key)))
        (save-excursion
          (if joined
              (message-replace-header header (romacs-mail-api--header-value joined))
            (save-restriction
              (message-narrow-to-headers)
              (message-remove-header header))))))))

(defun romacs-mail-api--apply-headers (arguments)
  "Apply explicit header overrides from ARGUMENTS in the current compose buffer."
  (when-let* ((from (romacs-mail-api-core-arg arguments "from")))
    (save-excursion (message-replace-header "From" (romacs-mail-api--header-value
                                                    (romacs-mail-api--resolve-from from)))))
  (romacs-mail-api--replace-or-remove-header arguments "to" "To")
  (romacs-mail-api--replace-or-remove-header arguments "cc" "Cc")
  (romacs-mail-api--replace-or-remove-header arguments "bcc" "Bcc")
  (when-let* ((subject (romacs-mail-api-core-arg arguments "subject")))
    (save-excursion (message-replace-header "Subject" (romacs-mail-api--header-value subject))))
  (when-let* ((extra (romacs-mail-api-core-arg arguments "headers")))
    (unless (hash-table-p extra)
      (user-error "headers must be a JSON object of header name to string value"))
    (maphash (lambda (k v)
               (unless (and (stringp k) (stringp v))
                 (user-error "Extra header %S must map to a string" k))
               (unless (string-match-p "\\`[A-Za-z0-9-]+\\'" k)
                 (user-error "Invalid extra header name %S" k))
               (when (string-equal-ignore-case k "X-Message-SMTP-Method")
                 (user-error "Header %s would send around Romacs's mail daemon: use from to choose an account" k))
               (save-excursion (message-replace-header k (romacs-mail-api--header-value v))))
             extra)))

(defun romacs-mail-api--insert-text (text)
  "Insert literal TEXT into the compose body, quoting any MML tags."
  (require 'mml)
  (let ((start (point)))
    (insert text)
    (mml-quote-region start (point))
    (unless (bolp) (insert "\n"))))

(defun romacs-mail-api--insert-body (mode body quote)
  "Insert BODY into the current compose buffer for MODE and QUOTE flag."
  (let ((reply (member mode '("reply" "reply_all"))))
    (unless (and reply quote)
      (message-goto-body)
      (when (or reply (and (equal mode "compose") (stringp body) (not (string-empty-p body))))
        (delete-region (point) (point-max))))
    (when (and (stringp body) (not (string-empty-p body)))
      (romacs-mail-api--insert-text body)
      (when (equal mode "forward") (insert "\n")))))

(defun romacs-mail-api--attach-files (paths)
  "Attach validated file PATHS as MML parts in the current compose buffer."
  (when paths
    (require 'mml)
    (require 'mm-encode)
    (save-excursion
      (goto-char (point-max))
      (unless (bolp) (insert "\n"))
      (dolist (path paths)
        (let ((ctype (or (mm-default-file-type path) "application/octet-stream")))
          (mml-attach-file path ctype nil "attachment"))))))

(defun romacs-mail-api--apply-crypto (arguments)
  "Insert MML PGP security directives when `sign' or `encrypt' is requested."
  (let ((sign (eq (romacs-mail-api-bool-arg arguments "sign") t))
        (encrypt (eq (romacs-mail-api-bool-arg arguments "encrypt") t)))
    (when (or sign encrypt)
      (require 'mml-sec)
      (cond (encrypt (mml-secure-message-encrypt-pgpmime (not sign)))
            (sign (mml-secure-message-sign-pgpmime))))))

(defun romacs-mail-api--compose-new (arguments)
  "Build a fresh compose buffer from ARGUMENTS without changing windows."
  (require 'romacs-mail-send)
  (let* ((to (romacs-mail-api--header-value (romacs-mail-api--join-addrs arguments "to")))
         (subject (romacs-mail-api--header-value (or (romacs-mail-api-core-arg arguments "subject") "")))
         (from (romacs-mail-api--header-value
                (romacs-mail-api--resolve-from (romacs-mail-api-core-arg arguments "from"))))
         (other (delq nil
                      (list (and from (cons "From" from))
                            (when-let* ((cc (romacs-mail-api--join-addrs arguments "cc")))
                              (cons "Cc" (romacs-mail-api--header-value cc)))
                            (when-let* ((bcc (romacs-mail-api--join-addrs arguments "bcc")))
                              (cons "Bcc" (romacs-mail-api--header-value bcc))))))
         (buf nil))
    (save-window-excursion
      (romacs-mail-compose to subject other)
      (setq buf (current-buffer)))
    buf))

(defun romacs-mail-api-kill-draft (buf &optional tick)
  "Kill the compose buffer BUF, if it lives, without asking.
With TICK, its `buffer-chars-modified-tick' once, only if unedited since."
  (when (and (buffer-live-p buf)
             (or (null tick) (eql tick (buffer-chars-modified-tick buf))))
    ;; Drafts have a file to be saved in, and a modified one would ask.
    (with-current-buffer buf (set-buffer-modified-p nil))
    (let ((kill-buffer-query-functions nil)) (kill-buffer buf))))

(defun romacs-mail-api--compose-in (draft mode arguments orig-msg)
  "Have `message' make the empty buffer DRAFT one of MODE.
It is to ARGUMENTS or answers ORIG-MSG.  No window changes."
  (unless (or orig-msg (not (member mode '("reply" "reply_all" "forward"))))
    (user-error "%s requires a target message or thread" mode))
  (let ((message-generate-new-buffers
         (lambda (&rest about)
           ;; What a hook writes meanwhile is a draft of its own, and a new one.
           (setq message-generate-new-buffers 'unsent)
           (with-current-buffer draft (rename-buffer (apply #'message-buffer-name about)))))
        (message-mail-user-agent nil)
        ;; A buffer that is there already would be shown in another window.
        (display-buffer-overriding-action '(display-buffer-same-window)))
    (save-window-excursion
      (pcase mode
        ("reply" (romacs-mail-reply orig-msg nil))
        ("reply_all" (romacs-mail-reply orig-msg t))
        ("forward" (romacs-mail-compose-forward orig-msg romacs-mail-api--forward-paths))
        ("compose" (set-buffer (romacs-mail-api--compose-new arguments)))
        (_ (user-error "Unknown compose mode %S; expected compose, reply, reply_all, or forward" mode)))
      (unless (eq (current-buffer) draft)
        (user-error "Another draft, %s, came in the way of this one; nothing was done" (buffer-name)))
      (unless (derived-mode-p 'message-mode)
        (user-error "The new draft is in `%s', not `message-mode', as a hook left it; nothing was done" major-mode)))))

(defun romacs-mail-api-build-compose (mode arguments &optional orig-msg)
  "Create a styled `message-mode' buffer for MODE, ARGUMENTS, and ORIG-MSG.
One that cannot be finished is killed."
  (require 'romacs-mail-send)
  (let ((attachments (romacs-mail-api--validate-attachments
                      (romacs-mail-api-string-list arguments "attachments")))
        (quote (not (eq (romacs-mail-api-bool-arg arguments "quote") :false)))
        (draft (generate-new-buffer "*unsent mail*")) (built nil))
    (unwind-protect
        (progn
          (romacs-mail-api--compose-in draft mode arguments orig-msg)
          (with-current-buffer draft
            (romacs-mail-api--apply-headers arguments)
            (romacs-mail-api--insert-body mode (romacs-mail-api-core-arg arguments "body") quote)
            (romacs-mail-api--attach-files attachments)
            (romacs-mail-api--apply-crypto arguments))
          (setq built draft))
      (unless built (romacs-mail-api-kill-draft draft)))))

(defun romacs-mail-api-compose-attachments (buf)
  "Return vector of attachment file paths found in MML tags of BUF."
  (require 'mml)
  (with-current-buffer buf
    (save-excursion
      (message-goto-body)
      (with-syntax-table mml-syntax-table
        (let ((case-fold-search t) files)
          (while (re-search-forward "<#part\\b" nil t)
            (goto-char (match-beginning 0))
            (let* ((tag (ignore-errors (mml-read-tag)))
                   (file (and tag (not (equal (cdr (assq 'nofile tag)) "yes"))
                              (cdr (assq 'filename tag)))))
              (if tag
                  (when (stringp file) (push file files))
                (forward-char 2))))
          (vconcat (nreverse files)))))))

(defun romacs-mail-api-header-field (name)
  "Fetch header NAME strictly from the current compose buffer's header block."
  (save-excursion
    (save-restriction
      (message-narrow-to-headers)
      (message-fetch-field name))))

(defun romacs-mail-api--summary-headers (&optional decode)
  "Return the headers a summary names of the mail in the current buffer.
With DECODE they are encoded there."
  (cl-loop for (key . missing) in '(("from" . :null) ("to" . :null) ("cc" . :null) ("bcc" . :null)
                                    ("subject" . "") ("in_reply_to" . :null))
           for value = (romacs-mail-api-header-field (string-replace "_" "-" key))
           append (list key (cond ((not value) missing)
                                  ((not decode) value)
                                  ((equal key "subject") (mail-decode-encoded-word-string value))
                                  (t (mail-decode-encoded-address-string value))))))

(defun romacs-mail-api-compose-summary (buf)
  "Return a structured JSON summary of compose buffer BUF."
  (require 'romacs-mail-send)
  (with-current-buffer buf
    (let* ((ctx (romacs-mail-send-context buf))
           (body (save-excursion
                   (message-goto-body)
                   (buffer-substring-no-properties (point) (point-max))))
           (trim-body (if (> (length body) 4000) (substring body 0 4000) body)))
      (apply
       #'romacs-rpc-object
       "draft" (buffer-name buf)
       "mode" (romacs-mail-api-core-normalize-mode (plist-get ctx :mode))
       (append (romacs-mail-api--summary-headers)
               (list "attachments" (romacs-mail-api-compose-attachments buf)
                     "body" trim-body
                     "body_truncated" (if (> (length body) 4000) t :false)))))))

(defun romacs-mail-api--recipient-addresses (buf)
  "Return deduplicated lowercase recipient addresses from To, Cc, and Bcc of BUF."
  (require 'mail-parse)
  (with-current-buffer buf
    (let ((seen (make-hash-table :test #'equal)) addrs)
      (dolist (hdr '("to" "cc" "bcc"))
        (when-let* ((val (romacs-mail-api-header-field hdr)))
          (dolist (pair (ignore-errors (mail-header-parse-addresses val)))
            (when (and (stringp (car pair)) (not (string-empty-p (car pair))))
              (let ((addr (downcase (car pair))))
                (unless (gethash addr seen)
                  (puthash addr t seen)
                  (push addr addrs)))))))
      (nreverse addrs))))

(defun romacs-mail-api--recipient-policy (buf)
  "Evaluate `ROMACS_MAIL_ALLOW_RCPT' against recipients of compose buffer BUF."
  (let ((env (getenv "ROMACS_MAIL_ALLOW_RCPT")))
    (if (null env)
        (romacs-rpc-object "allowed" t "allowlist_active" :false "refused" [])
      (let* ((allowed (delq nil
                            (mapcar (lambda (s)
                                      (let* ((p (car (ignore-errors (mail-header-parse-addresses s))))
                                             (a (string-trim (or (car-safe p) s) "[ \t<>]+" "[ \t<>]+")))
                                        (unless (string-empty-p a) (downcase a))))
                                    (split-string env ","))))
             (refused (cl-remove-if (lambda (addr) (member addr allowed))
                                    (romacs-mail-api--recipient-addresses buf))))
        (romacs-rpc-object
         "allowed" (if refused :false t)
         "allowlist_active" t
         "refused" (vconcat refused))))))

(defun romacs-mail-api--check-recipients ()
  "Refuse the mail in the current buffer unless it says to whom it goes."
  (unless (cl-some (lambda (header) (not (string-blank-p (or (romacs-mail-api-header-field header) "")))) '("to" "cc" "bcc"))
    (user-error "Message has no recipients (set To, Cc, or Bcc)")))

(defun romacs-mail-api--validate-before-send (buf &optional final)
  "Verify compose buffer BUF has at least one recipient and a valid sender account.
With FINAL it is the mail as it goes out, and must say itself whom it is from."
  (require 'romacs-mail-send)
  (require 'romacs-mail-bridge)
  (with-current-buffer buf
    (romacs-mail-api--check-recipients)
    (let ((from (if final (romacs-mail-address-sender buf) (romacs-mail-send-extract-from buf))))
      (when (or (null from) (string-empty-p from))
        (user-error "Message has no From address and no mail accounts are configured"))
      (when romacs-mail-accounts
        (let ((acc (romacs-mail-api-find-account from romacs-mail-accounts)))
          (unless acc
            (user-error "Sender %s does not match any configured account in romacs-mail-accounts" from))
          (unless (romacs-mail-account-get (cdr acc) :smtp)
            (user-error "Account %s has no SMTP server configured" (car acc)))))
      from)))

(defun romacs-mail-api--encode-message ()
  "Encode the text of the current buffer, a mail, and return how it goes out.
That is a plist of its :spool file, and of the :from, :headers of a summary
and recipient :policy that its headers say once every hook had them.
It is what `message-send' does up to where a mail is sent, and none of what
sends one or is done for one that went.  A question is refused as an error."
  (require 'mml-sec)
  (let* ((work (current-buffer)) (sent nil) (inhibit-message t) (message-generate-new-buffers 'unsent)
         (refuse (lambda (prompt &rest _) (user-error "%s" (string-trim prompt)))))
    (cl-letf (((symbol-function 'y-or-n-p) refuse) ((symbol-function 'yes-or-no-p) refuse)
              ((symbol-function 'read-multiple-choice) refuse))
      (message-call-here #'message-mode)
      (message-fix-before-sending)
      (message-run-hook 'message-send-hook)
      (when (and (mml-secure-is-encrypted-p 'anywhere) (not (mml-secure-is-encrypted-p)))
        (user-error "This message has a <#secure tag, but is not going to be encrypted"))
      (romacs-mail-api--check-recipients)
      (let ((message-options message-options))
        (message-send-mail
         nil (lambda ()
               (unless (buffer-live-p work) (error "The mail was killed as it was encoded"))
               ;; `message-header-hook' ran since.
               (save-restriction
                 (message-narrow-to-headers)
                 (message-remove-header "X-Message-SMTP-Method"))
               (setq sent (list :from (romacs-mail-api--validate-before-send (current-buffer) t)
                                :headers (romacs-mail-api--summary-headers t)
                                :policy (romacs-mail-api--recipient-policy (current-buffer))
                                :spool (romacs-mail-send-spool-buffer (current-buffer))))))))
    sent))

(defun romacs-mail-api-encode-to-spool (buf)
  "Encode compose buffer BUF non-interactively into a fresh spool file.
Leaves BUF untouched and returns a plist with :spool, :from, :size, :policy,
:replied-id, :summary, and :tick, when BUF had the text sent."
  (require 'romacs-mail-send)
  (romacs-mail-api--validate-before-send buf)
  (let* ((summary (romacs-mail-api-compose-summary buf))
         (replied-id (plist-get (romacs-mail-send-context buf) :replied-id))
         (tick (buffer-chars-modified-tick buf))
         (raw-text (with-current-buffer buf
                     (without-restriction (buffer-substring-no-properties (point-min) (point-max)))))
         (work (generate-new-buffer " *romacs-mail-api-encode*"))
         sent spool)
    (unwind-protect
        (with-current-buffer work
          (insert raw-text)
          (setq sent (romacs-mail-api--encode-message) spool (plist-get sent :spool)))
      (when (buffer-live-p work)
        ;; It has a file as any draft does, which would keep in clear what is encrypted.
        (with-current-buffer work (delete-auto-save-file-if-necessary t))
        (romacs-mail-api-kill-draft work)))
    (unless (and (stringp spool) (file-readable-p spool))
      (user-error "Failed to encode message to spool file"))
    (cl-loop for (key value) on (plist-get sent :headers) by #'cddr do (puthash key value summary))
    (list :spool spool :from (plist-get sent :from) :policy (plist-get sent :policy)
          :size (file-attribute-size (file-attributes spool))
          :replied-id replied-id :tick tick :summary summary)))

(defun romacs-mail-api-find-draft-buffer (name)
  "Return the live compose buffer named NAME, or signal `user-error'."
  (let ((buf (get-buffer name)))
    (unless (buffer-live-p buf)
      (user-error "No draft buffer named %S" name))
    (with-current-buffer buf
      (unless (derived-mode-p 'message-mode)
        (user-error "Buffer %S is not a mail compose buffer" name)))
    buf))

(defun romacs-mail-api--draft-sent-p (buf)
  "Non-nil when the draft BUF was sent, or is being sent, by whomever."
  (memq 'mail (buffer-local-value 'message-sent-message-via buf)))

(defun romacs-mail-api-claim-draft (buf)
  "Mark the draft BUF as sent, as Message does, or refuse to send it again."
  (when (romacs-mail-api--draft-sent-p buf)
    (user-error "Draft %S was sent already, or is being sent: not sent again" (buffer-name buf)))
  (with-current-buffer buf (push 'mail message-sent-message-via))
  (romacs-mail-send-forget-failed buf))

(defun romacs-mail-api-release-draft (buf)
  "Let the draft BUF, if it lives, be sent again: its message did not go."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      ;; This send's own mark: the user may have sent it too, when asked.
      (setq message-sent-message-via (cl-remove 'mail message-sent-message-via :count 1)))))

(defun romacs-mail-api-list-drafts ()
  "Return a vector of summaries for all live `message-mode' drafts not yet sent."
  (vconcat
   (cl-loop for buf in (buffer-list)
            when (and (buffer-live-p buf)
                      (not (string-prefix-p " " (buffer-name buf)))
                      (with-current-buffer buf (derived-mode-p 'message-mode))
                      (not (romacs-mail-api--draft-sent-p buf)))
            collect (romacs-mail-api-compose-summary buf))))

(defun romacs-mail-api--extract-mml-parts ()
  "Extract and remove existing MML `<#part ...><#/part>' blocks from body."
  (require 'mml)
  (let ((case-fold-search t) parts)
    (save-excursion
      (message-goto-body)
      (with-syntax-table mml-syntax-table
        (while (re-search-forward "^<#part\\b" nil t)
          (let ((beg (match-beginning 0)))
            (goto-char beg)
            (if (and (ignore-errors (mml-read-tag))
                     (re-search-forward "<#/part>[ \t]*\n?" nil t))
                (progn
                  (push (buffer-substring-no-properties beg (point)) parts)
                  (delete-region beg (point)))
              (goto-char (+ beg 2)))))))
    (nreverse parts)))

(defun romacs-mail-api--extract-mml-secure ()
  "Extract and remove any leading `<#secure ...>' line from the body."
  (save-excursion
    (message-goto-body)
    (when (re-search-forward "^<#secure\\b[^>]*>[ \t]*\n?" nil t)
      (prog1 (match-string-no-properties 0)
        (delete-region (match-beginning 0) (match-end 0))))))

(defun romacs-mail-api-update-draft (buf arguments)
  "Update headers, body, attachments, or crypto directives on draft BUF.
Preserves existing attachments unless `attachments' is explicitly passed.
An update that fails leaves BUF as it was."
  (let* ((has-atts (not (eq (gethash "attachments" arguments :absent) :absent)))
         (attachments (and has-atts
                           (romacs-mail-api--validate-attachments
                            (romacs-mail-api-string-list arguments "attachments"))))
         (body (romacs-mail-api-core-arg arguments "body")))
    (with-current-buffer buf
      (atomic-change-group
        (romacs-mail-api--apply-headers arguments)
        (let ((kept-parts (romacs-mail-api--extract-mml-parts))
              (kept-secure (romacs-mail-api--extract-mml-secure)))
          (when (stringp body)
            (message-goto-body)
            (delete-region (point) (point-max))
            (unless (string-empty-p body)
              (romacs-mail-api--insert-text body)))
          (when kept-secure
            (save-excursion (message-goto-body) (insert kept-secure)))
          (if has-atts
              (romacs-mail-api--attach-files attachments)
            (when kept-parts
              (save-excursion
                (goto-char (point-max))
                (unless (bolp) (insert "\n"))
                (dolist (p kept-parts) (insert p))))))
        (romacs-mail-api--apply-crypto arguments))))
  (romacs-mail-api-compose-summary buf))

(defun romacs-mail-api-discard-draft (name)
  "Kill live draft buffer NAME and return confirmation JSON object."
  (romacs-mail-api-kill-draft (romacs-mail-api-find-draft-buffer name))
  (romacs-rpc-object "status" "discarded" "draft" name))

(provide 'romacs-mail-api-compose)
;;; romacs-mail-api-compose.el ends here
