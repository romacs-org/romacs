;;; romacs-agent-glyphs.el --- The marks the agents' views draw -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Every mark a view of agents draws (the chat, its rows, the board and
;; the menus) by the role it plays, in one table a user may
;; change: `romacs-agent-glyph-alist' (`romacs-agent-glyphs' says whether
;; a state is said by its glyph or its word).  A mark is text, or the name
;; of an icon (`romacs-icons-roles'): a picture comes from Romacs Icons, in
;; one column and the theme's colours, with a symbol where the font is not.
;; The views read a mark as they draw, so a change shows in what is drawn
;; next, no reload.  A row hung under a mark is indented by its width.

;;; Code:

(require 'romacs-icons-roles)

(defconst romacs-agent-glyphs--roles
  '(;; The chat's transcript
    (thinking agent-thinking "Before each paragraph of an agent's thinking")
    (prompt "❯" "Before the user's message")
    (steer "↪" "Before a message sent while the agent works")
    (composer "❯" "Before the composer's line")
    (queue-held "»" "Before a queued message being edited")
    (queue-other "«" "Before a queued message from elsewhere")
    (tool "·" "Before a tool call without its own mark")
    (output "⎿" "Before what a call put out")
    (running "⋮" "Before a running call's last lines")
    (subagent "│" "The rule a subagent's work hangs on")
    (turn-end agent-turn "Before a turn's footer")
    (asks agent-you "Before what waits on the user, as on the board")
    (warning warning "Before what went wrong in a view")
    (allowed agent-done "Before an approval allowed")
    (denied agent-failed "Before an approval denied, or an error")
    (plan agent-plan "Before a plan")
    (earlier agent-earlier "Before the line that shows earlier turns")
    (rolled-back "↶" "Before a rollback's note")
    (image agent-image "Before an image's link")
    (from agent-from "Before whom a message from elsewhere is from")
    ;; A call's row
    (message agent-message "A message sent to a session")
    (delegate agent-delegate "A task delegated")
    (romacs "◈" "Romacs's own tools, where its icon cannot be drawn")
    (tasks agent-tasks "Tasks listed or watched")
    (result "⇒" "Before what an evaluation returned")
    (listing agent-listing "Instances or files listed")
    (limits agent-limits "Accounts' limits asked for")
    (restart agent-restart "A restart asked for")
    (dev-check agent-check "A dev-check")
    (ok agent-done "Done well: committed, merged, enabled")
    (failed agent-failed "A task's failure")
    (read agent-read "A file read")
    (skill agent-skill "A skill loaded")
    (edit agent-edit "A file written or edited")
    (search search "A search of files")
    (fetch agent-fetch "A page fetched")
    (web-search agent-web "A search of the web")
    (todos agent-plan "A todo list")
    (eval "λ" "Lisp evaluated")
    (shell "$" "A shell command")
    (task-failed "!" "A task failed, in a list of tasks")
    (task-cancelled "×" "A task cancelled, in a list of tasks")
    (task-idle "·" "A task idle, in a list of tasks")
    (step-doing agent-now "A plan's step under way")
    (step-todo agent-next "A plan's step to do")
    ;; A harness, where views name it
    (claude "✳" "Claude Code")
    (codex "◎" "Codex")
    (agy "✦" "Antigravity")
    ;; A session's state, where views show it
    (approval agent-you "A session that needs an approval, as on the board")
    (question agent-you "A session that asks the user, as on the board")
    (failure agent-failed "A session failed, or never started")
    (speed "»" "A faster service tier")
    (working agent-now "A session working")
    (queued agent-queued "A session waiting on its queued messages")
    (watching agent-watching "A session waiting on a watched job, or a watch")
    (waiting agent-waiting "A session waiting on its workers")
    (completed agent-done "A session that completed")
    (detached agent-detached "A session detached")
    (ended agent-ended "A session ended")
    (history agent-history "A session from history")
    (limited agent-limited "A session stopped at its usage limit")
    (resume agent-resume "Before when a session resumes")
    (chip-you agent-you "A chip: needs the user")
    (chip-failed agent-failed "A chip: failed")
    (chip-working agent-now "A chip: working")
    (chip-rests agent-todo "A thread not at work, that needs nothing of the user")
    ;; The board and the answering layer
    (board-mark "•" "Before a thread on the board that works or has news")
    (board-waits "◦" "Before a thread on the board that waits on workers, a job, its queue or a limit")
    (board-history "◇" "Before a session from history on the board")
    (board-closed "▸" "Before what the board folds")
    (board-open "▾" "Before a project on the board whose threads show")
    (off "·" "Off: an instance disabled, an account not picked")
    (picked agent-working "A choice picked, one of several")
    (unpicked agent-todo "A choice not picked, one of several")
    (checked agent-checked "A choice picked, any of several")
    (unchecked agent-unchecked "A choice not picked, any of several")
    (own agent-edit "Before the user's own answer")
    (send "↵" "Before the key that sends the answers")
    (attachment agent-attachment "An attachment, where its icon cannot be drawn")
    ;; The *Limits* view
    (limits-bar "▅" "A usage bar's fill, a cell of it: short of the row's top")
    (limits-slack "╌" "The unused rest of a usage bar: a light track")
    (limits-taut "▅" "A usage bar used up, end to end")
    (limits-tick "┋" "Where a usage window's time is, on its bar: within its row")
    (limits-ahead "▔" "A window used faster than its time runs: a high mark")
    (limits-on "─" "A window used as fast as its time runs: a level mark")
    (limits-under "▁" "A window used slower than its time runs: a low mark")
    (limits-paused "⏸" "Before an account whose limits cannot be asked now"))
  "Each mark's role, its default and what it marks: (ROLE DEFAULT DOC),
DEFAULT its text or the name of its icon (`romacs-icons-roles').")

;;; Semantic faces for monochrome marks (Tier 2 HUD accents)

;; None that an icon takes is bold: drawn thicker, it stands out of its row.

(defface romacs-agent-glyph-inspect '((t :inherit font-lock-constant-face))
  "Face for read, search, listing, check and task inspection glyphs."
  :group 'romacs-agent)

(defface romacs-agent-glyph-skill '((t :inherit font-lock-type-face))
  "Face for skill load glyphs, and in bold for their names."
  :group 'romacs-agent)

;; Warning is for what waits on the user; keywords, functions and links are
;; red in some themes, as a failure is.
(defface romacs-agent-glyph-mutate '((t :inherit font-lock-property-name-face))
  "Face for edit and write glyphs."
  :group 'romacs-agent)

(defface romacs-agent-glyph-exec '((t :inherit (romacs-agent-glyph-inspect bold)))
  "Face for shell and Lisp evaluation glyphs."
  :group 'romacs-agent)

(defface romacs-agent-glyph-net '((t :inherit romacs-agent-glyph-inspect))
  "Face for web fetch and web search glyphs."
  :group 'romacs-agent)

(defface romacs-agent-glyph-agent '((t :inherit romacs-working-running))
  "Face for delegation, agent message, and queue glyphs."
  :group 'romacs-agent)

(defface romacs-agent-glyph-ok '((t :inherit romacs-ui-success))
  "Face for positive verdict glyphs."
  :group 'romacs-agent)

(defface romacs-agent-glyph-fail '((t :inherit romacs-ui-error))
  "Face for negative verdict and failure glyphs."
  :group 'romacs-agent)

(defface romacs-agent-glyph-warn '((t :inherit romacs-ui-warning))
  "Face for warning and cancellation glyphs."
  :group 'romacs-agent)

(defface romacs-agent-glyph-turn-end '((t :inherit romacs-agent-glyph-inspect))
  "Face for the turn-end footer sparkle."
  :group 'romacs-agent)

(defface romacs-agent-glyph-claude '((t :inherit (font-lock-string-face bold)))
  "Face for Claude Code's harness glyph."
  :group 'romacs-agent)

(defface romacs-agent-glyph-codex '((t :inherit (success bold)))
  "Face for Codex's harness glyph."
  :group 'romacs-agent)

(defface romacs-agent-glyph-agy '((t :inherit (font-lock-keyword-face bold)))
  "Face for Antigravity's harness glyph."
  :group 'romacs-agent)

(defconst romacs-agent-glyph--faces
  '((read . romacs-agent-glyph-inspect)
    (skill . romacs-agent-glyph-skill)
    (search . romacs-agent-glyph-inspect)
    (listing . romacs-agent-glyph-inspect)
    (limits . romacs-agent-glyph-inspect)
    (tasks . romacs-agent-glyph-inspect)
    (todos . romacs-agent-glyph-inspect)
    (edit . romacs-agent-glyph-mutate)
    (restart . romacs-agent-glyph-inspect)
    (dev-check . romacs-agent-glyph-inspect)
    (shell . romacs-agent-glyph-exec)
    (eval . romacs-agent-glyph-exec)
    (fetch . romacs-agent-glyph-net)
    (web-search . romacs-agent-glyph-net)
    (delegate . romacs-agent-glyph-agent)
    (message . romacs-agent-glyph-agent)
    (queued . romacs-agent-glyph-agent)
    (step-doing . romacs-agent-glyph-agent)
    (ok . romacs-agent-glyph-ok)
    (allowed . romacs-agent-glyph-ok)
    (completed . romacs-agent-glyph-ok)
    (failed . romacs-agent-glyph-fail)
    (denied . romacs-agent-glyph-fail)
    (failure . romacs-agent-glyph-fail)
    (task-failed . romacs-agent-glyph-fail)
    (warning . romacs-agent-glyph-warn)
    (asks . romacs-agent-glyph-warn)
    (task-cancelled . romacs-agent-glyph-warn)
    (limited . romacs-agent-glyph-warn)
    (watching . romacs-agent-glyph-inspect)
    (turn-end . romacs-agent-glyph-turn-end)
    (claude . romacs-agent-glyph-claude)
    (codex . romacs-agent-glyph-codex)
    (agy . romacs-agent-glyph-agy))
  "Default semantic face for monochrome glyph roles.")

(defvar romacs-agent-glyph-alist-changed-hook nil
  "Refresh agent views when the glyphs or their use change.")

(defun romacs-agent-glyphs--set (symbol value)
  (set-default symbol value)
  (run-hooks 'romacs-agent-glyph-alist-changed-hook))

(defcustom romacs-agent-glyphs t
  "Whether chats say a state by a glyph (● working, ✗ failed...) where the
frame can draw it: the word shows on hover."
  :type 'boolean :group 'romacs-agent
  :initialize #'custom-initialize-default
  :set #'romacs-agent-glyphs--set)

(defcustom romacs-agent-glyph-alist
  (mapcar (pcase-lambda (`(,role ,default ,_)) (cons role default)) romacs-agent-glyphs--roles)
  "The marks the views of agents draw, by role: text, or a symbol naming
an icon of `romacs-icons-roles'.  Change one and what is drawn next shows
it; a role left out draws its default."
  :type `(alist :key-type symbol :value-type (choice string symbol)
                :options ,(mapcar (pcase-lambda (`(,role ,_ ,doc)) `(,role (choice :tag ,doc string symbol)))
                                  romacs-agent-glyphs--roles))
  :group 'romacs-agent
  :initialize #'custom-initialize-default
  :set #'romacs-agent-glyphs--set)

(add-hook 'romacs-icons-refresh-hook
          (defun romacs-agent-glyphs--icons-changed ()
            "Have the views draw their marks again, icons shown or not."
            (run-hooks 'romacs-agent-glyph-alist-changed-hook)))

(defun romacs-agent-glyph (role)
  "The text of ROLE's mark, as `romacs-agent-glyph-alist' says, else its
default, also where the icon named there is no more or shows nothing here.
It has no face: whoever draws it gives one."
  (let ((marks (delq nil (list (alist-get role romacs-agent-glyph-alist)
                               (nth 1 (assq role romacs-agent-glyphs--roles))))))
    (unless marks (error "No mark has the role %S" role))
    (or (seq-some (lambda (mark) (if (stringp mark) mark (romacs-icon-text mark))) marks)
        (romacs-icons-shipped-text (car (last marks)))
        (error "No icon has the role %S" (car marks)))))

(defun romacs-agent-glyph-face (role)
  "Semantic face for glyph ROLE, or nil when its context styles it."
  (cdr (assq role romacs-agent-glyph--faces)))

(defun romacs-agent-glyph-styled (role &optional face)
  "The mark for ROLE propertized with FACE (default `romacs-agent-glyph-face')."
  (let ((mark (romacs-agent-glyph role))
        (face (or face (romacs-agent-glyph-face role))))
    (if face (propertize mark 'face face) mark)))

(defun romacs-agent-glyph-padded (role &rest peers)
  "ROLE's mark padded to the widest of it and PEERS', the marks that share
its column, so what follows any of them lines up."
  (let ((mark (romacs-agent-glyph role))
        (width (apply #'max (mapcar (lambda (r) (string-width (romacs-agent-glyph r))) (cons role peers)))))
    (concat mark (make-string (- width (string-width mark)) ?\s))))

(defun romacs-agent-glyph-hang (prefix)
  "Spaces as wide as PREFIX, a mark and what pads it: what a line hung
under it starts with."
  (make-string (string-width prefix) ?\s))

(provide 'romacs-agent-glyphs)
;;; romacs-agent-glyphs.el ends here
