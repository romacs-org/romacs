;;; romacs-agent-composer.el --- Floating glass composer for agent chats -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Agent-chat floating glass composer built on `romacs-input' (`romacs-input-session').
;; The chat buffer stays a pure read-only transcript until the user types,
;; yanks, recalls history, edits a queued message, or opens the composer.
;;
;; All child-frame placement, glass surface/contrast faces, word-wrapped
;; sizing, placeholder overlay, collapsed 1-line pill, focus return, and
;; window-tracking lifecycle live in `romacs-input'.  This file owns only
;; agent-domain policy: slash-command recognition/FX pills, permission-mode
;; badges and rims, and composer commands.  Attachments show in a card on
;; top of it (romacs-agent-composer-tray.el).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-input)
(require 'romacs-agent-core)
(require 'romacs-agent-drivers)
(require 'romacs-agent-ui-marks)
(require 'romacs-agent-log-core)
(require 'romacs-attach)
(require 'romacs-agent-log-attach)
(require 'romacs-agent-composer-slash)
(require 'romacs-agent-composer-foot)
(require 'romacs-agent-log-foot)
(require 'romacs-agent-composer-tray)
(autoload 'romacs-agent-complete-ui-setup "romacs-agent-complete-ui")
(defvar romacs-agent-complete-ui--hint)

(autoload 'romacs-agent-log--submit "romacs-agent-log-draft")
(autoload 'romacs-agent-log-interrupt "romacs-agent-log")
(autoload 'romacs-agent-log-interrupt-and-send "romacs-agent-log")
(autoload 'romacs-agent-log-history-previous "romacs-agent-log-draft")
(autoload 'romacs-agent-log-history-next "romacs-agent-log-draft")
(autoload 'romacs-agent-chat-attach "romacs-agent-menu")
(autoload 'romacs-agent-menu-map-popup "romacs-agent-menu")
(autoload 'romacs-agent-chat-switch "romacs-agent-menu")

(declare-function romacs-agent-log--separator "romacs-agent-log-render" (&optional force))

(defcustom romacs-agent-composer-floating t
  "Whether agent chats use a floating glass composer on graphic displays.
When non-nil, the chat buffer stays a pure read-only transcript and typing
opens a floating glass child frame anchored at the chat window's bottom."
  :type 'boolean
  :group 'romacs-agent)

(defcustom romacs-agent-composer-min-lines 1
  "Fewest text lines the floating composer shows."
  :type 'natnum
  :group 'romacs-agent)

(defcustom romacs-agent-composer-max-lines 10
  "Most text lines the floating composer grows to before scrolling."
  :type 'natnum
  :group 'romacs-agent)

;;; Faces

(defface romacs-agent-composer-glass '((t :inherit romacs-input-surface))
  "Elevated glass surface of the floating agent composer."
  :group 'romacs-agent)

;;; The rim

(defun romacs-agent-composer--rim-face (blank editing &optional slash)
  "The composer's edge: quiet while its draft is BLANK, the theme's accent
once there is one, a warning for EDITING a queued message, or SLASH's own.
The permission mode is said by its word, a border in its colour is an error's."
  (cond (editing 'romacs-agent-glyph-warn)
        ((and slash (plist-get (cdddr slash) :rim)))
        (blank 'romacs-input-rim)
        (t 'romacs-layer-glow)))

;;; State and lifecycle (backed by `romacs-input-session')

(defvar-local romacs-agent-composer--session nil
  "The `romacs-input-session' owned by this agent chat buffer.")
(put 'romacs-agent-composer--session 'permanent-local t)

(defvar-local romacs-agent-composer--fx nil
  "Active or settling slash-command state plist owned by a chat buffer.")
(put 'romacs-agent-composer--fx 'permanent-local t)

(defvar-local romacs-agent-composer--fx-settle-timer nil
  "One-shot timer clearing a settled slash-command pill for this chat.")
(put 'romacs-agent-composer--fx-settle-timer 'permanent-local t)

(defun romacs-agent-composer--session-of (chat)
  "Return CHAT's live `romacs-input-session', clearing stale entries."
  (when (buffer-live-p chat)
    (let ((s (buffer-local-value 'romacs-agent-composer--session chat)))
      (cond
       ((and (romacs-input-session-p s)
             (not (romacs-input-session-destroyed-p s))
             (buffer-live-p (romacs-input-session-buffer s)))
        s)
       (s
        (when (romacs-input-session-p s) (romacs-input-destroy s))
        (with-current-buffer chat (setq romacs-agent-composer--session nil))
        nil)))))

(defun romacs-agent-composer--anchor-window ()
  "Anchor window for the current composer buffer when live, or nil."
  (when-let* ((s (romacs-input-buffer-session))
              (win (romacs-input-session-window s))
              ((window-live-p win)))
    win))

(defun romacs-agent-composer--window-for (chat &optional window)
  "The window showing CHAT that anchors its floater, or nil if none shows it."
  (if-let* ((s (romacs-agent-composer--session-of chat)))
      (romacs-input-window-for s window)
    (when (buffer-live-p chat)
      (let ((shows (lambda (w) (and (window-live-p w) (eq (window-buffer w) chat) w))))
        (or (funcall shows window)
            (funcall shows (selected-window))
            (get-buffer-window chat t))))))

(defun romacs-agent-composer-active-p ()
  "Whether floating glass composers are active in this display."
  (and romacs-agent-composer-floating (romacs-input-active-p)))

(defun romacs-agent-composer-floating-p (chat)
  "Whether CHAT, a chat buffer, composes in a floating composer."
  (and (buffer-live-p chat) (buffer-local-value 'romacs-agent-log--floating chat)))

(defun romacs-agent-composer-visible-p (chat)
  "Whether CHAT's floating composer is currently visible."
  (when-let* ((s (romacs-agent-composer--session-of chat)))
    (romacs-input-visible-p s)))

(defun romacs-agent-composer--fx-cancel-settle ()
  "Cancel the current chat's pending slash command timer, if any."
  (when (timerp romacs-agent-composer--fx-settle-timer)
    (cancel-timer romacs-agent-composer--fx-settle-timer)
    (setq romacs-agent-composer--fx-settle-timer nil)))

(defun romacs-agent-composer--chat-killed ()
  "Kill this chat's companion composer, input session, and slash-fx state."
  (romacs-agent-composer--fx-cancel-settle)
  (setq romacs-agent-composer--fx nil)
  (when-let* ((s (romacs-agent-composer--session-of (current-buffer))))
    (romacs-input-destroy s)
    (setq romacs-agent-composer--session nil))
  ;; Let go first: a composer killed alone gives up the chat's draft.
  (when-let* ((composer romacs-agent-log--composer) ((buffer-live-p composer)))
    (setq romacs-agent-log--composer nil)
    (kill-buffer composer)))
(put 'romacs-agent-composer--chat-killed 'permanent-local-hook t)

;;; Draft edits

(defun romacs-agent-log--draft-buffer ()
  "The buffer holding this chat's composer draft."
  (if romacs-agent-log--floating
      (romacs-agent-composer-buffer (current-buffer))
    (current-buffer)))

(defun romacs-agent-log--draft-emptied (_beg _end _length)
  "Forget the draft ID when the user empties the composer.
Keep it during history recall and let undo restore it with the text."
  (when (and romacs-agent-log--draft-id
             (not romacs-agent-log--sending)
             (not romacs-agent-log--recalling)
             (markerp romacs-agent-log--input)
             (if romacs-agent-log--floating
                 (or (not (buffer-live-p romacs-agent-log--composer))
                     (zerop (buffer-size romacs-agent-log--composer)))
               (= romacs-agent-log--input (1+ (buffer-size)))))
    (let ((id romacs-agent-log--draft-id)
          (chat (current-buffer))
          (draft-buf (romacs-agent-log--draft-buffer)))
      (with-current-buffer draft-buf
        (when (listp buffer-undo-list)
          (push (if (eq draft-buf chat)
                    (list 'apply #'romacs-agent-log--draft-id-again id)
                  (list 'apply #'romacs-agent-log--draft-id-again id chat))
                buffer-undo-list))))
    (setq romacs-agent-log--draft-id nil)))

(defun romacs-agent-log--draft-id-again (id &optional chat)
  "Restore ID in CHAT or the current chat when undo restores the draft."
  (if (and chat (buffer-live-p chat))
      (with-current-buffer chat (setq romacs-agent-log--draft-id id))
    (setq romacs-agent-log--draft-id id)))

(defun romacs-agent-log--composer-plain (beg end _length)
  "Strip properties from text inserted between BEG and END in the draft.
A secret stays marked, so no save writes it (`romacs-agent-log--draft-saved');
what is typed after it is no part of it."
  (when (and (markerp romacs-agent-log--input) (< beg end) (>= beg romacs-agent-log--input)
             (or (text-properties-at beg)
                 (and (< (1+ beg) end)
                      (< (next-property-change beg nil end) end))))
    (let ((inhibit-modification-hooks t) (inhibit-read-only t))
      (while (< beg end)
        (let ((next (next-single-property-change beg 'romacs-secret nil end)))
          (set-text-properties beg next (and (romacs-secret-in beg next) '(romacs-secret t)))
          (setq beg next))))))

(defun romacs-agent-composer--open-p ()
  "Whether the current composer has an open input session."
  (when-let* ((session (romacs-input-buffer-session)))
    (romacs-input-session-open-p session)))

(defvar-local romacs-agent-composer--blank t
  "Whether the draft was blank as its composer last said so.")

(defun romacs-agent-composer--blank-p (buffer)
  "Whether BUFFER's draft has nothing in it to send."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (skip-chars-forward " \t\n\r")
      (eobp))))

(defun romacs-agent-composer--on-change (beg end length)
  "Keep the draft plain, and say anew what it is once that changed: blank or
not, or another slash command."
  (when (buffer-live-p romacs-agent-composer--chat)
    (let* ((comp (current-buffer))
           (chat romacs-agent-composer--chat)
           (slash (romacs-agent-composer-slash-match comp))
           (slash-changed (romacs-agent-composer--sync-slash-overlay slash))
           (blank (romacs-agent-composer--blank-p comp))
           (changed (or slash-changed (not (eq blank romacs-agent-composer--blank)))))
      (setq romacs-agent-composer--blank blank)
      (romacs-agent-log--composer-plain beg end length)
      (with-current-buffer chat
        (romacs-agent-log--draft-emptied beg end length))
      (when (and changed (romacs-agent-composer--open-p))
        (romacs-agent-composer-refresh-foot chat)))))

;;; Composer commands

(defun romacs-agent-composer--with-chat (fn &rest args)
  "Run FN with ARGS in the owning chat buffer."
  (let ((chat romacs-agent-composer--chat))
    (unless (buffer-live-p chat)
      (user-error "The chat buffer is gone"))
    (with-current-buffer chat (apply fn args))))

(defun romacs-agent-composer-send ()
  "Send or steer the composer's text in its owning chat."
  (interactive nil romacs-agent-composer-mode)
  (romacs-agent-composer--with-chat #'romacs-agent-log--submit 'send))

(defun romacs-agent-composer-queue ()
  "Queue the composer's text for after the current turn."
  (interactive nil romacs-agent-composer-mode)
  (romacs-agent-composer--with-chat #'romacs-agent-log--submit 'queue))

(defun romacs-agent-composer-interrupt ()
  "Interrupt the turn under way in the owning chat."
  (interactive nil romacs-agent-composer-mode)
  (romacs-agent-composer--with-chat #'romacs-agent-log-interrupt))

(defun romacs-agent-composer-interrupt-and-send ()
  "Run `romacs-agent-log-interrupt-and-send' for the owning chat."
  (interactive nil romacs-agent-composer-mode)
  (romacs-agent-composer--with-chat #'romacs-agent-log-interrupt-and-send))

(defun romacs-agent-composer-history-previous ()
  "Recall the previous prompt into the composer."
  (interactive nil romacs-agent-composer-mode)
  (romacs-agent-composer--with-chat #'romacs-agent-log-history-previous))

(defun romacs-agent-composer-history-next ()
  "Recall the next prompt into the composer."
  (interactive nil romacs-agent-composer-mode)
  (romacs-agent-composer--with-chat #'romacs-agent-log-history-next))

(defun romacs-agent-composer-attach (&optional ask)
  "Attach a file or image into the composer, forwarding prefix ASK."
  (interactive "P" romacs-agent-composer-mode)
  (romacs-agent-composer--with-chat #'romacs-agent-chat-attach ask))

(defun romacs-agent-composer-menu ()
  "Hide the composer (keeping its draft) and open the owning chat's menu."
  (interactive nil romacs-agent-composer-mode)
  (let ((chat romacs-agent-composer--chat))
    (unless (buffer-live-p chat)
      (user-error "The chat buffer is gone"))
    (romacs-agent-composer-hide chat t)
    (with-current-buffer chat (romacs-agent-menu-map-popup))))

(defun romacs-agent-composer-switch ()
  "Switch the chat's model or harness (`romacs-agent-chat-switch')."
  (interactive nil romacs-agent-composer-mode)
  (romacs-agent-composer--with-chat #'call-interactively #'romacs-agent-chat-switch))

(defun romacs-agent-composer-dismiss ()
  "Hide the floating composer, preserving its draft, and return to the chat."
  (interactive nil romacs-agent-composer-mode)
  (when (buffer-live-p romacs-agent-composer--chat)
    (romacs-agent-composer-hide romacs-agent-composer--chat t)))

(defun romacs-agent-composer-quit ()
  "Dismiss the floating composer via `C-g'.
Separate command from `romacs-agent-composer-dismiss' so key hints show
`ESC hide' instead of preferring the shorter `C-g'."
  (interactive nil romacs-agent-composer-mode)
  (romacs-agent-composer-dismiss))

(defun romacs-agent-composer-other-window (count)
  "Cycle windows on the root frame from inside the floating composer."
  (interactive "p" romacs-agent-composer-mode)
  (if-let* ((s (romacs-input-buffer-session)))
      (romacs-input-other-window s count)
    (other-window count)))

(autoload 'romacs-agent-log-activity-cursor-setup "romacs-agent-log-activity")
(autoload 'romacs-mode-menu "romacs-mode-menu" nil t)
(declare-function romacs-mode-menu-register-default "romacs-menu-registry" (mode target))
(with-eval-after-load 'romacs-mode-menu
  (romacs-mode-menu-register-default 'romacs-agent-composer-mode 'romacs-agent-composer-menu))

(autoload 'romacs-markdown-insert-link "romacs-markdown-links" nil t)

(defun romacs-agent-composer-end ()
  "Go to the end of the draft, keeping its last line at the bottom."
  (interactive nil romacs-agent-composer-mode)
  (call-interactively #'end-of-buffer)
  (when (eobp) (recenter -1)))

(defvar-keymap romacs-agent-composer-mode-map
  :doc "Keys of the floating agent composer."
  :parent romacs-floater-text-mouse-map
  "RET" #'romacs-agent-composer-send
  "S-<return>" #'newline
  "C-j" #'newline "<escape>" #'romacs-agent-composer-dismiss
  "C-g" #'romacs-agent-composer-quit
  "DEL" #'romacs-agent-log-attach-delete-backward
  "<remap> <end-of-buffer>" #'romacs-agent-composer-end
  "<remap> <yank>" #'romacs-agent-log-attach-yank
  "<remap> <other-window>" #'romacs-agent-composer-other-window
  ;; The last bound is the one a hint names.
  "C-c C-i" #'romacs-agent-composer-interrupt "C-c C-c" #'romacs-agent-composer-interrupt
  "C-c C-k" #'romacs-agent-composer-interrupt-and-send
  "C-c C-q" #'romacs-agent-composer-queue "C-c C-s" #'romacs-agent-composer-send
  "C-c C-v" #'romacs-agent-log-attach-view
  "C-c C-a" #'romacs-agent-composer-attach "C-c ?" #'romacs-mode-menu
  "C-c C-l" #'romacs-markdown-insert-link
  "C-c C-m" #'romacs-agent-composer-switch
  "<remap> <romacs-agent-chat-switch>" #'romacs-agent-composer-switch
  "M-p" #'romacs-agent-composer-history-previous
  "M-n" #'romacs-agent-composer-history-next)

(defun romacs-agent-composer--refill ()
  "Let redisplay fill a resized composer up to the end of the draft."
  (let* ((frame (romacs-input-session-frame (romacs-input-buffer-session)))
         (window (frame-root-window frame)))
    (when (= (window-point window) (point-max))
      (set-window-start window (point-min) t))))

(define-derived-mode romacs-agent-composer-mode fundamental-mode "Compose"
  "Major mode for a chat's floating glass composer."
  (buffer-enable-undo)
  (romacs-agent-complete-ui-setup)
  (setq-local romacs-agent-link-function
              (lambda ()
                (when (buffer-live-p romacs-agent-composer--chat)
                  (with-current-buffer romacs-agent-composer--chat (romacs-agent-link-here))))
              truncate-lines nil word-wrap t nobreak-char-display nil
              scroll-conservatively 101 scroll-margin 0
              cursor-type '(bar . 2)
              left-margin-width 1
              right-margin-width 1
              romacs-agent-log--input (point-min-marker))
  (face-remap-add-relative 'default 'romacs-agent-composer-glass)
  (romacs-layer-wrap-words (current-buffer))
  (display-line-numbers-mode -1)
  (romacs-agent-composer-tray-setup)
  (add-hook 'romacs-input-after-fit-hook #'romacs-agent-composer--refill nil t)
  (romacs-agent-log-attach-setup
   ;; Fitted anew, the composer draws what floats on top of it.
   (lambda ()
     (romacs-agent-composer-tray-reserve)
     (when (romacs-agent-composer--open-p)
       (romacs-agent-composer-fit (current-buffer) nil t))))
  (add-hook 'after-change-functions #'romacs-agent-composer--on-change nil t))

(defun romacs-agent-composer--title ()
  "Keep the OS window title on the owning chat buffer while composing."
  (let ((fmt (default-value 'frame-title-format)))
    (if (buffer-live-p romacs-agent-composer--chat)
        (format-mode-line fmt nil (get-buffer-window romacs-agent-composer--chat t)
                          romacs-agent-composer--chat)
      (format-mode-line fmt))))

(defun romacs-agent-composer--busy-p (chat)
  "Whether CHAT's session is actively running a foreground turn."
  (with-current-buffer chat
    (and (romacs-agent-log--running-p)
         (not (and romacs-agent-log--session
                   (romacs-agent--background-waiting-p romacs-agent-log--session))))))

(defvar-local romacs-agent-composer--focused nil
  "Whether this composer has the focus.  It is kept, not asked for: while
window hooks run, each frame in turn is the selected one.")

(defun romacs-agent-composer--follow-focus (window)
  "Draw this composer anew as WINDOW, which shows it, is selected or left."
  (setq romacs-agent-composer--focused (eq (window-frame window) (romacs-floater-focused-frame)))
  (when (buffer-live-p romacs-agent-composer--chat)
    (romacs-agent-composer-refresh-foot romacs-agent-composer--chat)))

(defun romacs-agent-composer--session-rim (chat)
  "Rim face callback for CHAT's `romacs-input-session'."
  (if (not (buffer-live-p chat))
      'romacs-input-rim
    (let ((editing (buffer-local-value 'romacs-agent-log-queue--editing chat))
          (comp (buffer-local-value 'romacs-agent-log--composer chat)))
      (romacs-agent-composer--rim-face
       ;; The accent is where the keys go: not here from another window, nor
       ;; while the card of attachments has them.
       (or (not (buffer-live-p comp)) (romacs-agent-composer--blank-p comp)
           (not (buffer-local-value 'romacs-agent-composer--focused comp))
           (with-current-buffer comp (romacs-attach-editing-p)))
       editing
       (and (not editing) (buffer-live-p comp) (romacs-agent-composer-slash-match comp))))))

(defun romacs-agent-composer--session-pill (chat)
  "Pill callback returning (LABEL . RIM) for CHAT when collapsed, or nil."
  (when (romacs-agent-composer-floating-p chat)
    (or (romacs-agent-composer--fx-pill (buffer-local-value 'romacs-agent-composer--fx chat))
        (when-let* ((comp (buffer-local-value 'romacs-agent-log--composer chat))
                    (words (romacs-agent-composer--draft-start comp)))
          (let ((slash (romacs-agent-composer-slash-match comp))
                (hint (buffer-local-value 'romacs-agent-composer-resume-hint chat)))
            (cons (romacs-agent-composer--draft-pill words slash hint)
                  (or (plist-get (cdddr slash) :rim) 'romacs-input-rim)))))))

(defun romacs-agent-composer-pill-p (chat)
  "Whether the pill of CHAT's hidden composer shows."
  (when-let* ((s (romacs-agent-composer--session-of chat))) (romacs-input-pill-visible-p s)))

(defun romacs-agent-composer--create-session (chat comp)
  "Create and store CHAT's single `romacs-input-session' for COMP."
  (let ((session (romacs-input-create
                  :owner chat
                  :buffer comp
                  :min-lines romacs-agent-composer-min-lines
                  :max-lines romacs-agent-composer-max-lines
                  :align 'left
                  :side-inset 0 :bottom-inset 12 :top-inset 12
                  :placeholder (romacs-agent-composer--placeholder nil)
                  :foot-fn (lambda (w) (romacs-agent-composer--chat-foot chat w))
                  :rim-fn (lambda () (romacs-agent-composer--session-rim chat))
                  :pill-fn (lambda () (romacs-agent-composer--session-pill chat))
                  :cover-fn #'romacs-agent-log-foot-cover
                  :on-pill-click (lambda (_s win) (romacs-agent-composer-open chat win)))))
    (with-current-buffer chat
      (setq romacs-agent-composer--session session)
      (romacs-agent-log-activity-cursor-setup))
    (with-current-buffer comp
      (add-hook 'window-selection-change-functions #'romacs-agent-composer--follow-focus nil t))
    session))

(defun romacs-agent-composer--ensure-session (chat)
  "Return CHAT's `romacs-input-session', creating buffer and session once."
  (or (romacs-agent-composer--session-of chat)
      (let ((comp (romacs-agent-composer-buffer chat)))
        (or (romacs-agent-composer--session-of chat)
            (romacs-agent-composer--create-session chat comp)))))

(defun romacs-agent-composer-buffer (chat)
  "Return CHAT's companion composer buffer, creating it once."
  (with-current-buffer chat
    (if (buffer-live-p romacs-agent-log--composer)
        romacs-agent-log--composer
      (let* ((id (and romacs-agent-log--session (romacs-agent-id romacs-agent-log--session)))
             (buf (generate-new-buffer (format " *agent-composer:%s*" (or id (buffer-name chat))))))
        (with-current-buffer buf
          (romacs-agent-composer-mode)
          (setq-local romacs-agent-composer--chat chat
                      ;; A draft's lines are as far apart as the page's.
                      line-spacing (buffer-local-value 'line-spacing chat)
                      frame-title-format '(:eval (romacs-agent-composer--title))))
        (setq romacs-agent-log--composer buf)
        (add-hook 'kill-buffer-hook #'romacs-agent-composer--chat-killed nil t)
        (romacs-agent-composer--create-session chat buf)
        (when-let* ((text romacs-agent-log--draft-left))
          (setq romacs-agent-log--draft-left nil)
          (with-current-buffer buf (insert text)))
        buf))))

;;; Slash command actions

(defun romacs-agent-composer--refresh-separator ()
  "Refresh the current chat buffer's separator when initialized."
  (when (and (fboundp 'romacs-agent-log--separator) romacs-agent-log--end)
    (romacs-agent-log--separator)))

(defun romacs-agent-composer--refresh-fx (chat)
  "Show the current CHAT's slash command state wherever it appears."
  (romacs-agent-composer-sync-pill chat)
  (romacs-agent-composer-refresh-foot chat)
  (romacs-agent-composer--refresh-separator))

(defun romacs-agent-composer-slash-clear (chat)
  "Remove any active or settling slash command state on CHAT."
  (when (buffer-live-p chat)
    (with-current-buffer chat
      (romacs-agent-composer--fx-cancel-settle)
      (setq romacs-agent-composer--fx nil)
      (romacs-agent-composer--refresh-fx chat))))

(cl-defun romacs-agent-composer-slash-start (chat name &key deferred before-pct)
  "Show the in-flight state of slash command NAME on CHAT."
  (when (and (buffer-live-p chat) (romacs-agent-composer-slash-spec name))
    (with-current-buffer chat
      (romacs-agent-composer--fx-cancel-settle)
      (let ((pct (or before-pct
                     (and (equal name "compact")
                          (romacs-agent-context-percent romacs-agent-log--session)))))
        (setq romacs-agent-composer--fx
              (list :name name :phase 'active :start (float-time)
                    :deferred (and deferred t) :before-pct pct)))
      (add-hook 'kill-buffer-hook #'romacs-agent-composer--chat-killed nil t)
      (romacs-agent-composer--refresh-fx chat))))

(defun romacs-agent-composer-slash-finish (chat phase &optional after-pct)
  "Settle CHAT's active slash command to PHASE (`done' or `failed')."
  (when (buffer-live-p chat)
    (with-current-buffer chat
      (when-let* ((fx romacs-agent-composer--fx)
                  ((eq (plist-get fx :phase) 'active)))
        (romacs-agent-composer--fx-cancel-settle)
        (setq romacs-agent-composer--fx
              (plist-put (plist-put (copy-sequence fx) :phase phase) :after-pct after-pct))
        (romacs-agent-composer--refresh-fx chat)
        (let ((delay (if (eq phase 'failed) 2.5 2.2)))
          (setq romacs-agent-composer--fx-settle-timer
                (run-at-time delay nil #'romacs-agent-composer-slash-clear chat)))))))

(defun romacs-agent-composer-slash-doing (chat)
  "Return divider (STATE . WORDS) for CHAT's active slash effect, or nil."
  (when-let* (((buffer-live-p chat))
              (fx (buffer-local-value 'romacs-agent-composer--fx chat))
              ((not (plist-get fx :deferred)))
              (text (romacs-agent-composer--fx-status-text fx)))
    (cons 'working text)))

(defun romacs-agent-composer-observe-event (chat session event)
  "Drive CHAT's slash-command state from SESSION's live EVENT."
  (when (buffer-live-p chat)
    (let ((type (plist-get event :type))
          (fx (buffer-local-value 'romacs-agent-composer--fx chat)))
      (cond
       ((not (and fx (eq (plist-get fx :phase) 'active)))
        (when (and (eq type 'input)
                   (eq (romacs-agent--harness-get session :compact-input) 'prompt)
                   (romacs-agent--compact-command-p
                    (plist-get event :text) (plist-get event :own) (plist-get event :messages)))
          (romacs-agent-composer-slash-start
           chat "compact" :before-pct (romacs-agent-context-percent session))
          nil))
       ((equal (plist-get fx :name) "compact")
        (pcase type
          ('error (romacs-agent-composer-slash-finish chat 'failed))
          ('done
           (romacs-agent-composer-slash-finish
            chat (if (plist-get event :error) 'failed 'done) (romacs-agent-context-percent session)))
          ((and 'compacted (guard (eq (romacs-agent-state session) 'idle)))
           (romacs-agent-composer-slash-finish chat 'done (romacs-agent-context-percent session)))
          ('exit
           (romacs-agent-composer-slash-finish
            chat (if (eql (plist-get event :status) 0) 'done 'failed)
            (romacs-agent-context-percent session)))))
       ((equal (plist-get fx :name) "clear")
        (pcase type
          ('renewed (romacs-agent-composer-slash-finish chat 'done))
          ((and 'done (guard (plist-get fx :deferred)))
           (with-current-buffer chat
             (setq romacs-agent-composer--fx (plist-put (copy-sequence fx) :deferred nil))
             (romacs-agent-composer-sync-pill chat)))
          ((and 'error (guard (not (plist-get fx :deferred))))
           (romacs-agent-composer-slash-finish chat 'failed))))))))

;;; Public floating composer operations (thin wrappers over `romacs-input')

(defun romacs-agent-composer-sync-pill (chat &optional window)
  "Show CHAT's bottom action or draft pill when composer is hidden, else hide it."
  (when-let* ((s (or (romacs-agent-composer--session-of chat)
                     (and (romacs-agent-composer-floating-p chat)
                          (buffer-local-value 'romacs-agent-composer--fx chat)
                          (romacs-agent-composer--ensure-session chat)))))
    (romacs-input-sync-pill s window)))

(defun romacs-agent-composer--placeholder (running)
  "What a blank draft says: whom it goes to, an agent RUNNING or not."
  (if running "Steer the agent…" "Ask anything…"))

(defun romacs-agent-composer--chat-foot (chat width)
  "The foot of CHAT's composer, WIDTH columns wide."
  (when (buffer-live-p chat)
    (let ((comp (buffer-local-value 'romacs-agent-log--composer chat))
          ;; The keys are of the question that waits, if any.
          (asked (romacs-layer-question-reads-p)))
      (with-current-buffer (if (buffer-live-p comp) comp chat)
        (if-let* (((not asked)) (keys (romacs-attach-edit-keys)))
            (romacs-agent-composer--keys-foot keys width)
          (romacs-agent-composer--foot
           (buffer-local-value 'romacs-agent-log--session chat) width
           :chip (romacs-agent-ui-chip-of chat)
           :blank (or (not (buffer-live-p comp)) (romacs-agent-composer--blank-p comp))
           :running (romacs-agent-composer--busy-p chat)
           :editing (buffer-local-value 'romacs-agent-log-queue--editing chat)
           :sending (buffer-local-value 'romacs-agent-log--sending chat)
           :slash (and (buffer-live-p comp) (romacs-agent-composer-slash-match comp))
           :fx (buffer-local-value 'romacs-agent-composer--fx chat)
           :menu (and (buffer-live-p comp) romacs-agent-complete-ui--hint)
           :away (or asked (not romacs-agent-composer--focused))))))))

(defun romacs-agent-composer-refresh-foot (chat)
  "Say anew what CHAT's floating composer is: its foot, rim and placeholder."
  (when-let* ((s (romacs-agent-composer--session-of chat)))
    (let ((placeholder (romacs-agent-composer--placeholder (romacs-agent-composer--busy-p chat))))
      (unless (equal placeholder (romacs-input-session-placeholder s))
        (setf (romacs-input-session-placeholder s) placeholder)
        (romacs-input-sync-placeholder (romacs-input-session-buffer s) (romacs-input-session-start-ov s) placeholder)))
    (romacs-input-refresh-foot s)))

(defun romacs-agent-composer--question ()
  "Draw the foot of the selected composer anew: a question starts or has ended."
  (when-let* ((chat (buffer-local-value 'romacs-agent-composer--chat (window-buffer))) ((buffer-live-p chat)))
    (romacs-agent-composer-refresh-foot chat)))
(add-hook 'romacs-layer-question-hook #'romacs-agent-composer--question)

(defun romacs-agent-composer-fit (comp &optional window force)
  "Position and size COMP's glass layer at the bottom of WINDOW."
  (when-let* (((buffer-live-p comp))
              (chat (buffer-local-value 'romacs-agent-composer--chat comp))
              (s (romacs-agent-composer--session-of chat)))
    (setf (romacs-input-session-min-lines s) romacs-agent-composer-min-lines
          (romacs-input-session-max-lines s) romacs-agent-composer-max-lines)
    (romacs-input-fit s window force)))

(defvar romacs-agent-composer-open-functions nil
  "Functions called with the composer buffer each time it opens.")

(defun romacs-agent-composer-open (chat &optional window initial-char)
  "Open and focus CHAT's floating glass composer over WINDOW, then run
`romacs-agent-composer-open-functions'.
When INITIAL-CHAR is non-nil (a character or string), insert it at point."
  (let ((s (romacs-agent-composer--ensure-session chat)))
    (setf (romacs-input-session-min-lines s) romacs-agent-composer-min-lines
          (romacs-input-session-max-lines s) romacs-agent-composer-max-lines)
    (prog1 (romacs-input-open s window initial-char)
      (romacs-agent--run-hook 'romacs-agent-composer-open-functions
                              (romacs-input-session-buffer s)))))

(defun romacs-agent-composer-hide (chat &optional return-focus)
  "Hide CHAT's floating composer, optionally returning focus to its chat window.
When a non-empty draft remains and CHAT is visible, collapses into a
1-line floating glass draft pill in the same spot."
  (when-let* ((s (romacs-agent-composer--session-of chat)))
    (romacs-input-hide s return-focus)))

(provide 'romacs-agent-composer)
;;; romacs-agent-composer.el ends here
