;;; romacs-term-input.el --- Logical key encoding and text sending for terminals -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Public terminal input engine: logical key-name parsing (including
;; `ctrl+c' aliases), key encoding via `romacs--term-encode-event',
;; bracketed-paste encoding, and validated sending to running
;; `romacs-term' buffers.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-term)

(declare-function romacs--term-send "terminal.rs" (session bytes))
(declare-function romacs--term-encode-event "terminal.rs" (event &optional application-cursor kitty-flags))
(declare-function romacs--term-state "terminal.rs" (session))

(defconst romacs-term-input--key-aliases
  '(("enter" . "RET") ("return" . "RET") ("ret" . "RET")
    ("tab" . "TAB") ("backtab" . "<backtab>")
    ("esc" . "ESC") ("escape" . "ESC")
    ("bs" . "DEL") ("backspace" . "DEL")
    ("del" . "<delete>") ("delete" . "<delete>")
    ("space" . "SPC") ("spc" . "SPC")
    ("up" . "<up>") ("down" . "<down>") ("left" . "<left>") ("right" . "<right>")
    ("home" . "<home>") ("end" . "<end>")
    ("pgup" . "<prior>") ("pageup" . "<prior>")
    ("pgdn" . "<next>") ("pagedown" . "<next>")
    ("ins" . "<insert>") ("insert" . "<insert>")
    ("f1" . "<f1>") ("f2" . "<f2>") ("f3" . "<f3>") ("f4" . "<f4>")
    ("f5" . "<f5>") ("f6" . "<f6>") ("f7" . "<f7>") ("f8" . "<f8>")
    ("f9" . "<f9>") ("f10" . "<f10>") ("f11" . "<f11>") ("f12" . "<f12>"))
  "Case-insensitive logical key aliases mapped to Elisp `key-parse' syntax.")

(defconst romacs-term-input--mod-aliases
  '(("ctrl" . "C-") ("control" . "C-")
    ("alt" . "M-") ("meta" . "M-")
    ("shift" . "S-"))
  "Modifier prefixes accepted in `mod+key' terminal key names.")

;;;; Pure validation and encoding

(defun romacs-term-input--normalize-plus-key (spec)
  "Convert `ctrl+c'-style key SPEC into Elisp `key-parse' syntax."
  (let* ((parts (split-string spec "+"))
         (mods (butlast parts))
         (base (car (last parts)))
         (prefixes (mapcar (lambda (m)
                             (or (cdr (assoc (downcase m) romacs-term-input--mod-aliases))
                                 (user-error "Invalid terminal key modifier: %s" spec)))
                           mods))
         (mapped (or (cdr (assoc (downcase base) romacs-term-input--key-aliases)) base)))
    (when (string-empty-p base)
      (user-error "Invalid terminal key: %s" spec))
    (concat (apply #'concat prefixes) mapped)))

(defun romacs-term-input--normalize-key (spec)
  "Normalize logical key name SPEC into Elisp `key-parse' syntax."
  (unless (and (stringp spec) (not (string-empty-p spec)))
    (user-error "Invalid terminal key: %S" spec))
  (cond ((and (> (length spec) 1) (string-search "+" spec))
         (romacs-term-input--normalize-plus-key spec))
        ((cdr (assoc (downcase spec) romacs-term-input--key-aliases)))
        (t spec)))

(defun romacs-term-input--parse-key-event (spec)
  "Parse single logical key name SPEC into one Elisp key event."
  (let* ((normalized (romacs-term-input--normalize-key spec))
         (parsed (condition-case nil (key-parse normalized) (error nil))))
    (unless (and parsed (= (length parsed) 1))
      (user-error "Invalid terminal key: %s" spec))
    (aref parsed 0)))

(defun romacs-term-encode-keys (keys &optional app-cursor kitty-flags)
  "Validate and encode every key in sequence KEYS before any write.
KEYS is a non-empty vector or list of logical key names (Emacs `key-parse'
syntax or aliases such as `ctrl+c', `esc', `enter').  Returns a list of
byte strings encoded for APP-CURSOR and KITTY-FLAGS."
  (unless (and (or (vectorp keys) (proper-list-p keys)) (> (length keys) 0))
    (user-error "keys must be a non-empty array of key names"))
  (cl-loop for spec in (if (vectorp keys) (append keys nil) keys)
           for event = (romacs-term-input--parse-key-event spec)
           for bytes = (condition-case err
                           (romacs--term-encode-event event app-cursor kitty-flags)
                         (error (user-error "Invalid terminal key %s: %s"
                                            spec (error-message-string err))))
           when (or (not (stringp bytes)) (string-empty-p bytes))
           do (user-error "Unsupported terminal key: %s" spec)
           collect bytes))

(defun romacs-term-encode-text (text &optional paste bracketed)
  "Encode TEXT for terminal input; honor BRACKETED paste when PASTE or multiline."
  (let ((as-paste (or paste (and (string-search "\n" text) t))))
    (cond ((and as-paste bracketed)
           (concat "\e[200~"
                   (replace-regexp-in-string "[\e\C-c]" "" text)
                   "\e[201~"))
          (as-paste
           (replace-regexp-in-string "\r?\n" "\r" text))
          (t text))))

;;;; Sending to running terminals

(defun romacs-term-require-running (buffer)
  "Return `(SESSION . STATE)' for running terminal BUFFER.
Signals `user-error' if BUFFER is not running."
  (with-current-buffer buffer
    (let* ((session romacs-term-session)
           (state (and session (ignore-errors (romacs--term-state session)))))
      (unless (and session (or (plist-get state :running) (romacs-term-running-p)))
        (user-error "Terminal %s is not running" (buffer-name buffer)))
      (cons session (or state '(:running t))))))

(defun romacs-term-send-bytes (buffer chunks)
  "Send each non-empty byte string in CHUNKS to BUFFER's active session.
Returns non-nil when at least one chunk was written."
  (with-current-buffer buffer
    (unless romacs-term-session
      (user-error "Terminal %s is not running" (buffer-name buffer)))
    (let ((sent nil))
      (dolist (bytes chunks sent)
        (unless (string-empty-p bytes)
          (romacs--term-send romacs-term-session bytes)
          (setq sent t))))))

(defun romacs-term-send-keys (buffer keys)
  "Validate and encode all KEYS for running terminal BUFFER, then send them.
Returns the number of keys sent."
  (pcase-let* ((`(,_session . ,state) (romacs-term-require-running buffer))
               (encoded (romacs-term-encode-keys
                         keys
                         (plist-get state :application-cursor)
                         (plist-get state :kitty-flags))))
    (romacs-term-send-bytes buffer encoded)
    (length encoded)))

(defun romacs-term-send-text (buffer text &optional paste)
  "Encode TEXT for running terminal BUFFER and send it, honoring bracketed paste.
Returns a plist `(:sent BOOL :bracketed-paste BOOL)'."
  (pcase-let* ((`(,_session . ,state) (romacs-term-require-running buffer))
               (bracketed (and (plist-get state :bracketed-paste) t))
               (as-paste (and (or paste (string-search "\n" text)) t))
               (encoded (romacs-term-encode-text text paste bracketed)))
    (list :sent (and (romacs-term-send-bytes buffer (list encoded)) t)
          :bracketed-paste (and bracketed as-paste t))))

(provide 'romacs-term-input)
;;; romacs-term-input.el ends here
