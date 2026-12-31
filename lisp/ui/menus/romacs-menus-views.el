;;; romacs-menus-views.el --- Menus for list views  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Build each menu on the view's current map.  The popup resolves the
;; commands when it opens, so a rebound key follows the user's map.

;;; Code:

(require 'cl-lib)
(require 'keymap-popup)
(require 'romacs-view-keys)

(defun romacs-menus-views--keys (command local)
  "Return the typed keys of COMMAND in LOCAL."
  (seq-filter #'romacs-key-hint-typed-p (where-is-internal command (list local))))

(defun romacs-menus-views--row (command label local)
  "Return the binding and row of COMMAND, named LABEL, for its keys in LOCAL."
  (let ((keys (romacs-menus-views--keys command local)))
    (if (cdr keys)
        (list (keymap-popup-alias-key (mapcar #'key-description keys)
                                      (romacs-view-keys-binding command))
              (list label command))
      (list command label))))

(defun romacs-menus-views--commands (groups)
  "Return the commands that GROUPS name, those of a submenu too."
  (let (commands)
    (while groups
      (let ((item (pop groups)))
        (if (consp item) (setq commands (nconc (romacs-menus-views--commands (cddr item)) commands))
          (unless (keywordp item) (push item commands))
          (pop groups))))
    commands))

(defun romacs-menus-views--letters-p (prefix commands all local)
  "Whether LOCAL has each of COMMANDS at letters under PREFIX, a character.
No other of ALL the menu's commands is there: a menu at PREFIX would hide it."
  (seq-every-p
   (lambda (command)
     (let ((keys (romacs-menus-views--keys command local)) (one (memq command commands)))
       (and (or keys (not one))
            (seq-every-p (lambda (key)
                           (if one (and (length= key 2) (eq (aref key 0) prefix) (characterp (aref key 1)) (< ?\s (aref key 1) ?\d))
                             (not (eq (aref key 0) prefix))))
                         keys))))
   all))

(defun romacs-menus-views--submenu (label prefix groups all local)
  "Return the rows of LABEL, whose GROUPS are under PREFIX unless rebound.
It is a menu at PREFIX while `romacs-menus-views--letters-p' has it so of ALL
the commands in LOCAL.  Else each command has a row of its own."
  (if (romacs-menus-views--letters-p prefix (romacs-menus-views--commands groups) all local)
      (list (string prefix) (list label :keymap (romacs-menus-views--map label groups (lookup-key local (vector prefix)))))
    (cl-loop for (item name) on groups by #'cddr
             unless (keywordp item)
             append (romacs-menus-views--row item (format "%s: %s" label name) local))))

(defun romacs-menus-views--map (title groups &optional local)
  "Return the menu TITLE of GROUPS on the keymap LOCAL, by default the view's.
GROUPS holds commands and their labels, and `:group' and a group's name.
A list (LABEL PREFIX . GROUPS) is a submenu (`romacs-menus-views--submenu')."
  (let ((map (make-sparse-keymap)) (local (or local (current-local-map)))
        (all (romacs-menus-views--commands groups)) specs)
    (set-keymap-parent map local)
    (while groups
      (let ((item (pop groups)))
        (push (cond ((consp item) (romacs-menus-views--submenu (car item) (cadr item) (cddr item) all local))
                    ((keywordp item) (list item (pop groups)))
                    (t (romacs-menus-views--row item (pop groups) local)))
              specs)))
    (keymap-popup-attach map (apply #'append (nreverse specs)) :description title :exit-key "C-g" :flow t)))

(defvar calendar-pick-function)

(defun romacs-menus-views-calendar ()
  "Return the calendar's menu for the current date action."
  (romacs-menus-views--map
   "Calendar"
   `(:group "Show"
     ,@(cond ((eq calendar-pick-function 'calendar-floater-agenda)
              '(calendar-floater-pick "Agenda for this day"))
             ((and (functionp calendar-pick-function) (not (eq calendar-pick-function 'ignore)))
              '(calendar-floater-pick "Pick date")))
     org-calendar-goto-agenda "Agenda from this day"
     calendar-cursor-holidays "Holidays"
     org-agenda-diary-entry "Add diary entry"
     :group "Go to"
     calendar-goto-today "Today"
     calendar-goto-date "Go to date"
     :group "Move"
     calendar-backward-day "Previous day"
     calendar-forward-day "Next day"
     calendar-backward-week "Previous week"
     calendar-forward-week "Next week"
     calendar-scroll-right "Previous month"
     calendar-scroll-left "Next month"
     calendar-scroll-calendar-right "Back three months"
     calendar-scroll-calendar-left "Forward three months"
     calendar-backward-year "Previous year"
     calendar-forward-year "Next year"
     calendar-set-mark "Mark date"
     :group "View"
     describe-mode "Describe mode"
     calendar-exit "Close calendar")))

(defun romacs-menus-views-xref ()
  "Return the current cross-reference list's menu."
  (romacs-menus-views--map
   "Xref"
   '(:group "Results"
     xref-goto-xref "Open match"
     xref-show-location-at-point "Preview match"
     xref-quit-and-goto-xref "Open match, close view"
     xref-query-replace-in-results "Replace in matches"
     xref-change-to-xref-edit-mode "Edit matches"
     :group "Navigate"
     xref-next-line "Next match"
     xref-prev-line "Previous match"
     xref-next-group "Next group"
     xref-prev-group "Previous group"
     xref-quit-and-pop-marker-stack "Go back, close view"
     :group "List"
     revert-buffer "Refresh matches"
     describe-mode "Describe mode"
     quit-window "Close view")))

(defun romacs-menus-views-proced ()
  "Return the current process list's menu."
  (romacs-menus-views--map
   "Proced"
   '(:group "Processes"
     proced-send-signal "Send signal"
     proced-renice "Change priority"
     proced-omit-processes "Hide processes"
     :group "Mark"
     proced-mark "Mark process"
     proced-mark-all "Mark all"
     proced-mark-children "Mark children"
     proced-mark-parents "Mark parents"
     proced-toggle-marks "Invert marks"
     :group "Unmark"
     proced-unmark "Unmark process"
     proced-unmark-backward "Unmark previous"
     proced-unmark-all "Clear marks"
     :group "View"
     proced-filter-interactive "Choose filter"
     proced-refine "Filter by value"
     proced-toggle-tree "Toggle process tree"
     proced-format-interactive "Choose columns"
     :group "Sort"
     proced-sort-pcpu "Sort by CPU"
     proced-sort-pmem "Sort by memory"
     proced-sort-pid "Sort by process ID"
     proced-sort-start "Sort by start time"
     proced-sort-time "Sort by CPU time"
     proced-sort-user "Sort by user"
     proced-sort-interactive "Choose sort field"
     :group "List"
     revert-buffer "Refresh processes"
     quit-window "Close view")))

(defun romacs-menus-views-bookmarks ()
  "Return the current bookmark list's menu."
  (romacs-menus-views--map
   "Bookmark List"
   '(:group "Open"
     bookmark-bmenu-this-window "Open bookmark"
     bookmark-bmenu-other-window "Open in other window"
     bookmark-bmenu-switch-other-window "Preview bookmark"
     bookmark-bmenu-other-frame "Open in other frame"
     bookmark-bmenu-select "Open marked bookmarks"
     :group "Find"
     bookmark-jump "Jump by name"
     bookmark-bmenu-search "Search bookmarks" bookmark-bmenu-locate "Show location"
     bookmark-bmenu-toggle-filenames "Toggle file names"
     :group "Edit"
     bookmark-bmenu-rename "Rename bookmark"
     bookmark-bmenu-relocate "Change location"
     bookmark-bmenu-save "Save bookmarks" bookmark-bmenu-load "Load bookmarks"
     :group "Notes"
     bookmark-bmenu-show-annotation "Show note" bookmark-bmenu-show-all-annotations "Show all notes"
     bookmark-bmenu-edit-annotation "Edit note"
     :group "Mark"
     bookmark-bmenu-mark "Mark bookmark" bookmark-bmenu-mark-all "Mark all"
     bookmark-bmenu-unmark "Unmark bookmark" bookmark-bmenu-backup-unmark "Unmark previous"
     bookmark-bmenu-unmark-all "Clear marks"
     :group "Delete"
     bookmark-bmenu-delete "Flag for deletion"
     bookmark-bmenu-delete-backwards "Flag previous"
     bookmark-bmenu-execute-deletions "Delete flagged bookmarks"
     bookmark-bmenu-delete-all "Flag all for deletion"
     :group "Windows"
     bookmark-bmenu-1-window "Open in one window"
     bookmark-bmenu-2-window "Open beside previous buffer"
     :group "List"
     tabulated-list-sort "Sort by column"
     tabulated-list-widen-current-column "Widen column"
     tabulated-list-narrow-current-column "Narrow column"
     revert-buffer "Refresh list"
     quit-window "Close view")))

(defun romacs-menus-views-problems ()
  "Return the project diagnostics menu."
  (romacs-menus-views--map
   "Project problems"
   '(:group "Problems"
     flymake-goto-diagnostic "Open location"
     flymake-show-diagnostic "Preview location"
     next-error-this-buffer-no-select "Preview next problem"
     previous-error-this-buffer-no-select "Preview previous problem"
     :group "List"
     tabulated-list-filter "Filter problems"
     tabulated-list-sort "Sort by column"
     tabulated-list-widen-current-column "Widen column"
     tabulated-list-narrow-current-column "Narrow column"
     revert-buffer "Refresh problems"
     quit-window "Close view")))

;;; Packages and files

(defun romacs-menus-views-packages ()
  "Return the current package list's menu."
  (romacs-menus-views--map
   "Packages"
   '(:group "Open"
     package-menu-describe-package "Open package"
     package-browse-url "Open website"
     package-report-bug "Report a bug"
     :group "Mark"
     package-menu-mark-install "Mark to install"
     package-menu-mark-delete "Mark to delete"
     package-menu-mark-upgrades "Mark all upgrades"
     package-menu-mark-obsolete-for-deletion "Mark obsolete"
     package-menu-mark-unmark "Unmark package"
     package-menu-backup-unmark "Unmark previous"
     package-menu-execute "Execute marks"
     :group "Show"
     ("Filter" ?/
      :group "Text"
      package-menu-filter-by-name "Name"
      package-menu-filter-by-description "Description"
      package-menu-filter-by-name-or-description "Name or description"
      package-menu-filter-by-keyword "Keyword"
      :group "Package"
      package-menu-filter-by-archive "Archive"
      package-menu-filter-by-status "Status"
      package-menu-filter-by-version "Version"
      :group "Marks and upgrades"
      package-menu-filter-marked "Marked only"
      package-menu-filter-upgradable "Upgrades only"
      package-menu-clear-filter "All packages")
     package-menu-toggle-hiding "Toggle hidden"
     package-menu-hide-package "Hide by name"
     :group "List"
     tabulated-list-sort "Sort by column"
     tabulated-list-widen-current-column "Widen column"
     tabulated-list-narrow-current-column "Narrow column"
     revert-buffer "Refresh packages"
     package-menu-quick-help "Show main keys"
     quit-window "Close view")))

(defun romacs-menus-views-recent-files ()
  "Return the current list of recent files' menu.
The digits stand beside the files in the list; the first is here for all."
  (romacs-menus-views--map
   "Recent files"
   '(:group "Open"
     recentf-list-open "Open file"
     recentf-open-most-recent-file-1 "Open by number"
     recentf-list-toggle "Fold or unfold"
     :group "Mark"
     recentf-list-mark "Mark file"
     recentf-list-unmark "Unmark file"
     recentf-list-remove "Remove from list"
     :group "Move"
     romacs-list-next "Next file"
     romacs-list-previous "Previous file"
     :group "List"
     recentf-list-filter "Filter files"
     revert-buffer "Refresh files"
     describe-mode "Describe mode"
     quit-window "Close view")))

;;; Version control

(defun romacs-menus-views-research ()
  "Return the journal menu, including its globally bound link commands."
  (let ((links (make-sparse-keymap)))
    (dolist (command '(romacs-link-copy romacs-link-backlinks))
      (when-let* ((key (romacs-key-hint-key command)))
        (define-key links key command)))
    (romacs-menus-views--map
     "Research"
     '(:group "Finding"
       romacs-agent-research-open "Open finding"
       romacs-agent-research-add "Add finding"
       romacs-agent-research-amend "Amend finding"
       romacs-link-copy "Copy link"
       romacs-link-backlinks "Backlinks"
       :group "Journal"
       romacs-agent-research-filter "Search"
       romacs-agent-research-history "History"
       romacs-agent-research-next "More results"
       romacs-agent-research-back "Results"
       :group "Move"
       next-line "Next row"
       previous-line "Previous row"
       :group "List"
       romacs-agent-research-refresh "Refresh"
       quit-window "Close view")
     (make-composed-keymap links (current-local-map)))))

(defun romacs-menus-views-log ()
  "Return the current commit log's menu, in the words of VC status."
  (romacs-menus-views--map
   "Log"
   '(:group "Commit"
     vc-log-graph-show-commit "Open change"
     vc-log-graph-describe "Commit message"
     vc-log-graph-copy-id "Copy commit ID"
     vc-log-graph-mark "Mark or unmark"
     vc-log-graph-show-marked "Compare with marked"
     :group "History"
     vc-ops-branch-map-popup "Branch"
     vc-ops-merge-map-popup "Merge"
     vc-ops-rebase-map-popup "Rebase"
     vc-ops-cherry-pick-map-popup "Cherry-pick"
     vc-ops-revert-map-popup "Revert"
     vc-ops-reset-map-popup "Reset"
     vc-ops-tag-map-popup "Tag"
     vc-ops-bisect-map-popup "Bisect"
     vc-ops-stash-map-popup "Stash"
     :group "Remotes"
     vc-ops-fetch-map-popup "Fetch"
     vc-ops-pull-map-popup "Pull"
     vc-ops-push-map-popup "Push"
     :group "Move"
     romacs-list-next "Next commit"
     romacs-list-previous "Previous commit"
     :group "List"
     romacs-list-rows-filter "Filter commits"
     vc-log-filter-map-popup "Search"
     vc-log-graph-refresh "Refresh log"
     describe-mode "Describe mode"
     quit-window "Close view")))

(defun romacs-menus-views-reflog ()
  "Return the current reflog's menu, in the words of the log's."
  (romacs-menus-views--map
   "Reflog"
   '(:group "Commit"
     vc-reflog-show-commit "Open change"
     vc-reflog-copy-id "Copy commit ID"
     :group "History"
     vc-ops-branch-map-popup "Branch"
     vc-ops-cherry-pick-map-popup "Cherry-pick"
     vc-ops-reset-map-popup "Reset"
     :group "Move"
     romacs-list-next "Next entry"
     romacs-list-previous "Previous entry"
     :group "List"
     romacs-list-rows-filter "Filter entries"
     vc-reflog-refresh "Refresh reflog"
     describe-mode "Describe mode"
     quit-window "Close view")))

(defun romacs-menus-views-review ()
  "Return the current list of work in flight's menu."
  (romacs-menus-views--map
   "Review"
   '(:group "Open"
     vc-review-show "Open change"
     vc-review-show-uncommitted "Show uncommitted change"
     vc-review-log "Show log"
     vc-review-dired "Open directory"
     :group "Work"
     vc-review-work-map-popup "Land or drop"
     vc-review-describe "Show location"
     vc-review-copy-branch "Copy branch name"
     :group "Move"
     romacs-list-next "Next work"
     romacs-list-previous "Previous work"
     :group "List"
     vc-review-toggle-settled "Show or hide settled"
     vc-review-refresh "Refresh work"
     describe-mode "Describe mode"
     quit-window "Close view")))

(defun romacs-menus-views-change ()
  "Return the current change's menu."
  (romacs-menus-views--map
   "Change"
   '(:group "Review"
     vc-change-visit "Visit source"
     vc-change-toggle-reviewed "Mark file reviewed or not"
     vc-change-next-unreviewed "Next unreviewed file"
     vc-change-revert "Revert at point"
     :group "Move"
     romacs-sections-forward "Next heading"
     romacs-sections-backward "Previous heading"
     romacs-sections-forward-sibling "Next of same level"
     romacs-sections-backward-sibling "Previous of same level"
     romacs-sections-up "Up a level"
     :group "Fold"
     romacs-sections-toggle "Fold or unfold"
     romacs-sections-toggle-all "Fold or unfold all"
     vc-change-toggle-message "Show or hide message"
     :group "View"
     vc-change-refresh "Refresh change"
     describe-mode "Describe mode"
     quit-window "Close view")))

(defun romacs-menus-views--list (title groups &optional refresh)
  "Return the list menu TITLE with GROUPS and its REFRESH command."
  (romacs-menus-views--map
   title (append groups
                 `(:group "List"
                   romacs-list-next "Next row"
                   romacs-list-previous "Previous row"
                   ,(or refresh 'revert-buffer) "Refresh"
                   describe-mode "Describe mode"
                   quit-window "Close view"))))

(defun romacs-menus-views-limits ()
  "Return the account limits menu."
  (romacs-menus-views--list
   "Limits" '(:group "Account"
              romacs-agent-limits-open "Open session"
              romacs-agent-limits-start "Start session")
   'romacs-agent-limits-refresh))

(defun romacs-menus-views-terminals ()
  "Return the terminal list menu."
  (romacs-menus-views--list
   "Terminals" '(:group "Terminal"
                 romacs-term-attention-visit "Visit terminal"
                 romacs-term-attention-kill "Kill terminal")
   'romacs-term-attention-refresh))

(defun romacs-menus-views-services ()
  "Return the services menu."
  (romacs-menus-views--list
   "Services" '(:group "Service"
                romacs-services-connect "Connect"
                romacs-services-close "Disconnect"
                romacs-services-restart "Restart service")))

(defun romacs-menus-views-authenticator ()
  "Return the authenticator menu."
  (romacs-menus-views--list
   "Authenticator" '(:group "Account"
                     romacs-authenticator-copy "Copy code"
                     romacs-authenticator-reveal "Show or hide code"
                     romacs-authenticator-add "Add account"
                     romacs-authenticator-scan "Scan QR code")))

(defun romacs-menus-views-pass ()
  "Return the password store menu."
  (romacs-menus-views--list
   "Passwords" '(:group "Entry"
                 romacs-pass-menu-visit "Copy password or toggle folder"
                 romacs-pass-menu-copy "Copy password"
                 romacs-pass-menu-otp "Copy one-time code"
                 romacs-pass-menu-autotype "Type username and password"
                 romacs-pass-menu-edit "Edit entry"
                 romacs-pass-menu-generate "Generate password"
                 romacs-pass-menu-insert "Add password"
                 :group "Folder"
                 romacs-pass-menu-open "Expand folder"
                 romacs-pass-menu-close "Collapse folder")))

(defconst romacs-menus-views--print
  '(:group "Print"
    backtrace-expand-ellipses "Expand \"...\""
    backtrace-multi-line "On many lines"
    backtrace-single-line "On one line"
    backtrace-toggle-print-circle "Show or hide shared parts"
    backtrace-toggle-print-gensym "Show or hide uninterned"))

(defun romacs-menus-views-backtrace ()
  "Return the backtrace menu."
  (romacs-menus-views--map
   "Backtrace"
   `(:group "Frame"
     backtrace-forward-frame "Next frame"
     backtrace-backward-frame "Previous frame"
     backtrace-toggle-locals "Show or hide locals"
     backtrace-help-follow-symbol "Describe symbol"
     ,@(when (> (recursion-depth) 0) '(abort-recursive-edit "Abort this level"))
     ,@romacs-menus-views--print
     :group "View"
     revert-buffer "Refresh backtrace"
     describe-mode "Describe mode"
     quit-window "Close view")))

;;; Debugger

(defun romacs-menus-views-debugger ()
  "Return the debugger's menu."
  (romacs-menus-views--map
   "Debugger"
   `(:group "Run"
     debugger-continue "Continue"
     debugger-step-through "Step through"
     debugger-jump "Run until frame exits"
     debugger-return-value "Return a value"
     debugger-quit "Quit to top level"
     abort-recursive-edit "Abort this level"
     :group "Look"
     backtrace-toggle-locals "Show or hide locals"
     debugger-eval-expression "Evaluate expression"
     debugger-record-expression "Evaluate and record"
     backtrace-help-follow-symbol "Describe symbol"
     :group "Frame"
     debugger-frame "Stop when frame exits"
     debugger-frame-clear "Do not stop at exit"
     backtrace-forward-frame "Next frame"
     backtrace-backward-frame "Previous frame"
     debugger-list-functions "List debugged functions"
     ,@romacs-menus-views--print
     :group "View"
     revert-buffer "Refresh backtrace"
     describe-mode "Describe mode")))

(provide 'romacs-menus-views)
;;; romacs-menus-views.el ends here
