;;; romacs-agent-term.el --- Agent-native terminal MCP tools -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Leaf MCP bridge exposing `term_*' tools over live `romacs-term'
;; buffers (`romacs-term.el', `romacs-term-events.el',
;; `romacs-term-attention.el').  Never enters the `romacs-agent'
;; session DAG.  Agents list, open (without stealing focus by default),
;; read (visible, recent, recent-unwrapped, last-output), send validated
;; keys/text (honoring bracketed paste), run shell commands (guarded by
;; `require_prompt' by default), and wait non-blockingly via
;; `romacs-agent-term-wait'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-mcp)
(require 'romacs-term)
(require 'romacs-term-compat)
(require 'romacs-term-events)
(require 'romacs-term-attention)
(require 'romacs-agent-term-wait)

(declare-function romacs--term-send "terminal.rs" (session bytes))
(declare-function romacs--term-encode-event "terminal.rs" (event &optional application-cursor kitty-flags))
(declare-function romacs--term-marks "terminal.rs" (session))

(defvar-local romacs-agent-term--size nil
  "Recorded `(COLS . ROWS)' for a background terminal opened via `term_open'.")

(defconst romacs-agent-term--key-aliases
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

(defconst romacs-agent-term--mod-aliases
  '(("ctrl" . "C-") ("control" . "C-")
    ("alt" . "M-") ("meta" . "M-")
    ("shift" . "S-"))
  "Modifier prefixes accepted in `mod+key' terminal key names.")

;;;; Pure validation and encoding

(defun romacs-agent-term--normalize-plus-key (spec)
  "Convert `ctrl+c'-style key SPEC into Elisp `key-parse' syntax."
  (let* ((parts (split-string spec "+"))
         (mods (butlast parts))
         (base (car (last parts)))
         (prefixes (mapcar (lambda (m)
                             (or (cdr (assoc (downcase m) romacs-agent-term--mod-aliases))
                                 (user-error "Invalid terminal key modifier: %s" spec)))
                           mods))
         (mapped (or (cdr (assoc (downcase base) romacs-agent-term--key-aliases)) base)))
    (when (string-empty-p base)
      (user-error "Invalid terminal key: %s" spec))
    (concat (apply #'concat prefixes) mapped)))

(defun romacs-agent-term--normalize-key (spec)
  "Normalize logical key name SPEC into Elisp `key-parse' syntax."
  (unless (and (stringp spec) (not (string-empty-p spec)))
    (user-error "Invalid terminal key: %S" spec))
  (cond ((and (> (length spec) 1) (string-search "+" spec))
         (romacs-agent-term--normalize-plus-key spec))
        ((cdr (assoc (downcase spec) romacs-agent-term--key-aliases)))
        (t spec)))

(defun romacs-agent-term--parse-key-event (spec)
  "Parse single logical key name SPEC into one Elisp key event."
  (let* ((normalized (romacs-agent-term--normalize-key spec))
         (parsed (condition-case nil (key-parse normalized) (error nil))))
    (unless (and parsed (= (length parsed) 1))
      (user-error "Invalid terminal key: %s" spec))
    (aref parsed 0)))

(defun romacs-agent-term--encode-keys (keys app-cursor kitty-flags)
  "Validate and encode every key in JSON vector KEYS before any write.
Returns a list of byte strings encoded for APP-CURSOR and KITTY-FLAGS."
  (unless (and (vectorp keys) (> (length keys) 0))
    (user-error "keys must be a non-empty array of key names"))
  (cl-loop for spec across keys
           for event = (romacs-agent-term--parse-key-event spec)
           for bytes = (condition-case err
                           (romacs--term-encode-event event app-cursor kitty-flags)
                         (error (user-error "Invalid terminal key %s: %s"
                                            spec (error-message-string err))))
           when (or (not (stringp bytes)) (string-empty-p bytes))
           do (user-error "Unsupported terminal key: %s" spec)
           collect bytes))

(defun romacs-agent-term--encode-text (text paste bracketed)
  "Encode TEXT for terminal input; honor BRACKETED paste when PASTE or multiline."
  (let ((as-paste (or paste (and (string-search "\n" text) t))))
    (cond ((and as-paste bracketed)
           (concat "\e[200~"
                   (replace-regexp-in-string "[\e\C-c]" "" text)
                   "\e[201~"))
          (as-paste
           (replace-regexp-in-string "\r?\n" "\r" text))
          (t text))))

(defun romacs-agent-term--check-dimension (value name minimum)
  "Validate terminal dimension VALUE for NAME (>= MINIMUM and <= 65535)."
  (unless (and (integerp value) (>= value minimum) (<= value 65535))
    (user-error "%s must be an integer between %d and 65535" name minimum))
  value)

;;;; Target resolution and inspection

(defun romacs-agent-term--buffer-by-session (session)
  "Return the live terminal buffer owning SESSION, or nil."
  (cl-find-if (lambda (buf)
                (and (buffer-live-p buf)
                     (eql (buffer-local-value 'romacs-term-session buf) session)))
              (buffer-list)))

(defun romacs-agent-term--resolve (arguments)
  "Resolve target terminal buffer from ARGUMENTS' `buffer' or `session'."
  (let* ((buf-name (romacs-mcp-arg arguments "buffer"))
         (session (romacs-mcp-arg arguments "session"))
         (by-name (and buf-name (get-buffer buf-name)))
         (by-sess (and (integerp session) (romacs-agent-term--buffer-by-session session))))
    (unless (or buf-name session)
      (user-error "Give buffer or session (term_list lists them)"))
    (when (and buf-name (not by-name))
      (user-error "No buffer named %s (term_list lists live terminals)" buf-name))
    (when (and session (not by-sess))
      (user-error "No live terminal with session %s (term_list lists them)" session))
    (when (and by-name by-sess (not (eq by-name by-sess)))
      (user-error "buffer %s does not match session %s" buf-name session))
    (let ((buf (or by-name by-sess)))
      (unless (romacs-term-attention-terminal-p buf)
        (user-error "Buffer %s is not a terminal" (buffer-name buf)))
      buf)))

(defun romacs-agent-term--require-running (buffer)
  "Return `(SESSION . STATE)' for running terminal BUFFER.
Signals `user-error' if BUFFER is not running."
  (with-current-buffer buffer
    (let* ((session romacs-term-session)
           (state (romacs-term-attention-safe-state session)))
      (unless (and session (or (plist-get state :running) (romacs-term-running-p)))
        (user-error "Terminal %s is not running" (buffer-name buffer)))
      (cons session state))))

(defun romacs-agent-term--dimensions (buffer state)
  "Return `(COLS . ROWS)' for terminal BUFFER and STATE, elements or `:null'."
  (let* ((win (get-buffer-window buffer t))
         (saved (buffer-local-value 'romacs-agent-term--size buffer))
         (cols (or (plist-get state :columns) (plist-get state :cols)
                   (and (window-live-p win) (window-body-width win))
                   (car saved) :null))
         (rows (or (plist-get state :rows)
                   (and (window-live-p win) (window-body-height win))
                   (cdr saved) :null)))
    (cons cols rows)))

(defun romacs-agent-term--entry-object (entry)
  "Convert attention ENTRY plist into a `term_list' JSON hash table."
  (let* ((buf (plist-get entry :buffer))
         (session (buffer-local-value 'romacs-term-session buf))
         (state (romacs-term-attention-safe-state session))
         (dims (romacs-agent-term--dimensions buf state)))
    (with-current-buffer buf
      (romacs-mcp--object
       "buffer" (plist-get entry :name)
       "session" (or session :null)
       "cwd" (or (plist-get entry :cwd) :null)
       "title" (or (plist-get entry :title) :null)
       "running" (if (plist-get entry :running) t :false)
       "shell_foreground" (if (plist-get state :shell-foreground) t :false)
       "alternate_screen" (if (plist-get state :alternate) t :false)
       "cols" (car dims)
       "rows" (cdr dims)
       "attention_state" (symbol-name (plist-get entry :state))
       "status" (romacs-agent-term-wait--status-object romacs-term-program-status)
       "progress" (romacs-agent-term-wait--progress-object romacs-term-progress)
       "last_exit_code" (if (integerp (plist-get entry :last-exit-code))
                            (plist-get entry :last-exit-code)
                          :null)
       "focused" (if (romacs-term-attention-focused-p buf) t :false)))))

;;;; Tool handlers

(defun romacs-agent-term--list (_arguments)
  "Return JSON array of all live `romacs-term' buffers."
  (vconcat (mapcar #'romacs-agent-term--entry-object (romacs-term-attention-entries))))

(defun romacs-agent-term--resolve-open-dir (cwd)
  "Resolve and validate local working directory CWD for `term_open'."
  (let ((raw (or cwd default-directory "/")))
    (when (and (stringp raw) (fboundp 'file-remote-p) (file-remote-p raw))
      (user-error "Remote cwd is not supported by term_open: %s" raw))
    (let* ((file-name-handler-alist nil)
           (dir (file-name-as-directory (expand-file-name raw))))
      (unless (file-directory-p dir)
        (user-error "Directory does not exist: %s" dir))
      dir)))

(defun romacs-agent-term--command-shell (shell)
  "Return the shell executable used to run an initial `term_open' command."
  (or (and (stringp shell) (not (string-empty-p shell)) shell)
      (and (stringp romacs-term-shell) (not (string-empty-p romacs-term-shell)) romacs-term-shell)
      (let ((env (getenv "SHELL"))) (and (stringp env) (not (string-empty-p env)) env))
      "/bin/sh"))

(defun romacs-agent-term--open (arguments)
  "Open a `romacs-term' buffer according to ARGUMENTS without stealing focus."
  (let* ((raw-name (romacs-mcp-arg arguments "name"))
         (dir (romacs-agent-term--resolve-open-dir (romacs-mcp-arg arguments "cwd")))
         (shell (romacs-mcp-arg arguments "shell"))
         (command (romacs-mcp-arg arguments "command"))
         (focus (eq (romacs-mcp-arg arguments "focus") t))
         (cols (romacs-agent-term--check-dimension (or (romacs-mcp-arg arguments "cols") 80) "cols" 2))
         (rows (romacs-agent-term--check-dimension (or (romacs-mcp-arg arguments "rows") 24) "rows" 1))
         (has-cmd (and (stringp command) (not (string-empty-p command))))
         (buf-name (generate-new-buffer-name (or raw-name "*romacs-term*")))
         (buffer (if has-cmd
                     (romacs-term-create-command-buffer
                      buf-name (romacs-agent-term--command-shell shell) (list "-c" command) dir cols rows focus)
                   (romacs-term-create-buffer buf-name shell dir cols rows focus))))
    (with-current-buffer buffer
      (setq romacs-agent-term--size (cons cols rows))
      (romacs-mcp--object
       "buffer" (buffer-name buffer)
       "session" romacs-term-session
       "cwd" default-directory
       "running" (if (romacs-term-running-p) t :false)
       "cols" cols
       "rows" rows
       "focused" (if (romacs-term-attention-focused-p buffer) t :false)))))

(defun romacs-agent-term--read (arguments)
  "Read terminal output from ARGUMENTS' target and source."
  (let* ((buf (romacs-agent-term--resolve arguments))
         (source (romacs-agent-term-wait--check-source (romacs-mcp-arg arguments "source") "recent"))
         (lines (romacs-agent-term-wait--clamp-lines (romacs-mcp-arg arguments "lines")))
         (snap (romacs-agent-term-read-snapshot buf source lines))
         (entry (romacs-term-attention-entry buf))
         (obj (romacs-mcp--object
               "buffer" (buffer-name buf)
               "source" source
               "text" (plist-get snap :text)
               "lines" (plist-get snap :lines)
               "running" (if (plist-get entry :running) t :false)
               "attention_state" (symbol-name (plist-get entry :state))
               "last_exit_code" (if (integerp (plist-get entry :last-exit-code))
                                    (plist-get entry :last-exit-code)
                                  :null))))
    (when (plist-get snap :note) (puthash "note" (plist-get snap :note) obj))
    (romacs-agent-term-wait--fit obj)))

(defun romacs-agent-term--send (arguments)
  "Send validated text and/or logical keys to ARGUMENTS' terminal."
  (let* ((buf (romacs-agent-term--resolve arguments))
         (text (romacs-mcp-arg arguments "text"))
         (keys (romacs-mcp-arg arguments "keys"))
         (paste (eq (romacs-mcp-arg arguments "paste") t)))
    (unless (or text keys) (user-error "Give text or keys to send"))
    (pcase-let* ((`(,session . ,state) (romacs-agent-term--require-running buf))
                 (bracketed (and (plist-get state :bracketed-paste) t))
                 (encoded-keys (when keys
                                 (romacs-agent-term--encode-keys
                                  keys (plist-get state :application-cursor) (plist-get state :kitty-flags))))
                 (encoded-text (when text (romacs-agent-term--encode-text text paste bracketed))))
      (when encoded-text (romacs--term-send session encoded-text))
      (dolist (bytes encoded-keys) (romacs--term-send session bytes))
      (romacs-mcp--object
       "buffer" (buffer-name buf)
       "sent_text" (if encoded-text t :false)
       "sent_keys" (length encoded-keys)
       "bracketed_paste" (if (and encoded-text bracketed (or paste (string-search "\n" text))) t :false)
       "running" (if (with-current-buffer buf (romacs-term-running-p)) t :false)))))

(defun romacs-agent-term--check-empty-prompt (buffer session state &optional waited)
  "Require an empty prompt in BUFFER for SESSION, with OSC marks if WAITED."
  (let ((hint (if waited "" " (pass require_prompt: false to send anyway)")))
    (unless (and (plist-get state :shell-foreground) (not (plist-get state :alternate)))
      (user-error "Terminal %s is not at a shell prompt%s" (buffer-name buffer) hint))
    (let* ((mark (car (last (ignore-errors (romacs--term-marks session)))))
           (input (nth 1 mark)))
      (with-current-buffer buffer
        (save-restriction
          (widen)
          (let ((known (and (integerp input) (<= (point-min) input (point-max)))))
            (when (or (nth 2 mark) (and waited (or (not known) (nth 3 mark) (nth 4 mark))))
              (user-error "Terminal %s needs an idle shell prompt%s"
                          (buffer-name) (if waited " with OSC 133 integration" hint)))
            (when (and known (not (string-blank-p (buffer-substring-no-properties input (point-max)))))
              (user-error "Terminal %s has non-empty input at prompt%s" (buffer-name) hint))))))))

(defvar-local romacs-agent-term--pending-run nil
  "A waited run (SESSION . STATE) until both its command and wait end.")

(defun romacs-agent-term--clear-run ()
  (setq romacs-agent-term--pending-run nil)
  (remove-hook 'romacs-term-command-finished-functions #'romacs-agent-term--command-ended t))

(defun romacs-agent-term--finish-run (run event)
  ;; A timeout or cancellation retires only the wait. Its command can
  ;; still emit a completion, even with no change in the prompt marks.
  (when (eq run romacs-agent-term--pending-run)
    (if (or (eq (cdr run) 'waiting) (eq (cdr run) event))
        (setcdr run event)
      (romacs-agent-term--clear-run))))

(defun romacs-agent-term--command-ended (_exit)
  (when romacs-agent-term--pending-run
    (romacs-agent-term--finish-run romacs-agent-term--pending-run 'completed)))

(defun romacs-agent-term--waited-run (buffer session payload ms)
  "Reserve SESSION in BUFFER before sending PAYLOAD and wait up to MS."
  (with-current-buffer buffer
    (when (eql session (car romacs-agent-term--pending-run))
      (user-error "A waited command on %s is still pending" (buffer-name)))
    (let* ((args (romacs-mcp--object "until_command_done" t "until_exit" t "timeout_ms" ms))
           (wait (romacs-agent-term-wait-start buffer args))
           (run (cons session 'waiting))
           sent)
      (unless (eq (car-safe wait) 'romacs-mcp--deferred)
        (user-error "Terminal exited or wait expired before sending"))
      (unwind-protect
          (progn
            (add-hook 'romacs-term-command-finished-functions #'romacs-agent-term--command-ended nil t)
            (setq romacs-agent-term--pending-run run)
            (romacs--term-send session payload)
            (setq sent t))
        (unless sent
          (romacs-agent-term--clear-run)
          (funcall (nth 3 wait))))
      (romacs-mcp-defer
       (nth 1 wait) (nth 2 wait)
       (lambda ()
         (when (buffer-live-p buffer)
           (with-current-buffer buffer (romacs-agent-term--finish-run run 'retired)))
         (funcall (nth 3 wait)))))))

(defun romacs-agent-term--run (arguments)
  "Run a shell command atomically in ARGUMENTS' terminal."
  (let* ((buf (romacs-agent-term--resolve arguments))
         (command (romacs-mcp-arg arguments "command"))
         (require-prompt (not (eq (romacs-mcp-arg arguments "require_prompt") :false))))
    (unless (and (stringp command) (not (string-empty-p command)))
      (user-error "command must be a non-empty string"))
    (pcase-let* ((`(,session . ,state) (romacs-agent-term--require-running buf))
                 (shell-fg (and (plist-get state :shell-foreground) t)))
      (let* ((ms (romacs-mcp-arg arguments "wait_ms"))
             (bracketed (and (plist-get state :bracketed-paste) t))
             (payload (concat (romacs-agent-term--encode-text command nil bracketed) "\r")))
        (when (or ms require-prompt)
          (romacs-agent-term--check-empty-prompt buf session state ms))
        (if ms (romacs-agent-term--waited-run buf session payload ms)
          (romacs--term-send session payload)
          (romacs-mcp--object
           "buffer" (buffer-name buf) "command" command "sent" t
           "shell_foreground" (if shell-fg t :false)
           "running" (if (with-current-buffer buf (romacs-term-running-p)) t :false)))))))

(defun romacs-agent-term--wait (arguments)
  "Wait non-blockingly on ARGUMENTS' terminal via `romacs-agent-term-wait-start'."
  (let ((buf (romacs-agent-term--resolve arguments)))
    (romacs-agent-term-wait-start buf arguments)))

;;;; MCP tool registration

(defconst romacs-agent-term--string-array
  (romacs-mcp--object "type" "array" "items" (romacs-mcp--object "type" "string"))
  "JSON schema for an array of strings.")

(defconst romacs-agent-term--target-props
  '(("buffer" . "string") ("session" . "integer"))
  "Common target selection properties for `term_*' tools.")

(romacs-mcp-register-instance-tool "term_list"
  "List live Romacs terminal buffers with session id, cwd, title, running/shell/alternate flags, size, attention state, OSC 7501 status, progress, last exit code and focus."
  nil nil #'romacs-agent-term--list (romacs-mcp--object "readOnlyHint" t))

(romacs-mcp-register-instance-tool "term_open"
  "Open a new Romacs terminal buffer without stealing user focus unless focus is true. Supports name, cwd, shell, initial command, cols and rows."
  '(("name" . "string") ("cwd" . "string") ("shell" . "string") ("command" . "string")
    ("focus" . "boolean") ("cols" . "integer") ("rows" . "integer"))
  nil #'romacs-agent-term--open)

(romacs-mcp-register-instance-tool "term_read"
  "Read output from a terminal buffer or session. source is visible, recent (default), recent-unwrapped (soft wraps joined), or last-output (OSC 133 command bounds); lines bounds recent sources (default 80)."
  (append romacs-agent-term--target-props '(("source" . "string") ("lines" . "integer")))
  nil #'romacs-agent-term--read (romacs-mcp--object "readOnlyHint" t))

(romacs-mcp-register-instance-tool "term_send"
  "Send text (honoring bracketed paste when paste is true or text has newlines) and/or logical key names (validated before writing a single byte) to a running terminal."
  (append romacs-agent-term--target-props
          `(("text" . "string") ("keys" . ,romacs-agent-term--string-array) ("paste" . "boolean")))
  nil #'romacs-agent-term--send)

(romacs-mcp-register-instance-tool "term_run"
  "Send a shell command plus Enter atomically to a running terminal. Refuses terminals not at a shell prompt unless require_prompt is false. \
With wait_ms (1..300000), start a term_wait before sending and return its result for OSC 133 completion or exit. \
This always needs an empty OSC 133 prompt, even with require_prompt false. Use an exclusive shell. \
A timeout leaves the command running and blocks another waited run until completion."
  (append romacs-agent-term--target-props '(("command" . "string") ("require_prompt" . "boolean") ("wait_ms" . "integer")))
  '("command") #'romacs-agent-term--run)

(romacs-mcp-register-instance-tool "term_wait"
  "Wait non-blockingly for terminal output (match substring or regex), OSC 7501/attention state (until_status), the next OSC 133 completion (until_command_done, misses already finished commands, use term_run with wait_ms), or process exit (until_exit) within timeout_ms (default 30000, max 300000)."
  (append romacs-agent-term--target-props
          `(("match" . "string") ("regex" . "string") ("source" . "string") ("lines" . "integer")
            ("until_status" . ,romacs-agent-term--string-array)
            ("until_command_done" . "boolean") ("until_exit" . "boolean") ("timeout_ms" . "integer")))
  nil #'romacs-agent-term--wait (romacs-mcp--object "readOnlyHint" t))

(provide 'romacs-agent-term)
;;; romacs-agent-term.el ends here
