;;; romacs-icons-roles.el --- Icons by role and display settings  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; An icon is a character of Romacs Icons (RomacsIcons.ttf, which
;; crates/romacs-icon-font builds from Symbols Nerd Font, assets/icons):
;; a glyph at its Nerd Fonts codepoint in a Private Use Area, under its
;; Nerd Fonts name (`romacs-icons-glyph', `romacs-icons-glyph-names').
;; The GUI host makes the font a Fontconfig application font at startup,
;; and the layout draws every Private Use character from it first, in
;; one column, so an icon is text in any face: `format-mode-line'
;; returns it, the glyph atlas caches it.
;;
;; Require this library for `romacs-icon' without loading the file and
;; major mode tables.  With the font absent, `romacs-icons-mode' off or
;; `romacs-icons-source' set to `text', a role falls back to its Unicode
;; symbol.  `romacs-icons-ascii' selects its ASCII character instead.
;; A role with no fallback shows nothing.  See divergence VM2-MODE-LINE.
;;
;; `romacs-icon' is a sign of its text, as an agent's state is: it is drawn
;; whatever the options say, at least as a symbol.  A view that puts icons
;; beside its rows asks `romacs-icons-for-role' or a `romacs-icons-for-'
;; function of romacs-icons.el, which give none while icons are off, and
;; puts the answer in a `romacs-icons-cell' of its surface.

;;; Code:

(defgroup romacs-icons nil
  "Romacs's icons."
  :group 'faces
  :prefix "romacs-icons-")

(require 'romacs-icons-faces
         (and load-file-name
              (expand-file-name "romacs-icons-faces" (file-name-directory load-file-name))))

;;;; The switch

(defvar romacs-icons-refresh-hook nil
  "Run when where icons show changes: `romacs-icons-mode' toggled,
`romacs-icons-surfaces' set.")

(define-minor-mode romacs-icons-mode
  "Show icons: beside files, buffers and modes, in the mode line, in
completion.  Off, no icon shows anywhere; `romacs-icons-surfaces' turns
off one place's."
  :global t
  :init-value t
  (run-hooks 'romacs-icons-refresh-hook))

;; A list saved before a surface was new does not name it, and shows it.
(defconst romacs-icons--first-surfaces '(dired ibuffer completion vc)
  "The surfaces every list of `romacs-icons-surfaces' was made knowing:
one it leaves out is off.")

(defcustom romacs-icons-surfaces '(dired ibuffer completion vc menu list toast question)
  "The places icons show in while `romacs-icons-mode' is on: `dired',
beside each file; `ibuffer', beside each buffer; `completion', beside
files, buffers, modes and commands as completion offers them; `vc', in the
views of version control (change views, branches, worktrees); `menu',
beside each action of a menu and of the welcome page; `list', beside the
rows of other lists, as packages; `toast' and `question', before a notice's
and a question's words, for what it is about.  Leave out one of the first
four to turn it off.  Turn any other off with (not SURFACE), as (not menu):
one this list does not name shows icons.  The empty list turns every
place off."
  :type '(repeat (choice symbol (list (const not) symbol)))
  :set (lambda (symbol value)
         (set-default symbol value)
         (run-hooks 'romacs-icons-refresh-hook)))

(defcustom romacs-icons-source 'romacs
  "Where icons come from: `romacs', Romacs Icons where the font is there,
else each role's Unicode symbol; `text', always the symbol."
  :type '(choice (const romacs) (const text))
  :set (lambda (symbol value)
         (set-default symbol value)
         (run-hooks 'romacs-icons-refresh-hook)))

(defcustom romacs-icons-ascii nil
  "Non-nil to show each icon as its ASCII character, or nothing."
  :type 'boolean
  :set (lambda (symbol value)
         (set-default symbol value)
         (run-hooks 'romacs-icons-refresh-hook)))

(defvar romacs-icons--font 'unknown
  "Whether Romacs Icons is there, once a graphic display answered.")

;; SMELL(impure-predicate): romacs-icons--font, a memo of the display's answer.
(defun romacs-icons-font-p ()
  "Whether Romacs Icons can draw icons here."
  (when (eq romacs-icons--font 'unknown)
    (when (display-graphic-p)
      (setq romacs-icons--font (and (find-font (font-spec :family "Romacs Icons")) t))))
  (eq romacs-icons--font t))

(defun romacs-icons-show-p (&optional surface)
  "Whether icons show in SURFACE, a place of `romacs-icons-surfaces', nil
for any: as glyphs, symbols or ASCII characters."
  (and romacs-icons-mode
       (or (null surface)
           (memq surface romacs-icons-surfaces)
           (and romacs-icons-surfaces
                (not (memq surface romacs-icons--first-surfaces))
                (not (member (list 'not surface) romacs-icons-surfaces))))
       t))

(defun romacs-icons-p (&optional surface)
  "Whether icons show in SURFACE (`romacs-icons-show-p') as glyphs of
Romacs Icons: the font is there and wanted."
  (and (romacs-icons-show-p surface) (eq romacs-icons-source 'romacs) (not romacs-icons-ascii)
       (romacs-icons-font-p)))

(defun romacs-icons--rest (icon)
  "The blank after ICON that ends its two columns.  A symbol the text's font
lacks comes from another, often nearly two columns wide, so what is left is
measured; Romacs Icons and ASCII are one column."
  (let ((blank (make-string (max 0 (- 2 (string-width icon))) ?\s)))
    (if (or (romacs-icons-p) (string-empty-p blank) (< (aref icon 0) 128) (not (display-graphic-p)))
        blank
      (propertize blank 'display `(space :width (,(max 1 (- (* 2 (frame-char-width)) (string-pixel-width icon)))))))))

(defun romacs-icons-cell (icon surface)
  "ICON, a string or nil, as a column of SURFACE: two columns wide, blank
for nil, so that the text after it starts at one place in every row.  The
empty string while SURFACE shows no icons (`romacs-icons-show-p')."
  (cond ((not (romacs-icons-show-p surface)) "")
        ((null icon) "  ")
        ((string-empty-p icon) "  ")
        (t (let ((shown (if (> (string-width icon) 2) (truncate-string-to-width icon 2) icon)))
             (concat shown (romacs-icons--rest shown))))))

;;;; Roles

(defvar romacs-icons-alist nil
  "Each role's icon as it is looked up: `romacs-icons-roles', then the
defaults, with each glyph as its codepoint: (NAME CODEPOINT TEXT ASCII [FACE]).")

(defun romacs-icons--codepoint (glyph)
  "GLYPH's codepoint: GLYPH a character, or a glyph's Nerd Fonts name; nil
for nil and for a name Romacs Icons lacks."
  (if (stringp glyph) (romacs-icons-glyph glyph) glyph))

(defconst romacs-icons-default-roles
  '((modified "nf-md-content_save_edit" "●" "*") (saved "nf-md-content_save_outline" "○" "-")
    (read-only "nf-md-lock" "⊘" "%") (remote "nf-md-earth" "⊕" "@" romacs-icons-cyan)
    (narrow "nf-md-unfold_less_horizontal" "⧖" "N") (branch "nf-oct-git_branch" "⎇" "~" romacs-icons-blue)
    (copy "nf-md-content_copy" "⧉" "+" romacs-icons-dim) (attachment "nf-oct-paperclip" "▫" "@")
    (tag "nf-md-tag_outline" "⌗" "#" romacs-icons-magenta) (commit "nf-oct-git_commit" "●" "o" romacs-icons-green) (error "nf-md-alert_circle_outline" "✖" "!")
    (warning "nf-md-alert_outline" "⚠" "!" romacs-icons-yellow) (note "nf-md-information_outline" "ⓘ" "i")
    (check "nf-md-check_circle_outline" "✔" "+") (lsp "nf-oct-rocket" "⇄" "L" romacs-icons-cyan)
    (process "nf-oct-gear" "⚙" "&") (agent "nf-md-robot" "◉" "A" romacs-icons-magenta)
    (record "nf-md-record_rec" "⏺" "R" romacs-icons-dim) (overwrite "nf-md-pencil_box_outline" "⌧" "O")
    (search "nf-md-magnify" "⌕" "/" romacs-icons-blue) (filter "nf-md-filter_outline" "∇" "F" romacs-icons-blue) (region "nf-md-selection" "▭" "=" romacs-icons-dim)
    (keyboard "nf-md-keyboard_outline" "⌨" "K" romacs-icons-dim) (clock "nf-md-clock_outline" "◷" "T")
    (missing "nf-md-cancel" "⊘" "!") (vc-edited "nf-dev-git_compare" "±" "*")
    (vc-conflict "nf-oct-alert" "⚠" "!") (worktree "nf-md-folder_multiple_outline" "▣" "W" romacs-icons-cyan) (vc-untracked "nf-md-file_plus_outline" "+" "+")
    (vc-agent "nf-oct-sparkle_fill" "✦" "A")
    (vc-modified "nf-oct-dot_fill" "●" "*") (vc-ahead "nf-oct-arrow_up" "+" "+")
    (vc-behind "nf-oct-arrow_down" "-" "-")
    (vc-settled "nf-oct-check_circle" "≡" "=")
    (vc-stash "nf-md-archive_outline" "≡" "$" romacs-icons-dim) (vc-push "nf-md-tray_arrow_up" "↑" "^" romacs-icons-cyan)
    (vc-pull "nf-md-tray_arrow_down" "↓" "v" romacs-icons-cyan)
    (mail-inbox "nf-md-inbox_outline" "▣" "I") (mail-unread "nf-cod-circle_filled" "●" "*")
    (mail-flag "nf-md-flag" "⚑" "F") (mail-attach "nf-fa-paperclip" "‡" "@" romacs-icons-dim)
    (mail-replied "nf-md-reply" "↩" "R" romacs-icons-cyan)
    (mail-spam "nf-md-alert_octagon_outline" "⊘" "!" romacs-icons-dim) (mail-sent "nf-md-send_outline" "→" ">" romacs-icons-cyan)
    (mail-draft "nf-md-file_edit_outline" "✎" "D") (mail-today "nf-md-calendar_today" "◷" "T")
    (mail-all "nf-md-tray_full" "▤" "*") (mail-encrypted "nf-md-lock_outline" "⊘" "E")
    (mail-signed "nf-md-shield_check_outline" "✔" "S")
    (library "nf-md-bookshelf" "▤" "L" romacs-icons-blue)
    (library-book "nf-md-book_open_page_variant_outline" "◫" "B")
    (library-paper "nf-md-text_box_outline" "▤" "P")
    (library-film "nf-md-movie_open_outline" "▶" "F")
    (library-series "nf-md-television_classic" "▣" "S")
    (library-course "nf-md-presentation_play" "◈" "C")
    (library-audiobook "nf-md-headphones" "♫" "A")
    (library-music "nf-md-music_box_outline" "♪" "M")
    (library-manual "nf-md-notebook_outline" "ⓘ" "I")
    (library-web "nf-md-web" "⊕" "W")
    (library-done "nf-md-check" "✓" "+")
    (library-current "nf-md-play" "▸" ">")
    (library-video "nf-md-play_circle_outline" "▷" "V")
    ;; What agents do and wait for; the symbols are one column, as icons are.
    (agent-thinking "nf-oct-light_bulb" "∴" "~") (agent-message "nf-oct-mail" "✉︎" ">")
    (agent-delegate "nf-md-sitemap_outline" "⑂" "Y") (agent-tasks "nf-oct-stack" "◷" "T")
    (agent-listing "nf-oct-list_unordered" "▤" "=") (agent-limits "nf-oct-meter" "◔" "%") (agent-restart "nf-oct-sync" "↻" "R")
    (agent-check "nf-oct-shield_check" "⚑" "C") (agent-read "nf-oct-file" "◧" "r")
    (agent-skill "nf-oct-book" "§" "S") (agent-edit "nf-oct-pencil" "✎" "e")
    (agent-fetch "nf-oct-link_external" "↗" "^")
    (agent-web "nf-oct-globe" "◍" "w") (agent-plan "nf-md-clipboard_check_outline" "☐" "P")
    (agent-image "nf-oct-image" "▣" "i")
    (agent-queued "nf-oct-inbox" "⋯" "q")
    (agent-you "nf-md-rhombus" "◆" "!")
    (agent-watching "nf-oct-eye" "⊙" "&")
    (agent-waiting "nf-oct-hourglass" "⧖" "z")
    (agent-detached "nf-oct-plug" "◌" "d") (agent-history "nf-oct-archive" "◇" "h")
    (agent-limited "nf-oct-circle_slash" "⊘" "_") (agent-resume "nf-oct-clock" "◷" "@")
    (agent-done "nf-oct-check" "✓" "+") (agent-failed "nf-oct-x" "✗" "x")
    (agent-turn "nf-md-asterisk" "✻" "*") (agent-now "nf-oct-dot_fill" "●" ">") (agent-next "nf-oct-dot" "○" "o")
    (agent-todo "nf-md-checkbox_blank_circle_outline" "○" "o")
    (agent-working "nf-md-checkbox_blank_circle" "●" "*") (agent-ended "nf-md-square_outline" "□" "#")
    (agent-from "nf-oct-arrow_left" "←" "<") (agent-earlier "nf-oct-arrow_up" "↑" "^")
    (agent-checked "nf-md-checkbox_marked_outline" "☑" "x") (agent-unchecked "nf-md-checkbox_blank_outline" "☐" "_")
    ;; Modes', which show nothing without the font.
    (lisp "nf-custom-emacs" nil nil romacs-icons-magenta) (rust "nf-dev-rust" nil nil) (c "nf-custom-c" nil nil)
    (python "nf-dev-python" nil nil) (shell "nf-dev-terminal" nil nil)
    (text "nf-md-file_document_outline" nil nil) (org "nf-custom-orgmode" nil nil romacs-icons-green)
    (markdown "nf-oct-markdown" nil nil romacs-icons-blue) (dired "nf-custom-folder_oct" nil nil romacs-icons-blue)
    (mail "nf-md-email_outline" nil nil romacs-icons-blue) (chat "nf-md-chat" nil nil) (term "nf-md-console" nil nil romacs-icons-green)
    (web "nf-md-web" nil nil romacs-icons-blue) (image "nf-md-image_outline" nil nil romacs-icons-dim)
    (scratch "nf-md-note_text_outline" nil nil) (help "nf-md-help_circle_outline" nil nil romacs-icons-blue)
    (default "nf-md-file_outline" nil nil) (javascript "nf-dev-javascript" nil nil)
    (typescript "nf-dev-typescript" nil nil) (go "nf-dev-go" nil nil) (java "nf-dev-java" nil nil)
    (nix "nf-dev-nixos" nil nil) (haskell "nf-dev-haskell" nil nil) (json "nf-md-code_json" nil nil)
    (html "nf-dev-html5" nil nil) (css "nf-dev-css3" nil nil) (lua "nf-dev-lua" nil nil)
    (conf "nf-md-cog_outline" nil nil) (data "nf-md-code_braces" nil nil)
    (calendar "nf-md-calendar_outline" nil nil romacs-icons-dim) (info "nf-md-book_open_outline" nil nil)
    (database "nf-md-database_outline" nil nil)
    (board "nf-md-view_dashboard_outline" nil nil) (compose "nf-md-pencil_outline" nil nil)
    (history "nf-md-history" nil nil romacs-icons-blue) (limits "nf-md-gauge" nil nil)
    (document "nf-md-book_open_page_variant" nil nil romacs-icons-red) (pass "nf-md-shield_key_outline" nil nil romacs-icons-yellow)
    (model "nf-md-cube_outline" nil nil) (shader "nf-fa-paint_brush" nil nil)
    (live "nf-fa-bolt" nil nil) (gnosis "nf-md-brain" nil nil romacs-icons-magenta)
    (study "nf-md-cards_outline" nil nil)
    ;; What a command does (romacs-icons-commands.el), a hue for a meaning:
    ;; green makes or keeps, blue looks or opens, yellow changes what is
    ;; there, cyan goes or sends, red destroys; the rest is quiet.
    (open "nf-md-folder_open_outline" "→" ">" romacs-icons-blue) (view "nf-md-eye_outline" nil nil romacs-icons-blue)
    (save "nf-md-content_save_outline" nil nil romacs-icons-green) (new "nf-md-plus" "+" "+" romacs-icons-green)
    (hide "nf-md-eye_off_outline" nil nil romacs-icons-dim) (tree "nf-md-file_tree_outline" nil nil romacs-icons-blue)
    (message "nf-md-message_text_outline" nil nil romacs-icons-blue) (send "nf-md-send_outline" "→" ">" romacs-icons-cyan)
    (table "nf-md-table" nil nil romacs-icons-dim) (heading "nf-md-format_header_pound" nil nil romacs-icons-dim)
    (edit "nf-md-pencil_outline" "✎" nil romacs-icons-yellow) (rename "nf-md-form_textbox" nil nil romacs-icons-yellow)
    (cut "nf-md-content_cut" nil nil romacs-icons-yellow) (paste "nf-md-content_paste" nil nil romacs-icons-yellow)
    (undo "nf-md-undo" "↶" "<" romacs-icons-yellow) (redo "nf-md-redo" "↷" ">" romacs-icons-yellow)
    (refresh "nf-md-refresh" "↻" nil romacs-icons-dim) (close "nf-md-close" "×" nil romacs-icons-dim)
    (delete "nf-md-trash_can_outline" "×" "-" romacs-menu-danger) (danger "nf-md-alert_octagon_outline" "⚠" "!" romacs-menu-danger)
    (erase "nf-md-eraser" nil nil romacs-icons-yellow) (move "nf-md-arrow_all" "↔" nil romacs-icons-yellow)
    (back "nf-oct-arrow_left" "←" nil romacs-icons-cyan) (forward "nf-oct-arrow_right" "→" nil romacs-icons-cyan)
    (first "nf-oct-move_to_top" nil nil romacs-icons-cyan)
    (last "nf-oct-move_to_bottom" nil nil romacs-icons-cyan) (next "nf-oct-arrow_down" "↓" nil romacs-icons-cyan)
    (previous "nf-oct-arrow_up" "↑" nil romacs-icons-cyan) (replace "nf-md-find_replace" nil nil romacs-icons-yellow)
    (sort "nf-md-sort" "⇅" nil romacs-icons-yellow) (mark "nf-md-checkbox_marked_outline" "☑" nil romacs-icons-dim)
    (toggle "nf-md-toggle_switch_outline" nil nil romacs-icons-dim) (settings "nf-md-cog_outline" "⚙" nil romacs-icons-dim)
    (run "nf-md-play_outline" "▷" ">" romacs-icons-dim) (stop "nf-md-stop_circle_outline" "■" nil romacs-icons-dim)
    (link "nf-md-link_variant" nil nil romacs-icons-cyan) (listing "nf-oct-list_unordered" "▤" "=" romacs-icons-blue)
    (bookmark "nf-md-bookmark_outline" nil nil romacs-icons-dim) (window "nf-md-dock_window" "▣" nil romacs-icons-dim)
    (tab "nf-md-tab" nil nil romacs-icons-dim) (frame "nf-md-monitor" nil nil romacs-icons-dim)
    (zoom "nf-md-magnify_plus_outline" nil nil romacs-icons-dim) (theme "nf-md-palette_outline" nil nil romacs-icons-dim)
    (print "nf-md-printer_outline" nil nil romacs-icons-dim) (spelling "nf-md-spellcheck" nil nil romacs-icons-dim)
    (debug "nf-md-bug_outline" nil nil romacs-icons-dim) (compare "nf-oct-diff" "±" nil romacs-icons-blue)
    (stage "nf-md-plus_box_outline" "+" "+" romacs-icons-green) (unstage "nf-md-minus_box_outline" "-" "-" romacs-icons-dim)
    (fetch "nf-md-cloud_download_outline" nil nil romacs-icons-cyan) (rebase "nf-oct-git_merge_queue" nil nil romacs-icons-yellow)
    (cherry-pick "nf-md-fruit_cherries" nil nil romacs-icons-yellow) (reset "nf-md-backup_restore" nil nil romacs-icons-yellow)
    (bisect "nf-md-arrow_split_vertical" nil nil romacs-icons-yellow) (blame "nf-md-account_search_outline" nil nil romacs-icons-blue)
    (import "nf-md-import" nil nil romacs-icons-dim) (export "nf-md-export" nil nil romacs-icons-dim)
    ;; What it does to text, and the things a command is about.
    (case "nf-md-format_letter_case" nil nil romacs-icons-yellow) (indent "nf-md-format_indent_increase" nil nil romacs-icons-yellow)
    (comment "nf-md-comment_outline" nil nil romacs-icons-yellow) (fill "nf-md-format_align_left" nil nil romacs-icons-yellow)
    (newline "nf-md-keyboard_return" nil nil romacs-icons-yellow) (highlight "nf-md-format_color_highlight" nil nil romacs-icons-dim)
    (complete "nf-md-form_dropdown" nil nil romacs-icons-dim) (count "nf-md-counter" nil nil romacs-icons-blue)
    (recenter "nf-md-format_vertical_align_center" nil nil romacs-icons-cyan) (repeat "nf-md-repeat" nil nil romacs-icons-dim)
    (lock "nf-md-lock_outline" nil nil romacs-icons-dim) (unlock "nf-md-lock_open_variant_outline" nil nil romacs-icons-dim)
    (key "nf-md-key_outline" nil nil romacs-icons-dim) (verify "nf-md-check_circle_outline" nil nil romacs-icons-blue)
    (file "nf-md-file_outline" nil nil romacs-icons-dim) (register "nf-md-alpha_r_box_outline" nil nil romacs-icons-dim)
    (rectangle "nf-md-rectangle_outline" nil nil romacs-icons-dim) (sexp "nf-md-code_parentheses" nil nil romacs-icons-dim)
    (abbrev "nf-md-alphabetical_variant" nil nil romacs-icons-dim) (emoji "nf-md-emoticon_outline" nil nil romacs-icons-dim)
    (time "nf-md-clock_outline" nil nil romacs-icons-dim) (server "nf-md-server" nil nil romacs-icons-dim)
    (sql "nf-md-database_outline" nil nil romacs-icons-dim) (dictionary "nf-md-book_alphabet" nil nil romacs-icons-dim)
    (calculator "nf-md-calculator" nil nil romacs-icons-dim) (mouse "nf-md-mouse" nil nil romacs-icons-dim)
    (menu "nf-md-menu" nil nil romacs-icons-dim)
    ;; Whose a command is, in the hue of its owner's buffers; on a command,
    ;; of which it tells no act, it is quiet.  Git's own orange is too near
    ;; danger's red.  An owner's mode above has the icon already where it has one.
    (vc "nf-dev-git" nil nil romacs-icons-dim) (project "nf-md-briefcase_outline" nil nil romacs-icons-yellow)
    (package "nf-md-package_variant_closed" nil nil romacs-icons-yellow) (buffer "nf-md-file_multiple_outline" nil nil romacs-icons-dim)
    ;; What a commit does, by its subject's prefix or its parents.
    (commit-merge "nf-oct-git_merge" "⋎" nil romacs-icons-yellow) (commit-fix "nf-md-wrench_outline" nil nil romacs-icons-yellow)
    (commit-feature "nf-md-star_four_points_outline" nil nil romacs-icons-green) (commit-docs "nf-md-text_box_outline" nil nil romacs-icons-blue)
    (commit-test "nf-md-flask_outline" nil nil romacs-icons-cyan) (commit-perf "nf-md-speedometer" nil nil romacs-icons-magenta)
    (commit-refactor "nf-md-recycle_variant" nil nil romacs-icons-dim) (commit-revert "nf-md-undo_variant" nil nil romacs-icons-yellow)
    (commit-release "nf-md-rocket_launch_outline" nil nil romacs-icons-green)
    ;; A package's state, package-STATUS for each of `package-menu-status-faces'.
    (package-installed "nf-md-check_circle_outline" nil nil romacs-icons-green) (package-dependency "nf-md-link_variant" nil nil romacs-icons-dim)
    (package-built-in "nf-md-cube_outline" nil nil romacs-icons-dim) (package-available "nf-md-cloud_download_outline" nil nil romacs-icons-cyan)
    (package-new "nf-md-star_outline" nil nil romacs-icons-blue) (package-held "nf-md-pin_outline" nil nil romacs-icons-yellow)
    (package-disabled "nf-md-minus_circle_outline" nil nil romacs-icons-yellow) (package-obsolete "nf-md-archive_outline" nil nil romacs-icons-yellow)
    (package-avail-obso "nf-md-archive_outline" nil nil romacs-icons-dim) (package-unsigned "nf-md-shield_alert_outline" nil nil romacs-icons-yellow)
    (package-incompat "nf-md-close_circle_outline" nil nil romacs-icons-red) (package-external "nf-md-folder_outline" nil nil romacs-icons-dim)
    (package-source "nf-md-code_tags" nil nil romacs-icons-cyan) (package-deleted "nf-md-trash_can_outline" nil nil romacs-icons-dim)
    ;; Romacs's own R, for a buffer no mode icon names.
    (romacs #xFE038 nil nil romacs-icons-dim))
  "The icons of `romacs-icons-roles' as Romacs has them.")

(defconst romacs-icons--old-names '((vc-branch . branch) (agent-search . search) (agent-warning . warning)
                                    (agent-attachment . attachment))
  "Roles that became one with another: (OLD . NEW), for who still asks for OLD.")

(defun romacs-icons--migrate-roles (roles)
  "Add canonical entries for renamed roles in ROLES.
Explicit entries for the new role name take precedence."
  (let ((seen (make-hash-table :test 'eq :size (length roles)))
        migrated)
    (dolist (entry roles) (puthash (car entry) t seen))
    (dolist (entry roles)
      (when-let* ((new (cdr (assq (car entry) romacs-icons--old-names)))
                  ((not (gethash new seen))))
        (puthash new t seen)
        (push (cons new (cdr entry)) migrated)))
    (append roles (nreverse migrated))))

(defcustom romacs-icons-roles romacs-icons-default-roles
  "Each role's icon: (NAME GLYPH TEXT ASCII [FACE]), GLYPH a glyph's Nerd
Fonts name in Romacs Icons (`romacs-icons-insert' lists them) or a
character, TEXT the Unicode symbol shown without that font, ASCII the
character shown with `romacs-icons-ascii', nil for any it has none of, and
FACE its hue (`romacs-icons-for-role').  A role left out has its default
\(`romacs-icons-default-roles').  Set it with `setopt'."
  :type '(repeat (cons symbol (list (choice (const nil) string character)
                                    (choice (const nil) string) (choice (const nil) string)
                                    (set :inline t face))))
  :set (lambda (symbol roles)
         (set-default symbol roles)
         (setq romacs-icons-alist
               (mapcar (lambda (role) (cons (car role) (cons (romacs-icons--codepoint (nth 1 role)) (nthcdr 2 role))))
                       (if (eq roles romacs-icons-default-roles) roles
                         (append (romacs-icons--migrate-roles roles) romacs-icons-default-roles))))
         (run-hooks 'romacs-icons-refresh-hook)))

(defun romacs-icons--role (name)
  "The entry of role NAME in `romacs-icons-alist', or nil: that of its new
name where only that has one."
  (or (assq name romacs-icons-alist) (assq (cdr (assq name romacs-icons--old-names)) romacs-icons-alist)))

(defun romacs-icons--text (entry)
  "The string ENTRY, (NAME CODEPOINT TEXT ASCII), shows as here, or nil."
  (cond (romacs-icons-ascii (nth 3 entry))
        ((and (nth 1 entry) (romacs-icons-p)) (string (nth 1 entry)))
        (t (nth 2 entry))))

(defun romacs-icon-text (name)
  "The icon of role NAME (`romacs-icons-roles') as a string without a face,
or nil where it has none here."
  (romacs-icons--text (romacs-icons--role name)))

(defun romacs-icons-shipped-text (name)
  "As `romacs-icon-text', but as Romacs has NAME, whatever the user made of
it: for a sign that has to show something."
  (when-let* ((entry (or (assq name romacs-icons-default-roles)
                         (assq (cdr (assq name romacs-icons--old-names)) romacs-icons-default-roles))))
    (romacs-icons--text `(,name ,(romacs-icons--codepoint (nth 1 entry)) ,@(nthcdr 2 entry)))))

(defun romacs-icon (name &optional face)
  "The icon of role NAME (`romacs-icon-text') in FACE, or nil for none."
  (when-let* ((text (romacs-icon-text name)))
    (propertize text 'face (if face (list face 'romacs-icon) 'romacs-icon))))

(defun romacs-icons-for-role (name)
  "The icon of role NAME in its own hue, or nil where it has none here and
while icons are off (`romacs-icons-show-p')."
  (when (romacs-icons-show-p)
    (romacs-icon name (nth 4 (romacs-icons--role name)))))

;;;###autoload
(defun romacs-icons-lead (name text surface)
  "TEXT led by the icon of role NAME, where SURFACE shows icons as glyphs
\(`romacs-icons-p'); TEXT as it is elsewhere, its words say it all."
  (if-let* (((romacs-icons-p surface)) (icon (romacs-icons-for-role name)))
      (concat (romacs-icons-cell icon surface) text)
    text))

;;;###autoload
(defun romacs-icons-question (kind question)
  "QUESTION, a prompt, led by the icon of its KIND, a role: `file' about what
is on disk, `lock', `delete' for what does not come back, a file written over
included, `agent' for what an agent asks or loses.  A plain yes or no has
none and does not come here."
  (romacs-icons-lead kind question 'question))

;;;; Glyphs by name

(defun romacs-icons--affixate-glyphs (names)
  "NAMES of glyphs, each with its glyph before it."
  (mapcar (lambda (name) (list name (concat (string (romacs-icons-glyph name)) " ") "")) names))

(defun romacs-icons-insert (name)
  "Insert the glyph of Romacs Icons named NAME, read with completion over
every glyph's Nerd Fonts name."
  (interactive
   (let ((names (romacs-icons-glyph-names)))
     (list (completing-read "Icon: " (lambda (string predicate action)
                                       (if (eq action 'metadata)
                                           '(metadata (category . romacs-icon)
                                                      (affixation-function . romacs-icons--affixate-glyphs))
                                         (complete-with-action action names string predicate)))
                            nil t))))
  (insert (string (or (romacs-icons-glyph name) (user-error "No glyph named %s" name)))))

(provide 'romacs-icons-roles)
;;; romacs-icons-roles.el ends here
