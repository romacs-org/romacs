;;; vc-status-worktrees.el --- Worktrees section and review actions for vc-status  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; First-class worktree viewing and reviewing inside `vc-status'.
;; Queries the backend asynchronously through `review-main-root',
;; `review-trunk', `review-work', `review-dirty' and `review-counts'
;; (never touching git directly), highlights live agent owners via
;; `vc-review-owner-functions', tracks review progress via
;; `vc-change-marks', and offers review, uncommitted diff, log,
;; status, dired, land and drop actions directly from the status buffer.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'keymap-popup)
(require 'romacs-sections)
(require 'vc-change)
(require 'vc-change-marks)
(require 'vc-status-render)
(require 'vc-ops)

(declare-function vc-status "vc-status" (&optional directory))
(declare-function vc-log-graph-show "vc-log-graph" (root scope &optional title))
(declare-function vc-review "vc-review" ())
(defvar vc-review-owner-functions nil)
(defvar vc-review-trunk nil)
(defvar vc-status--data)

(defcustom vc-status-worktree-limit 8
  "Maximum non-agent worktrees shown in the status buffer's Worktrees section.
Worktrees owned by a live agent are always shown."
  :type 'natnum
  :group 'vc-status)

(defvar-local vc-status-worktrees--gen 0 "Generation counter dropping stale worktree answers.")
(defvar-local vc-status-worktrees--action 0 "Action counter dropping stale review openings.")
(defvar-local vc-status-worktrees--jobs nil "Running backend handles for worktree queries.")
(defvar-local vc-status-worktrees--loading nil "Non-nil while `review-work' is in flight.")
(defvar-local vc-status-worktrees--running 0 "Count of in-flight worktree probes.")
(defvar-local vc-status-worktrees--raw nil "The last listing `review-work' gave: a plist.")
(defvar-local vc-status-worktrees--trunk nil "Resolved trunk branch name.")
(defvar-local vc-status-worktrees--main-root nil "Main worktree root directory.")
(defvar-local vc-status-worktrees--probes nil
  "Hash table of worktree paths to what each last said: a plist of its
:dirty state and, on a detached head, its :ahead and :behind counts.
It holds only worktrees asked again since the last listing, each answer
standing until the next one replaces it.")
(defvar-local vc-status-worktrees--summary nil "Computed summary plist.")
(defvar-local vc-status-worktrees--timer nil "Coalescing timer for probe redraws.")
(defvar-local vc-status-worktrees--on-change nil "Callback run in this buffer when worktree data changes.")

;;;; Pure selection and ordering

(defun vc-status-worktrees--same-dir-p (a b)
  "Return non-nil when A and B name the same directory."
  (and a b
       (equal (file-name-as-directory (file-truename (expand-file-name a)))
              (file-name-as-directory (file-truename (expand-file-name b))))))

(defun vc-status-worktrees--newest (rows)
  "Return ROWS sorted by :time descending, entries without time last."
  (sort (copy-sequence rows)
        (lambda (a b) (> (or (plist-get a :time) -1) (or (plist-get b :time) -1)))))

(defun vc-status-worktrees--decorate (wt owners probes marks)
  "Enrich raw worktree plist WT with OWNERS, PROBES, MARKS and :settled."
  (let* ((path (plist-get wt :path))
         (probe (and probes (gethash path probes)))
         (owner (and owners (gethash path owners)))
         (target (or (plist-get wt :branch) (plist-get wt :head)))
         (progress (and marks (vc-change-marks-progress marks target (plist-get wt :head))))
         (row (append (list :target target)
                      (and owner (list :owner owner))
                      (and progress (list :progress progress))
                      ;; The listing counts a branch: counts probed are of the
                      ;; detached head it had before.
                      (if (plist-get wt :branch) (list :dirty (plist-get probe :dirty)) probe)
                      wt))
         (settled (not (or (> (or (plist-get row :ahead) 0) 0)
                           (memq (plist-get row :dirty) '(modified untracked))))))
    (append (list :settled settled) row)))

(defun vc-status-worktrees-select (worktrees current-root trunk owners probes marks limit)
  "Select and order WORKTREES for display in CURRENT-ROOT against TRUNK.
OWNERS maps worktree paths to agent titles; PROBES maps paths to dirty
and count state; MARKS holds reviewed counts; LIMIT caps non-agent rows.
Return (:shown :probe :more :total :active :agents :trunk): :probe are
the rows to ask, those shown and the ones the listing alone puts first.
A state kept in PROBES takes no other worktree's turn to be asked."
  (let* ((linked (seq-remove (lambda (w)
                               (or (plist-get w :main)
                                   (plist-get w :prunable)
                                   (vc-status-worktrees--same-dir-p (plist-get w :path) current-root)))
                             worktrees))
         (rows (mapcar (lambda (w) (vc-status-worktrees--decorate w owners probes marks)) linked))
         (owned (vc-status-worktrees--newest (seq-filter (lambda (r) (plist-get r :owner)) rows)))
         (rest (vc-status-worktrees--newest (seq-remove (lambda (r) (plist-get r :owner)) rows)))
         (room (max 0 (- limit (length owned))))
         (active (seq-remove (lambda (r) (plist-get r :settled)) rest))
         (shown (if (or owned active)
                    (append owned (seq-take active room))
                  (seq-take rest (min 4 limit))))
         (ahead (lambda (r) (and (plist-get r :branch) (> (or (plist-get r :ahead) 0) 0))))
         (first (seq-take (append (seq-filter ahead rest) (seq-remove ahead rest)) room))
         (total (length rows)))
    (list :shown shown :probe (append shown (seq-remove (lambda (r) (memq r shown)) first))
          :more (max 0 (- total (length shown)))
          :total total :active (+ (length owned) (length active))
          :agents (length owned) :trunk trunk)))

;;;; Async queries

(defun vc-status-worktrees-busy-p (&optional buffer)
  "Return non-nil while BUFFER (default current) has worktree queries running."
  (with-current-buffer (or buffer (current-buffer))
    (or vc-status-worktrees--loading (> vc-status-worktrees--running 0))))

(defun vc-status-worktrees-summary ()
  "Return the current buffer's computed worktree summary plist, or nil."
  vc-status-worktrees--summary)

(defun vc-status-worktrees--kill-handle (handle)
  "Stop HANDLE, a process, function stopper, or list of them."
  (dolist (item (ensure-list handle))
    (cond ((functionp item) (funcall item))
          ((and (processp item) (process-live-p item)) (delete-process item)))))

(defun vc-status-worktrees-stop ()
  "Cancel all in-flight worktree queries, actions and timers in this buffer."
  (cl-incf vc-status-worktrees--gen)
  (cl-incf vc-status-worktrees--action)
  (setq vc-status-worktrees--loading nil vc-status-worktrees--running 0)
  (mapc #'vc-status-worktrees--kill-handle vc-status-worktrees--jobs)
  (setq vc-status-worktrees--jobs nil)
  (when (timerp vc-status-worktrees--timer)
    (cancel-timer vc-status-worktrees--timer)
    (setq vc-status-worktrees--timer nil)))

(defun vc-status-worktrees--marks (backend main-root)
  "Read review marks for BACKEND at MAIN-ROOT, or nil."
  (when-let* ((file (vc-change-marks-file backend main-root)))
    (vc-change-marks-read file)))

(defun vc-status-worktrees--resolve-owners (worktrees)
  "Return a hash table mapping WORKTREES' paths to live agent owner titles."
  (let ((table (make-hash-table :test #'equal)))
    (when (boundp 'vc-review-owner-functions)
      (dolist (w worktrees)
        (unless (plist-get w :main)
          (when-let* ((path (plist-get w :path))
                      (owner (run-hook-with-args-until-success 'vc-review-owner-functions path)))
            (puthash path owner table)))))
    table))

(defun vc-status-worktrees--recompute ()
  "Recompute `vc-status-worktrees--summary' from raw data, owners and probes."
  (when vc-status-worktrees--raw
    (let* ((backend (vc-change-backend-name vc-change--change))
           (root (vc-change-root vc-change--change))
           (main (or vc-status-worktrees--main-root root))
           (worktrees (plist-get vc-status-worktrees--raw :worktrees))
           (owners (vc-status-worktrees--resolve-owners worktrees))
           (marks (vc-status-worktrees--marks backend main)))
      (setq vc-status-worktrees--summary
            (vc-status-worktrees-select worktrees root vc-status-worktrees--trunk
                                        owners vc-status-worktrees--probes marks
                                        vc-status-worktree-limit)))))

(defun vc-status-worktrees--notify ()
  "Invoke `vc-status-worktrees--on-change' if set."
  (when (functionp vc-status-worktrees--on-change)
    (funcall vc-status-worktrees--on-change)))

(defun vc-status-worktrees--notify-soon ()
  "Schedule a coalesced redraw after probes arrive."
  (unless vc-status-worktrees--timer
    (let ((buffer (current-buffer)))
      (setq vc-status-worktrees--timer
            (run-at-time 0.05 nil
                         (lambda ()
                           (when (buffer-live-p buffer)
                             (with-current-buffer buffer
                               (setq vc-status-worktrees--timer nil)
                               (vc-status-worktrees--recompute)
                               (vc-status-worktrees--notify)))))))))

(defun vc-status-worktrees--record-probe (path props)
  "Replace what PATH's probe entry says of PROPS' keys and schedule a redraw."
  (let ((entry (gethash path vc-status-worktrees--probes)))
    (cl-loop for (key value) on props by #'cddr do (setq entry (plist-put entry key value)))
    (puthash path entry vc-status-worktrees--probes))
  (vc-status-worktrees--notify-soon))

(defun vc-status-worktrees--start-probe (gen path failed fn args answer)
  "Ask backend function FN with ARGS about the worktree PATH under GEN.
ANSWER turns what it calls back with into PATH's probe properties; FAILED
is those of a query that cannot start."
  (let* ((buffer (current-buffer))
         (land (lambda (value)
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (when (eql gen vc-status-worktrees--gen)
                       (cl-decf vc-status-worktrees--running)
                       (vc-status-worktrees--record-probe path (funcall answer value))))))))
    (cl-incf vc-status-worktrees--running)
    (condition-case nil
        (push (apply #'vc-call-backend (vc-change-backend-name vc-change--change) fn (append args (list land)))
              vc-status-worktrees--jobs)
      (t (when (eql gen vc-status-worktrees--gen)
           (cl-decf vc-status-worktrees--running)
           (vc-status-worktrees--record-probe path failed))))))

(defun vc-status-worktrees--probe-row (gen backend main trunk row)
  "Ask for ROW's dirty state and, on a detached head, its counts under GEN."
  (let ((path (plist-get row :path)) (head (plist-get row :head)))
    (when (vc-find-backend-function backend 'review-dirty)
      (vc-status-worktrees--start-probe
       gen path '(:dirty unknown) 'review-dirty (list main path)
       (lambda (state) (list :dirty (or state 'clean)))))
    (when (and trunk head (not (plist-get row :branch)) (vc-find-backend-function backend 'review-counts))
      (vc-status-worktrees--start-probe
       gen path '(:ahead nil :behind nil) 'review-counts (list main trunk head)
       (lambda (counts) (list :ahead (plist-get counts :ahead) :behind (plist-get counts :behind)))))))

(defun vc-status-worktrees--probe-shown (gen)
  "Ask the candidate rows' worktrees for their state again under GEN.
Their last answers stand until then; those of any other worktree go."
  (let ((backend (vc-change-backend-name vc-change--change))
        (main (or vc-status-worktrees--main-root (vc-change-root vc-change--change)))
        (rows (plist-get vc-status-worktrees--summary :probe))
        (last vc-status-worktrees--probes))
    (setq vc-status-worktrees--probes (make-hash-table :test #'equal))
    (dolist (row rows)
      (when-let* ((path (plist-get row :path)) (entry (and last (gethash path last))))
        (puthash path entry vc-status-worktrees--probes)))
    (dolist (row rows)
      (vc-status-worktrees--probe-row gen backend main vc-status-worktrees--trunk row))))

(defun vc-status-worktrees--landed (gen work)
  "Apply WORK from `review-work' if GEN is still current.
A listing that failed leaves the last one."
  (when (eql gen vc-status-worktrees--gen)
    (setq vc-status-worktrees--loading nil)
    (unless (plist-get work :error) (setq vc-status-worktrees--raw work))
    (vc-status-worktrees--recompute)
    (vc-status-worktrees--notify)
    (vc-status-worktrees--probe-shown gen)))

(defun vc-status-worktrees--not-read ()
  "The worktrees' query did not start: what shows of them stays, and is all."
  (setq vc-status-worktrees--loading nil)
  (vc-status-worktrees--notify))

(defun vc-status-worktrees--start-work (buffer gen backend main trunk)
  "Start `review-work' for MAIN against TRUNK, landing into BUFFER at GEN."
  (with-current-buffer buffer
    (setq vc-status-worktrees--trunk trunk)
    (condition-case nil
        (push (vc-call-backend
               backend 'review-work main trunk
               (lambda (work)
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (vc-status-worktrees--landed gen work)))))
              vc-status-worktrees--jobs)
      (t (vc-status-worktrees--not-read)))))

(defun vc-status-worktrees--dir-trunk (directory)
  "Return the `vc-review-trunk' set by DIRECTORY's directory-local variables."
  (with-temp-buffer
    (setq default-directory (file-name-as-directory directory))
    (hack-dir-local-variables-non-file-buffer)
    (and (local-variable-p 'vc-review-trunk) vc-review-trunk)))

(defun vc-status-worktrees--no-trunk (gen)
  "Clear stale worktree state when no trunk was found under GEN."
  (when (eql gen vc-status-worktrees--gen)
    (setq vc-status-worktrees--loading nil
          vc-status-worktrees--raw nil
          vc-status-worktrees--probes nil
          vc-status-worktrees--summary nil)
    (vc-status-worktrees--notify)))

(defun vc-status-worktrees-refresh (on-change)
  "Refresh worktree information asynchronously; call ON-CHANGE on updates."
  (vc-status-worktrees-stop)
  (setq vc-status-worktrees--on-change on-change)
  (let* ((backend (vc-change-backend-name vc-change--change))
         (root (vc-change-root vc-change--change)))
    (when (and (vc-find-backend-function backend 'review-work)
               (vc-find-backend-function backend 'review-trunk))
      (let* ((buffer (current-buffer))
             (gen vc-status-worktrees--gen)
             (main (or (ignore-error vc-not-supported
                         (vc-call-backend backend 'review-main-root root))
                       root))
             (configured (or (and (boundp 'vc-review-trunk) vc-review-trunk)
                             (vc-status-worktrees--dir-trunk root)
                             (vc-status-worktrees--dir-trunk main))))
        (setq vc-status-worktrees--main-root (file-name-as-directory (expand-file-name main))
              vc-status-worktrees--loading t)
        (if configured
            (vc-status-worktrees--start-work buffer gen backend main configured)
          (condition-case nil
              (push (vc-call-backend
                     backend 'review-trunk main
                     (lambda (trunk)
                       (when (buffer-live-p buffer)
                         (with-current-buffer buffer
                           (if trunk
                               (when (eql gen vc-status-worktrees--gen)
                                 (vc-status-worktrees--start-work buffer gen backend main trunk))
                             (vc-status-worktrees--no-trunk gen))))))
                    vc-status-worktrees--jobs)
            (t (vc-status-worktrees--not-read))))))))

;;;; Section helpers and actions

(defun vc-status-worktrees-redraw (section width)
  "Update SECTION's rows in place at WIDTH if paths and counts are unchanged.
Return non-nil if updated in place, nil when a full render is needed."
  (when-let* ((section)
              (sdata (romacs-section-data section))
              (wt (vc-status-worktrees-summary))
              (shown (plist-get wt :shown))
              ((equal (list (plist-get sdata :total) (plist-get sdata :agents) (plist-get sdata :more))
                      (list (plist-get wt :total) (plist-get wt :agents) (plist-get wt :more))))
              (children (seq-filter (lambda (c) (plist-get (romacs-section-data c) :worktree))
                                    (romacs-section-children section)))
              ((equal (mapcar (lambda (c) (plist-get (plist-get (romacs-section-data c) :worktree) :path)) children)
                      (mapcar (lambda (r) (plist-get r :path)) shown))))
    (let ((now (float-time))
          (cols (vc-status-render-worktree-widths shown width)))
      (cl-mapc (lambda (child row)
                 (setf (romacs-section-data child) (list :worktree row))
                 (romacs-sections-set-heading child (vc-status-render-worktree row now width cols)))
               children shown)
      (when (romacs-section-hidden section)
        (romacs-sections-collapse section)))
    (force-mode-line-update)
    t))

(defun vc-status-worktrees-at-point ()
  "Return the worktree row plist at point, or nil."
  (when-let* ((section (romacs-sections-at)))
    (plist-get (romacs-section-data section) :worktree)))

(defun vc-status-worktrees-more-at-point-p ()
  "Return non-nil when point is on the `+N more worktrees' row."
  (when-let* ((section (romacs-sections-at)))
    (plist-get (romacs-section-data section) :worktrees-more)))

(defun vc-status-worktrees--require ()
  "Return the worktree row at point, or signal a `user-error'."
  (or (vc-status-worktrees-at-point) (user-error "Not on a worktree")))

(defun vc-status-worktrees-review ()
  "Review the worktree at point against the trunk; fall back to uncommitted
changes when no commits are ahead, or open its status when clean."
  (interactive nil vc-status-mode)
  (let* ((row (vc-status-worktrees--require))
         (path (plist-get row :path))
         (target (plist-get row :target))
         (trunk vc-status-worktrees--trunk)
         (ahead (or (plist-get row :ahead) 0))
         (dirty (memq (plist-get row :dirty) '(modified untracked)))
         (backend (vc-change-backend-name vc-change--change))
         (buffer (current-buffer))
         (action (cl-incf vc-status-worktrees--action)))
    (cond
     ((and (> ahead 0) trunk)
      (push (vc-call-backend
             backend 'change-merge-base path trunk target
             (lambda (base error)
               (when (and (buffer-live-p buffer)
                          (eql action (buffer-local-value 'vc-status-worktrees--action buffer)))
                 (if error
                     (message "No common ancestor of %s and %s: %s" trunk target error)
                   (let ((view (vc-change-show path base target)))
                     (with-current-buffer view
                       (setq vc-change-progress-name target)
                       (vc-change-record-progress)))))))
            vc-status-worktrees--jobs))
     (dirty (vc-change-show path "HEAD" :worktree))
     (t (vc-status path)))))

(defun vc-status-worktrees-uncommitted ()
  "Show the uncommitted changes of the worktree at point (HEAD to disk)."
  (interactive nil vc-status-mode)
  (let ((row (vc-status-worktrees--require)))
    (vc-change-show (plist-get row :path) "HEAD" :worktree)))

(defun vc-status-worktrees-status ()
  "Open the `vc-status' buffer for the worktree at point."
  (interactive nil vc-status-mode)
  (vc-status (plist-get (vc-status-worktrees--require) :path)))

(defun vc-status-worktrees-log ()
  "Show the log graph of the worktree at point's branch since the trunk."
  (interactive nil vc-status-mode)
  (let* ((row (vc-status-worktrees--require))
         (path (plist-get row :path))
         (target (plist-get row :target))
         (trunk vc-status-worktrees--trunk))
    (if trunk
        (vc-log-graph-show path (list :revisions (list target) :exclude (list trunk))
                           (format "%s..%s" trunk target))
      (vc-log-graph-show path nil target))))

(defun vc-status-worktrees-dired ()
  "Open Dired in the worktree at point."
  (interactive nil vc-status-mode)
  (dired (plist-get (vc-status-worktrees--require) :path)))

(defun vc-status-worktrees-land ()
  "Fast-forward land the worktree at point's commit into the trunk."
  (interactive nil vc-status-mode)
  (let* ((row (vc-status-worktrees--require))
         (target (plist-get row :target))
         (trunk (or vc-status-worktrees--trunk (user-error "The trunk is not known yet")))
         (ahead (or (plist-get row :ahead) 0))
         (behind (or (plist-get row :behind) 0))
         (head (plist-get row :head))
         (root (or vc-status-worktrees--main-root (vc-change-root vc-change--change))))
    (cond ((> behind 0) (user-error "%s lacks %d commits of %s: rebase it onto %s first" target behind trunk trunk))
          ((zerop ahead) (user-error "%s has no commit %s lacks" target trunk)))
    (vc-ops-run root (format "Landing %s" target) (format "landed %s into %s" target trunk)
                (lambda (finish)
                  (vc-ops-ask finish (format "Land %d commits of %s into %s? " ahead target trunk)
                              (lambda () (vc-ops-step finish root 'ops-land head trunk finish)))))))

(defun vc-status-worktrees-drop ()
  "Drop the worktree at point and its branch after confirmation."
  (interactive nil vc-status-mode)
  (let* ((row (vc-status-worktrees--require))
         (root (or vc-status-worktrees--main-root (vc-change-root vc-change--change))))
    (vc-ops-drop root (plist-get row :path) (plist-get row :branch)
                 (plist-get row :head) (plist-get row :ahead))))

(defun vc-status-worktrees-remove ()
  "Remove the worktree at point, keeping its branch."
  (interactive nil vc-status-mode)
  (let ((row (vc-status-worktrees--require)))
    (vc-ops-worktree-remove (plist-get row :path)
                            (list :branch (plist-get row :branch) :head (plist-get row :head)))))

(defun vc-status-worktrees-main ()
  "Open the `vc-status' buffer of the repository's main worktree."
  (interactive nil vc-status-mode)
  (let* ((root (vc-change-root vc-change--change))
         (main (or vc-status-worktrees--main-root (plist-get vc-status--data :main-root))))
    (when (or (null main) (vc-status-worktrees--same-dir-p main root))
      (user-error "Already in the main worktree"))
    (vc-status main)))

(defun vc-status-worktrees-all ()
  "Open the full `vc-review' worktree and branch review dashboard."
  (interactive nil vc-status-mode)
  (vc-review))

(keymap-popup-define vc-status-worktree-map
  "Worktrees"
  :group ("At point" :if #'vc-status-worktrees-at-point)
  "r" ("Review diff" vc-status-worktrees-review)
  "=" ("Uncommitted diff" vc-status-worktrees-uncommitted)
  "s" ("Status" vc-status-worktrees-status)
  "l" ("Branch log" vc-status-worktrees-log)
  "d" ("Dired" vc-status-worktrees-dired)
  :group ("Manage" :if #'vc-status-worktrees-at-point)
  "L" ("Land into trunk" vc-status-worktrees-land)
  "k" ("Drop worktree & branch" vc-status-worktrees-drop)
  "x" ("Remove worktree" vc-status-worktrees-remove)
  :group "Repository"
  "W" ("All worktrees (Review)" vc-status-worktrees-all)
  "a" ("Add worktree" vc-ops-worktree-add)
  "m" ("Main worktree status" vc-status-worktrees-main))

(provide 'vc-status-worktrees)
;;; vc-status-worktrees.el ends here
