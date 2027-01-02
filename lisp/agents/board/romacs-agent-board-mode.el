;;; romacs-agent-board-mode.el --- Browse and act on agent threads  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A drawer of unsettled root sessions by project, those that need the user
;; first. Delegated children stay in their parent chat and can be
;; reached via a `parent:ID' filter. Settling moves a thread to the Settled
;; view and records it for undo. Harness transcripts count as settled.
;; On graphic displays the default drawer floats over the left edge of the
;; frame; opening a thread uses the underlying window.

;;; Code:
(require 'cl-lib)
(require 'romacs-menu-registry)
(require 'seq)
(require 'subr-x)
(require 'romacs-agent-board-card)
(require 'romacs-agent-board-view)
(require 'romacs-agent-session)
(require 'romacs-agent-settle)
(require 'romacs-agent-summary)
(require 'romacs-desktop-view)
(require 'romacs-key-hint)
(require 'romacs-list)
(require 'romacs-list-whole)
(require 'romacs-popup)

(declare-function romacs-agent-history-open "romacs-agent-history" (item &optional action))
(declare-function romacs-agent-history-resume "romacs-agent-history" (item &optional action))
(declare-function romacs-agent-log-settle-recorded "romacs-agent-log" (id &optional undo))

;;; Commands

(defvar-local romacs-agent-board--settled-undo nil "Stack of recently settled session ID lists for undo.")

(defun romacs-agent-board--acting ()
  "Refuse unless this editor acts on the sessions the board shows, drawn whole."
  (unless (and (not (eq romacs-agent-board--drawn-source 'drawing))
               (romacs-agent-log-source-commands-p (or romacs-agent-board--drawn-source romacs-agent-board-source)))
    (user-error "These sessions are another machine's: shown, not acted on from here")))

(defun romacs-agent-board--acknowledge (&optional window ids)
  "Accept WINDOW's row, with IDS only if this command removed one of them."
  (when-let* ((entry (assq (or window (selected-window)) romacs-agent-board--lost))
              ((or (not ids) (member (nth 2 entry) ids))))
    (setq romacs-agent-board--lost (delq entry romacs-agent-board--lost))))

(defun romacs-agent-board--select ()
  "Accept a deliberate move, even at the last row."
  (when-let* ((entry (assq (selected-window) romacs-agent-board--lost))
              ((or (memq this-command '(romacs-list-next romacs-list-previous))
                   (not (equal (cadr entry) (plist-get (romacs-list-row) :id))))))
    (romacs-agent-board--acknowledge)))

(defun romacs-agent-board--show-whole ()
  "Scroll to the entry a command moved to; a wheel leaves point be."
  (when (memq this-command '(romacs-list-next romacs-list-previous))
    (romacs-list-show-whole)))

(defun romacs-agent-board--selected-row ()
  "Require a deliberate selection if the previous row disappeared."
  (romacs-agent-board--select)
  (when (assq (selected-window) romacs-agent-board--lost)
    (user-error "That thread left the board. Move to a row or refresh to select it"))
  (romacs-list-row))

(defun romacs-agent-board-link ()
  "Cite a recorded thread, without loading its history."
  (when-let* (((eq (or romacs-agent-board--drawn-source romacs-agent-board-source) romacs-agent-log-local))
              (row (romacs-agent-board--selected-row))
              (summary (plist-get row :summary)))
    (cons (concat "agent:" (romacs-agent-summary-id summary))
          (romacs-agent-summary-title summary))))

(defun romacs-agent-board--session ()
  "The session on this item, to act on."
  (romacs-agent-board--acting)
  (romacs-agent-board--live (or (plist-get (romacs-agent-board--selected-row) :summary) (user-error "No thread on this line"))))

(defconst romacs-agent-board--here '(display-buffer-same-window)
  "Where what the board opens shows: in its window (or the user's, from a drawer).")

(defun romacs-agent-board--show-chat (session)
  "Show SESSION's chat."
  (romacs-agent-show session romacs-agent-board--here romacs-agent-board-source))

(defun romacs-agent-board--open-row (row)
  "Open ROW, a thread or transcript, or show or fold what it stands for."
  (pcase (plist-get row :kind)
    ((or 'section 'fold) (romacs-agent-board-toggle-fold))
    ('thread (romacs-agent-board--show-chat (romacs-agent-board--live (plist-get row :summary))))
    ('history (romacs-agent-history-open (plist-get row :item) romacs-agent-board--here))
    ('more (romacs-agent-board-history))))

(defun romacs-agent-board-open ()
  "Open the thread on this item, the transcript read-only, or expand
all transcripts.  A project's heading folds it, or shows it again."
  (interactive nil romacs-agent-board-mode)
  (romacs-agent-board--open-row (or (romacs-agent-board--selected-row) (user-error "Nothing on this line"))))

(defun romacs-agent-board--worker-waits-p (id root source)
  "Whether ID still asks under ROOT on SOURCE."
  (when-let* ((worker (romacs-agent-summary id source))
              ((memq (romacs-agent-summary-state-key worker) '(approval question))))
    (let ((parent (romacs-agent-summary-parent worker)) (seen (list id)))
      (while (and parent (not (equal parent root)) (not (member parent seen)))
        (push parent seen)
        (setq parent (when-let* ((summary (romacs-agent-summary parent source)))
                       (romacs-agent-summary-parent summary))))
      (equal parent root))))

(defun romacs-agent-board-open-worker ()
  "Open a worker waiting for you under this thread, without answering it."
  (interactive nil romacs-agent-board-mode)
  (let* ((row (romacs-agent-board--selected-row))
         (source romacs-agent-board-source)
         (asks (or (plist-get row :worker-asks) (user-error "No worker waiting for you")))
         (choices (mapcar (pcase-lambda (`(,_ ,id ,title)) (cons (format "%s  %s" (or title "") id) id)) asks))
         (id (if (cdr choices)
                 (cdr (assoc (completing-read "Waiting worker: " choices nil t) choices))
               (cdar choices)))
         (worker (and id (romacs-agent-board-source-live source id))))
    (unless (and worker (eq source romacs-agent-board--drawn-source) (eq source romacs-agent-board-source)
                 (romacs-agent-board--worker-waits-p id (plist-get row :id) source))
      (user-error "That worker is no longer waiting here"))
    (romacs-agent-board--show-chat worker)))

(defun romacs-agent-board-mouse-open (event)
  "Select and open the board item clicked by mouse EVENT."
  (interactive "e" romacs-agent-board-mode)
  (when (numberp (posn-point (event-start event)))
    (posn-set-point (event-start event))
    (when-let* ((bounds (romacs-list-row-bounds)))
      (goto-char (car bounds))
      (romacs-list-highlight)
      (romacs-agent-board--acknowledge)
      (romacs-agent-board-open))))

(defun romacs-agent-board--live (summary)
  "The session of SUMMARY as it is now, unless gone: then redraw the board."
  (or (romacs-agent-board-source-live romacs-agent-board-source (romacs-agent-summary-id summary))
      (progn (romacs-agent-board--redraw t)
             (user-error "That thread is gone: the board is drawn again"))))

(defun romacs-agent-board--shown-approval ()
  "Request on the detail line at point, only for a complete preview."
  (when-let* ((bounds (romacs-list-row-bounds)))
    (save-excursion
      (goto-char (car bounds))
      (forward-line 1)
      (when (< (point) (cdr bounds))
        (get-text-property (point) 'romacs-agent-board-approval)))))

(defun romacs-agent-board-approve ()
  "Allow the pending tool call if shown in full, else open its chat.
Questions and calls that arrived since the row was drawn open there too."
  (interactive nil romacs-agent-board-mode)
  (let* ((session (romacs-agent-board--session))
         (key (plist-get (romacs-list-row) :key))
         (asks (romacs-agent-asks session))
         (tool (car (seq-difference asks (romacs-agent-questions session))))
         (shown (romacs-agent-board--shown-approval)))
    (cond ((and tool (eq key 'approval) (equal (car shown) tool)
                (equal shown (plist-get (romacs-agent-driver-state session) :ask-says)))
           (romacs-agent-respond session tool t nil 'user))
          ((or asks (eq key 'question)) (romacs-agent-board--show-chat session))
          (t (user-error "%s waits on no approval" (romacs-agent-title session))))))

(defun romacs-agent-board-interrupt ()
  "Interrupt this thread's turn."
  (interactive nil romacs-agent-board-mode)
  (romacs-agent-interrupt (romacs-agent-board--session)))

(defun romacs-agent-board-stop ()
  "Stop this thread's harness."
  (interactive nil romacs-agent-board-mode)
  (let ((session (romacs-agent-board--session)))
    (when (yes-or-no-p (romacs-icons-question 'agent (format "Stop %s? " (romacs-agent-title session))))
      (romacs-agent-stop session))))

(defun romacs-agent-board-resume ()
  "Resume this thread, or go on with this transcript as a thread."
  (interactive nil romacs-agent-board-mode)
  (romacs-agent-board--acting)
  (let ((row (romacs-agent-board--selected-row)))
    (if (eq (plist-get row :kind) 'history)
        (romacs-agent-history-resume (plist-get row :item) romacs-agent-board--here)
      (romacs-agent-resume (romacs-agent-board--session)))))

(defun romacs-agent-board--live-workers-p (summary)
  "Whether SUMMARY has any delegated worker still live."
  (> (romacs-agent-summary-count summary :threads) 0))

(defun romacs-agent-board-settle ()
  "Hide this thread in Settled or restore it.  Keep unfinished drafts open."
  (interactive nil romacs-agent-board-mode)
  (romacs-agent-board--acting)
  (let* ((win (selected-window))
         (row (romacs-agent-board--selected-row))
         (summary (or (plist-get row :summary) (user-error "No thread on this line")))
         (id (romacs-agent-summary-id summary))
         (was-settled (eq (plist-get row :key) 'settled)))
    (unless (romacs-agent-log-settle-recorded id was-settled) (user-error "That thread is gone"))
    (unless was-settled
      (push (list id) romacs-agent-board--settled-undo))
    (romacs-agent-board--redraw t)
    (romacs-agent-board--acknowledge win (list id))
    (unless was-settled
      (if (romacs-agent-board--live-workers-p summary)
          (message "Delegated tasks are still at work. Their results will wait until you bring this thread back.")
        (message "%s" (romacs-key-hint "Settled (\\[romacs-agent-board-undo-settle] to undo)"))))))

(defun romacs-agent-board-undo-settle ()
  "Restore the most recently settled thread or batch on this board."
  (interactive nil romacs-agent-board-mode)
  (romacs-agent-board--acting)
  (unless romacs-agent-board--settled-undo
    (user-error "Nothing to undo"))
  (let* ((ids (pop romacs-agent-board--settled-undo))
         (restored (cl-remove-if-not (lambda (id) (romacs-agent-settle-recorded id t)) ids)))
    (unless restored
      (user-error "That thread is gone"))
    (romacs-agent-board--redraw t)
    (romacs-list-goto (car restored))
    (romacs-list-highlight)
    (message "Restored %d thread%s" (length restored) (if (cdr restored) "s" ""))))

(declare-function romacs-agent-adopt "romacs-agent-delegate" (child parent &optional steal))
(declare-function romacs-agent-read-adoption "romacs-agent-delegate" (&optional child))

(defun romacs-agent-board-adopt ()
  "Move this thread under another thread, read, as its parent
\(`romacs-agent-adopt')."
  (interactive nil romacs-agent-board-mode)
  (let ((id (romacs-agent-id (romacs-agent-board--session))))
    (apply #'romacs-agent-adopt (romacs-agent-read-adoption id))
    (romacs-agent-board--redraw t)
    (romacs-agent-board--acknowledge nil (list id))))

(defun romacs-agent-board--finished-p (shown &optional above)
  "Whether SHOWN and its descendants can retire now.
Check the same turn after reading the children, which can wait.
ABOVE holds ancestor IDs to guard against cycles."
  (let ((id (romacs-agent-summary-id shown)))
    (ignore-error romacs-agent-store-unread
      (and (not (member id above))
           (cl-every (lambda (child) (romacs-agent-board--finished-p child (cons id above)))
                     (romacs-agent-summaries-under id))
           (when-let* ((now (romacs-agent-summary id))
                       (key (romacs-agent-summary-state-key now)))
             (and (equal (romacs-agent-summary-parent now) (romacs-agent-summary-parent shown))
                  (eql (romacs-agent-summary-input-seq now) (romacs-agent-summary-input-seq shown))
                  (eql (romacs-agent-summary-done-seq now) (romacs-agent-summary-done-seq shown))
                  (or (memq key romacs-agent-board--over-keys) (and above (eq key 'settled)))
                  (not (memq (romacs-agent-summary-state now) '(unstarted starting running waiting-approval)))
                  (not (romacs-agent-summary-limited now))
                  (not (romacs-agent-summary-undelivered now))
                  (if-let* ((live (romacs-agent-loaded id)))
                      (and (romacs-agent--read-through-p live)
                           (not (romacs-agent-settle--work-p live))
                           (not (romacs-agent-settle--pending-requests-p live)))
                    (not (or (romacs-agent-summary-resume-at now) (romacs-agent-summary-pending-selection now)
                             (romacs-agent-tools--waits now) (romacs-agent-tools--asks-user-p now)
                             (and (romacs-agent-summary-parent now)
                                  (romacs-agent-store-row-owed-p (romacs-agent-index-one id))))))))))))

(defun romacs-agent-board-settle-finished ()
  "Settle the view's finished threads, folded ones too, once confirmed."
  (interactive nil romacs-agent-board-mode)
  (romacs-agent-board--acting)
  (let ((finished (cl-loop for row in romacs-agent-board--rows
                           for summary = (plist-get row :summary)
                           when (and (romacs-agent-board--looks-finished-p row)
                                     (romacs-agent-board--finished-p summary))
                           collect summary))
        changed)
    (when (or (null finished)
              (y-or-n-p (format "Settle %d finished thread%s? " (length finished) (if (cdr finished) "s" ""))))
      (unwind-protect
          (dolist (summary finished)
            (let ((id (romacs-agent-summary-id summary)))
              (when (and (romacs-agent-board--finished-p summary)
                         (romacs-agent-log-settle-recorded id))
                (push id changed))))
        (when changed (push (reverse changed) romacs-agent-board--settled-undo)))
      (romacs-agent-board--redraw t)
      (if (not changed) (message "No finished threads to settle")
        (romacs-agent-board--acknowledge nil changed)
        (message "%s" (romacs-key-hint
                       (format "Settled %d thread%s (\\[romacs-agent-board-undo-settle] to undo)"
                               (length changed) (if (cdr changed) "s" ""))))))))

(defun romacs-agent-board-new (&optional source)
  "Start a new thread on SOURCE, offering this item's project directory."
  (interactive (list (romacs-agent-board--read-machine)) romacs-agent-board-mode)
  (let* ((source (or source romacs-agent-board-source))
         (row (romacs-list-row))
         (shown (or romacs-agent-board--drawn-source romacs-agent-board-source))
         (cwd (and (eq source shown)
                   (cond ((plist-get row :summary) (romacs-agent-summary-cwd (plist-get row :summary)))
                         ((plist-get row :item) (plist-get (plist-get row :item) :cwd))
                         ((plist-get row :cwd) (expand-file-name (plist-get row :cwd)))))))
    (romacs-agent-board-source-new source cwd)))

(declare-function romacs-agent-remote--hosts "romacs-agent-remote-connection" ())
(declare-function romacs-agent-remote-source "romacs-agent-remote-connection" (name))

(defun romacs-agent-board--read-machine (&optional prompt)
  "Read a machine source with PROMPT, choosing local when alone."
  (let* ((board (or romacs-agent-board--drawn-source romacs-agent-board-source))
         (shown (and (not (eq board 'drawing)) (romacs-agent-board-source-machine board))))
    (if (not (or shown (romacs-agent-machines-other) (bound-and-true-p romacs-agent-remote-hosts)))
        romacs-agent-log-local
      (require 'romacs-agent-remote)
      (let* ((here (or (car (romacs-agent-machine-here)) (system-name)))
             (others (mapcar #'car (romacs-agent-remote--hosts)))
             (names (delete-dups (append (list here) (and shown (list shown)) others nil)))
             (name (romacs-agent--read-ordered (or prompt "Run on machine: ") names nil nil t nil nil (or shown here))))
        (cond ((equal name here) romacs-agent-log-local)
              ((and (equal name shown) (not (member name others))) board)
              (t (romacs-agent-remote-source name)))))))

(cl-defgeneric romacs-agent-board-source-new (source cwd)
  "Start a session where SOURCE's sessions run, in directory CWD offered.")

(defun romacs-agent-board--show-view (&optional listing-changed)
  "Draw the board's view, just chosen; LISTING-CHANGED is as in
`romacs-agent-board--redraw'."
  (unless (romacs-desktop-view-supersede)
    (setq romacs-agent-board--wanted nil)
    (romacs-agent-board--redraw listing-changed)
    (when (romacs-agent-board--skip-heading) (romacs-list-highlight))
    (romacs-agent-board--acknowledge)))

(defun romacs-agent-board-filter ()
  "Show only threads whose title, project, provider, or model match every word.
A parent:ID term matches threads directly delegated by session ID."
  (interactive nil romacs-agent-board-mode)
  (let ((board (current-buffer)) (before romacs-agent-board--words))
    (cl-flet ((filter (text)
                (with-current-buffer board
                  (setq romacs-agent-board--words (split-string text nil t))
                  (romacs-agent-board--show-view))))
      (condition-case nil
          (filter (minibuffer-with-setup-hook
                      (lambda ()
                        (add-hook 'after-change-functions
                                  (lambda (&rest _) (when (buffer-live-p board) (filter (minibuffer-contents-no-properties))))
                                  nil t))
                    (read-from-minibuffer "Filter: " (string-join before " "))))
        (quit (filter (string-join before " ")))))))

(defun romacs-agent-board-narrow-project ()
  "Show only the threads of this item's project, or all of them again."
  (interactive nil romacs-agent-board-mode)
  (let ((row (romacs-list-row)))
    (setq romacs-agent-board--project
          (unless romacs-agent-board--project
            (or (romacs-agent-board--project-of row) (user-error "No project on this line"))))
    (romacs-agent-board--show-view)
    (or (romacs-list-goto (plist-get row :id)) (romacs-list-goto (romacs-agent-board--first-thread)))
    (romacs-list-highlight)))

;;; Projects

(defun romacs-agent-board--stop-p (row)
  "Whether motion stops on ROW: not on the heading of what shows under it."
  (not (romacs-agent-board--heading-p row)))

(defun romacs-agent-board--skip-heading ()
  "Leave point on an entry when a change of view exposes a heading."
  (when (romacs-agent-board--heading-p (romacs-list-row)) (romacs-list-next)))

(defun romacs-agent-board-first ()
  "Move to the first entry on the board."
  (interactive nil romacs-agent-board-mode)
  (unless (region-active-p) (push-mark))
  (goto-char (point-min))
  (romacs-agent-board--skip-heading))

(defun romacs-agent-board-last ()
  "Move to the last entry on the board."
  (interactive nil romacs-agent-board-mode)
  (unless (region-active-p) (push-mark))
  (goto-char (point-max))
  (romacs-list-previous))

(defun romacs-agent-board-toggle-fold ()
  "Fold this item's project, or show it again; on the row of the finished
threads it folds, show those, or fewer again."
  (interactive nil romacs-agent-board-mode)
  (let* ((row (romacs-list-row)) (section (plist-get row :section)) (rest (eq (plist-get row :kind) 'fold))
         (was (cdr (assoc section romacs-agent-board--folds)))
         (next (pcase was ('closed nil) ('open (unless rest 'closed)) (_ (if rest 'open 'closed))))
         (shown (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows))))
    (unless (and section (not (or romacs-agent-board--settled romacs-agent-board--project)))
      (user-error "No project on this line"))
    (when romacs-agent-board--words (user-error "A filter shows all it finds"))
    (setf (alist-get section romacs-agent-board--folds nil t #'equal) next)
    (romacs-agent-board--redraw)
    (romacs-list-goto
     (or (and rest (eq next 'open)
              (cl-find-if-not (lambda (id) (member id shown))
                              (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows))))
         (and rest (cons 'fold section))
         (cons 'section section)))
    (romacs-agent-board--skip-heading)
    ;; Here, as RET and a click fold too.
    (romacs-list-show-whole)
    (romacs-list-highlight)
    (romacs-agent-board--acknowledge)))

(defun romacs-agent-board-next-project (&optional n)
  "Move to the first thread of the Nth next project (previous, N negative),
or to the heading of a folded one."
  (interactive "p" romacs-agent-board-mode)
  (let* ((n (or n 1)) (rows (romacs-list-shown-rows))
         (starts (cl-loop for (row next) on rows when (eq (plist-get row :kind) 'section)
                          collect (if (romacs-agent-board--heading-p row) next row)))
         (at (romacs-list-row))
         ;; A click can put point on a heading: it stands for its first thread.
         (at (if (and at (romacs-agent-board--heading-p at)) (cadr (memq at rows)) at))
         (rest (cdr (memq at (if (< n 0) (reverse rows) rows))))
         (to (seq-filter (lambda (row) (memq row starts)) rest)))
    (when to
      (romacs-list-goto (plist-get (nth (1- (min (abs n) (length to))) to) :id))
      (romacs-list-show-whole 3)
      (romacs-list-highlight))))

(defun romacs-agent-board-previous-project (&optional n)
  "Move to the first thread of this project, or of the Nth previous one."
  (interactive "p" romacs-agent-board-mode)
  (romacs-agent-board-next-project (- (or n 1))))

(defun romacs-agent-board-toggle-settled ()
  "Switch between the active todo inbox and the Settled view."
  (interactive nil romacs-agent-board-mode)
  (setq romacs-agent-board--settled (not romacs-agent-board--settled)
        romacs-agent-board--window-size nil romacs-agent-board--history-stale t)
  (romacs-agent-board--show-view t)
  (goto-char (point-min))
  (romacs-agent-board--skip-heading)
  (dolist (win (romacs-list-windows (current-buffer)))
    (romacs-agent-board--top win))
  (romacs-list-highlight))

(defun romacs-agent-board-history ()
  "Show every transcript in Settled, or toggle back to the newest slice."
  (interactive nil romacs-agent-board-mode)
  (if romacs-agent-board--settled
      (setq romacs-agent-board--all-history (not romacs-agent-board--all-history))
    (setq romacs-agent-board--settled t romacs-agent-board--all-history t))
  (setq romacs-agent-board--history-stale t)
  (romacs-agent-board--show-view t))

(defun romacs-agent-board--start-over ()
  "Have the next paint list the view from its first window, sorted anew, as
the store is now; what must be looked for, and the transcripts, are read
after it."
  (setq romacs-agent-board--window-size nil romacs-agent-board--order nil
        romacs-agent-board--history-stale t romacs-agent-board--listing nil
        romacs-agent-board--wanted nil)
  ;; A project's sessions may have recorded other directories since.
  (pcase romacs-agent-board--project
    (`(,directory ,label . ,recorded)
     (setq romacs-agent-board--project
           (cl-list* directory label (seq-union recorded (romacs-agent-board--directories (car recorded)))))))
  (romacs-agent-board--compare))

(defun romacs-agent-board--revert (&rest _)
  "Draw the board again, as the store is now (`romacs-agent-board--start-over')."
  (unless (romacs-desktop-view-refill)
    (romacs-agent-board--acknowledge)
    (romacs-agent-project-forget)
    (romacs-agent-board--start-over)
    (romacs-agent-board--redraw t)
    (romacs-agent-board--catch-up)))

(defun romacs-agent-board-close ()
  "Close the agent board drawer or window."
  (interactive nil romacs-agent-board-mode)
  (if (or (romacs-popup-drawer-p romacs-agent-board--name)
          (eq (frame-parameter nil 'romacs-popup-kind) 'drawer))
      (romacs-popup-dismiss romacs-agent-board--name)
    (quit-window)))

;;; Scrolling

(defvar-local romacs-agent-board--growing nil "Non-nil while auto-growing the board window.")
(defconst romacs-agent-board--scroll-margin 8
  "Lines from the end of the board at which the next window loads automatically.")

(defun romacs-agent-board--near-end-p (pos)
  "Whether buffer position POS is near `point-max' for auto-growing the window."
  (let* ((total (count-lines (point-min) (point-max)))
         (margin (min romacs-agent-board--scroll-margin (max 2 (/ total 3)))))
    (<= (count-lines pos (point-max)) margin)))

(defun romacs-agent-board--maybe-grow (&optional window start)
  "Load the next board window when point or WINDOW nears the end of loaded rows."
  (when (and (not romacs-agent-board--growing)
             (> romacs-agent-board--more-sessions 0)
             (not (romacs-agent-board--full-needed-p romacs-agent-board-source))
             (if window
                 (and (> start (point-min))
                      (romacs-agent-board--near-end-p (window-end window t)))
               (and (not (memq this-command '(romacs-agents revert-buffer)))
                    ;; Moving at the only row there is asks for more too.
                    (or (> (point) (point-min)) (memq this-command '(romacs-list-next romacs-agent-board-next-project)))
                    (romacs-agent-board--near-end-p (point)))))
    (let ((romacs-agent-board--growing t)
          (base (or romacs-agent-board--window-size romacs-agent-board-window-limit)))
      (setq romacs-agent-board--window-size (* 2 (max base 1)))
      (romacs-list-keep-selection #'romacs-agent-board--redraw))))

;;; Command hints

(defun romacs-agent-board--footer-specs (row)
  "Prioritized (COMMAND . LABEL) hints for ROW."
  (let ((kind (plist-get row :kind))
        (key (plist-get row :key))
        (hist-label (if romacs-agent-board--all-history "recent" "all")))
    (if romacs-agent-board--settled
        (delq nil
              (list (when (memq kind '(thread history)) '(romacs-agent-board-open . "open"))
                    (when (eq kind 'thread) '(romacs-agent-board-settle . "restore"))
                    (when (eq kind 'history) '(romacs-agent-board-resume . "resume"))
                    (cons 'romacs-agent-board-history hist-label)
                    '(romacs-agent-board-toggle-settled . "inbox")))
      (delq nil
            ;; What every thread has comes first, to stay in its place as
            ;; point moves.
            (list (pcase kind
                    ('nil nil)
                    ('section (cons 'romacs-agent-board-open (if (plist-get row :closed) "unfold" "fold")))
                    ('fold (cons 'romacs-agent-board-open (if (zerop (plist-get row :count)) "hide" "show")))
                    (_ '(romacs-agent-board-open . "open")))
                  (pcase kind
                    ('thread '(romacs-agent-board-settle . "settle"))
                    ((or 'section 'fold) '(romacs-agent-board-filter . "filter")))
                  (pcase key
                    ('approval (cons 'romacs-agent-board-approve
                                     (if (romacs-agent-board--shown-approval) "approve" "review")))
                    ('question '(romacs-agent-board-approve . "answer")))
                  (when (plist-get row :worker-asks) '(romacs-agent-board-open-worker . "worker"))
                  (when romacs-agent-board--project '(romacs-agent-board-narrow-project . "all"))
                  (unless romacs-agent-board--project '(romacs-agent-board-narrow-project . "project"))
                  (when romacs-agent-board--has-finished
                    '(romacs-agent-board-settle-finished . "settle finished"))
                  '(romacs-agent-board-toggle-settled . "settled")
                  (when romacs-agent-board--settled-undo '(romacs-agent-board-undo-settle . "undo"))
                  (unless (memq kind '(section fold)) '(romacs-agent-board-filter . "filter"))
                  '(romacs-agent-board-new . "new"))))))

(defun romacs-agent-board--footer-string (width row)
  "Pinned 1-line footer WIDTH columns wide for ROW: what can be done with
it, and how full the thread's context is."
  (let* ((specs (romacs-agent-board--footer-specs row))
         (close (unless row (romacs-key-hints '((romacs-agent-board-close . "close")) 'romacs-popup-also)))
         (limit (max 8 (- width 3 (if close (string-width close) 0))))
         ;; Drop settle before the response to a request when all three
         ;; bindings won't fit.  Keep the usual positions otherwise.
         (compact (and (eq (car-safe (nth 2 specs)) 'romacs-agent-board-approve)
                       (> (string-width (romacs-key-hints (seq-take specs 3) nil nil "  ")) limit)))
         (left (romacs-key-hints (if compact (cons (car specs) (cddr specs)) specs) 'romacs-ui-card-note limit "  "))
         ;; Context only takes space left over by whole key hints.
         (right (when-let* (((and (eq (plist-get row :kind) 'thread) (not compact)))
                            (context (romacs-agent-board-context row))
                            (label (concat "ctx " context))
                            ((<= (+ (string-width left) (length label)) limit)))
                  (propertize label 'face 'romacs-popup-also))))
    (romacs-agent-board--band (concat " " left) (or right close "") width)))

(defun romacs-agent-board--footer ()
  "Cached pinned bottom footer for the board's `mode-line-format'."
  (let* ((row (romacs-list-row))
         (width (or romacs-list-drawn-width 55))
         (undo (and romacs-agent-board--settled-undo t))
         (key (list (romacs-key-hint-generation) romacs-agent-board--settled
                    romacs-agent-board--project romacs-agent-board--all-history undo
                    (plist-get row :kind) (plist-get row :key) (plist-get row :id) (plist-get row :closed)
                    (plist-get row :summary)
                    (and (plist-get row :worker-asks) t) width)))
    (unless (equal key (car romacs-agent-board--footer-cache))
      (setq romacs-agent-board--footer-cache
            (cons key (romacs-agent-board--footer-string width row))))
    (cdr romacs-agent-board--footer-cache)))

;;; Mode and drawer

(defvar-keymap romacs-agent-board-mode-map
  :doc "Keys of the agent board, besides `special-mode''s."
  :parent romacs-list-mode-map
  "<remap> <beginning-of-buffer>" #'romacs-agent-board-first
  "<remap> <end-of-buffer>" #'romacs-agent-board-last
  "RET" #'romacs-agent-board-open "c" #'romacs-agent-board-new
  "w" #'romacs-agent-board-open-worker
  "a" #'romacs-agent-board-approve "A" #'romacs-agent-board-adopt
  "i" #'romacs-agent-board-interrupt "k" #'romacs-agent-board-stop
  "r" #'romacs-agent-board-resume "h" #'romacs-agent-board-history
  "s" #'romacs-agent-board-settle "S" #'romacs-agent-board-settle-finished
  "u" #'romacs-agent-board-undo-settle "/" #'romacs-agent-board-filter
  "." #'romacs-agent-board-narrow-project
  "TAB" #'romacs-agent-board-toggle-fold
  "M-n" #'romacs-agent-board-next-project "M-p" #'romacs-agent-board-previous-project
  "M-RET" #'romacs-agent-board-toggle-settled
  "q" #'romacs-agent-board-close
  "<escape>" #'romacs-agent-board-close "C-g" #'romacs-agent-board-close
  "C-x M-l" #'romacs-link-copy "C-x M-b" #'romacs-link-backlinks
  "C-x C-a a" #'romacs-agent-board-close
  "<down-mouse-1>" #'ignore "<mouse-1>" #'romacs-agent-board-mouse-open)

(put 'romacs-agent-board-close :advertised-binding [?q])

;; The drawer only keeps taking keys for events bound in its own map.
(dolist (wheel '("wheel-up" "wheel-down" "mouse-4" "mouse-5"))
  (dolist (prefix '("" "double-" "triple-"))
    (keymap-set romacs-agent-board-mode-map (concat "<" prefix wheel ">") #'mwheel-scroll)))

(romacs-mode-menu-annotate-default romacs-agent-board-mode-map
  :description "Agents" :exit-key "C-g"
  :group "Sessions" romacs-agent-board-open "Open" romacs-agent-board-new "New session"
  romacs-agent-board-resume "Resume" romacs-agent-board-history "History"
  :group "Running" romacs-agent-board-open-worker "Open waiting worker"
  romacs-agent-board-approve "Approve" romacs-agent-board-adopt "Adopt"
  romacs-agent-board-interrupt "Interrupt" romacs-agent-board-stop "Stop"
  :group "Settle" romacs-agent-board-settle "Settle session"
  romacs-agent-board-settle-finished "Settle finished" romacs-agent-board-undo-settle "Undo settle"
  :group "Links" romacs-link-copy "Copy link" romacs-link-backlinks "Backlinks"
  :group "Board" romacs-agent-board-filter "Filter"
  romacs-agent-board-toggle-settled "Show active or settled"
  :group "Projects" romacs-agent-board-next-project "Next" romacs-agent-board-previous-project "Previous"
  romacs-agent-board-toggle-fold "Fold or show" romacs-agent-board-narrow-project "This one alone, or all")
(define-derived-mode romacs-agent-board-mode romacs-list-mode "Agents"
  "The agent board: every unsettled thread by project, what needs you first.
\\{romacs-agent-board-mode-map}"
  :interactive nil
  (setq-local cursor-type nil
              romacs-agent-link-function #'romacs-agent-board-link
              desktop-save-buffer #'romacs-desktop-view-save
              revert-buffer-function #'romacs-agent-board--revert
              mode-line-format '((:eval (romacs-agent-board--footer)))
              romacs-list-multiline t
              romacs-list-selection-box #'romacs-agent-board--selected-box
              romacs-list-redraw-function #'romacs-agent-board--redraw
              romacs-list-line-function #'romacs-agent-board--line
              romacs-list-empty-function #'romacs-agent-board--empty
              romacs-list-empty-mark t
              romacs-list-stop-function #'romacs-agent-board--stop-p
              romacs-list-live-function #'romacs-agent-board--live-p
              romacs-list-fresh-function #'romacs-agent-board--fresh
              romacs-floater-row-function (lambda (at) (car (romacs-list-row-bounds at))))
  (add-hook 'pre-command-hook #'romacs-agent-board--key-pressed nil t)
  (add-hook 'post-command-hook #'romacs-agent-board--select nil t)
  (add-hook 'post-command-hook #'romacs-agent-board--show-whole nil t)
  (add-hook 'post-command-hook #'romacs-agent-board--maybe-grow nil t)
  (add-hook 'post-command-hook #'romacs-agent-board-card-follow nil t)
  (add-hook 'window-scroll-functions #'romacs-agent-board--maybe-grow nil t)
  (add-hook 'change-major-mode-hook #'romacs-agent-board--know-stop nil t)
  (add-hook 'kill-buffer-hook #'romacs-agent-board--know-stop nil t)
  (add-hook 'kill-buffer-hook #'romacs-agent-board-card-hide nil t)
  (add-hook 'change-major-mode-hook #'romacs-agent-board--order-stop nil t)
  (add-hook 'kill-buffer-hook #'romacs-agent-board--order-stop nil t))

;;; Across a restart

(defun romacs-agent-board--recipe ()
  "This editor's board as saved: its view, window and row at point.
Another machine's is not: its connection is gone."
  (when (romacs-agent-log-local-source-p romacs-agent-board-source)
    `(board :window ,romacs-agent-board--window-size
            :row ,(romacs-agent-board--row-id)
            :settled ,romacs-agent-board--settled :words ,romacs-agent-board--words
            :only ,romacs-agent-board--project :folds ,romacs-agent-board--folds
            :all-history ,romacs-agent-board--all-history)))

(defun romacs-agent-board--restore (_what how)
  "Fill the board as HOW says, then know what others recorded."
  (require 'romacs-agent-board)
  (setq romacs-agent-board--project (plist-get how :only))
  (romacs-agent-board--start-over)
  (setq romacs-agent-board--settled (plist-get how :settled)
        romacs-agent-board--words (plist-get how :words)
        romacs-agent-board--folds (plist-get how :folds)
        romacs-agent-board--all-history (plist-get how :all-history)
        romacs-agent-board--window-size (plist-get how :window))
  (romacs-agent-board--render (current-buffer))
  (romacs-agent-board--await (plist-get how :row))
  (romacs-desktop-view-settle)
  (romacs-agent-board--catch-up))

(romacs-desktop-view-define 'romacs-agent-board-mode
  :save #'romacs-agent-board--recipe
  :fill #'romacs-agent-board--restore
  :refresh #'revert-buffer)

;;; Showing it

(defun romacs-agent-board--buffer ()
  "Return the board buffer, creating and initializing it if needed."
  (or (get-buffer romacs-agent-board--name)
      (with-current-buffer (get-buffer-create romacs-agent-board--name)
        (romacs-agent-board-mode)
        (current-buffer))))

(defun romacs-agent-board--use-drawer-p ()
  "Whether `romacs-agents' should default to the floating glass side drawer."
  (and (eq romacs-agent-board-display 'drawer)
       (display-graphic-p)
       (not noninteractive)))

(defun romacs-agent-board--show ()
  "Show or refresh the agent board without toggling an open drawer closed.
It paints from the sessions known, keeping rows still drawn, then loads
those recorded by others that want it."
  (unless (romacs-agent-board--now-p) (romacs-agent-know-sessions))
  (let* ((buffer (romacs-agent-board--buffer))
         (drawer (romacs-agent-board--use-drawer-p))
         (action (if drawer
                     `((romacs-popup-drawer-display-buffer)
                       (side . ,romacs-agent-board-drawer-side)
                       (window-width . ,romacs-agent-board-drawer-width)
                       (footer . t))
                   '(display-buffer-same-window)))
         (window (display-buffer buffer action)))
    (with-current-buffer buffer
      (unless (romacs-desktop-view-refill)
        (romacs-agent-board--start-over)
        (romacs-agent-board--render buffer nil t)
        (when window
          (romacs-agent-board--top window)
          (unless (and (not (assq window romacs-agent-board--lost))
                       (romacs-agent-board--stop-p (get-text-property (window-point window) 'romacs-list-row))
                       (romacs-agent-board--fits-p window))
            (with-selected-window window
              (goto-char (point-min))
              (romacs-agent-board--skip-heading)
              (romacs-agent-board--show-entry window))
            (romacs-list-highlight)))
        (romacs-agent-board--catch-up))
      (when window (romacs-agent-board--acknowledge window)))
    (when window
      (romacs-agent-board-card-follow)
      (unless (frame-parameter (window-frame window) 'no-accept-focus)
        (unless (eq (window-frame window) (selected-frame)) (select-frame-set-input-focus (window-frame window)))
        (select-window window)))))

;;;###autoload
(defun romacs-agents ()
  "Show the agent board: all unsettled sessions, by project.
On graphic displays, opens as a floating glass side drawer by default
\(`romacs-agent-board-display'); calling it while the drawer is open
closes it.  A `display-buffer-alist' entry for `*romacs-agents*' overrides
the placement.  Its keys act on the selected thread.
\\{romacs-agent-board-mode-map}"
  (interactive)
  (if (romacs-popup-drawer-p romacs-agent-board--name)
      (romacs-popup-dismiss romacs-agent-board--name)
    (romacs-agent-board--show)))

(provide 'romacs-agent-board-mode)

;; Open the board through its entry point to install the local actions and hooks.
;; Local Variables:
;; generated-autoload-load-name: "romacs-agent-board"
;; End:
;;; romacs-agent-board-mode.el ends here
