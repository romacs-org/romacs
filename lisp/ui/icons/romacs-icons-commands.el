;;; romacs-icons-commands.el --- Which icon a command has  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A command's icon says what it does, else what it is about, else whose it
;; is.  Its name tells all three: `vc-status-refresh' is version control's
;; and refreshes, `vc-ops-stash-pop' is about a stash.  Three options map
;; the words of names to roles (`romacs-icons-roles'), and
;; `romacs-icons-command-role' reads a name with them.
;;
;; A command whose name misleads says its role itself:
;;     (put 'COMMAND 'romacs-icon ROLE)
;; `romacs-icons-for-command' (romacs-icons.el) gives the icon.

;;; Code:

(require 'cl-lib)
(require 'romacs-icons-roles)

(defcustom romacs-icons-command-actions
  '((open "open" "visit" "jump" "find-file" "find-alternate-file" "find-library" "find-function" "find-variable" "load"
          "switch" "browse" "follow" "find-definitions" "enter" "checkout" "project-find-dir" "recentf-open" "ffap" "pop-to-buffer" "display-buffer"
          "scratch-buffer" "context-menu-open" "goto-address-at" dired recentf
          "select" "goto-error" compile-goto-error compile-mouse-goto-error)
    (view "view" "show" "inspect" "preview" "source" "reveal" "review" "display" "print-current")
    (hide "hide" org-remove-occur-highlights ibuffer-kill-line ibuffer-do-kill-lines vc-dir-kill-line dired-do-kill-lines dired-kill-subdir dired-kill-tree)
    (tree "romacs-mail-search-tree" "romacs-mail-tree")
    (message "vc-log-graph-describe" "commit-message")
    (save "save" bookmark-edit-annotation-confirm "write" "backup" "append-to-file" "do-auto-save" basic-save-buffer)
    (register "append-to-register" "prepend-to-register" "increment-register" "copy-to-register" "insert-register" "jump-to-register" calculator-set-register)
    (abbrev "define-abbrevs" "define-global-abbrev" "define-mode-abbrev" "define-mail-abbrev" "add-global-abbrev" "add-mode-abbrev")
    (new "new" "add" "create" "insert" "clone" "duplicate" "make" "vc-register" "bookmark-set" "landing-chat" "agent-start" "mkdir" "define" "auto-insert")
    (edit "edit" "amend" "modify" "change" "reword" "extend" "fixup" "squash" "compose" "compose-mail" "resend" "chmod" "append-to-buffer" "prepend-to-buffer")
    (rename "rename")
    (file set-visited-file-name)
    (copy "copy" htmlfontify-copy-and-link-dir "ffap-copy" "kill-ring-save" "clipboard-kill-ring-save" "romacs-mail-stash" append-next-kill)
    (cut "kill" "backward-kill" "cut" "clipboard-kill-region" zap-to-char zap-up-to-char)
    (paste "yank" "paste" "clipboard-yank" rotate-yank-pointer)
    ;; What undo brings back, a row off a list, a cache: no work is lost.
    (erase "remove" "forget" "delete-output" "file-cache-delete" "ert-delete" "delete-file-local-variable"
           delete-dir-local-variable org-delete-indentation org-delete-property org-delete-property-globally
           org-table-delete-column table-delete-column table-delete-row diff-delete-other-hunks
           message-delete-not-region quail-delete-last-char
           "erase" smerge-kill-current save-place-forget-unreadable-files "clear" "delete-backward" "narrow-delete" "complete-directory-delete" "delete-char" "delete-backward-char" "delete-word" delete-region
           delete-active-region delete-all-space delete-forward-char delete-blank-lines
           delete-duplicate-lines delete-horizontal-space delete-indentation delete-matching-lines
           delete-non-matching-lines delete-minibuffer-contents delete-pair delete-rectangle delete-trailing-whitespace
           delete-whitespace-rectangle close-rectangle diff-delete-trailing-whitespace backward-delete-char backward-delete-char-untabify
           flush-lines keep-lines just-one-space cycle-spacing canonically-space-region whitespace-cleanup
           whitespace-cleanup-region unix-word-rubout unix-filename-rubout)
    ;; Red, so only for what loses work that nothing brings back.
    (delete "delete" ibuffer-do-delete ibuffer-do-kill-on-deletion-marks bookmark-bmenu-execute-deletions
            "trash" "move-file-to-trash" "drop" "discard" "reset-hard" "remove-worktree" "vc-ops-worktree-remove"
            "vc-status-worktrees-remove" "gnosis-model-author-remove" archive-expunge tar-expunge
            vc-revert vc-restore vc-revert-or-delete-revision ibuffer-do-revert
            image-dired-do-flagged-delete desktop-remove message-kill-buffer kill-all-abbrevs org-agenda-kill)
    (undo "undo" "restore" "recover" "undelete")
    (redo "redo" undo-redo)
    (refresh "refresh" "revert-buffer" "reload" "sync" "update" "upgrade" "recompile" "byte-recompile" "byte-force-recompile" "rebuild" "redraw" "restart" "db-sync" "db-force-sync")
    (close "close" "quit" "exit" "cancel" "abort" "dismiss" "bury" "keyboard-quit" "keyboard-escape-quit" "kill-buffers" finder-exit select-tags-table-quit
           gdb-delete-frame-or-window delete-window delete-other-windows delete-other-windows-vertically delete-windows-on delete-frame
           delete-other-frames "kill-buffer" ert-kill-all-test-buffers org-agenda-kill-all-agenda-buffers
           vc-kill-other-working-tree-buffers org-kill-note-or-show-branches kill-current-buffer kill-this-buffer kill-buffer-and-window kill-some-buffers
           kill-matching-buffers kill-matching-buffers-no-ask delete-completion-window
           kill-emacs save-buffers-kill-emacs save-buffers-kill-terminal suspend-emacs suspend-frame)
    (move "move" "windmove-swap" "transpose" "exchange" "relocate" "reassign" "swap")
    ;; By what the reader sees: `scroll-up' brings the text below.
    (next "next" "goto-next" "switch-to-next" "history-next" expand-jump-to-next-slot add-log-edit-next-comment documents-page-set-next documents-scroll-down-page "scroll-up" "scroll-line-down" "scroll-page-down" "down" scroll-up scroll-up-command scroll-up-line
          scroll-other-window mwheel-scroll)
    (previous "previous" "prev" "goto-prev" "goto-previous" "switch-to-prev" "history-previous" expand-jump-to-previous-slot add-log-edit-prev-comment documents-page-set-previous documents-scroll-up-page "scroll-down" "scroll-line-up" "scroll-page-up" "up" scroll-down scroll-down-command scroll-down-line
              scroll-other-window-down pop-to-mark-command pop-global-mark)
    (first "first" "beginning-of" "move-beginning-of" "scroll-top")
    (last "last" "end-of" "move-end-of" "scroll-bottom")
    (back "back" "history-back" "goto-last-change" "backward" "go-back" "left" "return" "pop-tag-mark" org-mark-ring-goto "xref-pop-marker-stack" scroll-right)
    (forward "forward" "history-forward" "go-forward" "right" "goto" "go" scroll-left)
    (recenter "recenter" tex-recenter-output-buffer "reposition-window")
    (search "search" "find" isearch-reverse-exit-minibuffer "isearch-forward" "isearch-backward" "isearch-repeat" "grep" "apropos" "lookup" "word-search" "how-many"
            "rgrep" "lgrep" "zrgrep" "rzgrep" "multi-occur" "nonincremental" "romacs-mail-search" "re-search" "posix-search" "text-property-search" "re-builder" "regexp-builder")
    (replace "replace" "query-replace" delete-selection-repeat-replace-region)
    (filter "filter" "narrow" "only" org-agenda-remove-filter org-agenda-remove-restriction-lock)
    (sort "sort" "reverse" "align")
    (mark bookmark-bmenu-delete bookmark-bmenu-delete-backwards bookmark-bmenu-delete-all "mark" "unmark" "backup-unmark" comint-set-process-mark "pick" "done" "complete-task" "accept" "approve" "settle" "toggle-reviewed" "allow" romacs-agent-resolve-queued)
    (toggle "toggle" "toggle-follow" elisp-last-sexp-toggle-display "enable" "disable")
    (settings "customize" romacs-agent-set-mode "set" "configure" "settings" "options" "setenv" "getenv" "prefer-coding-system")
    ;; To text.
    (case "capitalize" "upcase" "downcase")
    (indent "indent" "reindent" "tabify" "untabify" "tab-to-tab-stop" "back-to-indentation" "increase-left-margin"
            "decrease-left-margin" "increase-right-margin" "decrease-right-margin" "prog-indent-sexp" "check-indent")
    (comment "comment" go-ts-mode-docstring "uncomment" kill-comment)
    (fill "fill" "unfill" "center" "justify" "prog-fill" "fill-reindent" "json-pretty-print" "pp-buffer")
    (newline "newline" "org-return" align-newline-and-indent "open-line" "split-line" "join-line" "electric-newline-and-maybe-indent" "electric-indent-just-newline"
             "reindent-then-newline-and-indent" "default-indent-new-line" "comment-indent-new-line" "indent-new-comment-line")
    (highlight "highlight" align-highlight-rule align-unhighlight-rule "unhighlight" "hi-lock" "font-lock" "underline" "ununderline")
    (complete "complete" "completion" "completion-at-point" "choose-completion" "force-complete" "minibuffer-complete"
              "minibuffer-force-complete" "dabbrev" "expand" "unexpand")
    (count "count" "what-line" "what-page" "what-cursor-position")
    (repeat "repeat" "digit-argument" "negative-argument" "universal-argument")
    (rectangle "rectangle" "string-rectangle" "string-insert-rectangle" "delimit-columns")
    (unlock "decrypt" "do-decrypt")
    (lock "encrypt" "do-encrypt")
    (verify "check" "go-ts-mode-test" "verify" "do-verify" "sign" "do-sign" "lint" "whitespace-report" "validate")
    (run "run" octave-eval-print-last-sexp octave-source-file "ielm-return" "execute" "eval" "compile" "byte-compile" "prepare-user-lisp" "disassemble" "play" "start" "launch" "resume" "continue" "call" "submit" edebug-step-mode edebug-next-mode edebug-go-mode
         edebug-continue-mode edebug-trace-mode "async-shell-command"
         "shell-command" "sqlite" "pp-eval")
    (stop eglot-forget-pending-continuations "stop" "interrupt" "shutdown" "suspend" "kill-process" "delete-process" "kill-subjob" "quit-subjob" "quit-process" kill-compilation
          ispell-kill-ispell romacs-term-attention-kill vc-dir-kill-dir-status-process kill-find)
    (link "link" "backlinks" "make-xrefs")
    (listing "list" "ibuffer" "buffer-menu")
    (bookmark "bookmark")
    (window "split" "windmove-display" "windmove-delete" "other-window" "balance-windows" "enlarge-window" "shrink-window" "window" "maximize-window"
            "minimize-window" "fit-window-to-buffer" "rotate-windows")
    (tab "tab-bar" "tab-bar-merge" "tab-bar-split" "tab-new" "tab-next" "tab-previous" "tab-switch" "tab-close" "other-tab-prefix" "tab-switcher")
    (frame "make-frame" "other-frame" "frame" "raise-frame" "lower-frame" "iconify-frame" "select-frame" "clone-frame"
           "iconify-or-deiconify-frame" "tear-off-window")
    (zoom "zoom" "text-scale" "enlarge" "shrink" "fit")
    (mouse "mouse" "scroll-bar")
    (menu "menu-bar")
    (theme "load-theme" "enable-theme" "disable-theme" "theme" "toggle-theme" "customize-themes" "customize-create-theme")
    (print "print-buffer" "print-region" "lpr" "ps-print")
    (debug edebug-remove-instrumentation edebug-delete-eval-item gdb-delete-breakpoint "debug" "toggle-debug-on-error" "toggle-debug-on-quit" "trace-function" edebug-set-breakpoint edebug-set-conditional-breakpoint
           edebug-set-global-break-condition "lldb" "pdb" "jdb" "perldb" "xdb" "sdb" "dbx" "guiler"
           "benchmark" "memory-report" "garbage-collect")
    (record "start-kbd-macro" "kmacro-start-macro" "end-kbd-macro" "defining-kbd-macro" "name-last-kbd-macro" "apply-macro-to-region-lines" "kbd-macro-query")
    (history "history" "log-edit-comment" "print-change-log" "earlier" "log" "reflog" "print-log" "print-root-log" "command-history")
    (help "help" "describe" "where-is" "about" "tutorial" "manual" describe-mode describe-minor-mode "eldoc" "finder" "cheat-sheet"
          "command-apropos" "display-local-help" Helper-describe-mode "emacs-version" "version" "report-emacs-bug" "minor-mode-help")
    (import "import")
    (export "export" "output")
    (image "image")
    (table "table" orgtbl-tab "table-split" "table-narrow")
    (time org-resolve-clocks)
    (calendar "calendar" "agenda")
    ;; Version control.
    (branch "branch" "create-branch" "switch-branch")
    (tag "tag" "set-tags" "create-tag" "retrieve-tag" "romacs-mail-remove-tag" "romacs-mail-add-tag")
    (commit "commit" "next-action" "land" "log-edit-done")
    (compare "diff" "diff-split" ediff-make-or-kill-fine-diffs dired-backup-diff ediff-backup "compare" "root-diff" "version-diff" "version-ediff" "root-version-diff" "ediff3" "edirs" "edir" "vc-log-graph-show-marked"
             "show-uncommitted")
    (stage "stage")
    (unstage "unstage")
    (vc-stash "stash" "archive" "show-archive" "tree-archive")
    (vc-push "push" "pull-and-push")
    (vc-pull "pull")
    (fetch "fetch" "download")
    (rebase "rebase")
    (reset "reset" kill-local-variable)
    (cherry-pick "cherry-pick")
    (bisect "bisect")
    (blame "blame" "annotate")
    (commit-merge "merge" "resolve")
    (commit-revert "revert" "uncommit")
    (worktree "worktree" "worktrees")
    ;; Mail.
    (mail-replied "reply")
    (send "send" scheme-send-last-sexp org-submit-bug-report submit-emacs-patch romacs-submit-patch "interrupt-and-send" "romacs-mail-search-forward" "romacs-mail-show-forward" "romacs-mail-tree-forward")
    (mail-attach "attach" "save-attachment")
    (mail-spam "spam")
    ;; Names that mislead.
    (calculator calculator-open-paren calculator-close-paren)
    (nil "drop-files" easy-menu-remove compose-region compose-last-chars indian-compose-region lao-compose-region thai-compose-region thai-compose-buffer
         tibetan-compose-region tibetan-compose-buffer evil-visual-make-region rst-bullet-list-region follow-mwheel-scroll "follow-scroll" "follow-delete" set-mark-command remove-hook delete-other-windows-internal))
  "What commands do: (ROLE KEY...), ROLE one of `romacs-icons-roles', nil for
no icon.  KEY is a command's name, a symbol, or whole words, a string, that
its name starts with, its owner's left out or not: \"refresh\" is that of
`vc-status-refresh', whose owner's words are \"vc-status\"
\(`romacs-icons-command-owners').  A name comes before words, and the
reading that explains the most words before others.
Set this option and the two after it to a new list: a change made inside
the old one, as by `push' on a row, is not seen."
  :type '(repeat (cons (choice (const nil) symbol) (repeat (choice symbol string))))
  :group 'romacs-icons)

(defcustom romacs-icons-command-things
  '((branch "vc-ops-branch" "vc-review-branch")
    (tag "vc-ops-tag")
    (vc-stash "vc-ops-stash" "vc-git-stash")
    (worktree "vc-status-worktrees" "vc-status-worktree" "vc-ops-worktree" "vc-working-tree")
    (history "recentf" "change-log" "vc-log" "vc-log-graph" "vc-print" "vc-reflog" "vc-region-history" "vc-root-log")
    (search "vc-log-filter" "isearch" "multi-isearch" "occur" "locate" "imenu")
    (window "windmove" "winner") (spelling "ispell" "flyspell") (debug "edebug" "profiler" "gdb" "gud" "elp")
    (record "kmacro") (verify "checkdoc" "ert" "ert-results" "testcover") (mail-attach "org-attach") (export "org-export-stack")
    (edit "org-edit-src" "romacs-pass-edit" "image-dired-edit" "bookmark-edit-annotation" "gnosis-edit"
          "gnosis-review-edit-pending" "abbrev-edit" "server-edit" "xref-edit" "grep-edit")
    (view "hex-view") (table "table") (region "region") (fetch "romacs-browser-download")
    (compare "vc-change" "diff" "ediff" "log-view-diff")
    (commit "vc-commit" "vc-git-log-edit")
    (blame "vc-blame" "vc-annotate")
    (rebase "vc-rebase")
    (warning "flymake" "flymake-show" "romacs-problems" "romacs-problems-show")
    (keyboard "keymap" "which-key")
    (theme "wallpaper" "omarchy")
    (bookmark "bookmark" "bookmark-bmenu")
    (keyboard "global-set-key" "global-unset-key" "local-set-key" "local-unset-key" "key-translate" "quail" "keyboard-layout")
    (time "display-time" "world-clock" "time-stamp" "type-break" "emacs-uptime")
    (tab "tab" "tabs" "tab-bar") (menu "menu" "tmm" "easy-menu") (server "server") (sql "sql" "sqlite-mode")
    (emoji "emoji") (dictionary "dictionary") (calculator "calculator" "calc") (key "epa" "epa-dired" "keys")
    (tree "treesit" "outline") (complete "romacs-complete" "icomplete" "icomplete-fido" "pcomplete" "minibuffer-completion" "completion-preview")
    (file "file" "files" "file-cache" "file-notify" "ff") (dired "directory" "dir" "cd" "pwd") (register "register") (abbrev "abbrev" "abbrevs")
    (rectangle "rectangle") (sexp "sexp" "parens" "pp" "defun") (process "process" "proced") (warning "error"))
  "What commands are about, as `romacs-icons-command-owners' says whose they
are.  A command that does nothing `romacs-icons-command-actions' knows has
the icon of its thing, which the last word of its name says where nothing
else does: a file for \"unix-sync-file\", but sending for \"lua-send-file\"."
  :type '(repeat (cons symbol (repeat string)))
  :group 'romacs-icons)

(defcustom romacs-icons-command-owners
  '((vc "vc" "vc-status" "vc-review" "vc-review-change" "vc-ops" "vc-root" "vc-git" "vc-dir" "smerge" "log-view" "log-edit")
    (mail "romacs-mail" "romacs-mail-search" "romacs-mail-show" "romacs-mail-tree" "romacs-mail-home" "romacs-mail-html"
          "romacs-mail-send" "mail" "message" "mml" "epa-mail")
    (agent "romacs-agents" "romacs-agent" "romacs-agent-board" "romacs-agent-chat" "romacs-agent-log" "romacs-agent-log-queue"
           "romacs-agent-composer" "romacs-agent-ask" "romacs-agent-limits" "romacs-agent-menu" "romacs-agent-research"
           "romacs-agent-history" "romacs-mcp" "romacs-attach" "romacs-attach-view" "romacs-attach-edit")
    (org "org" "org-agenda" "org-table" "org-babel" "org-goto" "romacs-org")
    (markdown "romacs-markdown" "markdown" "gfm")
    (library "library" "library-ui" "library-ui-parts" "library-ui-pick" "romacs-media")
    (document "documents" "documents-page" "doc-view")
    (gnosis "gnosis" "gnosis-dashboard" "gnosis-dashboard-nodes" "gnosis-dashboard-themata" "gnosis-dashboard-tags"
            "gnosis-exam" "gnosis-image" "gnosis-inbox" "gnosis-journal" "gnosis-model" "gnosis-model-author"
            "gnosis-model-explore" "gnosis-nodes" "gnosis-review" "gnosis-review-feedback" "gnosis-study" "gnosis-study-day"
            "gnosis-weak" "gnosis-links" "gnosis-vc" "gnosis-backup" "gnosis-lecture")
    (web "romacs-browser" "romacs-browser-menu" "romacs-browser-video" "browse-url" "browse-web" "eww" "shr" "goto-address")
    (term "romacs-term" "romacs-term-attention" "term" "ansi-term" "shell" "eshell" "comint")
    (package "package" "package-menu" "package-vc" "use-package" "list-packages")
    (project "project" "project-or-external")
    (remote "romacs-remote" "tramp")
    (pass "romacs-pass" "romacs-otp" "romacs-authenticator")
    (dired "dired" "dired-do" "dired-do-flagged" "image-dired" "image-dired-dired" "image-dired-do" "wdired")
    (buffer "ibuffer" "ibuffer-do" "recentf-list" "buffer")
    (lisp "emacs-lisp" "elisp" "lisp" "romacs-lisp" "romacs-live" "ielm")
    (lsp "eglot")
    (help "help" "info" "Info" "romacs-manuals" "romacs-manual" "man" "woman" "shortdoc")
    (romacs "romacs")
    ;; Owners without an icon of their own, whose verbs tell.
    (nil "minibuffer" "desktop" "follow" "xref" "tabulated-list" "romacs-list" "romacs-list-rows" "romacs-page" "tab-line" "occur-mode" "compilation" "romacs-search"
         "romacs-link" "tags"))
  "Whose commands are: (ROLE WORDS...), ROLE one of `romacs-icons-roles', nil
for an owner without an icon.  A command is of the owner whose WORDS, a
string, its name starts with, the most words first."
  :type '(repeat (cons (choice (const nil) symbol) (repeat string)))
  :group 'romacs-icons)

(defvar romacs-icons--command-index nil
  "The options, indexed: (OPTIONS . INDEX), the values INDEX was built from
\(`romacs-icons--command-index').")

(defun romacs-icons--keys (rows kind table)
  "Add each KEY of ROWS, (ROLE KEY...), to TABLE as (ROLE . KIND); the first wins."
  (dolist (row rows table)
    (dolist (key (cdr row))
      (unless (gethash key table) (puthash key (cons (car row) kind) table)))))

(defun romacs-icons--command-index ()
  "The options as tables, and what was found so far, as a plist; built again
once an option changed."
  (let ((options (list romacs-icons-command-actions romacs-icons-command-things romacs-icons-command-owners
                       auto-mode-alist))) ; `romacs-icons--read-command' asks it.
    (unless (and romacs-icons--command-index (cl-every #'eq options (car romacs-icons--command-index)))
      (setq romacs-icons--command-index
            (cons options
                  (list :actions (romacs-icons--keys (nth 0 options) 'action (make-hash-table :test 'equal))
                        :owners (romacs-icons--keys (nth 2 options) 'owner
                                                    (romacs-icons--keys (nth 1 options) 'thing (make-hash-table :test 'equal)))
                        :found (make-hash-table :test 'eq)))))
    (cdr romacs-icons--command-index)))

(defun romacs-icons--starts (words table)
  "The most of WORDS, from the first, that are a key of TABLE: (VALUE . COUNT),
or nil."
  (let ((count (length words)) (value nil))
    (while (and (> count 0) (not (setq value (gethash (string-join (take count words) "-") table))))
      (setq count (1- count)))
    (and value (cons value count))))

(defun romacs-icons--read-command (command index)
  "What INDEX makes of COMMAND's name: (ROLE . KIND), KIND `action', `thing' or
`owner', or nil."
  (let* ((actions (plist-get index :actions))
         (words (split-string (symbol-name command) "-"))
         (owner (romacs-icons--starts words (plist-get index :owners)))
         (whole (romacs-icons--starts words actions))
         (last (car (last words))) (before (car (last words 2)))
         (rest (and owner (romacs-icons--starts (nthcdr (cdr owner) words) actions))))
    (cond ((gethash command actions))
          ;; Of a mode the name says what it does to text, not what this does.
          ;; Things done by or to a mode, as `ibuffer-filter-by-mode', are none.
          ((and (equal last "mode") (not (member before '("by" "to" "major"))))
           ;; One that files open in is a kind of file, no switch.
           (if (rassq command auto-mode-alist) '(file . thing) '(toggle . action)))
          ((and rest (> (+ (cdr owner) (cdr rest)) (if whole (cdr whole) 0))) (car rest))
          ((and whole (or (null owner) (>= (cdr whole) (cdr owner)))) (car whole))
          (owner (car owner))
          ;; Of an owner nobody named, as in `f90-comment-region': the verb
          ;; before the thing, else the thing.
          ((gethash last (plist-get index :owners))
           (or (gethash (string-join (last words 2) "-") actions) (gethash last actions) (gethash before actions)
               (gethash last (plist-get index :owners)))))))

(defun romacs-icons-subject-role (name)
  "The role of what NAME, a symbol, is about or else whose it is, as it
starts, or nil: neither what it does nor how it ends counts, nor that it is
Romacs's, as nearly all is."
  (let ((role (caar (romacs-icons--starts (split-string (symbol-name name) "-")
                                          (plist-get (romacs-icons--command-index) :owners)))))
    (and (not (eq role 'romacs)) role)))

(defun romacs-icons-command-declared (command)
  "What was said of COMMAND itself, a symbol, as (ROLE . KIND), ROLE nil for
no icon: its `romacs-icon' property, else its own name's row in
`romacs-icons-command-actions'; nil where neither says."
  (if-let* ((role (get command 'romacs-icon))) (list role)
    (gethash command (plist-get (romacs-icons--command-index) :actions))))

(defun romacs-icons-command-role (command &optional without-owner)
  "The role of COMMAND's icon, a symbol of `romacs-icons-roles', or nil: its
`romacs-icon' property's, else what its name says it does
\(`romacs-icons-command-actions') or is about
\(`romacs-icons-command-things'), else its owner's
\(`romacs-icons-command-owners'), but nil then for WITHOUT-OWNER.  The name of
a submenu's keymap reads as a command's."
  (or (get command 'romacs-icon)
      (let* ((index (romacs-icons--command-index)) (table (plist-get index :found))
             (found (gethash command table 'unknown)))
        (when (eq found 'unknown)
          (setq found (puthash command (romacs-icons--read-command command index) table)))
        (and (not (and without-owner (eq (cdr found) 'owner)))
             (car found)))))

(provide 'romacs-icons-commands)
;;; romacs-icons-commands.el ends here
