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
(require 'romacs-menu-registry)
(require 'mail-extr)
(require 'mail-parse)
(require 'mail-utils)
(require 'sendmail)
(require 'message)
(require 'romacs-key-hint)
(require 'romacs-mail)
(require 'romacs-mail-address)
(require 'romacs-mail-commands)
(require 'romacs-mail-find)
(require 'romacs-mail-message)
(require 'romacs-mail-tag)
(require 'romacs-mail-view)
(require 'romacs-ui)

(declare-function mml-attach-file "mml" (file &optional type description disposition))
(declare-function mml-insert-empty-tag "mml" (name &rest plist))
(declare-function mml-quote-region "mml" (beg end))
(declare-function mml-secure-message-sign-pgpmime "mml-sec" ())
(declare-function mml-secure-message-encrypt-pgpmime "mml-sec" (&optional dontsign))

(defvar gnus-message-archive-group)

(defvar-local message-romacs-mail-pending-draft nil
  "This message before `message-send-hook' runs, (DRAFT . TEXT), or nil.
DRAFT is its buffer and TEXT what that had, not encoded yet.  Named as
`message-romacs-mail-replied-id', to reach the send buffer too.")

(defun romacs-mail-sending-p ()
  "Return non-nil while a send is queued or awaiting the daemon's answer."
  (and (romacs-mail-awaiting-p "send") t))

(defun romacs-mail-send--query-exit ()
  "Ask once before leaving queued mail or losing a send's reply."
  (or noninteractive
      (not (romacs-mail-sending-p))
      (yes-or-no-p (romacs-icons-question 'delete "Mail is still being sent and may be lost. Quit Romacs anyway? "))))

(add-hook 'kill-emacs-query-functions #'romacs-mail-send--query-exit)

(defvar romacs-mail-send--last-failed nil
  "Plist (:spool PATH :from ADDR :draft TEXT) of the last failed send.
Its :buffer is the draft reopened for it, and its :unconfirmed is non-nil
when the server may have the message.  Gone once either is sent again.")

(defvar-local romacs-mail-send--kind 'compose
  "Composition kind: `compose', `reply', `reply-all', or `forward'.")

(defvar-local message-romacs-mail-replied-id nil
  "Name of the mail to tag as replied after successful delivery.
The `message-' prefix lets `message-clone-locals' carry it to the send buffer.")

(defvar-local message-romacs-mail-unconfirmed nil
  "What to say of a send of this draft that may have gone through, or nil.
It holds, whatever a later send fails for, until the daemon says one went.
Named as `message-romacs-mail-replied-id', to reach the send buffer too.")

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
    (romacs-mail-compose-minor-mode-map-popup . "keys"))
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

;;; Compose UI coherence

(defun romacs-mail-send--kind-info (kind)
  "Return (ICON LABEL MODE-NAME) for compose KIND."
  (pcase kind
    ('reply (list 'mail-replied "Reply" "Mail-Reply"))
    ('reply-all (list 'mail-replied "Reply all" "Mail-Reply"))
    ('forward (list 'mail-sent "Forward" "Mail-Forward"))
    (_ (list 'mail-draft "Compose" "Mail-Compose"))))

(defun romacs-mail-send--separator-position ()
  "Where the `mail-header-separator' line of this draft starts, or nil."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (when (re-search-forward (concat "^" (regexp-quote mail-header-separator) "$") nil t)
        (match-beginning 0)))))

(defun romacs-mail-send--live-subject ()
  "Return the current buffer's `Subject' header value, or nil."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (when (re-search-forward "^Subject:[ \t]*\\([^ \t\n].*\\)$" (romacs-mail-send--separator-position) t)
        (string-trim-right (match-string-no-properties 1))))))

(defvar-local romacs-mail-send--failure nil
  "Why this draft was not sent, (SHORT . FULL), or nil.")

(defun romacs-mail-send--header-line ()
  "The header line of this draft (`romacs-mail-message-draft-header')."
  (pcase-let ((`(,role ,label ,_) (romacs-mail-send--kind-info romacs-mail-send--kind))
              (failed (and romacs-mail-send--failure (romacs-mail-icon 'error 'error))))
    (romacs-mail-message-draft-header
     (pcase failed ('nil (romacs-mail-icon role 'romacs-mail-section)) ("" (propertize "✗" 'face 'error)) (_ failed))
     (if failed "" (propertize label 'face 'romacs-mail-muted))
     (romacs-mail-message-draft-titles (romacs-mail-send--live-subject) romacs-mail-send--failure)
     romacs-mail-send--header-hints
     '((message-send-and-exit . "✔") (message-kill-buffer . "✖")))))

(defvar-local romacs-mail-send--header-keys nil
  "The `romacs-key-hint-generation' whose keys this draft's header line names.")

(defun romacs-mail-send--show-header (&optional beg &rest _)
  "Show this draft's header line, unless it was text after BEG that changed."
  (save-match-data ; The command that changed it, or is drawn, may go on with its own.
    (unless (and beg (> beg (or (romacs-mail-send--separator-position) (point-max))))
      (setq romacs-mail-send--header-keys (romacs-key-hint-generation)
            header-line-format (romacs-mail-send--header-line)))))

(defun romacs-mail-send--freshen-header (&rest _)
  "Before this draft is drawn, have its header line name the keys bound now."
  (unless (eql romacs-mail-send--header-keys (romacs-key-hint-generation))
    (romacs-mail-send--show-header)))

(defun romacs-mail-send--separator-overlay ()
  "Return the compose divider overlay, creating it if needed."
  (if (and (overlayp romacs-mail-send--sep-overlay)
           (overlay-buffer romacs-mail-send--sep-overlay))
      romacs-mail-send--sep-overlay
    (when-let* ((start (romacs-mail-send--separator-position)))
      (setq romacs-mail-send--sep-overlay
            (make-overlay start (+ start (length mail-header-separator)) nil t nil))
      (overlay-put romacs-mail-send--sep-overlay 'evaporate t)
      romacs-mail-send--sep-overlay)))

(defun romacs-mail-send--decorate-separator ()
  "Show `mail-header-separator' as a rule across the text area, of any width.
The rule's own stretch and face go on the overlay: within a string shown
in place of text a stretch is not drawn, but its characters, with gaps."
  (when-let* ((overlay (romacs-mail-send--separator-overlay)))
    (cl-loop for (property value) on (text-properties-at 0 (romacs-ui-rule)) by #'cddr
             do (overlay-put overlay property value))))

(defun romacs-mail-send--bare-separator ()
  "Show `mail-header-separator' as the text it is."
  (when (overlayp romacs-mail-send--sep-overlay)
    (delete-overlay romacs-mail-send--sep-overlay)
    (setq romacs-mail-send--sep-overlay nil)))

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
        (let ((sep (romacs-mail-send--separator-position)) (beg nil) (end nil) (count 0) gap)
          (while (re-search-forward "^\\(?:In-Reply-To\\|References\\):.*\\(?:\n[ \t]+.*\\)*" sep t)
            (when (and end (/= (1+ end) (match-beginning 0))) (setq gap t))
            (setq beg (or beg (match-beginning 0))
                  end (match-end 0)
                  count (1+ count)))
          (when (and beg (not gap))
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
        (when-let* ((separator (romacs-mail-send--separator-position)))
          (goto-char separator)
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

(defun romacs-mail-send--style-buffer (kind)
  "Apply Romacs Mail typography, face remaps, header line, and divider for KIND."
  (pcase-let ((`(,_ ,_ ,mname) (romacs-mail-send--kind-info kind)))
    (setq-local romacs-mail-send--kind kind
                mode-name mname
                word-wrap t
                truncate-lines nil)
    (pcase-dolist (`(,from . ,to) romacs-mail-send--face-remaps)
      (face-remap-set-base from to))
    (font-lock-add-keywords nil romacs-mail-send--body-keywords 'append)
    (message-call-here #'romacs-mail-compose-minor-mode 1)
    (romacs-mail-send--show-header)
    (add-hook 'after-change-functions #'romacs-mail-send--show-header nil t)
    (add-hook 'pre-redisplay-functions #'romacs-mail-send--freshen-header nil t)
    (when (bound-and-true-p font-lock-mode) (font-lock-flush) (font-lock-ensure))
    (when (bound-and-true-p flyspell-mode) (message-call-here #'flyspell-mode 1))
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

(romacs-mode-menu-define-default romacs-mail-compose-minor-mode-map
  "Mail Compose" :description "Mail Compose" :exit-key keymap-popup-cancel-with-q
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

;; Keep the launcher and its key, but honor a registered Compose menu.
(defalias 'romacs-mail-compose-minor-mode-map-popup #'romacs-mode-menu)
(put 'romacs-mail-compose-minor-mode-map-popup 'command-modes
     '(romacs-mail-compose-minor-mode))


(with-eval-after-load 'romacs-mode-menu
  (romacs-mode-menu-register-default 'romacs-mail-compose-minor-mode
                                     'romacs-mail-compose-minor-mode-map))

;;;###autoload
(define-minor-mode romacs-mail-compose-minor-mode
  "Minor mode giving `message-mode' buffers Romacs Mail keys and chrome."
  :lighter nil
  :keymap romacs-mail-compose-minor-mode-map
  (if romacs-mail-compose-minor-mode
      (progn
        ;; Before Message's own, which has no people to offer and lets nothing after it try.
        (add-hook 'completion-at-point-functions #'romacs-mail-address-at-point -10 t)
        ;; A new major mode ends this one without turning it off.
        (add-hook 'change-major-mode-hook #'romacs-mail-send--bare-separator nil t)
        (setq-local romacs-mail-context-function #'romacs-mail-send-context)
        (romacs-mail-send--decorate-separator))
    (remove-hook 'completion-at-point-functions #'romacs-mail-address-at-point t)
    (remove-hook 'change-major-mode-hook #'romacs-mail-send--bare-separator t)
    (kill-local-variable 'romacs-mail-context-function)
    (romacs-mail-send--bare-separator)))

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

(defun romacs-mail-send--pick-from (&optional prompt-p)
  "Pick a `From' header string from `romacs-mail-accounts', or nil.
Prompts when PROMPT-P is non-nil and more than one account is configured."
  (when romacs-mail-accounts
    (let ((choices (mapcar #'romacs-mail-account-from romacs-mail-accounts)))
      (if (and prompt-p (> (length choices) 1))
          (completing-read "From: " choices nil nil nil nil (car choices))
        (car choices)))))

(defun romacs-mail-send--buffer-account (orig-buf)
  "Match an account in `romacs-mail-accounts' from ORIG-BUF's headers."
  (with-current-buffer orig-buf
    (save-restriction
      (mail-narrow-to-head)
      (romacs-mail-address-account
       (list (mail-fetch-field "delivered-to" nil t)
             (mail-fetch-field "to" nil t)
             (mail-fetch-field "cc" nil t))
       romacs-mail-accounts
       (list (mail-fetch-field "from"))))))

(defun romacs-mail-send--capture-draft ()
  "Record this draft and its editable text before `message-send-hook' runs."
  (setq message-romacs-mail-pending-draft
        (cons (current-buffer) (buffer-substring-no-properties (point-min) (point-max)))))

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
                    message-sent-message nil ; Only the daemon's answer says so.
                    gnus-message-archive-group nil)
        (add-hook 'message-send-hook #'romacs-mail-send--capture-draft -90 t)
        (add-hook 'message-sent-hook #'romacs-mail-send--note-sent nil t))
    (remove-hook 'message-send-hook #'romacs-mail-send--capture-draft t)
    (remove-hook 'message-sent-hook #'romacs-mail-send--note-sent t)
    (when (eq message-send-mail-function #'romacs-mail-send-it)
      (kill-local-variable 'message-send-mail-function))
    (when (eq message-fcc-handler-function #'ignore)
      (kill-local-variable 'message-fcc-handler-function))
    (kill-local-variable 'message-sent-message)
    (unless gnus-message-archive-group
      (kill-local-variable 'gnus-message-archive-group))))

(defun romacs-mail-send--restore-transport (locals)
  "Restore delivery only when LOCALS still select the Romacs outbox."
  (when (eq (alist-get 'message-send-mail-function locals) #'romacs-mail-send-it)
    (message-call-here #'romacs-mail-send--transport-mode 1)))

(defun romacs-mail-send--restore-compose (locals)
  "Restore compose keys, and the failure and draft style recorded in LOCALS."
  (setq romacs-mail-send--failure (alist-get 'romacs-mail-send--failure locals)) ; The style's header says it.
  (if-let* ((kind (alist-get 'romacs-mail-send--kind locals)))
      (romacs-mail-send--style-buffer kind)
    (message-call-here #'romacs-mail-compose-minor-mode 1)))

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
  (message-call-here #'romacs-mail-send--transport-mode 1)
  (setq-local desktop-locals-to-save
              (seq-union desktop-locals-to-save
                         '(message-send-mail-function romacs-mail-send--kind romacs-mail-send--failure
                           message-romacs-mail-replied-id message-romacs-mail-unconfirmed
                           message-sent-message-via warm-restart-text-elsewhere)))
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
    (let ((modified (and continue (buffer-modified-p))))
      (romacs-mail-send--setup-buffer 'compose)
      (set-buffer-modified-p modified))))

(defun romacs-mail-send--answer (msg command kind fill)
  "Compose a KIND of answer to MSG by COMMAND, then FILL its body."
  (let* ((orig (romacs-mail-message-original msg))
         (acc (romacs-mail-send--buffer-account orig))
         (user-mail-address (or (and acc (plist-get (cdr acc) :address)) user-mail-address))
         (user-full-name (or (and acc (plist-get (cdr acc) :name)) user-full-name)))
    (unwind-protect
        (progn
          (set-buffer (with-current-buffer orig (funcall command) (current-buffer)))
          (when acc (save-excursion (message-replace-header "From" (romacs-mail-account-from acc))))
          (funcall fill)
          (romacs-mail-send--setup-buffer kind)
          (set-buffer-modified-p nil))
      (when (buffer-live-p orig) (kill-buffer orig)))))

;;;###autoload
(defun romacs-mail-reply (msg &optional all)
  "Compose a reply to message hash table MSG using `message-reply'.
When ALL is non-nil, compose a wide reply."
  (let ((message-dont-reply-to-names (romacs-mail-address-dont-reply-regexp romacs-mail-accounts))
        (message-alter-recipients-function
         (apply-partially #'romacs-mail-address-reply message-alter-recipients-function)))
    (romacs-mail-send--answer
     msg (if all #'message-wide-reply #'message-reply) (if all 'reply-all 'reply)
     (lambda ()
       (romacs-mail-address-normalize)
       (let ((inhibit-message t)) (message-yank-original))
       (romacs-mail-send--pad-reply-body)
       (let ((mid (romacs-mail-name msg)))
         (when (and (stringp mid) (not (string-empty-p mid)))
           (setq-local message-romacs-mail-replied-id mid)))))))

;;;###autoload
(defun romacs-mail-forward (msg)
  "Compose a forwarded message for message hash table MSG using `message-forward'."
  (romacs-mail-with-attachments msg #'romacs-mail-compose-forward))

(defun romacs-mail-compose-forward (msg paths)
  "Forward the text of MSG and the attachment files in PATHS, in message order."
  (let ((message-forward-as-mime nil) (message-forward-decoded-p t))
    (romacs-mail-send--answer
     msg #'message-forward 'forward
     (lambda ()
       (when paths
         (save-excursion
           (goto-char (point-max)) (unless (bolp) (insert "\n"))
           (cl-loop for path in paths for part across (gethash "attachments" msg)
                    for type = (gethash "type" part)
                    for ctype = (if (and (stringp type) (not (string-empty-p type))) type "application/octet-stream")
                    do (mml-insert-empty-tag
                        'part 'type ctype 'filename path
                        'recipient-filename (romacs-mail-attachment-name (or (gethash "name" part) (format "part-%s" (gethash "part" part))))
                        'disposition "attachment" 'raw "t" 'encoding (unless (string-equal-ignore-case ctype "message/rfc822") "base64")))))))))

;;; Async spool delivery and retry

(defun romacs-mail-send--spool-path ()
  "Create the outbox directory if needed and return a fresh spool file path."
  (expand-file-name
   (format "msg-%d-%06x.eml" (truncate (* (float-time) 1000)) (random #xffffff))
   (romacs-mail-make-runtime-dir "outbox")))

(defun romacs-mail-send-extract-from (buf)
  "Return the sender's address of BUF, a draft, which need not say it yet.
Of a mail that goes out it is `romacs-mail-address-sender'."
  (or (romacs-mail-address-from buf)
      (plist-get (cdar romacs-mail-accounts) :address)
      user-mail-address
      ""))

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
          (unless (re-search-forward "^$" nil t)
            (goto-char (point-max))
            (insert "\n\n") (backward-char))
          (insert mail-header-separator))
        (message-call-here #'message-mode)
        (unless (stringp draft-text) (mml-quote-region (message-goto-body) (point-max)))
        (romacs-mail-send--setup-buffer)
        (when (and (stringp short-error) (not (string-empty-p short-error)))
          (setq romacs-mail-send--failure (cons short-error full-error))
          (romacs-mail-send--show-header))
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
              ;; The first four never reached a daemon that takes them.
              (not (or (member kind '("unavailable" "withdrawn" "outdated" "upgrading"))
                       (romacs-mail-find-capable-p "sent_copy_error"))))
      (romacs-mail-send-unconfirmed-text (romacs-mail-error-text err)))))

(defun romacs-mail-send-forget-failed (&optional buffer)
  "Forget the failed send whose reopened draft is BUFFER, or the current one.
The draft is sent anew, so its first message is not to be resent."
  (when (eq (or buffer (current-buffer)) (plist-get romacs-mail-send--last-failed :buffer))
    (setq romacs-mail-send--last-failed nil)))

(defun romacs-mail-send-draft-went (draft)
  "Have the buffer DRAFT, if it lives, no longer say why it was not sent.
Only for when the daemon answered that it went: until then that still holds."
  (when (and (buffer-live-p draft) (buffer-local-value 'romacs-mail-send--failure draft))
    (with-current-buffer draft
      (setq romacs-mail-send--failure nil
            message-romacs-mail-unconfirmed nil)
      (romacs-mail-send--show-header))))

(defconst romacs-mail-send--unconfirmed-short "Maybe sent · check first"
  "What the header line of a draft says when a send of it may have gone.")

(defun romacs-mail-send-draft-unconfirmed (draft unconfirmed)
  "Have the buffer DRAFT, if it lives, say that its message may have been sent.
UNCONFIRMED is what `romacs-mail-send-unconfirmed' said of that send.  Only
`romacs-mail-send-draft-went' ends it."
  (when (buffer-live-p draft)
    (with-current-buffer draft
      (setq message-romacs-mail-unconfirmed unconfirmed
            romacs-mail-send--failure (cons romacs-mail-send--unconfirmed-short unconfirmed))
      (romacs-mail-send--show-header))))

(defun romacs-mail-send--failed (failed err &optional sent-from)
  "Reopen the draft of FAILED, a `romacs-mail-send--last-failed', saying ERR.
SENT-FROM is the buffer it was sent from, or nil.  That an earlier send of it
may have gone through is said still: this one's failure does not unsend it."
  (let* ((reason (romacs-mail-error-text err))
         (new (romacs-mail-send-unconfirmed err))
         (earlier (or (plist-get failed :unconfirmed)
                      (and (buffer-live-p sent-from)
                           (buffer-local-value 'message-romacs-mail-unconfirmed sent-from))))
         (unconfirmed (or new earlier))
         (full (cond (new) (earlier (format "%s; sent again, it failed: %s" earlier reason)) (reason)))
         (replied-id (plist-get failed :replied-id)))
    ;; Opening the draft can wait, and another message fail meanwhile.
    (setq failed (cl-list* :unconfirmed unconfirmed :buffer nil failed)
          romacs-mail-send--last-failed failed)
    (when new (romacs-mail-send-draft-unconfirmed sent-from new))
    (let ((inhibit-message t))
      (message "%s" (if unconfirmed full (concat "Send failed: " reason))))
    (romacs-mail--notify (if unconfirmed "May have been sent · draft kept" "Send failed · draft kept") 'error)
    (let ((buf (romacs-mail-send--reopen-draft
                (plist-get failed :draft) (plist-get failed :spool)
                (if unconfirmed romacs-mail-send--unconfirmed-short (romacs-mail-message-send-error reason)) full)))
      (when buf
        (plist-put failed :buffer buf)
        (with-current-buffer buf
          ;; Message asks before it sends this one, and an agent may not.
          (when unconfirmed (push 'mail message-sent-message-via))
          (setq message-romacs-mail-unconfirmed unconfirmed)
          (message-add-action #'romacs-mail-send-forget-failed 'send)
          (setq-local message-romacs-mail-replied-id replied-id))))))

(defun romacs-mail-send--dispatch-spool (spool from draft-text &optional replied-id draft unconfirmed)
  "Send spooled file SPOOL from FROM via daemon, reopening DRAFT-TEXT on failure.
When REPLIED-ID is a nonempty name of a mail, tag it `replied' once sent.
DRAFT is the buffer it is sent from, or nil (`romacs-mail-send-draft-went').
UNCONFIRMED says that it may have gone before, or is nil
\(`message-romacs-mail-unconfirmed')."
  (romacs-mail--notify "Sending...")
  (when (equal (plist-get romacs-mail-send--last-failed :spool) spool)
    (setq romacs-mail-send--last-failed nil))
  (romacs-mail-request
   "send" (romacs-agent-rpc-object "path" spool "from" from)
   (lambda (result err)
     (if err
         (romacs-mail-send--failed
          (list :spool spool :from from :draft draft-text :replied-id replied-id :unconfirmed unconfirmed)
          err draft)
       ;; First, as it may keep the only copy.
       (romacs-mail-send--notify-sent spool (gethash "sent_copy_error" result))
       (romacs-mail-send-draft-went draft)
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
         (from (romacs-mail-address-sender mailbuf))
         (replied-id message-romacs-mail-replied-id)
         (draft message-romacs-mail-pending-draft)
         (spool (romacs-mail-send--spool-path)))
    (romacs-mail-send--write-spool mailbuf spool)
    ;; What came while this was encoded, only the draft was told: an answer, or its end.
    (unless (or (null draft) (buffer-live-p (car draft)))
      (delete-file spool)
      (user-error "The draft was killed: not sent"))
    (romacs-mail-send--dispatch-spool
     spool from (cdr draft) replied-id (car draft)
     (buffer-local-value 'message-romacs-mail-unconfirmed (or (car draft) mailbuf)))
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
         (unconfirmed (plist-get failed :unconfirmed))
         (buffer (plist-get failed :buffer)))
    (unless (and (stringp spool) (file-readable-p spool))
      (user-error "No failed spooled message to resend"))
    ;; A marked draft is on its way, though it may still be signed.
    (when (and (or unconfirmed
                   (and (buffer-live-p buffer)
                        (memq 'mail (buffer-local-value 'message-sent-message-via buffer))))
               (not (y-or-n-p "The mail may have been sent.  Send it again? ")))
      (user-error "Not sent again"))
    ;; It can have gone while that was asked.
    (unless (eq failed romacs-mail-send--last-failed)
      (user-error "Not sent again: it went, or another failed, meanwhile"))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer (push 'mail message-sent-message-via)))
    (romacs-mail-send--dispatch-spool spool from draft replied-id buffer unconfirmed)))

(defun romacs-mail-send-spool-buffer (buf)
  "Write RFC 5322 encoded BUF to a fresh outbox spool file and return its path."
  (let ((spool (romacs-mail-send--spool-path)))
    (romacs-mail-send--write-spool buf spool)
    spool))

(defun romacs-mail-send-context (&optional buf)
  "Return a read-only plist describing compose buffer BUF (default current)."
  (with-current-buffer (or buf (current-buffer))
    (save-excursion
      (save-restriction
        (ignore-errors (message-narrow-to-headers))
        (list :kind "compose"
              :draft (buffer-name (current-buffer))
              :mode (symbol-name (or romacs-mail-send--kind 'compose))
              :from (ignore-errors (message-fetch-field "from"))
              :to (ignore-errors (message-fetch-field "to"))
              :subject (or (ignore-errors (message-fetch-field "subject")) "")
              :replied-id message-romacs-mail-replied-id)))))

(provide 'romacs-mail-send)
;;; romacs-mail-send.el ends here
