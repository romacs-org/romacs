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
(require 'vc-review-probe)

(declare-function vc-status "vc-status" (&optional directory))
(declare-function vc-log-graph-show "vc-log-graph" (root scope &optional title))
(declare-function vc-review "vc-review" ())
(defvar vc-review-owner-functions nil)
(defvar vc-status--data)

(defcustom vc-status-worktree-limit 8
  "Maximum non-agent worktrees shown in the status buffer's Worktrees section.
Worktrees owned by a live agent are always shown."
  :type 'natnum
  :group 'vc-status)

(defvar-local vc-status-worktrees--gen 0 "Generation counter dropping stale worktree answers.")
(defvar-local vc-status-worktrees--review nil "What stops the merge base looked up to open a review from here.")
(defvar-local vc-status-worktrees--jobs nil "Running backend handles for worktree queries.")
(defvar-local vc-status-worktrees--loading nil
  "Non-nil while `review-work' is in flight, or its rows are yet to be asked.")
(defvar-local vc-status-worktrees--queue nil "The queue asking the worktrees their state (vc-review-probe.el).")
(defvar-local vc-status-worktrees--error nil "Why the last listing failed, or nil.")
(defvar-local vc-status-worktrees--rows nil
  "Nil, or (WORKTREES), those of the last good listing that may show here
\(`vc-status-worktrees--candidates').")
(defvar-local vc-status-worktrees--trunk nil "The trunk the last good listing is against.")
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

(defun vc-status-worktrees--newest (rows)
  "Return ROWS sorted by :time descending, entries without time last."
  (sort (copy-sequence rows)
        (lambda (a b) (> (or (plist-get a :time) -1) (or (plist-get b :time) -1)))))

(defun vc-status-worktrees--decorate (wt probes marks)
  "Enrich raw worktree plist WT with PROBES, MARKS and :settled."
  (let* ((path (plist-get wt :path))
         (probe (and probes (gethash path probes)))
         (target (or (plist-get wt :branch) (plist-get wt :head)))
         (progress (and marks (vc-change-marks-progress marks target (plist-get wt :head))))
         (row (append (list :target target)
                      (and progress (list :progress progress))
                      ;; The listing counts a branch: counts probed are of the
                      ;; detached head it had before.
                      (if (plist-get wt :branch) (list :dirty (plist-get probe :dirty)) probe)
                      wt))
         (settled (not (or (> (or (plist-get row :ahead) 0) 0)
                           (memq (plist-get row :dirty) '(modified untracked))))))
    (append (list :settled settled) row)))

(defun vc-status-worktrees-select (worktrees trunk probes marks limit)
  "Select and order WORKTREES for display against TRUNK.
Each has as :owner the title of the agent in it, if any.  PROBES maps
paths to dirty and count state; MARKS holds reviewed counts; LIMIT caps
non-agent rows.
Return (:shown :probe :more :total :active :agents :trunk): :probe are
the rows to ask, those shown and the ones the listing alone puts first.
A state kept in PROBES takes no other worktree's turn to be asked."
  (let* ((rows (mapcar (lambda (w) (vc-status-worktrees--decorate w probes marks)) worktrees))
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
  "Return non-nil while BUFFER (default current) has worktree queries running
or answers of theirs yet to show."
  (with-current-buffer (or buffer (current-buffer))
    (or vc-status-worktrees--loading vc-status-worktrees--timer
        (vc-review-probe-busy-p vc-status-worktrees--queue))))

(defun vc-status-worktrees-summary ()
  "Return the current buffer's computed worktree summary plist, or nil:
what `vc-status-worktrees-select' gave for the last good listing, with an
:error, why the listing after it failed."
  vc-status-worktrees--summary)

(defun vc-status-worktrees-stop ()
  "Cancel all in-flight worktree queries, actions and timers in this buffer."
  (vc-status-worktrees--stop-listing)
  (vc-status-worktrees--stop-review))

(defun vc-status-worktrees--stop-review ()
  "Drop the review waiting to open: forgotten first, as a git killed
answers at once, from inside its stopper."
  (vc-change-cancel (prog1 vc-status-worktrees--review (setq vc-status-worktrees--review nil))))

(defun vc-status-worktrees--stop-listing ()
  "Cancel the listing, its worktrees' queries and the redraw to come."
  (cl-incf vc-status-worktrees--gen)
  (setq vc-status-worktrees--loading nil)
  (vc-review-probe-stop vc-status-worktrees--queue)
  (mapc #'vc-review-cancel vc-status-worktrees--jobs)
  (setq vc-status-worktrees--jobs nil)
  (when (timerp vc-status-worktrees--timer)
    (cancel-timer vc-status-worktrees--timer)
    (setq vc-status-worktrees--timer nil)))

(defun vc-status-worktrees--marks (backend main-root)
  "Read review marks for BACKEND at MAIN-ROOT, or nil."
  (when-let* ((file (vc-change-marks-file backend main-root)))
    (vc-change-marks-read file)))

(defun vc-status-worktrees--true-directory (directory)
  "DIRECTORY's true name, as a directory name."
  (file-name-as-directory (file-truename (expand-file-name directory))))

(defun vc-status-worktrees--same-dir-p (a b)
  "Return non-nil when A and B name the same directory."
  (and a b (equal (vc-status-worktrees--true-directory a) (vc-status-worktrees--true-directory b))))

(defun vc-status-worktrees-linked-main (main root)
  "MAIN, the main worktree, when ROOT is another one, else nil."
  (and main (not (vc-status-worktrees--same-dir-p main root)) main))

(defun vc-status-worktrees--candidates (worktrees root)
  "Those of WORKTREES that may show in ROOT's status, each with its :owner,
the live agent there: neither the main one, nor ROOT, nor one gone.
It asks the disk and `vc-review-owner-functions' of each: once a listing."
  (let ((here (vc-status-worktrees--true-directory root)))
    (cl-loop for wt in worktrees for path = (plist-get wt :path)
             unless (or (plist-get wt :main) (plist-get wt :prunable)
                        (and path (equal (vc-status-worktrees--true-directory path) here)))
             collect (if-let* ((owner (and path (run-hook-with-args-until-success 'vc-review-owner-functions path))))
                         (append (list :owner owner) wt)
                       wt))))

(defun vc-status-worktrees--selection ()
  "Select from the last good listing with the probes and marks known now."
  (vc-status-worktrees-select (car vc-status-worktrees--rows) vc-status-worktrees--trunk vc-status-worktrees--probes
                              (vc-status-worktrees--marks (vc-change-backend-name vc-change--change)
                                                          (or vc-status-worktrees--main-root
                                                              (vc-change-root vc-change--change)))
                              vc-status-worktree-limit))

(defun vc-status-worktrees--recompute ()
  "Recompute `vc-status-worktrees--summary' from what is known now."
  (setq vc-status-worktrees--summary
        (append (and vc-status-worktrees--error (list :error vc-status-worktrees--error))
                (and vc-status-worktrees--rows (vc-status-worktrees--selection)))))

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

(defun vc-status-worktrees--probes-of (row)
  "ROW's probes that the backend can answer."
  (let ((backend (vc-change-backend-name vc-change--change)))
    (seq-filter (lambda (probe)
                  (if (eq (car probe) 'dirty)
                      (vc-find-backend-function backend 'review-dirty)
                    (and vc-status-worktrees--trunk (vc-find-backend-function backend 'review-counts))))
                (vc-review-probes-of row))))

(defun vc-status-worktrees--probe-shown ()
  "Ask the candidate rows' worktrees for their state again.
Their last answers stand until then; those of any other worktree go."
  (let ((rows (plist-get vc-status-worktrees--summary :probe))
        (last vc-status-worktrees--probes))
    (setq vc-status-worktrees--probes (make-hash-table :test #'equal)
          vc-status-worktrees--queue
          (vc-review-probe-queue-make (vc-change-backend-name vc-change--change)
                                      (or vc-status-worktrees--main-root (vc-change-root vc-change--change))
                                      vc-status-worktrees--trunk #'vc-status-worktrees--record-probe))
    (dolist (row rows)
      (when-let* ((path (plist-get row :path)) (entry (and last (gethash path last))))
        (puthash path entry vc-status-worktrees--probes)))
    (vc-review-probe-add vc-status-worktrees--queue (mapcan #'vc-status-worktrees--probes-of rows))))

(defun vc-status-worktrees--give-up (gen)
  "Load listing GEN no more, the last good one left, unless a newer came."
  (when (eql gen vc-status-worktrees--gen)
    (setq vc-status-worktrees--loading nil)
    (vc-status-worktrees--notify)))

(defun vc-status-worktrees--landed (work &optional trunk)
  "Apply WORK, `review-work' against TRUNK.  A listing that failed leaves
the last good one and its trunk, and says why."
  (let* ((gen vc-status-worktrees--gen)
         (error (plist-get work :error))
         (rows (unless error
                 (condition-case failure
                     (list (vc-status-worktrees--candidates (plist-get work :worktrees)
                                                            (vc-change-root vc-change--change)))
                   (error (setq error (error-message-string failure)) nil)
                   (quit (vc-status-worktrees--give-up gen) (signal 'quit nil))))))
    ;; Finding them can run Lisp that refreshes: the newer listing goes on.
    (when (eql gen vc-status-worktrees--gen)
      (setq vc-status-worktrees--error error)
      (when rows (setq vc-status-worktrees--rows rows vc-status-worktrees--trunk trunk))
      (vc-status-worktrees--show-listing))))

(defun vc-status-worktrees--show-listing ()
  "Show what the listing that landed gives, then ask its worktrees' state."
  (let ((gen vc-status-worktrees--gen))
    (setq vc-status-worktrees--loading nil)
    (vc-status-worktrees--recompute)
    ;; Either may refresh: loading and the probes are the newer listing's then.
    (when (eql gen vc-status-worktrees--gen)
      (setq vc-status-worktrees--loading
            (and (seq-some #'vc-status-worktrees--probes-of (plist-get vc-status-worktrees--summary :probe)) t)))
    (vc-status-worktrees--notify)
    (when (eql gen vc-status-worktrees--gen)
      (setq vc-status-worktrees--loading nil)
      (vc-status-worktrees--probe-shown))))

(defun vc-status-worktrees--while-current (function)
  "A callback applying FUNCTION in this buffer, unless a newer refresh came."
  (let ((buffer (current-buffer)) (gen vc-status-worktrees--gen))
    (lambda (value)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (when (eql gen vc-status-worktrees--gen) (funcall function value)))))))

(defun vc-status-worktrees--query (fn args land)
  "Ask backend function FN with ARGS; LAND gets its answer in this buffer,
unless a newer refresh came.  A query that cannot start is a failed listing."
  (let ((gen vc-status-worktrees--gen)
        (answer (vc-status-worktrees--while-current land))
        (failed (vc-status-worktrees--while-current #'vc-status-worktrees--landed)))
    (condition-case failure
        (push (apply #'vc-call-backend (vc-change-backend-name vc-change--change) fn (append args (list answer)))
              vc-status-worktrees--jobs)
      (error (funcall failed (list :error (error-message-string failure))))
      (quit (vc-status-worktrees--give-up gen) (signal 'quit nil)))))

(defun vc-status-worktrees--list (main trunk)
  "List MAIN's worktrees against TRUNK; without one, clear what was listed."
  (if trunk
      (vc-status-worktrees--query 'review-work (list main trunk)
                                  (lambda (work) (vc-status-worktrees--landed work trunk)))
    (setq vc-status-worktrees--loading nil
          vc-status-worktrees--error nil
          vc-status-worktrees--rows nil
          vc-status-worktrees--probes nil
          vc-status-worktrees--summary nil)
    (vc-status-worktrees--notify)))

(defun vc-status-worktrees-refresh (on-change)
  "Refresh worktree information asynchronously; call ON-CHANGE on updates."
  (vc-status-worktrees--stop-listing)
  (setq vc-status-worktrees--on-change on-change)
  (let* ((gen vc-status-worktrees--gen)
         (backend (vc-change-backend-name vc-change--change))
         (root (vc-change-root vc-change--change)))
    (when (and (vc-find-backend-function backend 'review-work)
               (vc-find-backend-function backend 'review-trunk))
      (let* ((main (or (ignore-error vc-not-supported
                         (vc-call-backend backend 'review-main-root root))
                       root))
             ;; One set in this buffer wins over the directories' and the option.
             (trunk (or (and (local-variable-p 'vc-review-trunk) vc-review-trunk)
                        (vc-review-named-trunk root main))))
        ;; Looking them up can run Lisp that refreshes: the newer one goes on.
        (when (eql gen vc-status-worktrees--gen)
          (setq vc-status-worktrees--main-root (file-name-as-directory (expand-file-name main))
                vc-status-worktrees--loading t)
          (if trunk
              (vc-status-worktrees--list main trunk)
            (vc-status-worktrees--query 'review-trunk (list main)
                                        (lambda (found)
                                          (if (consp found) (vc-status-worktrees--landed found)
                                            (vc-status-worktrees--list main found))))))))))

;;;; Section helpers and actions

(defun vc-status-worktrees-redraw (section width)
  "Update SECTION's rows in place at WIDTH if paths and counts are unchanged.
Return non-nil if updated in place, nil when a full render is needed."
  (when-let* ((section)
              (sdata (romacs-section-data section))
              (wt (vc-status-worktrees-summary))
              (shown (plist-get wt :shown))
              ((equal (mapcar (lambda (key) (plist-get sdata key)) '(:total :agents :more :error))
                      (mapcar (lambda (key) (plist-get wt key)) '(:total :agents :more :error))))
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
         (dirty (memq (plist-get row :dirty) '(modified untracked))))
    (vc-status-worktrees--stop-review)
    (cond
     ((and (> ahead 0) trunk) (vc-status-worktrees--review-from-base path trunk target))
     (dirty (vc-change-show path "HEAD" :worktree))
     (t (vc-status path)))))

(defun vc-status-worktrees--review-from-base (path trunk target)
  "Show the change of TARGET, in the worktree PATH, since it left TRUNK."
  (let ((buffer (current-buffer)) (stop nil))
    (setq stop (vc-call-backend
                (vc-change-backend-name vc-change--change) 'change-merge-base path trunk target
                (lambda (base error)
                  (when (and (buffer-live-p buffer)
                             (eq stop (buffer-local-value 'vc-status-worktrees--review buffer)))
                    (with-current-buffer buffer (setq vc-status-worktrees--review nil))
                    (if error
                        (message "No common ancestor of %s and %s: %s" trunk target error)
                      (with-current-buffer (vc-change-show path base target)
                        (setq vc-change-progress-name target)
                        (vc-change-record-progress))))))
          vc-status-worktrees--review stop)))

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
