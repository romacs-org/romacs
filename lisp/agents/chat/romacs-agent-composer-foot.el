;;; romacs-agent-composer-foot.el --- What a floating composer says of itself  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The words round a draft: the composer's foot and the pill it leaves when
;; hidden, made of values alone.  The draft comes first, so the foot is one
;; quiet line under it: at the left what the draft goes to, or what is being
;; done with it, at the right the one key that matters now.  The other keys
;; are in the menu that key opens while the draft is empty.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-input-core)
(require 'romacs-agent-glyphs)
(require 'romacs-agent-ui-marks)
(require 'romacs-agent-log-core)
(require 'romacs-agent-composer-slash)
(require 'romacs-quantity)

(defface romacs-agent-composer-hint '((t :inherit romacs-input-hint))
  "Key hints in the floating composer's foot and draft pill."
  :group 'romacs-agent)

(defface romacs-agent-composer-draft-pill '((t :inherit romacs-input-surface))
  "Saved-draft indicator in the floating pill when the composer is hidden."
  :group 'romacs-agent)

(defface romacs-agent-composer-mode-plan '((t :inherit romacs-input-badge))
  "Contrast-floored non-error accent face for `plan' mode in the composer."
  :group 'romacs-agent)

(defvar-local romacs-agent-composer-editing-state-function nil
  "Function returning a styled modal state for the composer's foot.")

;;; The foot

(defun romacs-agent-composer--mode-kind (session)
  "Non-default permission-mode symbol for SESSION, or nil."
  (when-let* ((session)
              (kind (romacs-agent-ui--mode-kind session))
              ((not (eq kind 'ask))))
    kind))

(defun romacs-agent-composer--mode-badge (session)
  "SESSION's permission mode when it is not the default, or nil."
  (when-let* ((kind (romacs-agent-composer--mode-kind session)))
    (propertize (symbol-name kind)
                'face (pcase kind
                        ('plan 'romacs-agent-composer-mode-plan)
                        ;; It has no colour of its own: the draft's, not the foot's.
                        ('bypass 'romacs-input-header)
                        (_ (romacs-agent-ui--mode-face kind))))))

(defun romacs-agent-composer--slash-badge (slash)
  "The matched SLASH command and what it does, or nil."
  (when slash
    (let ((spec (cdddr slash)))
      (concat (propertize (concat "/" (car slash)) 'face (or (plist-get spec :face) 'romacs-input-header))
              (when-let* ((summary (plist-get spec :summary)))
                (propertize (concat " · " summary) 'face 'romacs-agent-composer-hint))))))

(defun romacs-agent-composer--fx-status-text (fx &optional spec)
  "In-flight phrase for slash FX, using its command SPEC when supplied."
  (when-let* (((eq (plist-get fx :phase) 'active))
              (spec (or spec (romacs-agent-composer-slash-spec (plist-get fx :name)))))
    (concat (or (and (plist-get fx :deferred) (plist-get spec :deferred-status))
                (plist-get spec :status))
            "…")))

(defun romacs-agent-composer--doing (editing sending slash fx)
  "What is being done with the draft, EDITING a queued message, SENDING it,
SLASH or FX, a command to run or running; nil for a plain draft."
  (cond (sending (concat (romacs-agent-glyph 'waiting) " sending…"))
        (editing (propertize (concat (romacs-agent-glyph 'queue-held) " editing a queued message")
                             'face 'romacs-agent-glyph-warn))
        ((romacs-agent-composer--slash-badge slash))
        ((when-let* ((spec (and fx (romacs-agent-composer-slash-spec (plist-get fx :name))))
                     (text (romacs-agent-composer--fx-status-text fx spec)))
           (propertize text 'face (or (plist-get spec :face) 'romacs-agent-composer-hint))))))

(defun romacs-agent-composer--key (blank running editing sending slash menu)
  "The key that matters now, (COMMAND . LABEL), or nil while SENDING: over
an open MENU, for a BLANK draft, one to a RUNNING agent, one EDITING a queued
message, one that is a SLASH command."
  (cond ((eq menu 'held) nil)
        (menu '(romacs-capf-accept . "choose"))
        (sending nil)
        (editing '(romacs-agent-composer-send . "save"))
        ((and blank running) '(romacs-agent-composer-interrupt . "stop"))
        (blank '(romacs-mode-menu . "keys"))
        (t (cons 'romacs-agent-composer-send
                 (or (plist-get (cdddr slash) :verb) (if running "steer" "send"))))))

(defun romacs-agent-composer--key-hint (key width)
  "KEY, a (COMMAND . LABEL), as its binding here says it in WIDTH columns;
empty where it does not fit."
  (let ((text (if key (romacs-input-format-hints (list key)) "")))
    (if (> (string-width text) width) "" text)))

(defun romacs-agent-composer--keys-foot (keys width)
  "A foot of KEYS, (KEY . LABEL) each, those that fit in WIDTH columns, the
last at its right end."
  (let* ((words (mapcar (pcase-lambda (`(,key . ,label))
                          (concat (propertize key 'face 'romacs-input-key) " "
                                  (propertize label 'face 'romacs-agent-composer-hint)))
                        keys))
         (last (car (last words)))
         (room (- width (string-width last) 6))
         (left nil))
    (dolist (word (butlast words))
      (when (>= (setq room (- room (string-width word) 3)) 0) (push word left)))
    (romacs-input-format-header (string-join (nreverse left) "   ") last width)))

(cl-defun romacs-agent-composer--foot (session width &key chip blank running editing sending slash fx menu away)
  "The foot of a draft to SESSION, WIDTH columns wide: CHIP, what the chat
runs on (`romacs-agent-ui-chip-of'), or what is being done with the draft, the
permission mode, and the one key for it (`romacs-agent-composer--key'), none
while the keys go elsewhere, AWAY."
  (let* ((slash (unless editing slash))
         (state (when romacs-agent-composer-editing-state-function
                  (string-trim (or (funcall romacs-agent-composer-editing-state-function) ""))))
         (left (string-join
                (delq nil (list (or (romacs-agent-composer--doing editing sending slash fx)
                                    (and chip (romacs-agent-ui-chip-copy chip "\\[romacs-agent-composer-switch]")))
                                (romacs-agent-composer--mode-badge session)))
                " · "))
         (left (if (member state '(nil "")) left (concat state "  " left)))
         (romacs-key-hint-maps (and (keymapp menu) (list menu)))
         (key (unless away (romacs-agent-composer--key blank running editing sending slash menu))))
    (romacs-input-format-header
     left (romacs-agent-composer--key-hint key (- width (string-width left) 4)) width)))

;;; The pill of a hidden composer

(defvar-local romacs-agent-composer-resume-hint
  " · type or \\<romacs-agent-log-transcript-map>\\[romacs-agent-log-composer] to resume "
  "A chat's draft pill hint: a `romacs-key-hint' template saying how the
draft resumes.  An editing style sets it in the chats it takes over.")

(defconst romacs-agent-composer--pill-words 36
  "Columns of a draft its pill shows.")

(defun romacs-agent-composer--whole-words (text width)
  "TEXT in at most WIDTH columns, cut after a word where it has one there."
  (let* ((cut (romacs-truncate text width))
         (space (and (not (equal cut text)) (string-search " " cut (max 0 (- (length cut) 16)))))
         (next nil))
    (while (and space (setq next (string-search " " cut (1+ space)))) (setq space next))
    (if space (concat (substring cut 0 space) "…") cut)))

(defun romacs-agent-composer--draft-start (buffer)
  "How BUFFER's draft starts, on one line, its links by their labels; its
length alone where a secret is in it; nil when it is blank."
  (with-current-buffer buffer
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (skip-chars-forward " \t\n\r")
        (unless (eobp)
          (let ((end (min (point-max) (+ (point) 600))))
            (if (romacs-secret-in (point) end)
                (format "draft (%s)" (romacs-counted (- (point-max) (point)) "char"))
              (let* ((text (buffer-substring-no-properties (point) end))
                     (text (replace-regexp-in-string "\\[\\([^]\n]*\\)\\]([^)\n]*)" "\\1" text))
                     (text (string-trim (replace-regexp-in-string "[ \t\n\r]+" " " text))))
                (romacs-agent-composer--whole-words text romacs-agent-composer--pill-words)))))))))

(defun romacs-agent-composer--draft-pill (words &optional slash hint)
  "The pill of a hidden draft that starts with WORDS, a SLASH command or nil,
ending in HINT, a `romacs-key-hint' template, or the default resume hint."
  (when words
    (concat " " (propertize (romacs-agent-glyph 'edit) 'face 'romacs-agent-composer-hint) " "
            (propertize words 'face (or (and slash (plist-get (cdddr slash) :face))
                                            'romacs-agent-composer-draft-pill))
            (romacs-input-format-hint
             (or hint (default-value 'romacs-agent-composer-resume-hint))))))

(defun romacs-agent-composer--fx-delta (before after)
  "Show context AFTER a command, including BEFORE if usage dropped."
  (when (integerp after)
    (if (and (integerp before) (< after before))
        (propertize (format " · %d%% → %d%%" before after) 'face 'romacs-agent-glyph-ok)
      (propertize (format " · %d%%" after) 'face 'romacs-agent-composer-hint))))

(defun romacs-agent-composer--fx-pill (fx)
  "Return the action pill (LABEL . RIM) for slash FX, or nil."
  (when-let* ((fx)
              (spec (romacs-agent-composer-slash-spec (plist-get fx :name))))
    (let ((before (plist-get fx :before-pct)))
      (cl-flet ((pill (role rim text &optional pct)
                  (let* ((working (eq role 'working))
                         (face (if working (or (plist-get spec :face) 'romacs-agent-composer-draft-pill) rim)))
                    (cons (concat " " (romacs-agent-glyph-styled role face) (if working "  " " ")
                                  (propertize text 'face 'romacs-agent-composer-draft-pill)
                                  pct " ")
                          rim))))
        (pcase (plist-get fx :phase)
          ('done
           (pill 'ok 'romacs-agent-glyph-ok (or (plist-get spec :done) "done")
                 (romacs-agent-composer--fx-delta before (plist-get fx :after-pct))))
          ('failed
           (pill 'failed 'romacs-agent-glyph-fail (or (plist-get spec :fail) "failed")))
          (_
           (pill 'working (or (plist-get spec :rim) 'romacs-input-rim)
                 (or (romacs-agent-composer--fx-status-text fx spec) "")
                 (when (integerp before)
                   (propertize (format "  %d%%" before) 'face 'romacs-agent-composer-hint)))))))))

(provide 'romacs-agent-composer-foot)
;;; romacs-agent-composer-foot.el ends here
