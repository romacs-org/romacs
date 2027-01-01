;;; vc-status.el --- A repository's status: what to stage, commit and review  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `vc-status' shows one buffer per repository root.  Sections cover
;; files and hunks, worktrees, stashes and recent commits.  Rendering
;; lives in `vc-status-render.el', worktree queries and review actions
;; in `vc-status-worktrees.el'.

;;; Code:

(require 'cl-lib)
(require 'romacs-menu-registry)
(require 'romacs-view-keys)
(require 'vc-change)
(require 'vc-ops)
(require 'romacs-desktop-view)
(require 'romacs-fit)
(require 'vc-status-commit)
(require 'vc-status-render)
(require 'vc-status-worktrees)

(declare-function vc-log-graph-show "vc-log-graph" (root scope &optional title))
(declare-function vc-log-graph-range "vc-log-graph" (base target))
(declare-function vc-log-graph-search "vc-log-filter" (pattern &optional all))
(declare-function vc-reflog "vc-reflog" ())

(defcustom vc-status-slow-after 5
  "Seconds a status read may take before the buffer says what it waits on."
  :type 'number
  :group 'vc-status)

(defconst vc-status--sections
  '((conflict "Conflicts" vc-conflict)
    (untracked "Untracked" vc-untracked)
    (unstaged "Unstaged" vc-edited)
    (staged "Staged" check)
    (worktrees "Worktrees" worktree)
    (stashes "Stashes" vc-stash)
    (unpushed "Unpushed" vc-push)
    (unpulled "Unpulled" vc-pull)
    (recent "Recent commits" commit))
  "The status sections in order: (KIND TITLE ICON).")

(defvar vc-status--buffers nil "The live status buffers.")

(defvar-local vc-status--data nil "The status the buffer shows: the backend's plist.")
(defvar-local vc-status--tree-summary nil
  "Cached (DATA FILES . SUMMARY) working-tree summary for `vc-status--data'.")
(defvar-local vc-status--error nil "Why the status could not be read, or nil.")
(defvar-local vc-status--waiting nil "The backend's queries the read under way still waits on.")
(defvar-local vc-status--slow nil "Non-nil once the read under way took `vc-status-slow-after'.")
(defvar-local vc-status--slow-timer nil "The timer telling the read under way is slow.")
(defvar-local vc-status--reading nil "Non-nil while the main status query is in flight.")
(defvar-local vc-status--header-end nil "Where the text above the sections ends.")
(defvar-local vc-status--goal nil "(KEY . INDEX): the hunk to put point on once file KEY's patch comes.")

;;;; Layout

(defun vc-status--root ()
  "This status buffer's repository root; nil when it was restored and not
read yet."
  (and vc-change--change (vc-change-root vc-change--change)))

(defun vc-status--change (kind)
  "The change KIND's files are of, its endpoints resolved."
  (let ((head (plist-get vc-status--data :oid)))
    (pcase-let ((`(,base ,target) (pcase kind
                                    ('staged (list head :index))
                                    ('conflict (list head :worktree))
                                    (_ (list :index :worktree)))))
      (vc-change--make :root (vc-status--root) :backend-name (vc-change-backend-name vc-change--change)
                       :base base :target target))))

(defun vc-status--files (kind)
  "The files of section KIND in this buffer's status."
  (seq-filter (lambda (f) (eq (plist-get f :section) kind)) (plist-get vc-status--data :files)))

(defun vc-status--commits (kind)
  "The commits of section KIND: stashes, unpushed, unpulled or recent.
Recent commits exclude commits already listed in Unpushed."
  (pcase kind
    ('stashes (plist-get vc-status--data :stashes))
    ('unpushed (plist-get vc-status--data :unpushed))
    ('unpulled (plist-get vc-status--data :unpulled))
    ('recent (let ((unpushed (mapcar (lambda (c) (plist-get c :id))
                                     (plist-get vc-status--data :unpushed))))
               (seq-remove (lambda (c) (member (plist-get c :id) unpushed))
                           (plist-get vc-status--data :recent))))))

(defun vc-status--cache-tree-summary (data)
  "Compute and cache the working-tree header summary for DATA."
  (setq vc-status--tree-summary
        (when data
          (cons data (cons (plist-get data :files)
                           (vc-status-render-tree-summary-data data))))))

(defun vc-status--tree-summary ()
  "Return the cached working-tree summary for `vc-status--data'."
  (if (null vc-status--data)
      (setq vc-status--tree-summary nil)
    (unless (and vc-status--tree-summary
                 (eq (car vc-status--tree-summary) vc-status--data)
                 (eq (cadr vc-status--tree-summary) (plist-get vc-status--data :files)))
      (vc-status--cache-tree-summary vc-status--data))
    (cddr vc-status--tree-summary)))

(defun vc-status--hint-forms (stageable)
  "Header suffixes from the menu alone up to Stage when STAGEABLE."
  (let ((keys `((vc-status-visit . "visit") ,@(when stageable '((vc-status-stage . "stage"))))))
    (cl-loop for n from 0 to (length keys)
             collect (romacs-view-keys-after "  " (take n keys) t))))

(defun vc-status--header-line ()
  "Compute the persistent status header line, the menu's key its end."
  (let ((tree (vc-status--tree-summary)))
    (vc-status-render-header-line
     (vc-status--root) vc-status--data (vc-status-worktrees-summary)
     (and vc-status--reading (or (null vc-status--data) vc-status--slow)) tree
     (vc-status--hint-forms (plist-get tree :stageable)))))

(defvar-local vc-status--header-keys nil
  "Key hint generation of the displayed status header.")

(defun vc-status--freshen-header (&rest _)
  "Refresh the displayed actions after a binding changes."
  (when (and vc-status--header-keys (not (eql vc-status--header-keys (romacs-key-hint-generation))))
    (vc-status--show-header-line)))

(defun vc-status--show-header-line ()
  "Make the header line say the buffer's state: a string of its own, for
the pane's header chooses among its forms only then."
  (setq vc-status--header-keys (romacs-key-hint-generation)
        header-line-format (vc-status--header-line))
  (force-mode-line-update))

(defun vc-status--header (width)
  "Render the header block above the sections, within WIDTH columns."
  (vc-status-render-header vc-status--data vc-status--error
                           vc-status--slow vc-status--waiting (and vc-status--data (vc-status-worktrees-owner (vc-status--root)))
                           (float-time) width))

(defun vc-status--insert-commits (spec kind commits now width)
  "Insert a commit or stash section of KIND using SPEC for COMMITS."
  (romacs-sections-insert
   (vc-status-render-heading (nth 1 spec) (nth 2 spec) (length commits))
   :data (list :kind kind)
   :body (lambda ()
           (dolist (commit commits)
             (romacs-sections-insert (vc-status-render-entry kind commit now width) :data (list :commit commit)))
           (insert "\n"))))

(defun vc-status--insert-section (kind now width rows)
  "Insert section KIND at NOW within WIDTH columns, unless empty.
ROWS is how the files are laid out, in all their sections."
  (let ((spec (assq kind vc-status--sections)))
    (cond
     ((eq kind 'worktrees)
      (vc-status-worktrees-insert spec now width))
     ((memq kind '(conflict untracked unstaged staged))
      (when-let* ((files (vc-status--files kind)))
        (romacs-sections-insert
         (vc-status-render-heading (nth 1 spec) (nth 2 spec) (length files)
                                   (vc-status-render-file-totals files))
         :data (list :kind kind)
         :body (lambda ()
                 (vc-change-insert-files (vc-status--change kind) files rows)
                 (insert "\n")))))
     (t
      (when-let* ((commits (vc-status--commits kind)))
        (vc-status--insert-commits spec kind commits now width))))))

(defun vc-status--fit (width)
  "Draw the rows again WIDTH columns wide, each in place: folds, patches and
what stands in them stay, and nothing is read."
  (let ((now (float-time)) files)
    (vc-status--show-header width)
    (dolist (top (romacs-sections-roots))
      (pcase (vc-change-row-kind top)
        ('worktrees (vc-status-worktrees-redraw top width))
        ((or 'conflict 'untracked 'unstaged 'staged) (push (romacs-section-children top) files))
        (kind (dolist (row (romacs-section-children top))
                (romacs-sections-set-heading
                 row (vc-status-render-entry kind (plist-get (romacs-section-data row) :commit) now width))))))
    (vc-change-fit-files (apply #'append files) width)
    (romacs-list-highlight)))

(defun vc-status--render ()
  "Lay the buffer out again from its status."
  (romacs-fit-draw #'vc-status--draw))

(defun vc-status--draw (width)
  "Lay the buffer out from its status, WIDTH columns wide."
  (let ((inhibit-read-only t)
        (now (float-time)))
    (erase-buffer)
    (romacs-sections-reset)
    (insert (vc-status--header width))
    (setq vc-status--header-end (copy-marker (point)))
    (when vc-status--data
      (let ((rows (vc-change-file-rows (plist-get vc-status--data :files) width)))
        (dolist (spec vc-status--sections)
          (vc-status--insert-section (car spec) now width rows))))
    (vc-status--show-header-line)))

;;;; Keeping state over a refresh

(defun vc-status--state ()
  "What a refresh keeps: (FOLDED OPEN AT SLOT HUNK)."
  (let* ((roots (romacs-sections-roots))
         (at (romacs-sections-at))
         (item (and at (or (vc-change-file-section at) at)))
         (hunk (and at (let ((s at)) (while (and s (not (vc-change-hunk-p s))) (setq s (romacs-section-parent s))) s))))
    (list (mapcar #'vc-change-row-kind (seq-filter #'romacs-section-hidden roots))
          (mapcar #'vc-change-row-key
                  (seq-remove #'romacs-section-hidden
                              (mapcan (lambda (r) (copy-sequence (romacs-section-children r))) roots)))
          (and item (vc-change-row-key item))
          (and item (romacs-section-parent item)
               (seq-position (romacs-section-children (romacs-section-parent item)) item))
          (and hunk (seq-position (romacs-section-children item) hunk)))))

(defun vc-status--find (kind)
  "The top section of KIND, or nil."
  (seq-find (lambda (s) (eq (plist-get (romacs-section-data s) :kind) kind)) (romacs-sections-roots)))

(defun vc-status--restore (state)
  "Fold and unfold sections as STATE had them, and put point back."
  (pcase-let ((`(,folded ,open ,at ,slot ,hunk) state))
    (dolist (kind folded) (when-let* ((s (vc-status--find kind))) (romacs-sections-collapse s)))
    (when open
      (let ((want (make-hash-table :test #'equal :size (length open)))
            (reopen nil))
        (dolist (k open) (puthash k t want))
        (dolist (r (romacs-sections-roots))
          (dolist (s (romacs-section-children r))
            (when (gethash (vc-change-row-key s) want) (push s reopen))))
        (when reopen (romacs-sections-expand-all (nreverse reopen)))))
    (let* ((top (and at (vc-status--find (car at))))
           (children (and top (romacs-section-children top)))
           (target (or (and (cdr at) (seq-find (lambda (s) (equal (vc-change-row-key s) at)) children))
                       (and slot children (nth (min slot (1- (length children))) children))
                       top
                       (car (romacs-sections-roots)))))
      (setq vc-status--goal (and hunk target (equal (vc-change-row-key target) at) (cons at hunk)))
      (romacs-desktop-view-goto (if target (romacs-section-start target) (point-min))))
    (romacs-list-highlight)))

(defun vc-status--kept ()
  "The state the next layout keeps: a restored buffer's saved one until
its rows have come, else what shows."
  (or (plist-get (cdr (romacs-desktop-view-recipe)) :state) (vc-status--state)))

(defun vc-status--settle-restored ()
  "Settle a restored buffer whose rows came, a worktree's too if point was on one."
  (unless (or vc-status--reading
              (and (eq (car (nth 2 (plist-get (cdr (romacs-desktop-view-recipe)) :state))) 'worktrees)
                   (vc-status-worktrees-busy-p)))
    (romacs-desktop-view-settle)))

(defun vc-status--patch-came (file)
  "FILE's patch came: put point on the hunk `vc-status--goal' names in it."
  (when (and vc-status--goal (equal (vc-change-row-key file) (car vc-status--goal)))
    (when-let* ((hunks (romacs-section-children file)))
      (goto-char (romacs-section-start (nth (min (cdr vc-status--goal) (1- (length hunks))) hunks)))
      (when-let* ((window (get-buffer-window (current-buffer)))) (set-window-point window (point)))
      (romacs-list-highlight))
    (setq vc-status--goal nil)))

;;;; Refreshing

(defun vc-status--worktrees-changed ()
  "Reflect updated worktree data without discarding expanded file patches."
  (vc-status--show-header-line)
  (when (and vc-status--data (not vc-change--writing))
    (let ((section (vc-status--find 'worktrees))
          (wt (vc-status-worktrees-summary)))
      (cond
       ((not (or section (plist-get wt :shown) (plist-get wt :error))))
       ((vc-status-worktrees-redraw section (romacs-fit-columns)))
       ((not vc-status--reading)
        (let ((state (vc-status--kept)) (goal vc-status--goal))
          (vc-status--render)
          (vc-status--restore state)
          (unless vc-status--goal (setq vc-status--goal goal))))))
    (vc-status--settle-restored)))

(defun vc-status--facts (data)
  "DATA, a status, its files fingerprinted and its :linked-main found."
  (let ((root (vc-status--root)))
    (plist-put data :linked-main (vc-status-worktrees-linked-main (plist-get data :main-root) root))
    (plist-put data :files
               (mapcar (lambda (entry)
                         (if (eq (plist-get entry :section) 'staged) entry (vc-change-fingerprint entry root)))
                       (plist-get data :files)))))

(defun vc-status--arrived (state data error)
  "Show DATA, the backend's status, or ERROR, keeping STATE."
  (setq vc-status--reading nil)
  (vc-change-end-write)
  (vc-status--settled)
  (when data
    (setq vc-status--data (vc-status--facts data))
    (vc-status--cache-tree-summary vc-status--data))
  (setq vc-status--error error)
  (vc-status--render)
  (vc-status--restore state)
  (when data (vc-status--settle-restored)))

(defun vc-status-refresh ()
  "Read the status again; the buffer keeps showing the last one until the
new one comes, folds and point kept."
  (interactive nil vc-status-mode)
  (when (called-interactively-p 'any) (vc-change-release-write))
  (unless (romacs-desktop-view-refill) (vc-status--read (vc-status--kept))))

(defun vc-status--read (state)
  "Read the status for `vc-status-refresh', STATE kept.
Update the header even if the new read stops the last but cannot start."
  (unwind-protect (vc-status--start-read state)
    (vc-status--show-header-line)))

(defun vc-status--start-read (state)
  "Stop the read under way and start one, STATE kept."
  (let ((slow vc-status--slow))
    (setq vc-status--reading nil)
    (vc-change-stop)
    (vc-status--settled)
    (when slow (vc-status--show-header))
    (setq vc-ops-stale nil)
    (vc-change-forget-refined)
    (let ((buffer (current-buffer)) (generation vc-change--generation))
      (cl-flet ((current (fn) (when (buffer-live-p buffer)
                                (with-current-buffer buffer
                                  (when (= generation vc-change--generation) (funcall fn))))))
        (vc-change-call vc-change--change 'status
                        (list (lambda (names)
                                (current (lambda ()
                                           (setq vc-status--waiting names)
                                           (when vc-status--slow (vc-status--show-header))))))
                        (lambda (data error) (vc-status--arrived state data error)))
        (when (vc-change-busy-p)
          (setq vc-status--reading t
                vc-status--slow-timer
                (run-at-time vc-status-slow-after nil
                             (lambda () (current (lambda () (when (vc-change-busy-p)
                                                              (setq vc-status--slow t)
                                                              (vc-status--show-header))))))))
        (vc-status-worktrees-refresh #'vc-status--worktrees-changed)))))

(defun vc-status--settled ()
  "No read is under way to call slow."
  (when vc-status--slow-timer (cancel-timer vc-status--slow-timer))
  (setq vc-status--slow-timer nil vc-status--slow nil vc-status--waiting nil))

(defun vc-status--show-header (&optional width)
  "Make the text above the sections say the buffer's state again, in place,
within WIDTH columns, by default those the buffer has."
  (if (not (markerp vc-status--header-end)) (vc-status--render)
    (romacs-sections-replace-text 1 (1- vc-status--header-end)
                                  (substring (vc-status--header (or width (romacs-fit-columns))) 0 -1))
    (vc-status--show-header-line)))

(defun vc-status-stop ()
  "Stop reading the status; the buffer keeps showing the last one read.
A write under way is never stopped; the read after one is, ending it."
  (interactive nil vc-status-mode)
  (cond ((eq vc-change--writing t) (user-error "Busy with the last change; it is not stopped"))
        ((not (or (vc-change-busy-p) (vc-status-worktrees-busy-p))) (user-error "Not reading the status")))
  (setq vc-status--reading nil)
  (vc-change-stop)
  (vc-status-worktrees-stop)
  (vc-change-end-write)
  (vc-status--settled)
  (if vc-status--data (romacs-desktop-view-settle)
    (setq vc-status--error "Stopped reading the status"))
  (vc-status--show-header)
  (message "Stopped reading the status"))

(defun vc-status--saved ()
  "A file was saved: refresh the status buffers of its repository, once shown."
  (when-let* ((file (and buffer-file-name (expand-file-name buffer-file-name))))
    (dolist (buffer vc-status--buffers)
      (when (and (buffer-live-p buffer)
                 ;; One restored and not shown yet is read once it is.
                 (buffer-local-value 'vc-change--change buffer)
                 (string-prefix-p (buffer-local-value 'default-directory buffer) file))
        (vc-ops-view-changed buffer)))))

(defun vc-status--repository-changed (key)
  "An operation ended in repository KEY: refresh its status buffers, once shown."
  (dolist (buffer vc-status--buffers)
    (when (and (buffer-live-p buffer)
               (buffer-local-value 'vc-change--change buffer)
               (equal (vc-ops-repository (buffer-local-value 'default-directory buffer)) key))
      (vc-ops-view-changed buffer))))

(add-hook 'vc-ops-changed-functions #'vc-status--repository-changed)

(defun vc-status--marks-changed (file)
  "The reviewed marks FILE changed: show the progress in its repository's
status buffers."
  (dolist (buffer vc-status--buffers)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (and (vc-status-worktrees-summary) (equal (vc-change--marks-file) file))
          (vc-status-worktrees--recompute)
          (vc-status--worktrees-changed))))))

(add-hook 'vc-change-marks-changed-functions #'vc-status--marks-changed)

(defun vc-status--forget ()
  "Drop this buffer from the live status buffers."
  (vc-status--settled)
  (vc-status-worktrees-stop)
  (setq vc-status--buffers (delq (current-buffer) vc-status--buffers))
  (unless vc-status--buffers (remove-hook 'after-save-hook #'vc-status--saved)))

;;;; What point is on

(defun vc-status--at ()
  "What point is on: (KIND FILE-SECTION HUNK)."
  (let* ((section (or (vc-change-section-at-point) (user-error "Nothing here")))
         (file (vc-change-file-section section)))
    (list (vc-change-row-kind section) file (and (vc-change-hunk-p section) section))))

(defun vc-status--entry (file)
  "The entry of FILE, a file section."
  (romacs-section-data file))

(defun vc-status--paths (entry)
  "ENTRY's paths: its file, and the one it was renamed from."
  (delq nil (list (plist-get entry :old) (plist-get entry :file))))

(defun vc-status--backend (fn verb &rest args)
  "Call backend FN on this repository with ARGS and refresh."
  (let ((view (current-buffer)) (change vc-change--change))
    (vc-change-write
     verb (lambda ()
            (apply #'vc-call-backend (vc-change-backend-name change) fn (vc-change-root change)
                   (append args (list (vc-change-write-callback
                                       view (lambda (error) (vc-change-applied view change verb error))))))))))

(defun vc-status--commit-at-point ()
  "The commit point is on, or nil; a stash is none."
  (when-let* ((section (romacs-sections-at))
              (commit (plist-get (romacs-section-data section) :commit)))
    (unless (plist-get commit :name) (plist-get commit :id))))

(defun vc-status--stash-at-point ()
  "The stash point is on, a plist of its :name :id and :subject, or nil."
  (when-let* ((section (romacs-sections-at))
              (commit (plist-get (romacs-section-data section) :commit))
              (name (plist-get commit :name)))
    (list :name name :id (plist-get commit :id) :subject (plist-get commit :subject))))

(defun vc-status--shows-p (id)
  "Whether a row of this status shows commit ID."
  (cl-labels ((in (sections)
                (seq-some (lambda (section)
                            (or (equal id (plist-get (plist-get (romacs-section-data section) :commit) :id))
                                (in (romacs-section-children section))))
                          sections)))
    (in (romacs-sections-roots))))

;;;; Staging and discarding

(defun vc-status--section-paths (kind)
  "The paths of section KIND's files, both sides of a rename."
  (mapcan #'vc-status--paths (vc-status--files kind)))

(defun vc-status--stage-paths (paths)
  "Stage PATHS, refusing when there are none."
  (if paths (vc-status--backend 'stage "staged" paths) (user-error "Nothing to stage")))

(defun vc-status-stage ()
  "Stage what point is on: the region's lines in a hunk, a hunk, a file,
or the files of the section on its heading, only those."
  (interactive nil vc-status-mode)
  (pcase-let ((`(,kind ,file ,hunk) (vc-status--at)))
    (cond ((eq kind 'staged) (user-error "Already staged"))
          ((not (memq kind '(untracked unstaged conflict))) (user-error "Nothing to stage here"))
          ((and hunk (eq kind 'unstaged))
           (vc-change-apply-hunk (vc-status--entry file) (vc-change-read-hunk hunk) "staged" :cached t))
          ((and hunk (use-region-p)) (user-error "Only the whole of this file can be staged"))
          (t (vc-status--stage-paths (if file (vc-status--paths (vc-status--entry file)) (vc-status--section-paths kind)))))))

(defun vc-status-unstage ()
  "Unstage what point is on: the region's lines in a staged hunk, a hunk, a
file, or the staged files on the section's heading, only those."
  (interactive nil vc-status-mode)
  (pcase-let ((`(,kind ,file ,hunk) (vc-status--at)))
    (cond ((not (eq kind 'staged)) (user-error "Nothing staged here"))
          (hunk (vc-change-apply-hunk (vc-status--entry file) (vc-change-read-hunk hunk) "unstaged" :cached t :reverse t))
          (file (vc-status--backend 'unstage "unstaged" (vc-status--paths (vc-status--entry file))))
          (t (vc-status-unstage-all)))))

(defun vc-status-stage-all (&optional untracked)
  "Stage the files the Unstaged section lists; with UNTRACKED (the prefix
argument), the Untracked section's too.  Conflicts are left alone."
  (interactive "P" vc-status-mode)
  (vc-status--stage-paths (append (vc-status--section-paths 'unstaged)
                                  (and untracked (vc-status--section-paths 'untracked)))))

(defun vc-status-unstage-all ()
  "Unstage the files the Staged section lists, only those."
  (interactive nil vc-status-mode)
  (let ((paths (vc-status--section-paths 'staged)))
    (if paths (vc-status--backend 'unstage "unstaged" paths) (user-error "Nothing staged"))))

(defun vc-status--remove-empty-directories (directory)
  "Remove DIRECTORY and the directories in it that are empty, deepest first."
  (dolist (dir (sort (seq-filter #'file-directory-p (directory-files-recursively directory "" t))
                     (lambda (a b) (> (length a) (length b)))))
    (ignore-errors (delete-directory dir)))
  (ignore-errors (delete-directory directory)))

(defun vc-status--delete-files (entries root)
  "Delete ENTRIES' files under ROOT, all checked first and each again right
before its own delete.  One refused or failing then says what is gone."
  (let ((check (lambda (entry &optional again) (vc-change-check-disk entry nil again) (vc-change-unlinked-path (plist-get entry :file) root)))
        (gone 0))
    (mapc check entries)
    (condition-case err
        (dolist (entry entries)
          (let ((path (funcall check entry t)))
            (when (or (file-symlink-p path) (file-regular-p path)) (delete-file path delete-by-moving-to-trash)))
          (cl-incf gone))
      (t (error "%s (deleted %d of %d, kept the rest)" (error-message-string err) gone (length entries))))))

(defun vc-status--delete (status change root entries &optional directory)
  "Delete ENTRIES under ROOT, its true name before asking, then refresh STATUS."
  (with-current-buffer status
    (vc-change-write "discarded"
      (lambda ()
        (vc-status--delete-files entries root)
        (when directory (vc-status--remove-empty-directories (vc-change-unlinked-path directory root)))
        (vc-change-applied status change "discarded" nil)))))

(defun vc-status--confirm-delete (status change root directory files error)
  "Ask to delete FILES in ROOT's DIRECTORY, then do; ERROR says why listing failed."
  (cond (error (message "Not discarded: %s" error))
        ((not (vc-change--current-p status change)))
        ((null files) (message "No untracked file in %s" directory))
        (t (let ((entries (mapcar (lambda (file) (vc-change-fingerprint (list :file file :change change) root)) files)))
             (when (y-or-n-p (romacs-icons-question 'delete (format "Delete the %d untracked %s in %s? " (length files) (if (cdr files) "files" "file") directory)))
               (vc-status--delete status change root entries directory))))))

(defun vc-status--discard-untracked (entry)
  "Delete ENTRY's untracked file or directory after asking."
  (let ((file (plist-get entry :file))
        (status (current-buffer))
        (root (file-truename (vc-status--root)))
        (change vc-change--change))
    (cond ((not (string-suffix-p "/" file))
           (when (y-or-n-p (romacs-icons-question 'delete (format "Delete %s? " file))) (vc-status--delete status change root (list entry))))
          (t (message "Listing the untracked files in %s..." file)
             (vc-call-backend (vc-change-backend-name change) 'untracked-files (vc-status--root) file
                              (lambda (files error)
                                (run-at-time 0 nil #'vc-status--confirm-delete status change root file files error)))))))

(defun vc-status-discard ()
  "Discard what point is on: lines in a hunk, a hunk, a file, an untracked
path, or a worktree and its branch."
  (interactive nil vc-status-mode)
  (if (vc-status-worktrees-at-point)
      (vc-status-worktrees-drop)
    (pcase-let* ((`(,kind ,file ,hunk) (vc-status--at))
                 (entry (and file (vc-status--entry file))))
      (cond ((not entry) (user-error "Not on a file"))
            ((eq kind 'conflict) (user-error "Resolve the conflict, then stage it"))
            ((eq kind 'untracked) (vc-status--discard-untracked entry))
            (t (vc-change-take-out entry (and hunk (vc-change-read-hunk hunk))
                                   (format (if hunk "Discard this hunk of %s? " "Discard the changes of %s? ")
                                           (plist-get entry :file))
                                   "discarded" :index (eq kind 'staged)))))))
(put 'vc-status-discard 'romacs-danger t)

;;;; Visiting, diffs, logs and copy

(defun vc-status-visit ()
  "Visit what point is on: a worktree's review change, a commit's change,
a file's line, the full review dashboard, or toggle a section."
  (interactive nil vc-status-mode)
  (let* ((section (or (romacs-sections-at) (user-error "Nothing here")))
         (data (romacs-section-data section)))
    (cond ((plist-get data :worktree) (vc-status-worktrees-review))
          ((plist-get data :worktrees-more) (vc-status-worktrees-all))
          ((plist-get data :commit) (vc-status--show-commit (plist-get data :commit)))
          ((vc-change-file-section section) (vc-change-visit))
          (t (romacs-sections-toggle)))))

(defun vc-status-diff-unstaged ()
  "Show all unstaged changes (index to working tree) in a change view."
  (interactive nil vc-status-mode)
  (vc-status--show-change (vc-status--root) :index :worktree "unstaged"))

(defun vc-status-diff-staged ()
  "Show all staged changes (HEAD to index) in a change view."
  (interactive nil vc-status-mode)
  (vc-status--show-change (vc-status--root) (plist-get vc-status--data :oid) :index "staged"))

(defun vc-status-diff-worktree ()
  "Show all uncommitted changes (HEAD to working tree) in a change view."
  (interactive nil vc-status-mode)
  (vc-status--show-change (vc-status--root) (plist-get vc-status--data :oid) :worktree "uncommitted"))

(defun vc-status-diff-at-point ()
  "Show the most relevant diff for what point is on."
  (interactive nil vc-status-mode)
  (let* ((section (romacs-sections-at))
         (data (and section (romacs-section-data section))))
    (cond ((plist-get data :worktree) (vc-status-worktrees-uncommitted))
          ((plist-get data :commit) (vc-status--show-commit (plist-get data :commit)))
          ((and section (eq (vc-change-row-kind section) 'staged)) (vc-status-diff-staged))
          (t (vc-status-diff-unstaged)))))

(defun vc-status-open-other ()
  "Open the worktree at point in `vc-status', or visit the file in another window."
  (interactive nil vc-status-mode)
  (if (vc-status-worktrees-at-point)
      (vc-status-worktrees-status)
    (let ((file (or (vc-change-file-section) (user-error "Not on a file or worktree"))))
      ;; Git runs for this view already: show the state, and start on a conflict.
      (vc-visit-checked (vc-change-path (plist-get (romacs-section-data file) :file) (vc-status--root))
                        #'find-file-other-window))))

(defun vc-status-copy ()
  "Copy the identifier at point: worktree branch, commit id, file or branch."
  (interactive nil vc-status-mode)
  (let* ((section (romacs-sections-at))
         (data (and section (romacs-section-data section)))
         (text (cond ((plist-get data :worktree) (plist-get (plist-get data :worktree) :target))
                     ((plist-get data :commit) (or (plist-get (plist-get data :commit) :name)
                                                   (plist-get (plist-get data :commit) :id)))
                     ((vc-change-file-section section)
                      (plist-get (romacs-section-data (vc-change-file-section section)) :file))
                     (t (or (plist-get vc-status--data :branch) (plist-get vc-status--data :oid))))))
    (unless text (user-error "Nothing to copy here"))
    (kill-new text)
    (message "Copied %s" text)))

(defun vc-status-log-head ()
  "Show the commit log graph for this repository's HEAD."
  (interactive nil vc-status-mode)
  (vc-log-graph-show (vc-status--root) nil "head"))

(defun vc-status-log-all ()
  "Show the commit log graph for every ref in this repository."
  (interactive nil vc-status-mode)
  (vc-log-graph-show (vc-status--root) '(:all t) "all refs"))

(romacs-mode-menu-define-default vc-status-log-map
  "Log"
  :group "Log"
  "l" ("Head log" vc-status-log-head)
  "a" ("All refs" vc-status-log-all)
  "r" ("Revision range" vc-log-graph-range)
  "f" ("Reflog" vc-reflog)
  "s" ("Search messages" vc-log-graph-search)
  :group ("Worktree" :if #'vc-status-worktrees-at-point)
  "w" ("Worktree branch log" vc-status-worktrees-log))

(romacs-mode-menu-define-default vc-status-diff-map
  "Diff"
  :group "Working tree"
  "d" ("Unstaged" vc-status-diff-unstaged)
  "s" ("Staged" vc-status-diff-staged)
  "w" ("HEAD to working tree" vc-status-diff-worktree)
  :group ("Worktree" :if #'vc-status-worktrees-at-point)
  "r" ("Review worktree branch" vc-status-worktrees-review)
  "=" ("Worktree uncommitted" vc-status-worktrees-uncommitted))

;;;; The mode

(romacs-mode-menu-define-default vc-status-mode-map
  "Status" :description "VC status" :exit-key "C-g"
  :parent vc-change-files-mode-map
  :group "Stage"
  "s" ("Stage" vc-status-stage)
  "u" ("Unstage" vc-status-unstage)
  "k" ("Discard / drop" vc-status-discard)
  "S" ("Stage all" vc-status-stage-all)
  "U" ("Unstage all" vc-status-unstage-all)
  :group "Commit"
  "c" ("Commit" :keymap vc-status-commit-map)
  "z" ("Stash" :keymap vc-ops-stash-map)
  :group "Inspect"
  "l" ("Log" :keymap vc-status-log-map)
  "d" ("Diff" :keymap vc-status-diff-map)
  "W" ("Worktrees" :keymap vc-status-worktree-map)
  "=" ("Diff at point" vc-status-diff-at-point)
  "o" ("Open status / other window" vc-status-open-other)
  "w" ("Copy" vc-status-copy)
  :group "History"
  "b" ("Branch" :keymap vc-ops-branch-map)
  "m" ("Merge" :keymap vc-ops-merge-map)
  "r" ("Rebase" :keymap vc-ops-rebase-map)
  "A" ("Cherry-pick" :keymap vc-ops-cherry-pick-map)
  "V" ("Revert" :keymap vc-ops-revert-map)
  "X" ("Reset" :keymap vc-ops-reset-map)
  "t" ("Tag" :keymap vc-ops-tag-map)
  "B" ("Bisect" :keymap vc-ops-bisect-map)
  :group "Remotes"
  "f" ("Fetch" :keymap vc-ops-fetch-map)
  "F" ("Pull" :keymap vc-ops-pull-map)
  "P" ("Push" :keymap vc-ops-push-map)
  :group "View"
  "RET" ("Visit / review" vc-status-visit)
  "g" ("Refresh" vc-status-refresh)
  "C-c C-k" ("Stop reading" vc-status-stop)
  "q" ("Close view" quit-window))

(define-derived-mode vc-status-mode vc-change-files-mode "Status"
  "A repository's status: branch, files, worktrees, stashes and recent commits.
\\{vc-status-mode-map}"
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              truncate-lines t
              revert-buffer-function (lambda (&rest _) (vc-status-refresh)))
  (romacs-set-page-default 160)         ; The log's, which it leads to.
  (setq header-line-format nil vc-ops-revision-function #'vc-status--commit-at-point
        vc-ops-stash-function #'vc-status--stash-at-point
        vc-ops-shows-function #'vc-status--shows-p)
  (romacs-fit-watch #'vc-status--fit)
  (vc-icon-watch (lambda () (vc-change-redraw-icons (lambda () (romacs-fit-draw #'vc-status--fit)))))
  (add-hook 'pre-redisplay-functions #'vc-status--freshen-header nil t)
  (push (current-buffer) vc-status--buffers)
  (add-hook 'after-save-hook #'vc-status--saved)
  (vc-ops-refresh-when-shown #'vc-change-read-changed)
  (add-hook 'vc-change-patch-functions #'vc-status--patch-came nil t)
  (add-hook 'kill-buffer-hook #'vc-status--forget nil t)
  (add-hook 'change-major-mode-hook #'vc-status--forget nil t))

;;;; Entry points

(defun vc-status--set-up (root backend)
  "Make this buffer ROOT's status, through BACKEND, not read yet."
  (setq vc-change--change (vc-change--make :root root :backend-name backend) default-directory root)
  (hack-dir-local-variables-non-file-buffer)
  (vc-status--render))

;; Across a restart: the repository, then its folds and what point is on.
(romacs-desktop-view-define 'vc-status-mode
  :save (lambda ()
          (when-let* ((change vc-change--change))
            `((,(vc-change-root change) ,(vc-change-backend-name change)) :state ,(vc-status--kept))))
  :fill (pcase-lambda (`(,root ,backend) _how)
          (vc-change-check-root root backend)
          (vc-status--set-up root backend)
          (vc-status--read (vc-status--kept)))
  :refresh #'vc-status-refresh)

(defun vc-status--repository (directory)
  "DIRECTORY's repository as (ROOT . BACKEND), or a user error."
  (let* ((backend (or (vc-responsible-backend directory t) (user-error "%s is under no version control" directory)))
         (root (vc-call-backend backend 'root directory)))
    (cons (file-name-as-directory (expand-file-name root)) backend)))

(defun vc-status--buffer (root)
  "Reuse ROOT's status, even while a restored view awaits its first read."
  (or (seq-find (lambda (buffer)
                  (and (buffer-live-p buffer)
                       (with-current-buffer buffer (equal root (or (vc-status--root) (caar (romacs-desktop-view-recipe)))))))
                vc-status--buffers)
      (let ((name (concat "Status · " (file-name-nondirectory (directory-file-name root)))))
        (generate-new-buffer (if (get-buffer name) (format "%s <%s>" name (abbreviate-file-name root)) name)))))

;;;###autoload
(defun vc-status (&optional directory)
  "Show the status of DIRECTORY's repository, by default `default-directory''s.
One buffer per repository root; showing it again reads the status again."
  (interactive)
  (pcase-let* ((`(,root . ,backend) (vc-status--repository (or directory default-directory)))
               (buffer (vc-status--buffer root)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'vc-status-mode)
        (vc-status-mode)
        (vc-status--set-up root backend))
      (vc-status-refresh))
    (pop-to-buffer-same-window buffer)
    buffer))

;;;###autoload
(defun vc-status-or-dir (&optional directory)
  "Show the status of DIRECTORY's repository (default `default-directory')
where its backend reads one (`vc-status'; with a prefix argument and no
DIRECTORY, of a directory read), else run `vc-dir' as a command."
  (interactive)
  (let* ((dir (or directory
                  (if current-prefix-arg
                      (read-directory-name "Status of directory: ")
                    default-directory)))
         (backend (vc-responsible-backend dir t)))
    (if (and backend (vc-find-backend-function backend 'status))
        (vc-status dir)
      (if directory (vc-dir directory) (call-interactively #'vc-dir)))))

(provide 'vc-status)
;;; vc-status.el ends here
