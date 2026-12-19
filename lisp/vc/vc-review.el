;;; vc-review.el --- The work in flight in a repository, for review  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `vc-review' lists a repository's work in flight (romacs-list.el): its
;; worktrees but the main one, then its branches with commits the trunk
;; lacks and no worktree, each group newest first.  A row says where the
;; work is, its branch, how far it is ahead of and behind the trunk, how
;; old its last commit is and what it says; a worktree's row marks
;; uncommitted changes, and who works there (`vc-review-owner-functions').
;;
;; The backend answers these queries.  `review-main-root ROOT', the
;; repository's main worktree, is read from files at once: the list is one
;; per repository, its directory-local variables the main worktree's.  The
;; rest run asynchronously, call back with plain data and return their
;; processes, killed with the list: `review-trunk ROOT CALLBACK', the
;; trunk's name; `review-work ROOT TRUNK CALLBACK', the worktrees and
;; branches; `review-dirty ROOT WORKTREE CALLBACK', whether a worktree has
;; uncommitted changes, tracked or new files; `review-counts ROOT TRUNK REV
;; CALLBACK', a detached head's commits ahead of and behind the trunk.
;; The last two run only for the worktree rows a window shows, as the list
;; opens, scrolls or refreshes, a few at a time, each checked still shown
;; as it starts, and their answers are kept until the next refresh: never
;; a poll of every row.
;; A refresh counts a generation; an answer from an older one is dropped.
;;
;; A row's actions open the change view (vc-change.el) of its branch
;; against the trunk, or of a worktree's uncommitted changes, its log, or
;; its directory.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'vc)
(require 'romacs-list)
(require 'romacs-key-hint)

(require 'vc-change)
(require 'vc-log-graph)
(require 'vc-ops)
(require 'vc-review-view)

(declare-function vc-status "vc-status" (&optional directory))
(defgroup vc-review nil
  "The work in flight in a repository, for review."
  :group 'vc)

;;;###autoload
(put 'vc-review-trunk 'safe-local-variable #'stringp)
(defcustom vc-review-trunk nil
  "The branch work is reviewed against, or nil to find it: the one the
origin's HEAD names, else main, else master.  A directory may set it in
its .dir-locals.el."
  :type '(choice (const :tag "Find it" nil) string))

(defcustom vc-review-probe-limit 8
  "How many worktrees are asked at once whether they have uncommitted changes."
  :type 'natnum)

(defvar vc-review-owner-functions nil
  "Functions naming who works in a worktree, for its row's owner column.
Each is called with the worktree's directory and returns a short string or
nil; the first string wins.  Called once per worktree per refresh.")

(defface vc-review-group '((t :inherit bold))
  "A group's title: Worktrees, Branches.")
(defface vc-review-path '((t :inherit font-lock-function-name-face))
  "A worktree's directory.")
(defface vc-review-branch '((t :inherit font-lock-constant-face))
  "A branch's name.")
(defface vc-review-detached '((t :inherit font-lock-comment-face))
  "A detached worktree's commit.")
(defface vc-review-ahead '((t :inherit success))
  "The commits a branch has that the trunk lacks.")
(defface vc-review-behind '((t :inherit warning))
  "The commits the trunk has that a branch lacks.")
(defface vc-review-age '((t :inherit shadow))
  "How old a branch's last commit is.")
(defface vc-review-dirty '((t :inherit vc-edited-state))
  "The mark of a worktree with uncommitted changes.")
(defface vc-review-untracked '((t :inherit vc-locally-added-state))
  "The mark of a worktree whose only changes are new files.")
(defface vc-review-chip '((t :inherit (vc-review-branch romacs-layer-glass) :weight bold))
  "A ref set off as a chip, the trunk in the header: bold in the branch
colour on the glass background.")
(defface vc-review-owner '((t :inherit font-lock-keyword-face))
  "Who works in a worktree.")
(defface vc-review-merged '((t :inherit shadow))
  "A row whose branch the trunk holds whole.")
(defface vc-review-hint '((t :inherit shadow))
  "The hint line and quiet notes.")

;;; The buffer's state

(defvar-local vc-review--root nil "The repository directory the list is of.")
(defvar-local vc-review--backend nil "The backend answering the list's queries.")
(defvar-local vc-review--trunk nil "The trunk the list compares with, once known.")
(defvar-local vc-review--found-trunk nil "The trunk the backend found, kept for when none is set.")
(defvar-local vc-review--count-widths nil "The counts cells' widths of the rows drawn.")
(defvar-local vc-review--progress-width 0 "The widest progress cell of the rows drawn, 0 for none.")
(defvar-local vc-review--tally nil "What the rows drawn hold: (WORKTREES BRANCHES DIRTY), DIRTY nil until known.")
(defvar-local vc-review--work nil "What `review-work' gave last, or nil before its first answer.")
(defvar-local vc-review--loading nil "Whether a refresh waits on its answer: the rows drawn are the last ones.")
(defvar-local vc-review--action 0 "The latest action waiting on the backend: an older one's answer is dropped.")
(defvar-local vc-review--jobs nil "The backend's processes working for the list, killed with it.")
(defvar-local vc-review--generation 0 "Which refresh is current: older answers are dropped.")
(defvar-local vc-review--show-settled nil "Whether the settled rows show, not only their group's count.")
(defvar-local vc-review--probes nil
  "What each worktree shown this refresh was asked, as a plist: :dirty,
`modified', `untracked', `clean', `unknown' or `pending' while asked; a
detached one's :counts, `pending' or `done', with :ahead and :behind.  A
probe whose key is missing is not asked yet.")
(defvar-local vc-review--queue nil "Probes waiting to run: (dirty PATH) or (counts PATH REV).")
(defvar-local vc-review--running 0 "Worktree state queries running.")
(defvar-local vc-review--owners-p nil "Whether some worktree has an owner.")
(defvar-local vc-review--origin nil
  "In a change view opened from a review list: (:list :id :branch
:trunk), the list, the id of the row it shows the change of, the row's
branch and the trunk then.")

(defvar-local vc-review--timers nil "The pending redraw and probe timers, as (REDRAW . PROBE).")

(defun vc-review--landing (buffer generation function)
  "A callback applying FUNCTION in BUFFER while GENERATION is its current."
  (lambda (&rest args)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (eql generation vc-review--generation)
          (apply function args))))))

;;; Drawing

(defun vc-review--worktree-line (row width owners counts)
  "Render worktree ROW at WIDTH with OWNERS and COUNTS widths."
  (romacs-list-cells (vc-review--worktree-columns width owners counts vc-review--progress-width)
                     row width (vc-review--head row 'worktree)))

(defun vc-review--branch-line (row width counts)
  "Render branch ROW at WIDTH with COUNTS widths."
  (romacs-list-cells (vc-review--branch-columns width counts vc-review--progress-width)
                     row width (vc-review--head row 'vc-branch)))

(defun vc-review--line (row width)
  "ROW as a line WIDTH wide."
  (let ((counts (or vc-review--count-widths (vc-review-count-widths (list row)))))
    (pcase (plist-get row :kind)
      ('group (vc-review--group-line row width))
      ('worktree (vc-review--worktree-line row width vc-review--owners-p counts))
      ('branch (vc-review--branch-line row width counts)))))

(defun vc-review--marks ()
  "The repository's reviewed marks (vc-change-marks.el), or nil when its
backend keeps none."
  (when-let* ((file (vc-change-marks-file vc-review--backend vc-review--root)))
    (vc-change-marks-read file)))

(defun vc-review--draw ()
  "Draw the list from what is known now."
  (let* ((now (float-time))
         (marks (vc-review--marks))
         (selected (vc-review-rows vc-review--work vc-review--trunk vc-review--show-settled vc-review--probes))
         (rows (vc-review--display-rows selected marks now)))
    (setq vc-review--count-widths (vc-review-count-widths rows)
          vc-review--progress-width (vc-review--widest-progress rows)
          vc-review--tally (vc-review-tally rows))
    (romacs-list-render (current-buffer) rows)))

(defun vc-review--redraw (&optional fresh)
  "Draw the list again; FRESH, ask its data anew first."
  (if fresh (vc-review-refresh) (vc-review--draw)))

(defun vc-review--redraw-soon ()
  "Draw the list once this batch of answers is in."
  (unless (car vc-review--timers)
    (let ((buffer (current-buffer)))
      (setcar vc-review--timers
              (run-at-time 0.05 nil (lambda ()
                                      (when (buffer-live-p buffer)
                                        (with-current-buffer buffer
                                          (setcar vc-review--timers nil)
                                          (vc-review--draw)))))))))

(defun vc-review--empty ()
  "What the list says with no row: it is reading, what failed, or that
nothing is in flight."
  (cond ((plist-get vc-review--work :error)
         (propertize (concat "  " (plist-get vc-review--work :error)) 'face 'error))
        ((or vc-review--loading (null vc-review--work))
         (propertize "  Reading the work in flight..." 'face 'vc-review-hint))
        (t (propertize (format "  Nothing in flight: every branch is in %s." vc-review--trunk) 'face 'vc-review-hint))))

(defun vc-review--hints (width)
  "The hint line, WIDTH wide, of the list's commands."
  (concat "\n" (romacs-key-hints '((vc-review-show . "changes") (vc-review-show-uncommitted . "uncommitted")
                                   (vc-review-log . "log") (vc-review-dired . "files")
                                   (vc-review-copy-branch . "copy branch") (vc-review-work-map-popup . "land or drop")
                                   (vc-review-toggle-settled . "settled") (vc-review-describe . "where") (vc-review-refresh . "refresh"))
                                 'vc-review-hint width)))

(defun vc-review--header ()
  "The header line: the repository, its trunk as a chip, and what the
rows hold: worktrees, branches, and those with changes once known."
  (pcase-let ((`(,worktrees ,branches ,dirty) vc-review--tally))
    (concat " " (vc-review--icon-space 'worktree 'vc-review-path)
            (propertize (abbreviate-file-name (or vc-review--root "")) 'face 'vc-review-path)
            (propertize "  against " 'face 'vc-review-hint)
            (vc-review--icon-space 'vc-branch 'vc-review-chip)
            (propertize (format " %s " (or vc-review--trunk "...")) 'face 'vc-review-chip)
            (when worktrees
              (propertize (concat (format "  %d worktrees · %d branches" worktrees branches)
                                  (and dirty (format " · %d dirty" dirty)))
                          'face 'vc-review-hint)))))

(defun vc-review--live-p (_rows)
  "Whether the banner moves: while the work is read or worktrees asked."
  (or vc-review--loading (> vc-review--running 0) (and vc-review--queue t)))

;;; Asking

(defun vc-review--live-handle-p (handle)
  "Whether HANDLE, a process or a list of them, has one running."
  (seq-some (lambda (p) (and (processp p) (process-live-p p))) (ensure-list handle)))

(defun vc-review--track (handle)
  "Keep HANDLE, what a backend call returned, to kill its processes with
the list; return it.  A list is kept itself: the backend may add the
processes a call starts later to it."
  (setq vc-review--jobs (cons handle (seq-filter #'vc-review--live-handle-p vc-review--jobs)))
  handle)

(defun vc-review--stop ()
  "Stop the list's work: drop every answer to come, kill its processes and
timers."
  (cl-incf vc-review--generation)
  (cl-incf vc-review--action)
  (setq vc-review--queue nil)
  (dolist (handle vc-review--jobs)
    (dolist (p (ensure-list handle))
      (when (and (processp p) (process-live-p p)) (delete-process p))))
  (setq vc-review--jobs nil)
  (when (consp vc-review--timers)
    (dolist (timer (list (car vc-review--timers) (cdr vc-review--timers)))
      (when (timerp timer) (cancel-timer timer)))
    (setq vc-review--timers (cons nil nil))))

(defun vc-review--owned (work)
  "WORK with each worktree's owner, from `vc-review-owner-functions'."
  (let ((worktrees (mapcar (lambda (w)
                             (if-let* (((not (plist-get w :main)))
                                       (owner (run-hook-with-args-until-success 'vc-review-owner-functions
                                                                                (plist-get w :path))))
                                 (append (list :owner owner) w)
                               w))
                           (plist-get work :worktrees))))
    (setq vc-review--owners-p (and (seq-some (lambda (w) (plist-get w :owner)) worktrees) t))
    (append (list :worktrees worktrees) work)))

(defun vc-review--landed (work)
  "Show WORK, the backend's answer, in place of the rows drawn, and ask
the shown worktrees' state anew."
  (setq vc-review--work (if (plist-get work :error) work (vc-review--owned work))
        vc-review--loading nil
        vc-review--probes (make-hash-table :test #'equal)
        vc-review--queue nil)
  (vc-review--draw)
  (vc-review--onto-row)
  (vc-review--probe-soon (current-buffer)))

(defun vc-review--onto-row ()
  "Put point on the first row in the buffer and its windows where it is
on none: the banner or the reading line held it before the rows came."
  (unless (romacs-list-row)
    (goto-char (point-min))
    (romacs-list-next 1))
  (dolist (window (romacs-list-windows (current-buffer)))
    (unless (save-excursion (goto-char (window-point window)) (romacs-list-row))
      (set-window-point window (point)))))

(defun vc-review--with-trunk (generation then)
  "Call THEN with the trunk, found by the backend unless `vc-review-trunk'
names it; GENERATION drops an answer a newer refresh made stale."
  (cond (vc-review-trunk (funcall then (setq vc-review--trunk vc-review-trunk)))
        (vc-review--found-trunk (funcall then (setq vc-review--trunk vc-review--found-trunk)))
        (t (vc-review--track
            (vc-call-backend vc-review--backend 'review-trunk vc-review--root
                            (vc-review--landing
                             (current-buffer) generation
                             (lambda (trunk)
                               (if (not trunk)
                                   (vc-review--landed '(:error "No trunk found: set `vc-review-trunk'"))
                                 (funcall then (setq vc-review--trunk trunk vc-review--found-trunk trunk))))))))))

(defun vc-review-refresh ()
  "Read the repository's work in flight anew and draw it, the worktrees'
uncommitted state asked again as they show.  The rows drawn stay until
the new ones come."
  (interactive nil vc-review-mode)
  (let ((generation (cl-incf vc-review--generation))
        (buffer (current-buffer)))
    (setq vc-review--loading t
          vc-review--queue nil)
    (unless vc-review--probes (setq vc-review--probes (make-hash-table :test #'equal)))
    (vc-review--draw)
    (vc-review--with-trunk
     generation
     (lambda (trunk)
       (vc-review--track
        (vc-call-backend vc-review--backend 'review-work vc-review--root trunk
                         (vc-review--landing buffer generation #'vc-review--landed)))))))

;;; The worktrees shown: their uncommitted state

(defun vc-review--window-worktrees (window)
  "The worktree rows WINDOW shows, from its start over its height."
  (save-excursion
    (goto-char (window-start window))
    (let ((rows nil))
      (dotimes (_ (window-body-height window))
        (let ((row (romacs-list-row)))
          (when (and (eq (plist-get row :kind) 'worktree) (not (plist-get row :prunable)))
            (cl-pushnew row rows :test #'eq)))
        (forward-line 1))
      (nreverse rows))))

(defun vc-review--shown-paths ()
  "The worktrees the list's windows show now."
  (mapcan (lambda (window) (mapcar (lambda (row) (plist-get row :path)) (vc-review--window-worktrees window)))
          (romacs-list-windows (current-buffer))))

(defun vc-review--learnt (path props)
  "Record PROPS of worktree PATH, over what was known, and draw it soon."
  (puthash path (append props (gethash path vc-review--probes)) vc-review--probes)
  (vc-review--redraw-soon))

(defun vc-review--ask (probe)
  "Run PROBE, (dirty PATH) or (counts PATH REV); record its answer."
  (let* ((buffer (current-buffer)) (generation vc-review--generation) (path (nth 1 probe))
         (then (lambda (props)
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (cl-decf vc-review--running)
                     (when (eql generation vc-review--generation) (vc-review--learnt path props))
                     (vc-review--pump))))))
    (cl-incf vc-review--running)
    (vc-review--track
     (pcase probe
       (`(dirty ,_) (vc-call-backend vc-review--backend 'review-dirty vc-review--root path
                                     (lambda (state) (funcall then (list :dirty (or state 'clean))))))
       (`(counts ,_ ,rev) (vc-call-backend vc-review--backend 'review-counts vc-review--root vc-review--trunk rev
                                           (lambda (counts) (funcall then (append counts (list :counts 'done))))))))))

(defun vc-review--pump ()
  "Run the waiting probes, `vc-review-probe-limit' at once.  A probe whose
worktree scrolled out of view is dropped, to be asked when it shows again."
  (let ((shown 'unknown))
    (while (and vc-review--queue (< vc-review--running vc-review-probe-limit))
      (let ((probe (pop vc-review--queue)))
        (when (eq shown 'unknown) (setq shown (vc-review--shown-paths)))
        (if (member (nth 1 probe) shown)
            (vc-review--ask probe)
          (vc-review--unmark (nth 1 probe) (if (eq (car probe) 'dirty) :dirty :counts)))))))

(defun vc-review--unmark (path key)
  "Forget that PATH's probe KEY is pending: it is asked when it shows again."
  (let ((left (cl-loop for (k v) on (gethash path vc-review--probes) by #'cddr
                       unless (and (eq k key) (eq v 'pending)) append (list k v))))
    (if left (puthash path left vc-review--probes) (remhash path vc-review--probes))))

(defun vc-review--probes-of (row known)
  "The probes ROW, a worktree's, needs beyond KNOWN, what its probes
learnt or wait on: its state, and a detached head's counts."
  (append (unless (plist-member known :dirty) (list (list 'dirty (plist-get row :path))))
          (and (not (plist-get row :branch)) (plist-get row :head) (not (plist-member known :counts))
               (list (list 'counts (plist-get row :path) (plist-get row :head))))))

(defun vc-review--probe-shown (buffer)
  "Probe the worktrees BUFFER's windows show, not asked yet."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setcdr vc-review--timers nil)
      (when (and vc-review--work (not vc-review--loading) (not (plist-get vc-review--work :error)))
        (dolist (window (romacs-list-windows buffer))
          (dolist (row (vc-review--window-worktrees window))
            (let* ((path (plist-get row :path))
                   (known (gethash path vc-review--probes))
                   (probes (vc-review--probes-of row known)))
              (when probes
                (puthash path (append (mapcan (lambda (p) (list (if (eq (car p) 'dirty) :dirty :counts) 'pending))
                                              probes)
                                      known)
                         vc-review--probes)
                (setq vc-review--queue (append vc-review--queue probes))))))
        (vc-review--pump)))))

(defun vc-review--probe-soon (buffer)
  "Ask BUFFER's shown worktrees' state shortly: a scroll's window start is
known only after redisplay."
  (with-current-buffer buffer
    (unless (cdr vc-review--timers)
      (setcdr vc-review--timers (run-at-time 0.05 nil #'vc-review--probe-shown buffer)))))

(defun vc-review--scrolled (window _start)
  "WINDOW scrolled the list: ask the state of the worktrees it shows now."
  (vc-review--probe-soon (window-buffer window)))

;;; Actions

(defvar-local vc-review--noted nil
  "The row at point as the last popup opened here: the popup's rows act on it.")

(defun vc-review--note-row ()
  "Note the row at point as a popup opens here (`vc-review--noted')."
  (setq vc-review--noted (romacs-list-row)))

(defun vc-review--row ()
  "The worktree's or branch's row at point, or a `user-error'; for a
popup's row, the one at point as the popup opened, refused once the list
no longer shows it."
  (let ((row (if (keymap-popup-entry) vc-review--noted (romacs-list-row))))
    (cond ((not (memq (plist-get row :kind) '(worktree branch)))
           (user-error "No worktree or branch on this line"))
          ((not (save-excursion (romacs-list-goto (plist-get row :id))))
           (user-error "%s is no longer listed; open the popup again" (plist-get row :target)))
          (t row))))

(defun vc-review--row-root (row)
  "The directory ROW's changes are read in: its worktree, else the repository."
  (or (plist-get row :path) vc-review--root))

(defun vc-review--worktree-of (row)
  "ROW's worktree directory, or a `user-error' for a branch alone."
  (or (plist-get row :path) (user-error "%s has no worktree" (plist-get row :target))))

(defun vc-review-show ()
  "Show the change of the row's branch: from where it left the trunk to its tip."
  (interactive nil vc-review-mode)
  (vc-review--show (vc-review--row)))

(defun vc-review--show (row)
  "Show the change of ROW's branch, from where it left the trunk to its
tip, as a review of ROW (`vc-review--opened')."
  (let* ((root (vc-review--row-root row))
         (target (plist-get row :target))
         (buffer (current-buffer))
         (trunk vc-review--trunk)
         (action (cl-incf vc-review--action)))
    (vc-review--track
     (vc-call-backend vc-review--backend 'change-merge-base root trunk target
                      (lambda (base error)
                        ;; Dropped once the list is gone or a newer action asked.
                        (when (and (buffer-live-p buffer) (eql action (buffer-local-value 'vc-review--action buffer)))
                          (if error
                              (message "No common ancestor of %s and %s: %s" trunk target error)
                            (vc-review--opened (vc-change-show root base target) buffer row trunk))))))))

(defun vc-review--opened (view list row trunk)
  "VIEW, a change view, shows ROW's change against TRUNK, a row of the
review LIST: its files are recorded for ROW's progress, and it lands,
drops or moves on to the next work to review (`vc-review-change-mode')."
  (with-current-buffer view
    (setq vc-change-progress-name (plist-get row :target)
          vc-review--origin (list :list list :id (plist-get row :id) :branch (vc-review--branch-of row) :trunk trunk))
    (vc-review-change-mode)
    (vc-change-record-progress))
  view)

(defun vc-review-show-uncommitted ()
  "Show the uncommitted changes of the row's worktree: HEAD to the files."
  (interactive nil vc-review-mode)
  (vc-change-show (vc-review--worktree-of (vc-review--row)) "HEAD" :worktree))

(defun vc-review-log ()
  "Show the log graph of the row's branch since it left the trunk."
  (interactive nil vc-review-mode)
  (let* ((row (vc-review--row)) (target (plist-get row :target)))
    (vc-log-graph-show (vc-review--row-root row) (list :revisions (list target) :exclude (list vc-review--trunk))
                       (format "%s..%s" vc-review--trunk target))))

(defun vc-review-dired ()
  "Visit the row's worktree in Dired."
  (interactive nil vc-review-mode)
  (dired (vc-review--worktree-of (vc-review--row))))

(defun vc-review-copy-branch ()
  "Copy the row's branch name, or a detached worktree's commit, to the kill ring."
  (interactive nil vc-review-mode)
  (let ((target (plist-get (vc-review--row) :target)))
    (kill-new target)
    (message "Copied %s" target)))

(defun vc-review-describe ()
  "Say where the row's work is: its worktree directory and branch."
  (interactive nil vc-review-mode)
  (let ((row (vc-review--row)))
    (message "%s" (string-join (delq nil (list (and (plist-get row :path) (abbreviate-file-name (plist-get row :path)))
                                               (plist-get row :target) (plist-get row :owner)))
                               " · "))))

(defun vc-review-toggle-settled ()
  "Show or hide the settled work: worktrees and branches the trunk holds
whole, with no uncommitted change known.  The shown worktrees are asked
their state as they show, and move up should one have changes."
  (interactive nil vc-review-mode)
  (setq vc-review--show-settled (not vc-review--show-settled))
  (vc-review--draw)
  (vc-review--probe-soon (current-buffer)))

(defun vc-review--branch-of (row)
  "ROW's branch, or nil for a detached worktree."
  (if (eq (plist-get row :kind) 'branch) (plist-get row :name) (plist-get row :branch)))

(defun vc-review--linked-worktree (row)
  "ROW's worktree, refused when it is the main one or there is none."
  (let ((path (vc-review--worktree-of row)))
    (when (plist-get row :main) (user-error "%s is the main worktree" (abbreviate-file-name path)))
    path))

(defun vc-review-land ()
  "Move the trunk up to the row's work, after asking: to the commit the
row shows, whatever its branch did since; only a fast-forward, refused
when the trunk has commits the work lacks."
  (interactive nil vc-review-mode)
  (vc-review--land (vc-review--row)))

(defun vc-review--unreviewed-note (counts)
  "What a question says of COUNTS, (REVIEWED . TOTAL) files, while some
are not reviewed; else the empty string."
  (if (and counts (< (car counts) (cdr counts)))
      (format ", %d of its %d files unreviewed" (- (cdr counts) (car counts)) (cdr counts))
    ""))

(defun vc-review--land (row &optional counts base)
  "Move the trunk up to ROW's commit after asking, the question saying
how many of COUNTS, (REVIEWED . TOTAL) files, are not reviewed.  With
BASE, the backend refuses unless ROW's commit still leaves the trunk at
BASE."
  (let* ((target (plist-get row :target))
         (trunk (or vc-review--trunk (user-error "The trunk is not known yet")))
         (ahead (or (plist-get row :ahead) 0))
         (behind (or (plist-get row :behind) 0))
         (head (plist-get row :head))
         (root vc-review--root))
    (cond ((> behind 0) (user-error "%s lacks %d commits of %s: rebase it onto %s first" target behind trunk trunk))
          ((zerop ahead) (user-error "%s has no commit %s lacks" target trunk)))
    (vc-ops-run root (format "Landing %s" target) (format "landed %s into %s" target trunk)
                (lambda (finish)
                  (vc-ops-ask finish (format "Land %d commits of %s into %s%s? " ahead target trunk
                                             (vc-review--unreviewed-note counts))
                              (lambda () (vc-ops-step finish root 'ops-land head trunk finish :base base)))))))

(defun vc-review-drop ()
  "Drop the row's work, after one question listing what goes: its
worktree with any changes there, and its branch with its commits."
  (interactive nil vc-review-mode)
  (vc-review--drop (vc-review--row)))

(defun vc-review--drop (row)
  "Drop ROW's work, its worktree and branch, after one question."
  (vc-ops-drop vc-review--root (and (eq (plist-get row :kind) 'worktree) (vc-review--linked-worktree row))
               (vc-review--branch-of row) (plist-get row :head) (plist-get row :ahead)))

(defun vc-review-remove-worktree ()
  "Remove the row's worktree after asking, its branch kept; refused once
it no longer has the row's branch and commit out."
  (interactive nil vc-review-mode)
  (let ((row (vc-review--row)))
    (vc-ops-worktree-remove (vc-review--linked-worktree row)
                            (list :branch (plist-get row :branch) :head (plist-get row :head)))))

(defun vc-review-delete-branch ()
  "Delete the row's branch, refused while a worktree has it out."
  (interactive nil vc-review-mode)
  (vc-ops-branch-delete (or (vc-review--branch-of (vc-review--row)) (user-error "No branch on this line"))))

(defun vc-review-status ()
  "Show the status of the row's worktree."
  (interactive nil vc-review-mode)
  (vc-status (vc-review--worktree-of (vc-review--row))))

(keymap-popup-define vc-review-work-map
  "This work"
  :group "Land"
  "l" ("Land into the trunk" vc-review-land)
  :group "Drop"
  "k" ("Drop worktree and branch" vc-review-drop)
  "w" ("Remove worktree" vc-review-remove-worktree)
  "x" ("Delete branch" vc-review-delete-branch)
  :group "Visit"
  "s" ("Status" vc-review-status))

(defun vc-review--repository-changed (key)
  "An operation ended in the repository KEY names: read its lists anew."
  (dolist (buffer (buffer-list))
    (when (and (eq (buffer-local-value 'major-mode buffer) 'vc-review-mode)
               (equal (vc-ops-repository (buffer-local-value 'vc-review--root buffer)) key))
      (with-current-buffer buffer (vc-review-refresh)))))

(add-hook 'vc-ops-changed-functions #'vc-review--repository-changed)

(defun vc-review--marks-changed (file)
  "The reviewed marks FILE changed: draw the lists counting from it again."
  (dolist (buffer (buffer-list))
    (when (eq (buffer-local-value 'major-mode buffer) 'vc-review-mode)
      (with-current-buffer buffer
        (when (equal (vc-change-marks-file vc-review--backend vc-review--root) file)
          (vc-review--redraw-soon))))))

(add-hook 'vc-change-marks-changed-functions #'vc-review--marks-changed)

;;; Reviewing from the change view

(defun vc-review--all-rows ()
  "The list's rows as it knows them now, the settled ones too."
  (vc-review-rows vc-review--work vc-review--trunk t vc-review--probes))

(defun vc-review--origin-list ()
  "The live review list this change view was opened from, or a user error."
  (let ((list (plist-get (or vc-review--origin (user-error "Not opened from a review list")) :list)))
    (if (buffer-live-p list) list (user-error "The review list is gone"))))

(defun vc-review--origin-row ()
  "The review list's row this change view shows, as the list has it now;
refused once the list is gone, no longer lists it, the row's branch is
another, or its commit is not the one this view shows."
  (let* ((id (plist-get vc-review--origin :id))
         (row (with-current-buffer (vc-review--origin-list)
                (seq-find (lambda (r) (equal (plist-get r :id) id)) (vc-review--all-rows)))))
    (cond ((not row) (user-error "The review list no longer has this work"))
          ((vc-change-busy-p) (user-error "Still listing the files; try again when they show"))
          ((not (equal (vc-review--branch-of row) (plist-get vc-review--origin :branch)))
           (user-error "This work is no longer on branch %s; reopen the view"
                       (or (plist-get vc-review--origin :branch) "(detached)")))
          ((not (equal (plist-get row :head) (vc-change-target-id)))
           (user-error "%s moved on since; refresh the list and this view" (plist-get row :target)))
          (t row))))

(defun vc-review-change-land ()
  "Move the trunk up to the commit this view shows, a review list's work,
after asking; the question says how many files are not marked reviewed.
Refused once the list's trunk is not the one this view compared with, or
the work no longer leaves it where the view's change starts."
  (interactive nil vc-change-mode)
  (let ((row (vc-review--origin-row))
        (counts (vc-change-review-counts))
        (base (vc-change-base vc-change--change))
        (trunk (plist-get vc-review--origin :trunk)))
    (with-current-buffer (vc-review--origin-list)
      (unless (equal vc-review--trunk trunk) (user-error "The trunk changed; reopen the view"))
      (vc-review--land row counts base))))

(defun vc-review-change-drop ()
  "Drop the work this view shows, a review list's worktree and branch,
after one question listing what goes."
  (interactive nil vc-change-mode)
  (let ((row (vc-review--origin-row)))
    (with-current-buffer (vc-review--origin-list) (vc-review--drop row))))

(defun vc-review-next ()
  "Open the change of the review list's next work to review, after the
one this view shows; the list's point goes to its row."
  (interactive nil vc-change-mode)
  (let ((id (plist-get vc-review--origin :id)))
    (with-current-buffer (vc-review--origin-list)
      (let ((next (or (vc-review-next-row (vc-review--all-rows) id) (user-error "Nothing else to review"))))
        (romacs-list-goto (plist-get next :id))
        (dolist (window (get-buffer-window-list (current-buffer) nil t)) (set-window-point window (point)))
        (vc-review--show next)))))

(keymap-popup-define vc-review-change-map
  "This work"
  :group "Land"
  "l" ("Land into the trunk" vc-review-change-land)
  :group "Drop"
  "k" ("Drop worktree and branch" vc-review-change-drop)
  :group "Review"
  "n" ("Next to review" vc-review-next))

(defvar-keymap vc-review-change-mode-map
  :doc "Keys of a change view opened from a review list."
  "b" #'vc-review-change-map-popup
  "]" #'vc-review-next)

(define-minor-mode vc-review-change-mode
  "A change view of a review list's work: land it, drop it, or go on to
the next work to review.
\{vc-review-change-mode-map}"
  :interactive nil
  (setq-local vc-change-extra-hints
              (and vc-review-change-mode
                   '((vc-review-change-map-popup . "land or drop") (vc-review-next . "next to review")))))

;;; The mode

(defvar-keymap vc-review-mode-map
  :doc "Keys of the review list."
  :parent romacs-list-mode-map
  "RET" #'vc-review-show
  "=" #'vc-review-show-uncommitted
  "l" #'vc-review-log
  "d" #'vc-review-dired
  "w" #'vc-review-copy-branch
  "m" #'vc-review-toggle-settled
  "i" #'vc-review-describe
  "b" #'vc-review-work-map-popup
  "g" #'vc-review-refresh)

(define-derived-mode vc-review-mode romacs-list-mode "Review"
  "A repository's work in flight: its worktrees and unmerged branches.
\\{vc-review-mode-map}"
  :interactive nil
  (setq-local romacs-list-redraw-function #'vc-review--redraw
              romacs-list-line-function #'vc-review--line
              romacs-list-group-kind 'group
              romacs-list-empty-function #'vc-review--empty
              romacs-list-hint-function #'vc-review--hints
              romacs-list-banner t
              romacs-list-live-function #'vc-review--live-p
              vc-review--timers (cons nil nil)
              header-line-format '((:eval (vc-review--header))))
  (add-hook 'window-scroll-functions #'vc-review--scrolled nil t)
  (add-hook 'keymap-popup-open-hook #'vc-review--note-row nil t)
  (add-hook 'kill-buffer-hook #'vc-review--stop nil t))

(defun vc-review--dir-trunk (directory)
  "The `vc-review-trunk' DIRECTORY's directory-local variables set, or nil."
  (with-temp-buffer
    (setq default-directory (file-name-as-directory directory))
    (hack-dir-local-variables-non-file-buffer)
    (and (local-variable-p 'vc-review-trunk) vc-review-trunk)))

(defun vc-review--buffer (root backend)
  "The review list of ROOT, a BACKEND repository's main worktree, made
once: its directory-local variables are ROOT's."
  (let ((name (format "*vc-review %s*" (abbreviate-file-name (directory-file-name root)))))
    (or (get-buffer name)
        (with-current-buffer (get-buffer-create name)
          (vc-review-mode)
          (setq default-directory (file-name-as-directory root)
                vc-review--root (file-name-as-directory root)
                vc-review--backend backend)
          (hack-dir-local-variables-non-file-buffer)
          (current-buffer)))))

;;;###autoload
(defun vc-review ()
  "List the current repository's work in flight: its worktrees, and its
branches with commits the trunk (`vc-review-trunk') lacks, for review."
  (interactive)
  (let* ((backend (or (vc-deduce-backend) (ignore-errors (vc-responsible-backend default-directory))
                      (user-error "Not in a version-controlled directory")))
         (root (vc-call-backend backend 'root default-directory))
         ;; One list per repository, from whichever of its worktrees.
         (main (or (ignore-error vc-not-supported (vc-call-backend backend 'review-main-root root)) root))
         ;; The trunk the invoking directory names, else the main worktree's.
         (trunk (or (vc-review--dir-trunk default-directory) (vc-review--dir-trunk main)))
         (buffer (vc-review--buffer main backend))
         (from default-directory))
    (pop-to-buffer buffer)
    (with-current-buffer buffer
      (setq-local vc-review-trunk trunk
                  ;; It runs from the main worktree: the one it was opened in is in use.
                  vc-ops-opened-from from)
      (vc-review-refresh))))

(provide 'vc-review)
;;; vc-review.el ends here
