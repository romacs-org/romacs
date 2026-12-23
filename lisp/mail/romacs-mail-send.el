;;; romacs-mail-send.el --- Mail composition and async spool sending -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Compose, reply, and forward built on GNU `message.el' (keeping
;; `message-send-hook' and MML signing intact), plus `romacs-mail-user-agent'
;; and non-blocking spool delivery via the `romacs-mail' daemon's `send'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'face-remap)
(require 'keymap-popup)
(require 'mail-extr)
(require 'mail-parse)
(require 'mail-utils)
(require 'rfc2047)
(require 'sendmail)
(require 'message)
(require 'romacs-key-hint)
(require 'romacs-mail)
(require 'romacs-mail-find)
(require 'romacs-mail-message)

(declare-function mml-attach-file "mml" (file &optional type description disposition))
(declare-function mml-secure-message-sign-pgpmime "mml-sec" ())
(declare-function mml-secure-message-encrypt-pgpmime "mml-sec" (&optional dontsign))

(defvar gnus-message-archive-group)

(defvar-local message-romacs-mail-pending-draft nil
  "Pre-encoding text of this message, captured before `message-send-hook' runs.
Named as `message-romacs-mail-replied-id', to reach the send buffer too.")

(defvar romacs-mail-send--last-failed nil
  "Plist (:spool PATH :from ADDR :draft TEXT) of the last failed send.
Its :buffer is the draft reopened for it, and its :unconfirmed is non-nil
when the server may have the message.  Gone once either is sent again.")

(defvar-local romacs-mail-send--kind 'compose
  "Composition kind: `compose', `reply', `reply-all', or `forward'.")

(defvar-local message-romacs-mail-replied-id nil
  "Message-ID to tag as replied after successful delivery.
The `message-' prefix lets `message-clone-locals' carry it to the send buffer.")

(defvar-local romacs-mail-send--sep-overlay nil
  "Overlay styling `mail-header-separator' as a subtle horizontal divider.")

(defvar-local romacs-mail-send--folded-headers nil
  "Overlay folding threading headers (`In-Reply-To', `References'), or nil.")

(defvar-local romacs-mail-send--headers-expanded nil
  "Non-nil when folded threading headers are expanded in this compose buffer.")

(defvar-local romacs-mail-send--folded-quotes nil
  "Overlays folding nested (`>>') quote blocks in this compose buffer.")

(defvar-local romacs-mail-send--quotes-expanded t
  "Non-nil when nested (`>>') quotes are expanded in this compose buffer.")

(declare-function flyspell-mode "flyspell" (&optional arg))
(defvar flyspell-exclude-faces)

(defconst romacs-mail-send--header-hints
  '(message-send-and-exit mml-attach-file message-kill-buffer
    (romacs-mail-compose-minor-mode-map-popup . "help"))
  "Commands the compose header line names as space permits, in order.")

(defconst romacs-mail-send--face-remaps
  '((message-header-name . romacs-mail-header-label)
    (message-header-to . romacs-mail-header-value)
    (message-header-cc . romacs-mail-header-value)
    (message-header-subject . (romacs-mail-subject-unread romacs-mail-subject))
    (message-header-other . romacs-mail-muted)
    (message-header-xheader . romacs-mail-muted)
    (message-separator . romacs-mail-rail)
    (message-cited-text-1 . romacs-mail-quoted)
    (message-cited-text-2 . romacs-mail-quoted-deep)
    (message-cited-text-3 . romacs-mail-quoted-3)
    (message-cited-text-4 . romacs-mail-quoted-3)
    (gnus-signature . romacs-mail-context))
  "Face remappings aligning `message-mode' buffers with `romacs-mail-show'.")

(defconst romacs-mail-send--body-keywords
  '(("^\\([ \t]*>[ \t]*\\)\\(?:[^>\n]\\|$\\)" 1 'romacs-mail-quote-rail-1 t)
    ("^\\([ \t]*>[ \t]*>[ \t]*\\)\\(?:[^>\n]\\|$\\)" 1 'romacs-mail-quote-rail-2 t)
    ("^\\([ \t]*>[ \t]*>[ \t]*\\(?:>[ \t]*\\)+\\)" 1 'romacs-mail-quote-rail-3 t)
    ("^[^>\n].*\\(?:writes\\|wrote\\):[ \t]*$" 0 'romacs-mail-muted t))
  "Font-lock rules matching `romacs-mail-show' quote markers and attributions.")

;;;###autoload
(define-mail-user-agent 'romacs-mail-user-agent
  'romacs-mail-compose
  'message-send-and-exit
  'message-kill-buffer
  'message-send-hook)

;;; Pure account matching helpers

(defun romacs-mail-send--header-addresses (header-values)
  "Extract lowercase bare addresses from HEADER-VALUES."
  (let ((addrs nil))
    (dolist (val header-values)
      (when (and (stringp val) (not (string-empty-p (string-trim val))))
        (dolist (pair (mail-header-parse-addresses val))
          (when (and (stringp (car pair)) (not (string-empty-p (car pair))))
            (push (downcase (car pair)) addrs)))))
    (nreverse addrs)))

(defun romacs-mail-send--find-account (addrs accounts)
  "Return the first entry in ACCOUNTS whose `:address' appears in ADDRS."
  (cl-find-if (lambda (entry)
                (let ((addr (plist-get (cdr entry) :address)))
                  (and (stringp addr) (member (downcase addr) addrs))))
              accounts))

(defun romacs-mail-send--match-account (header-values accounts &optional fallback-values)
  "Match an account in ACCOUNTS from HEADER-VALUES, FALLBACK-VALUES, or first."
  (or (romacs-mail-send--find-account
       (romacs-mail-send--header-addresses header-values) accounts)
      (and fallback-values
           (romacs-mail-send--find-account
            (romacs-mail-send--header-addresses fallback-values) accounts))
      (car accounts)))

(defun romacs-mail-send--dont-reply-regexp (accounts)
  "Return a `message-dont-reply-to-names' regexp covering all ACCOUNTS."
  (let* ((addrs (delq nil (mapcar (lambda (e) (plist-get (cdr e) :address)) accounts)))
         (own (and addrs (regexp-opt addrs))))
    (cond
     ((and own (stringp message-dont-reply-to-names))
      (concat "\\(?:" message-dont-reply-to-names "\\)\\|\\(?:" own "\\)"))
     (own own)
     (t message-dont-reply-to-names))))

(defun romacs-mail-send--pick-from (&optional prompt-p)
  "Pick a `From' header string from `romacs-mail-accounts', or nil.
Prompts when PROMPT-P is non-nil and more than one account is configured."
  (when romacs-mail-accounts
    (let ((choices (mapcar #'romacs-mail-account-from romacs-mail-accounts)))
      (if (and prompt-p (> (length choices) 1))
          (completing-read "From: " choices nil nil nil nil (car choices))
        (car choices)))))

;;; Original message preparation for message.el reply/forward

(defun romacs-mail-send--insert-headers (path)
  "Insert the decoded headers of the message file PATH and a blank line.
Signal `user-error' when it is not there: a view has not all headers."
  (condition-case nil
      (insert-file-contents path)
    (error (user-error "The message's file is not there: look again")))
  (goto-char (point-min))
  (while (search-forward "\r\n" nil t)
    (replace-match "\n" t t))
  (goto-char (point-min))
  (delete-region (if (search-forward "\n\n" nil t) (point) (point-max)) (point-max))
  (rfc2047-decode-region (point-min) (point-max))
  (dolist (hdr '("Content-Type" "Content-Transfer-Encoding" "MIME-Version"))
    (message-remove-header hdr))
  (goto-char (point-max))
  (unless (string-suffix-p "\n\n" (buffer-string))
    (insert "\n\n")))

(defun romacs-mail-send--prepare-original (msg)
  "Create a temporary buffer holding MSG with decoded headers and body."
  ;; Headers first: marking the mail read renames its file at any time.
  (let* ((headers (with-temp-buffer
                    (romacs-mail-send--insert-headers (gethash "path" msg))
                    (buffer-string)))
         (body (replace-regexp-in-string "\r\n?" "\n" (or (romacs-mail-show-resolve-body msg) "") t t)))
    (with-current-buffer (generate-new-buffer " *romacs-mail-orig*")
      (insert headers body)
      (goto-char (point-min))
      (current-buffer))))

(defun romacs-mail-send--buffer-account (orig-buf)
  "Match an account in `romacs-mail-accounts' from ORIG-BUF's headers."
  (with-current-buffer orig-buf
    (save-restriction
      (mail-narrow-to-head)
      (romacs-mail-send--match-account
       (list (mail-fetch-field "delivered-to" nil t)
             (mail-fetch-field "to" nil t)
             (mail-fetch-field "cc" nil t))
       romacs-mail-accounts
       (list (mail-fetch-field "from"))))))

;;; Compose UI coherence

(defun romacs-mail-send--kind-info (kind)
  "Return (ICON LABEL MODE-NAME) for compose KIND."
  (pcase kind
    ('reply (list 'mail-replied "Reply" "Mail-Reply"))
    ('reply-all (list 'mail-replied "Reply all" "Mail-Reply"))
    ('forward (list 'mail-sent "Forward" "Mail-Forward"))
    (_ (list 'mail-draft "Compose" "Mail-Compose"))))

(defun romacs-mail-send--live-subject ()
  "Return the current buffer's `Subject' header value, or nil."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (let ((sep (save-excursion
                   (if (search-forward (concat "\n" mail-header-separator) nil t)
                       (match-beginning 0)
                     (point-max)))))
        (when (re-search-forward "^Subject:[ \t]*\\(.*\\)$" sep t)
          (let ((val (string-trim (match-string-no-properties 1))))
            (and (not (string-empty-p val)) val)))))))

(defun romacs-mail-send--header-line ()
  "Build a Romacs Mail header line for the current compose buffer."
  (pcase-let* ((`(,icon-role ,label ,_) (romacs-mail-send--kind-info romacs-mail-send--kind))
               (win (get-buffer-window (current-buffer)))
               (width (if win (window-body-width win) (frame-width)))
               (icon (romacs-mail-icon icon-role 'romacs-mail-section))
               (prefix (concat " " (if (string-empty-p icon) "" (concat icon " "))
                               (propertize label 'face 'romacs-mail-muted)
                               (propertize " · " 'face 'romacs-mail-muted)))
               (subject (or (romacs-mail-send--live-subject) "(no subject)"))
               (subj-room (max 10 (min 56 (- width (string-width prefix) 26))))
               (subj-fit (romacs-mail-truncate-width subject subj-room))
               (subj-str (if (equal subject "(no subject)")
                             (propertize subj-fit 'face 'romacs-mail-muted)
                           (romacs-mail-message-subject-heading subj-fit)))
               (lead (concat prefix subj-str))
               (room (- width (string-width lead) 4))
               (hints (if (> room 6)
                          (romacs-key-hints romacs-mail-send--header-hints 'romacs-mail-muted room)
                        "")))
    (romacs-mail-find-escape-header (if (string-empty-p hints) lead (concat lead "   " hints)))))

(defun romacs-mail-send--separator-overlay ()
  "Return the compose divider overlay, creating it if needed."
  (if (and (overlayp romacs-mail-send--sep-overlay)
           (overlay-buffer romacs-mail-send--sep-overlay))
      romacs-mail-send--sep-overlay
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (when (re-search-forward (concat "^" (regexp-quote mail-header-separator) "$") nil t)
          (setq romacs-mail-send--sep-overlay
                (make-overlay (match-beginning 0) (match-end 0) nil t nil))
          (overlay-put romacs-mail-send--sep-overlay 'evaporate t)
          romacs-mail-send--sep-overlay)))))

(defun romacs-mail-send--decorate-separator (&optional window)
  "Style `mail-header-separator' as a hairline fitted to WINDOW."
  (when-let* ((overlay (romacs-mail-send--separator-overlay))
              (win (or window (get-buffer-window (current-buffer)) (selected-window)))
              (width (max 16 (1- (window-body-width win)))))
    (overlay-put overlay 'display
                 (propertize (make-string width ?─) 'face 'romacs-mail-rail))))

(defun romacs-mail-send--fold-threading-headers ()
  "Fold `In-Reply-To' and `References' headers behind a compact summary."
  (when (overlayp romacs-mail-send--folded-headers)
    (delete-overlay romacs-mail-send--folded-headers)
    (setq romacs-mail-send--folded-headers nil))
  (unless romacs-mail-send--headers-expanded
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (let* ((sep (if (re-search-forward (concat "^" (regexp-quote mail-header-separator) "$") nil t)
                        (match-beginning 0) (point-max)))
               (beg nil) (end nil) (count 0))
          (goto-char (point-min))
          (while (re-search-forward "^\\(?:In-Reply-To\\|References\\):.*\\(?:\n[ \t]+.*\\)*" sep t)
            (setq beg (or beg (match-beginning 0))
                  end (match-end 0)
                  count (1+ count)))
          (when (and beg (> count 0))
            (let* ((label (format "%s %d threading header%s"
                                  (romacs-mail-glyph 'closed 'romacs-mail-muted)
                                  count (if (= count 1) "" "s")))
                   (ov (make-overlay beg end nil t nil)))
              (overlay-put ov 'display (propertize label 'face 'romacs-mail-muted))
              (overlay-put ov 'help-echo (romacs-key-hint "\\[romacs-mail-send-toggle-headers]: show threading headers"))
              (overlay-put ov 'evaporate t)
              (setq romacs-mail-send--folded-headers ov))))))))

(defun romacs-mail-send-toggle-headers ()
  "Toggle folding of technical threading headers (`In-Reply-To', `References')."
  (interactive nil romacs-mail-compose-minor-mode)
  (setq romacs-mail-send--headers-expanded (not romacs-mail-send--headers-expanded))
  (romacs-mail-send--fold-threading-headers))

(defun romacs-mail-send--fold-nested-quotes ()
  "Fold contiguous `>>'-or-deeper quote blocks in the compose body."
  (mapc #'delete-overlay romacs-mail-send--folded-quotes)
  (setq romacs-mail-send--folded-quotes nil)
  (unless romacs-mail-send--quotes-expanded
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (when (re-search-forward (concat "^" (regexp-quote mail-header-separator) "$") nil t)
          (forward-line 1)
          (while (not (eobp))
            (if (not (looking-at-p "[ \t]*>[ \t]*>"))
                (forward-line 1)
              (let ((beg (point)) (count 0))
                (while (and (not (eobp)) (looking-at-p "[ \t]*>[ \t]*>"))
                  (setq count (1+ count))
                  (forward-line 1))
                (when (> count romacs-mail-show-fold-lines)
                  (let* ((end (max beg (1- (point))))
                         (label (concat (propertize "> " 'face 'romacs-mail-rail)
                                        (romacs-mail-glyph 'closed 'romacs-mail-muted)
                                        (propertize (format " %d nested quoted lines" count)
                                                    'face 'romacs-mail-muted)))
                         (ov (make-overlay beg end nil t nil)))
                    (overlay-put ov 'display label)
                    (overlay-put ov 'help-echo
                                 (romacs-key-hint "\\[romacs-mail-send-toggle-quotes]: show nested quote"))
                    (overlay-put ov 'evaporate t)
                    (push ov romacs-mail-send--folded-quotes)))))))))))

(defun romacs-mail-send-toggle-quotes ()
  "Toggle folding of nested (`>>') quoted blocks in the compose body."
  (interactive nil romacs-mail-compose-minor-mode)
  (setq romacs-mail-send--quotes-expanded (not romacs-mail-send--quotes-expanded))
  (romacs-mail-send--fold-nested-quotes))

(defun romacs-mail-send--normalize-addresses ()
  "Collapse double spaces after commas in `To' and `Cc' headers in place."
  (save-excursion
    (save-restriction
      (message-narrow-to-headers)
      (goto-char (point-min))
      (while (re-search-forward "^\\(?:To\\|Cc\\):" nil t)
        (let ((end (save-excursion
                     (forward-line 1)
                     (while (looking-at-p "[ \t]") (forward-line 1))
                     (point))))
          (while (re-search-forward ",[ \t]\\{2,\\}" end t)
            (replace-match ", " t t)))))))

(defun romacs-mail-send--style-buffer (kind)
  "Apply Romacs Mail typography, face remaps, header line, and divider for KIND."
  (pcase-let ((`(,_ ,_ ,mname) (romacs-mail-send--kind-info kind)))
    (setq-local romacs-mail-send--kind kind
                mode-name mname
                word-wrap t
                truncate-lines nil
                header-line-format '(:eval (romacs-mail-send--header-line)))
    (pcase-dolist (`(,from . ,to) romacs-mail-send--face-remaps)
      (face-remap-set-base from to))
    (font-lock-add-keywords nil romacs-mail-send--body-keywords 'append)
    (romacs-mail-compose-minor-mode 1)
    (when (bound-and-true-p font-lock-mode) (font-lock-flush) (font-lock-ensure))
    (when (bound-and-true-p flyspell-mode) (flyspell-mode 1))
    (romacs-mail-send--decorate-separator)
    (romacs-mail-send--fold-threading-headers)))

(defun romacs-mail-send-switch-account ()
  "Pick a configured `romacs-mail-accounts' identity for the `From' header."
  (interactive nil romacs-mail-compose-minor-mode)
  (unless romacs-mail-accounts
    (user-error "No mail accounts configured"))
  (let* ((choices (mapcar #'romacs-mail-account-from romacs-mail-accounts))
         (from (completing-read "From: " choices nil t)))
    (save-excursion (message-replace-header "From" from))
    (message "From set to %s" from)))

(keymap-popup-define romacs-mail-compose-minor-mode-map
  "Mail Compose"
  :popup-key "C-c ?"
  :group "Send"
  "C-c C-c" ("Send" message-send-and-exit)
  "C-c C-s" ("Send keep open" message-send)
  "C-c C-d" ("Postpone" message-dont-send)
  "C-c C-k" ("Discard" message-kill-buffer)
  :group "Message"
  "C-c C-a" ("Attach" mml-attach-file)
  "C-c C-f f" ("Switch account" romacs-mail-send-switch-account)
  "C-c C-f h" ("Toggle headers" romacs-mail-send-toggle-headers)
  "C-c C-f q" ("Toggle quotes" romacs-mail-send-toggle-quotes)
  :group "Security"
  "C-c RET s p" ("Sign PGP" mml-secure-message-sign-pgpmime)
  "C-c RET c p" ("Encrypt PGP" mml-secure-message-encrypt-pgpmime))

(put 'romacs-mail-compose-minor-mode-map-popup 'command-modes
     '(romacs-mail-compose-minor-mode))

(declare-function romacs-mode-menu-register "romacs-mode-menu" (mode target))

(with-eval-after-load 'romacs-mode-menu
  (romacs-mode-menu-register 'romacs-mail-compose-minor-mode
                             'romacs-mail-compose-minor-mode-map))

;;;###autoload
(define-minor-mode romacs-mail-compose-minor-mode
  "Minor mode giving `message-mode' buffers Romacs Mail keys and chrome."
  :lighter nil
  :keymap romacs-mail-compose-minor-mode-map
  (if romacs-mail-compose-minor-mode
      (add-hook 'window-size-change-functions #'romacs-mail-send--decorate-separator nil t)
    (remove-hook 'window-size-change-functions #'romacs-mail-send--decorate-separator t)))

(with-eval-after-load 'flyspell
  (add-to-list 'flyspell-exclude-faces
               '(romacs-mail-compose-minor-mode
                 romacs-mail-muted romacs-mail-quoted romacs-mail-quoted-deep romacs-mail-quoted-3
                 romacs-mail-quote-rail-1 romacs-mail-quote-rail-2 romacs-mail-quote-rail-3 romacs-mail-rail)))

(defun romacs-mail-send--pad-reply-body ()
  "Ensure breathing room after the divider and place point on a blank reply line."
  (message-goto-body)
  (unless (or (eobp) (looking-at-p "\n"))
    (insert "\n"))
  (let ((sig (save-excursion
               (when (re-search-forward "^-- $" nil t)
                 (match-beginning 0)))))
    (goto-char (or sig (point-max)))
    (skip-chars-backward "\n")
    (let ((pos (point)))
      (delete-region pos (or sig (point-max)))
      (insert "\n\n")
      (let ((reply-pt (point)))
        (when sig (insert "\n"))
        (goto-char reply-pt)))))

;;; Compose buffer setup and commands

(defun romacs-mail-send--capture-draft ()
  "Record the editable pre-encoding draft text before `message-send-hook' runs."
  (setq message-romacs-mail-pending-draft
        (buffer-substring-no-properties (point-min) (point-max))))

(defvar warm-restart-text-elsewhere)

(defun romacs-mail-send--note-sent ()
  "Tell a restart that this text is sent, so it is no unsaved draft."
  (setq-local warm-restart-text-elsewhere (buffer-hash)))

;;;###autoload
(define-minor-mode romacs-mail-send--transport-mode
  "Use the Romacs outbox and keep an editable draft for retry."
  :interactive nil
  :lighter nil
  (if romacs-mail-send--transport-mode
      (progn
        (setq-local message-send-mail-function #'romacs-mail-send-it
                    message-fcc-handler-function #'ignore
                    gnus-message-archive-group nil)
        (add-hook 'message-send-hook #'romacs-mail-send--capture-draft -90 t)
        (add-hook 'message-sent-hook #'romacs-mail-send--note-sent nil t))
    (remove-hook 'message-send-hook #'romacs-mail-send--capture-draft t)
    (remove-hook 'message-sent-hook #'romacs-mail-send--note-sent t)
    (when (eq message-send-mail-function #'romacs-mail-send-it)
      (kill-local-variable 'message-send-mail-function))
    (when (eq message-fcc-handler-function #'ignore)
      (kill-local-variable 'message-fcc-handler-function))
    (unless gnus-message-archive-group
      (kill-local-variable 'gnus-message-archive-group))))

(defun romacs-mail-send--restore-transport (locals)
  "Restore delivery only when LOCALS still select the Romacs outbox."
  (when (eq (alist-get 'message-send-mail-function locals) #'romacs-mail-send-it)
    (romacs-mail-send--transport-mode 1)))

(defun romacs-mail-send--restore-compose (locals)
  "Restore compose keys and the draft style recorded in LOCALS."
  (if-let* ((kind (alist-get 'romacs-mail-send--kind locals)))
      (romacs-mail-send--style-buffer kind)
    (romacs-mail-compose-minor-mode 1)))

;; A draft left on disk, or one a restart visits again, is a message.
;;;###autoload
(add-to-list 'auto-mode-alist '("/\\*message\\*-[0-9]+-[0-9]+\\(?:-[0-9]+\\)?\\'" . message-mode))

(add-to-list 'desktop-minor-mode-handlers
             '(romacs-mail-send--transport-mode . romacs-mail-send--restore-transport))
(add-to-list 'desktop-minor-mode-handlers
             '(romacs-mail-compose-minor-mode . romacs-mail-send--restore-compose))

(defun romacs-mail-send--setup-buffer (&optional kind)
  "Configure the current `message-mode' buffer to send through `romacs-mail'.
KIND is `compose', `reply', `reply-all', or `forward'."
  (romacs-mail-send--transport-mode 1)
  (make-local-variable 'desktop-locals-to-save)
  (dolist (var '(message-send-mail-function romacs-mail-send--kind
                 message-romacs-mail-replied-id message-sent-message-via
                 warm-restart-text-elsewhere))
    (cl-pushnew var desktop-locals-to-save))
  (save-excursion
    (save-restriction
      (message-narrow-to-headers)
      (message-remove-header "Fcc")))
  (romacs-mail-send--style-buffer (or kind 'compose)))

;;;###autoload
(defun romacs-mail-compose (&optional to subject other-headers continue
                                      switch-function yank-action send-actions
                                      return-action)
  "Compose a new mail message sent asynchronously through `romacs-mail'.
Arguments TO, SUBJECT, OTHER-HEADERS, CONTINUE, SWITCH-FUNCTION,
YANK-ACTION, SEND-ACTIONS and RETURN-ACTION follow `compose-mail'."
  (interactive)
  (let ((headers (copy-sequence other-headers)))
    (unless (or continue (assoc-string "From" headers t))
      (when-let* ((from (romacs-mail-send--pick-from (called-interactively-p 'interactive))))
        (push (cons "From" from) headers)))
    (message-mail to subject headers continue switch-function
                  yank-action send-actions return-action)
    (romacs-mail-send--setup-buffer 'compose)
    (set-buffer-modified-p nil)))

(defun romacs-mail-send--set-from (acc)
  "Set the compose buffer's `From' header from account entry ACC."
  (when acc
    (save-excursion
      (message-replace-header "From" (romacs-mail-account-from acc)))))

;;;###autoload
(defun romacs-mail-reply (msg &optional all)
  "Compose a reply to message hash table MSG using `message-reply'.
When ALL is non-nil, compose a wide reply."
  (let* ((orig (romacs-mail-send--prepare-original msg))
         (acc (romacs-mail-send--buffer-account orig))
         (user-mail-address (or (and acc (plist-get (cdr acc) :address)) user-mail-address))
         (user-full-name (or (and acc (plist-get (cdr acc) :name)) user-full-name))
         (message-dont-reply-to-names (romacs-mail-send--dont-reply-regexp romacs-mail-accounts))
         (reply-buf nil))
    (unwind-protect
        (progn
          (with-current-buffer orig
            (if all (message-wide-reply) (message-reply))
            (setq reply-buf (current-buffer)))
          (when (buffer-live-p reply-buf)
            (set-buffer reply-buf)
            (romacs-mail-send--set-from acc)
            (romacs-mail-send--normalize-addresses)
            (let ((inhibit-message t)) (message-yank-original))
            (romacs-mail-send--pad-reply-body)
            (romacs-mail-send--setup-buffer (if all 'reply-all 'reply))
            (let ((mid (gethash "message_id" msg)))
              (when (and (stringp mid) (not (string-empty-p mid)))
                (setq-local message-romacs-mail-replied-id mid)))
            (set-buffer-modified-p nil)))
      (when (buffer-live-p orig) (kill-buffer orig)))))

;;;###autoload
(defun romacs-mail-forward (msg)
  "Compose a forwarded message for message hash table MSG using `message-forward'."
  (let* ((orig (romacs-mail-send--prepare-original msg))
         (acc (romacs-mail-send--buffer-account orig))
         (user-mail-address (or (and acc (plist-get (cdr acc) :address)) user-mail-address))
         (user-full-name (or (and acc (plist-get (cdr acc) :name)) user-full-name))
         (message-forward-as-mime nil)
         (message-forward-decoded-p t)
         (fwd-buf nil))
    (unwind-protect
        (progn
          (with-current-buffer orig
            (message-forward)
            (setq fwd-buf (current-buffer)))
          (when (buffer-live-p fwd-buf)
            (set-buffer fwd-buf)
            (romacs-mail-send--set-from acc)
            (romacs-mail-send--setup-buffer 'forward)
            (set-buffer-modified-p nil)))
      (when (buffer-live-p orig) (kill-buffer orig)))))

;;; Async spool delivery and retry

(defun romacs-mail-send--spool-path ()
  "Create the outbox directory if needed and return a fresh spool file path."
  (let ((dir (romacs-mail-outbox-dir)))
    (make-directory dir t)
    (set-file-modes dir #o700)
    (expand-file-name
     (format "msg-%d-%06x.eml" (truncate (* (float-time) 1000)) (random #xffffff))
     dir)))

(defun romacs-mail-send--extract-from (buf)
  "Return the bare sender email address from message buffer BUF."
  (with-current-buffer buf
    (save-restriction
      (message-narrow-to-headers)
      (let* ((raw (mail-fetch-field "from"))
             (parsed (and raw (car (mail-header-parse-addresses raw)))))
        (or (car parsed)
            (and romacs-mail-accounts (plist-get (cdar romacs-mail-accounts) :address))
            user-mail-address
            "")))))

(defun romacs-mail-send--write-spool (mailbuf spool-path)
  "Write RFC 5322 encoded MAILBUF to SPOOL-PATH without Fcc or header separator."
  (let* ((multibyte (with-current-buffer mailbuf enable-multibyte-characters))
         (coding (if multibyte
                     (with-current-buffer mailbuf (select-message-coding-system))
                   'no-conversion)))
    (with-temp-buffer
      (set-buffer-multibyte multibyte)
      (insert-buffer-substring mailbuf)
      (goto-char (point-max))
      (unless (eq (preceding-char) ?\n) (insert ?\n))
      (mail-sendmail-undelimit-header)
      (save-restriction
        (mail-narrow-to-head)
        (message-remove-header "Fcc"))
      (let ((coding-system-for-write (or coding 'utf-8-unix)))
        (write-region (point-min) (point-max) spool-path nil 'silent)))))

(defun romacs-mail-send--format-error (reason)
  "Format a concise send-failure toast string from daemon error REASON."
  (let ((clean (string-trim (replace-regexp-in-string "[\r\n]+" " " (or reason "unknown error")))))
    (if (string-match "recipients? refused by ROMACS_MAIL_ALLOW_RCPT:?\\s-*\\(.*\\)" clean)
        (let ((rcpts (string-trim (match-string 1 clean))))
          (if (string-empty-p rcpts)
              "Send failed: recipient refused (allowlist)"
            (format "Send failed: %s refused (allowlist)"
                    (romacs-mail-truncate-width rcpts 48))))
      (format "Send failed: %s" (romacs-mail-truncate-width clean 72)))))

(defun romacs-mail-send--reopen-draft (draft-text spool-path &optional short-error full-error)
  "Reopen failed DRAFT-TEXT (or SPOOL-PATH fallback) in a `message-mode' buffer.
Shows SHORT-ERROR in the header line and keeps FULL-ERROR in `help-echo'."
  (when (or (stringp draft-text) (and (stringp spool-path) (file-readable-p spool-path)))
    (let ((buf (generate-new-buffer "*romacs-mail-failed-draft*")))
      (with-current-buffer buf
        (if (stringp draft-text)
            (insert draft-text)
          (insert-file-contents spool-path)
          (goto-char (point-min))
          (if (re-search-forward "^$" nil t)
              (insert mail-header-separator)
            (goto-char (point-max))
            (insert "\n" mail-header-separator "\n")))
        (message-mode)
        (romacs-mail-send--setup-buffer)
        (when (and (stringp short-error) (not (string-empty-p short-error)))
          (let* ((icon (romacs-mail-icon 'error 'error))
                 (hints (romacs-key-hints '(message-send-and-exit message-kill-buffer) 'romacs-mail-muted)))
            (setq-local header-line-format
                        (romacs-mail-find-escape-header
                         (concat " " (if (string-empty-p icon) "✗" icon) " "
                                 (propertize short-error
                                             'face 'error
                                             'help-echo (or full-error short-error))
                                 (if (string-empty-p hints) "" (concat "   " hints)))))))
        (set-buffer-modified-p t))
      (pop-to-buffer buf)
      buf)))

(defun romacs-mail-send-unconfirmed-text (reason)
  "Return what to say of a send that may have gone through, given REASON."
  (format "The mail may have been sent, check before sending again: %s" reason))

(defun romacs-mail-send-unconfirmed (err)
  "Return what to say of a send that failed with daemon error ERR, or nil.
Non-nil when the server may have taken the message all the same: no
answer came to it, or the daemon went away before its reply.  A daemon
without the capability `sent_copy_error', which one from before an upgrade
still runs without, also fails a send whose Sent copy alone failed."
  (let* ((data (gethash "data" err))
         (kind (and (hash-table-p data) (gethash "kind" data))))
    (when (or (member kind '("unconfirmed" "disconnected"))
              ;; The first two never reached the daemon.
              (not (or (member kind '("unavailable" "withdrawn"))
                       (romacs-mail-find-capable-p "sent_copy_error"))))
      (romacs-mail-send-unconfirmed-text (gethash "message" err)))))

(defun romacs-mail-send-forget-failed (&optional buffer)
  "Forget the failed send whose reopened draft is BUFFER, or the current one.
The draft is sent anew, so its first message is not to be resent."
  (when (eq (or buffer (current-buffer)) (plist-get romacs-mail-send--last-failed :buffer))
    (setq romacs-mail-send--last-failed nil)))

(defun romacs-mail-send--failed (failed err)
  "Reopen the draft of FAILED, a `romacs-mail-send--last-failed', saying ERR."
  (let* ((reason (or (gethash "message" err) "unknown error"))
         (unconfirmed (romacs-mail-send-unconfirmed err))
         (replied-id (plist-get failed :replied-id)))
    ;; Opening the draft can wait, and another message fail meanwhile.
    (setq failed (cl-list* :unconfirmed unconfirmed :buffer nil failed)
          romacs-mail-send--last-failed failed)
    (let ((inhibit-message t))
      (message "%s" (or unconfirmed (concat "Send failed: " reason))))
    (romacs-mail--notify (if unconfirmed "May have been sent · draft kept" "Send failed · draft kept") 'error)
    (let ((buf (romacs-mail-send--reopen-draft
                (plist-get failed :draft) (plist-get failed :spool)
                (if unconfirmed "May have been sent · check before sending again"
                  (romacs-mail-send--format-error reason))
                (or unconfirmed reason))))
      (when buf
        (plist-put failed :buffer buf)
        (with-current-buffer buf
          ;; Message asks before it sends this one, and an agent may not.
          (when unconfirmed (push 'mail message-sent-message-via))
          (message-add-action #'romacs-mail-send-forget-failed 'send)
          (setq-local message-romacs-mail-replied-id replied-id))))))

(defun romacs-mail-send--dispatch-spool (spool from draft-text &optional replied-id)
  "Send spooled file SPOOL from FROM via daemon, reopening DRAFT-TEXT on failure.
When REPLIED-ID is a nonempty Message-ID, tag it `replied' once sent."
  (romacs-mail--notify "Sending...")
  (when (equal (plist-get romacs-mail-send--last-failed :spool) spool)
    (setq romacs-mail-send--last-failed nil))
  (romacs-mail-request
   "send" (romacs-agent-rpc-object "path" spool "from" from)
   (lambda (result err)
     (if err
         (romacs-mail-send--failed
          (list :spool spool :from from :draft draft-text :replied-id replied-id) err)
       ;; First, as it may keep the only copy.
       (romacs-mail-send--notify-sent spool (gethash "sent_copy_error" result))
       (when (and (stringp replied-id) (not (string-empty-p replied-id)))
         (romacs-mail-tag-message replied-id '("replied") nil))))))

(defun romacs-mail-send-keep-unsaved (spool why)
  "Keep the message at SPOOL, maybe its only copy, and return its file.
The file goes from the outbox, which goes with the login, to
`romacs-mail-unsaved-dir', or stays when it cannot.  Return nil when there
is none: the daemon removes it once the message has its Sent copy.
*Messages* says WHY, a sentence without its period, and names the file."
  (let ((file (condition-case nil
                  (let* ((dir (romacs-mail-unsaved-dir))
                         (kept (expand-file-name (file-name-nondirectory spool) dir)))
                    (with-file-modes #o700 (make-directory dir t))
                    (rename-file spool kept)
                    kept)
                ((error quit) spool)))
        (inhibit-message t))
    (if (file-exists-p file)
        (progn (message "%s.  The message is in %s" why file) file)
      (message "%s" why)
      nil)))

(defun romacs-mail-send--notify-sent (spool copy-error)
  "Tell that the message at SPOOL was sent, but has no Sent copy for COPY-ERROR."
  (if (not copy-error)
      (romacs-mail--notify "Sent" nil 'mail-sent 'success)
    (romacs-mail-send-keep-unsaved spool (concat "Sent, but no copy saved: " copy-error))
    (romacs-mail--notify "Sent, but no copy saved · see *Messages*" 'warning)))

(defun romacs-mail-send-it ()
  "Spool the prepared message buffer and ask the daemon to send it asynchronously.
Intended as `message-send-mail-function'; returns immediately without blocking."
  (let* ((mailbuf (current-buffer))
         (from (romacs-mail-send--extract-from mailbuf))
         (replied-id message-romacs-mail-replied-id)
         (draft message-romacs-mail-pending-draft)
         (spool (romacs-mail-send--spool-path)))
    (romacs-mail-send--write-spool mailbuf spool)
    (romacs-mail-send--dispatch-spool spool from draft replied-id)
    t))

;;;###autoload
(defun romacs-mail-resend ()
  "Retry sending the last failed spooled wire message without re-encoding.
Ask first when it may have gone.  Its reopened draft counts as sent."
  (interactive)
  (let* ((failed romacs-mail-send--last-failed)
         (spool (plist-get failed :spool))
         (from (plist-get failed :from))
         (draft (plist-get failed :draft))
         (replied-id (plist-get failed :replied-id))
         (buffer (plist-get failed :buffer)))
    (unless (and (stringp spool) (file-readable-p spool))
      (user-error "No failed spooled message to resend"))
    ;; A marked draft is on its way, though it may still be signed.
    (when (and (or (plist-get failed :unconfirmed)
                   (and (buffer-live-p buffer)
                        (memq 'mail (buffer-local-value 'message-sent-message-via buffer))))
               (not (y-or-n-p "The mail may have been sent.  Send it again? ")))
      (user-error "Not sent again"))
    ;; It can have gone while that was asked.
    (unless (eq failed romacs-mail-send--last-failed)
      (user-error "Not sent again: it went, or another failed, meanwhile"))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer (push 'mail message-sent-message-via)))
    (romacs-mail-send--dispatch-spool spool from draft replied-id)))

(defun romacs-mail-send-extract-from (buf)
  "Return the bare sender email address from compose buffer BUF."
  (romacs-mail-send--extract-from buf))

(defun romacs-mail-send-spool-buffer (buf)
  "Write RFC 5322 encoded BUF to a fresh outbox spool file and return its path."
  (let ((spool (romacs-mail-send--spool-path)))
    (romacs-mail-send--write-spool buf spool)
    spool))

(defun romacs-mail-send-context (&optional buf)
  "Return a read-only plist describing compose buffer BUF (default current)."
  (with-current-buffer (or buf (current-buffer))
    (save-restriction
      (ignore-errors (message-narrow-to-headers))
      (list :kind "compose"
            :draft (buffer-name (current-buffer))
            :mode (symbol-name (or romacs-mail-send--kind 'compose))
            :from (ignore-errors (message-fetch-field "from"))
            :to (ignore-errors (message-fetch-field "to"))
            :subject (or (ignore-errors (message-fetch-field "subject")) "")
            :replied-id message-romacs-mail-replied-id))))

(provide 'romacs-mail-send)
;;; romacs-mail-send.el ends here
