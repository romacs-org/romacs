;;; romacs-live-report.el --- Show Live Update reports and the ledger  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Turn the same report into a summary, the ledger buffer and MCP data.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-desktop-view)
(require 'romacs-live-forms)
(require 'romacs-live-source)
(require 'romacs-ui-card)

(defface romacs-live-patched '((t :inherit (bold font-lock-constant-face)))
  "The mark of a session running live-loaded files: an accent, not a warning."
  :group 'romacs-live)
(defface romacs-live-path '((t :inherit default))
  "A file in the live update's buffer: plain, since a theme's string or
constant colour may be its error colour."
  :group 'romacs-live)
(defface romacs-live-partial '((t :inherit (bold romacs-ui-warning)))
  "A file loaded in part, and a refusal: what wants a look, marked ◐ or ⊘."
  :group 'romacs-live)
(defface romacs-live-dim '((t :inherit romacs-ui-card-note))
  "Detail in the live update's buffer: blobs, sources, times, notes."
  :group 'romacs-live)
(defface romacs-live-ok '((t :inherit romacs-ui-success))
  "What went as it should."
  :group 'romacs-live)
(defface romacs-live-warning '((t :inherit romacs-ui-warning))
  "What the update left for you to look at."
  :group 'romacs-live)
(defface romacs-live-error '((t :inherit (bold romacs-ui-error)))
  "What failed or was refused."
  :group 'romacs-live)

(defvar romacs-live-last-report nil
  "The last update's report, a plist (`romacs-live-update').")

(defun romacs-live--report-row (record &optional action)
  "Summarize RECORD with its planned action or the ACTION actually taken."
  (list :path (plist-get record :path) :action (or action (plist-get record :action))
        :diff (plist-get record :diff)))

(defun romacs-live--plan-report (plan)
  "Summarize PLAN's refusals or the changes it would apply."
  (let ((label (plist-get plan :label))
        (refusals (plist-get plan :refusals)))
    (if refusals
        (list :label label :refusals refusals :dropped (plist-get plan :dropped))
      (list :label label :plan t :warnings (plist-get plan :warnings)
            :rows (mapcar #'romacs-live--report-row (plist-get plan :records))))))

(defun romacs-live--retirement-warning (loaded)
  "How to clear effects after a LOADED or merely staged file was deleted."
  (concat (if loaded "Retired from replay. Runtime " "If loading was attempted, runtime ")
          "effects may remain. Run romacs-session-reset to return to the installed build."))

;;;; Summary

(defun romacs-live--unfinished (ledger)
  "The paths of LEDGER's files that loaded in part or are owed a load."
  (append (cl-loop for entry in (plist-get ledger :entries)
                   when (eq (plist-get entry :state) 'partial) collect (plist-get entry :path))
          (plist-get ledger :owed)))

(defun romacs-live--outcome (report)
  "REPORT's outcome, a symbol: `refused', `stopped', `planned', `failed',
`unfinished', `current' or `done'.  It is not `current' or `done' while the
session has a file that did not load whole or is owed a load."
  (cond ((plist-get report :refusals) 'refused)
        ((plist-get report :stopped) 'stopped)
        ((plist-get report :plan) 'planned)
        ((plist-get report :failed) 'failed)
        ((plist-get report :unfinished) 'unfinished)
        ((null (plist-get report :rows)) 'current)
        (t 'done)))

(defun romacs-live--counts (report)
  "REPORT's counts, joined by middle dots."
  (cl-loop for row in (plist-get report :rows)
           for action = (plist-get row :action)
           for failure = (plist-get row :error)
           count (and (memq action '(load revert dependent)) (not failure)) into loaded
           count failure into partial
           count (eq action 'stage) into staged
           finally return
           (string-join (delq nil (list (format "%d loaded" loaded)
                                        (and (> partial 0) (format "%d partial" partial))
                                        (and (> staged 0) (format "%d staged" staged))
                                        (and (plist-get report :gone) (format "%d gone" (length (plist-get report :gone))))
                                        (and (plist-get report :ms) (format "%d ms" (plist-get report :ms)))))
                        " · ")))

(defun romacs-live--dropped-text (report)
  "REPORT's dropped entries, by why: \"2 landed, 1 superseded\"."
  (let ((whys nil))
    (dolist (d (plist-get report :dropped)) (cl-incf (alist-get (plist-get d :why) whys 0)))
    (mapconcat (lambda (w) (format "%d %s" (cdr w) (car w))) (nreverse whys) ", ")))

(defun romacs-live--summary-counts (report)
  "REPORT's counts with the recovery advice for deleted live files."
  (concat (romacs-live--counts report)
          (when-let* ((warning (cl-loop for action in '(deleted unstage)
                                       thereis (cl-loop for row in (plist-get report :rows)
                                                        thereis (and (eq (plist-get row :action) action)
                                                                     (car (plist-get row :warnings)))))))
            (concat " · " warning))))

(defun romacs-live-summary (report)
  "One line saying what REPORT did."
  (pcase (romacs-live--outcome report)
    ('refused (format "Live update refused, nothing loaded: %s%s" (string-join (plist-get report :refusals) "; ")
                      (if (plist-get report :dropped) (concat "; " (romacs-live--dropped-text report)) "")))
    ('stopped (format "Live update %s" (plist-get report :stopped)))
    ('planned (format "Live update from %s would touch %d files" (plist-get report :label) (length (plist-get report :rows))))
    ('current (if (plist-get report :dropped)
                  (format "Live update from %s: nothing put back; %s" (or (plist-get report :label) "the source")
                          (romacs-live--dropped-text report))
                (format "Live update from %s: the session has it already" (or (plist-get report :label) "the source"))))
    ('unfinished (format "Live update from %s: %s; unfinished: %s.  Update from their source again, or restart to finish"
                         (or (plist-get report :label) "the source") (romacs-live--summary-counts report)
                         (string-join (plist-get report :unfinished) ", ")))
    ('failed (format "Live update from %s stopped at %s, its changes so far applied: %s" (plist-get report :label)
                     (plist-get report :failed) (romacs-live--summary-counts report)))
    (_ (format "Live update from %s: %s%s" (plist-get report :label) (romacs-live--summary-counts report)
               (if (plist-get report :dropped) (concat "; " (romacs-live--dropped-text report)) "")))))

;;;; Ledger and report buffer

(defconst romacs-live--state-width 10
  "The width of the state column, in the ledger and the report alike, so
paths start at one column.")

(defun romacs-live--state-cell (state &optional face)
  "STATE in FACE, filled up to where paths start.  The gap after it ends at
a place, not after a width: a sign like ◐ may be drawn wider than its column."
  (concat (propertize (string-pad state romacs-live--state-width) 'face face)
          (propertize "  " 'display `(space :align-to ,(+ 4 romacs-live--state-width)))))

(defconst romacs-live--indent (make-string (+ 2 romacs-live--state-width) ?\s)
  "What puts a line of its own under a row's path.")

(defun romacs-live--build-label (build)
  "Return the abbreviated commit of BUILD, or \"unknown\"."
  (if-let* ((commit (plist-get build :commit))) (romacs-live--short commit) "unknown"))

(defun romacs-live--mode-line-mark (ledger map)
  "Describe LEDGER for the mode line, with mouse MAP: how many files are not
as the build alone would have them."
  (let* ((unfinished (romacs-live--unfinished ledger))
         (paths (mapcar (lambda (e) (plist-get e :path)) (plist-get ledger :entries)))
         (owed (plist-get ledger :owed)))
    (propertize (format " Δ%d%s " (length (cl-union paths owed :test #'equal)) (if unfinished "!" ""))
                'face (if unfinished 'romacs-live-partial 'romacs-live-patched)
                'help-echo (concat (format "Build %s + %d live files: %s" (romacs-live--build-label (plist-get ledger :build))
                                           (length paths) (string-join paths ", "))
                                   (and owed (format "\nStill to load again: %s" (string-join owed ", ")))
                                   "\nmouse-1: the ledger")
                'mouse-face 'mode-line-highlight 'local-map map)))

(defun romacs-live--verb (row)
  "What ROW's file is now, as the report's state column says it."
  (if (plist-get row :error) "◐ partial"
    (pcase (plist-get row :action)
      ('load "loaded") ('stage "staged") ('revert "reverted") ('unstage "unstaged")
      ('dependent "reloaded") (action (symbol-name action)))))

(defun romacs-live--detail (kind text &optional face)
  "Insert a detail line under its path: KIND dim, TEXT in FACE."
  (insert romacs-live--indent
          (propertize (format "%-9s" kind) 'face 'romacs-live-dim)
          (if face (propertize text 'face face) text) "\n"))

(defun romacs-live--remark (text face)
  "Insert TEXT, which starts with its sign, in FACE on a line under its path."
  (insert romacs-live--indent (propertize text 'face face) "\n"))

(defun romacs-live--row-effects (row)
  "Collect (NAME KIND EFFECT) details in ROW's display order."
  (nconc
   (cl-loop for map in (plist-get row :keymaps)
            collect (list (plist-get map :variable) 'keymap map))
   (cl-loop for value in (plist-get row :values)
            for option = (plist-get value :option)
            for face = (plist-get value :face)
            collect (cond (option (list option 'option value))
                          (face (list face 'face value))
                          (t (list (plist-get value :variable) 'variable value))))))

(defun romacs-live--insert-definitions (diff effects)
  "Group DIFF by kind in first-seen order, omitting names in EFFECTS."
  (pcase-dolist (`(,part . ,verb) '((:added . "added") (:changed . "changed") (:removed . "removed")))
    (let (by-kind)
      (dolist (key (plist-get diff part))
        (unless (assq (cadr key) effects)
          (push (cadr key) (alist-get (car key) by-kind))))
      (pcase-dolist (`(,kind . ,names) (nreverse by-kind))
        (romacs-live--detail (symbol-name kind)
                             (format "%s %s" (mapconcat #'symbol-name (nreverse names) ", ") verb))))))

(defun romacs-live--effect-text (name kind effect)
  "Describe what happened to NAME of KIND, as recorded in EFFECT."
  (cond
   ((plist-get effect :kept) (format "%s kept: %s" name (plist-get effect :kept)))
   ((eq kind 'keymap)
    (cond ((plist-get effect :unchecked)
           (cl-flet ((keys (label keys) (and keys (format "; %s: %s" label (mapconcat #'key-description keys " ")))))
             (propertize (concat (format "%s replaced; which keys were yours is not known" name)
                                 (keys "kept" (plist-get effect :user)) (keys "now the file's" (plist-get effect :conflicts)))
                         'face 'romacs-live-warning)))
          ((plist-get effect :conflicts)
           (propertize (format "%s replaced; your keys it now takes: %s" name
                               (mapconcat #'key-description (plist-get effect :conflicts) " "))
                       'face 'romacs-live-warning))
          ((plist-get effect :user)
           (format "%s replaced; yours kept: %s" name
                   (mapconcat #'key-description (plist-get effect :user) " ")))
          (t (format "%s replaced" name))))
   ((plist-get effect :error)
    (propertize (format "%s: %s" name (plist-get effect :error)) 'face 'romacs-live-error))
   ((plist-get effect :respecified) (format "%s takes its new spec" name))
   (t (format "%s takes its new default" name))))

(defun romacs-live--insert-row (row)
  "Insert report ROW with definitions, effects and diagnostics under the path."
  (let ((effects (romacs-live--row-effects row))
        (failure (plist-get row :error))
        (ms (plist-get row :ms)))
    (insert (romacs-live--state-cell (romacs-live--verb row) (and failure 'romacs-live-partial))
            (propertize (plist-get row :path) 'face 'romacs-live-path)
            (if ms (propertize (format "  %d ms" ms) 'face 'romacs-live-dim) "")
            "\n")
    (romacs-live--insert-definitions (plist-get row :diff) effects)
    (pcase-dolist (`(,name ,kind ,effect) effects)
      (romacs-live--detail (symbol-name kind) (romacs-live--effect-text (symbol-name name) kind effect)))
    (dolist (warning (plist-get row :warnings))
      (romacs-live--remark (concat "! " warning) 'romacs-live-warning))
    (when failure
      (romacs-live--remark (concat "✗ signalled: " failure) 'romacs-live-error))))

(defun romacs-live--insert-entry (entry width)
  "Insert ledger ENTRY's line, its path padded to WIDTH columns."
  (insert (if (eq (plist-get entry :state) 'partial)
              (romacs-live--state-cell "◐ partial" 'romacs-live-partial)
            (romacs-live--state-cell (symbol-name (plist-get entry :state))))
          (propertize (string-pad (plist-get entry :path) width) 'face 'romacs-live-path)
          (format "  %s→%s  %s  " (if (plist-get entry :base) (romacs-live--short (plist-get entry :base)) "new      ")
                  (romacs-live--short (plist-get entry :new)) (plist-get entry :source))
          (propertize (format-time-string "%H:%M" (plist-get entry :time)) 'face 'romacs-live-dim)
          "\n"))

(defun romacs-live--insert-owed (path)
  "Insert the line of PATH, a file the ledger owes a load."
  (insert (romacs-live--state-cell "◐ owed" 'romacs-live-partial)
          (propertize path 'face 'romacs-live-path)
          (propertize "  a macro it uses changed: an update or a restart loads it again" 'face 'romacs-live-dim) "\n"))

(defun romacs-live--ledger-state (ledger)
  "What LEDGER says of the session, as (STATE TONE): how many entries there
are of each state, each counted once, and how many files are owed a load."
  (let* ((entries (plist-get ledger :entries))
         (states (cl-loop for state in '(loaded staged partial owed)
                          for count = (if (eq state 'owed) (length (plist-get ledger :owed))
                                        (cl-count state entries :key (lambda (e) (plist-get e :state))))
                          when (> count 0) collect (format "%d %s" count state))))
    (cond (ledger (list (string-join states " · ") (if (romacs-live--unfinished ledger) 'warning 'accent)))
          (romacs-live--retired (list "no files to replay" 'muted))
          (t (list "✓ as built" 'success)))))

(defun romacs-live--insert-ledger ()
  "Insert the ledger's card: the build, then a line a live or owed file."
  (pcase-let* ((build (or (plist-get romacs-live-ledger :build) (romacs-live-build)))
               (entries (plist-get romacs-live-ledger :entries))
               (width (apply #'max 0 (mapcar (lambda (e) (length (plist-get e :path))) entries)))
               (`(,state ,tone) (romacs-live--ledger-state romacs-live-ledger)))
    (insert (romacs-ui-card
             (if romacs-live-ledger
                 (with-temp-buffer
                   (dolist (entry entries) (romacs-live--insert-entry entry width))
                   (mapc #'romacs-live--insert-owed (plist-get romacs-live-ledger :owed))
                   (buffer-string))
               (substitute-command-keys "\\[romacs-live-update] loads a branch's or a worktree's Lisp into this session"))
             :head (romacs-ui-card-head "Session" :state state :state-tone tone
                                        :meta (concat "build " (romacs-live--build-label build)))))))

(defun romacs-live--insert-dropped (report)
  "Insert a row for each ledger entry REPORT's replay left out, and why."
  (dolist (d (plist-get report :dropped))
    (insert (romacs-live--state-cell (format "%s" (plist-get d :why))
                                     (if (eq (plist-get d :why) 'landed) 'romacs-live-ok 'romacs-live-partial))
            (propertize (plist-get d :path) 'face 'romacs-live-path)
            (propertize (pcase (plist-get d :why)
                          ('landed "  the build has it now")
                          ('left (substitute-command-keys "  another build's: \\[romacs-live-reapply] loads it"))
                          ('superseded "  the build changed it since: not put back")
                          ('partial "  it failed to load before: not put back")
                          (_ "  its copy is gone from the store"))
                        'face 'romacs-live-dim)
            "\n")))

(defun romacs-live--report-state (report)
  "REPORT's outcome in words, and the tone they are said in, as (STATE TONE)."
  (pcase (romacs-live--outcome report)
    ('refused '("⊘ refused, nothing loaded" warning))
    ('stopped (list (concat "✗ " (plist-get report :stopped)) 'error))
    ('failed '("✗ stopped after a partial load" error))
    ('unfinished '("◐ files left unfinished" warning))
    ('current '("✓ already current" success))
    ('planned (list (format "plan · %d files" (length (plist-get report :rows))) 'info))
    (_ '("✓ done" success))))

(defun romacs-live--insert-origin (report outcome)
  "Insert how long REPORT's update took and where it came from, and for a
failed OUTCOME what that means.  Its rows and the session's tag have the
counts."
  (insert (if-let* ((ms (plist-get report :ms))) (format "%d ms " ms) "")
          (propertize (format "from %s" (or (plist-get report :label) "the source")) 'face 'romacs-live-dim) "\n")
  (when (eq outcome 'failed)
    (insert "Forms before the error ran, so some of its changes took effect; the rows list the file's changes.\n")))

(defun romacs-live--insert-gone (report)
  "Insert the names REPORT's sources no longer define."
  (when-let* ((gone (plist-get report :gone)))
    (insert (propertize "gone " 'face 'romacs-live-dim) (mapconcat #'symbol-name gone ", ")
            (propertize (if (plist-get report :unbound) "  unbound" "  still defined") 'face 'romacs-live-dim)
            "\n")))

(defun romacs-live--report-body (report)
  "What REPORT's card says under its head, a blank line between its parts:
why it was refused, or its counts and where it came from; a row a file;
what is left to look at.  Empty for an update that never began."
  (let ((outcome (romacs-live--outcome report)))
    (cl-flet ((part (fill &rest args) (with-temp-buffer (apply fill args) (buffer-string))))
      (string-join
       (delete ""
               (pcase outcome
                 ('stopped nil)
                 ('refused (list (concat (string-join (plist-get report :refusals) "\n") "\n")
                                 (part #'romacs-live--insert-dropped report)))
                 (_ (list (part #'romacs-live--insert-origin report outcome)
                          (part #'mapc #'romacs-live--insert-row (plist-get report :rows))
                          (part #'romacs-live--insert-dropped report)
                          (part (lambda ()
                                  (dolist (w (plist-get report :warnings))
                                    (insert (propertize (concat "! " w) 'face 'romacs-live-warning) "\n"))
                                  (romacs-live--insert-gone report)))))))
       "\n"))))

(defun romacs-live--insert-report (report)
  "Insert REPORT's card.  Its outcome is a tag in the head, and the row that
failed says so: the card itself has no look of its own."
  (pcase-let* ((`(,state ,tone) (romacs-live--report-state report))
               (body (romacs-live--report-body report)))
    (insert (romacs-ui-card (unless (string-empty-p body) body)
                            :head (romacs-ui-card-head "Last update" :state state :state-tone tone)))))

(defvar-keymap romacs-live-ledger-mode-map
  :doc "Keys of the live update's buffer."
  :parent special-mode-map
  "g" #'romacs-live-ledger-refresh)

(define-derived-mode romacs-live-ledger-mode special-mode "Live"
  "The session's ledger of live-loaded files and the last update's report."
  ;; Made in a remote buffer, it would ask that host about this build.
  (when (file-remote-p default-directory) (setq default-directory "~/"))
  (setq-local revert-buffer-function (lambda (&rest _) (romacs-live-ledger-refresh))))

(defun romacs-live-ledger-refresh ()
  "Show the ledger and the last report again."
  (interactive nil romacs-live-ledger-mode)
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert "\n") ; A card's box grows into the blank line above it.
    (romacs-live--insert-ledger)
    (when romacs-live-last-report
      (insert "\n")
      (romacs-live--insert-report romacs-live-last-report))
    ;; On the first card's title: a cursor above it cuts the box's corner.
    (goto-char (point-min))
    (romacs-desktop-view-goto (pos-bol 2))))

;;;; MCP report

(defun romacs-live--key-text (key)
  (format "%s %s" (car key) (cadr key)))

(defun romacs-live--json (value)
  "VALUE, a report, as JSON values: plists as objects, lists as arrays."
  (cond ((and (consp value) (keywordp (car value)))
         (let ((table (make-hash-table :test #'equal)))
           (cl-loop for (key item) on value by #'cddr
                    unless (memq key '(:forms :old-forms :bytes :text :old :names-its-file))
                    do (puthash (substring (symbol-name key) 1) (romacs-live--json item) table))
           table))
        ((and (consp value) (symbolp (car value)) (rassq (car value) romacs-live-forms--kinds))
         (romacs-live--key-text value))
        ((and (consp value) (vectorp (car value)) (cl-every #'vectorp value))
         (vconcat (mapcar #'key-description value)))
        ((consp value) (vconcat (mapcar #'romacs-live--json value)))
        ((eq value t) t)
        ((null value) :false)
        ((symbolp value) (symbol-name value))
        (t value)))

(provide 'romacs-live-report)
;;; romacs-live-report.el ends here
