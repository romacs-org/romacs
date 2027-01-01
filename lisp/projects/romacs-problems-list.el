;;; romacs-problems-list.el --- Navigate problems and list them by buffer or project  -*- lexical-binding: t; -*-

;; Copyright (C) 2003-2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Lists the problems of a buffer or project and moves between them.  A
;; shown project list is rebuilt once per burst of reports.
;; Adapted from GNU flymake.el.

;;; Code:

(require 'romacs-problems-check)
(require 'project)
(require 'tabulated-list)

(defvar flymake-wrap-around)

(defun romacs-problems--target (n filter)
  "The Nth mark matching FILTER from point, counting backwards for negative N."
  (let* ((order (if (< n 0) #'> #'<))
         (levels (mapcar #'romacs-problems--severity filter))
         (marks (cl-loop for mark in (overlays-in (point-min) (point-max))
                         for problem = (overlay-get mark 'flymake-diagnostic)
                         when (and problem
                                   (or (null levels)
                                       (memq (romacs-problems--severity (romacs-problem-type problem)) levels)))
                         collect mark)))
    (when marks
      (setq marks (cl-sort marks order :key #'overlay-start))
      (let* ((skip (cl-loop for mark in marks
                            until (funcall order (point) (overlay-start mark)) count t))
             (index (+ skip (max 0 (1- (abs n))))))
        (nth (if flymake-wrap-around (% index (length marks)) index) marks)))))

(defun romacs-problems-goto-next-error (&optional n filter interactive)
  "Visit the Nth next problem of a severity in FILTER, or any if nil.
With a prefix, limit to errors and warnings.  See `flymake-wrap-around'."
  (interactive (list 1 (and current-prefix-arg '(:error :warning)) t))
  (let ((target (romacs-problems--target (or n 1) filter)))
    (cond (target
           (goto-char (overlay-start target))
           (when interactive
             (message "%s" (funcall (overlay-get target 'help-echo) (selected-window) target (point)))))
          (interactive
           (user-error "No more Flymake diagnostics%s"
                       (if filter (format " of %s severity" (mapconcat #'symbol-name filter ", ")) ""))))))

(defun romacs-problems-goto-prev-error (&optional n filter interactive)
  "Visit the Nth previous problem of a severity in FILTER, or any if nil.
With a prefix, limit to errors and warnings.  See `flymake-wrap-around'."
  (interactive (list 1 (and current-prefix-arg '(:error :warning)) t))
  (romacs-problems-goto-next-error (- (or n 1)) filter interactive))

(defvar-local flymake-current-diagnostic-line 0
  "The line of the most recently focused diagnostic in a diagnostics buffer.")

(defvar-local romacs-problems--source-buffer nil)

(defvar-local romacs-problems--listed nil
  "What a listing's rows are of: from their ids, plists of `:diagnostic',
`:line', `:col' and `:severity'.")

(defun romacs-problems--listed (id property)
  "PROPERTY of the diagnostic whose row in this listing is named ID."
  (and romacs-problems--listed (plist-get (gethash id romacs-problems--listed) property)))

(defvar flymake-diagnostics-buffer-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map (kbd "RET") #'flymake-goto-diagnostic)
    (define-key map (kbd "SPC") #'flymake-show-diagnostic)
    (define-key map (kbd "C-o") #'flymake-show-diagnostic)
    (define-key map (kbd "C-m") #'flymake-goto-diagnostic)
    (when (fboundp 'next-error-this-buffer-no-select)
      (define-key map (kbd "n") #'next-error-this-buffer-no-select))
    (when (fboundp 'previous-error-this-buffer-no-select)
     (define-key map (kbd "p") #'previous-error-this-buffer-no-select))
    map))

(defvar-local romacs-problems--list-refresh nil
  "Nil for current rows, t for stale rows, or the pending refresh timer.
During a rebuild this is `reading', then `again' if a new report arrives.")

(defun romacs-problems--cancel-list-refresh (&optional next)
  "Cancel a queued refresh and set the list state to NEXT."
  (when (timerp romacs-problems--list-refresh)
    (cancel-timer romacs-problems--list-refresh))
  (setq romacs-problems--list-refresh next))

(defun romacs-problems--queue-list-refresh ()
  "Queue one refresh when shown, otherwise wait for display or use."
  (setq romacs-problems--list-refresh
        (if (get-buffer-window (current-buffer) t)
            (run-at-time 0 nil #'romacs-problems--refresh-visible (current-buffer))
          t)))

(defun romacs-problems--revert-project (&rest _)
  "Keep changes pending through both reading and printing project rows."
  (romacs-problems--cancel-list-refresh 'reading)
  (let (done)
    (unwind-protect
        (prog1 (tabulated-list-revert) (setq done t))
      (pcase romacs-problems--list-refresh
        ('reading (setq romacs-problems--list-refresh (not done)))
        ('again (romacs-problems--queue-list-refresh))))))

(defun romacs-problems--ensure-list (&optional window)
  "Read pending changes before use or when WINDOW starts showing this list.
Both the outgoing and incoming buffers receive a window change."
  (when (and romacs-problems--list-refresh
             (not (memq romacs-problems--list-refresh '(reading again)))
             (or (not window) (and (window-live-p window) (eq (window-buffer window) (current-buffer)))))
    (revert-buffer)))

(defun romacs-problems--before-list-command ()
  "Report a failed refresh without losing the pre-command hook."
  (condition-case err
      (romacs-problems--ensure-list)
    ((error quit) (message "Cannot update problem list: %s" (error-message-string err)))))

(defun romacs-problems--refresh-visible (listing)
  "Refresh LISTING after a burst unless it has since been hidden."
  (when (buffer-live-p listing)
    (with-current-buffer listing
      (setq romacs-problems--list-refresh t)
      (when (get-buffer-window listing t)
        (romacs-problems--ensure-list)))))

(defun romacs-problems-show-diagnostic (pos &optional other-window)
  "Preview the source of the problem listed at POS."
  (interactive (list (point) t))
  (let ((at-point (= pos (point))))
    (romacs-problems--ensure-list)
    (when at-point (setq pos (point))))
  (let* ((listing (current-buffer))
         (problem (or (romacs-problems--listed (tabulated-list-get-id pos) :diagnostic)
                      (user-error "Nothing at point")))
         (mark (romacs-problem-overlay problem))
         (live (and mark (overlay-buffer mark)))
         (locus (romacs-problem-locus problem))
         (source (or live (if (bufferp locus) locus (find-file-noselect locus))))
         (start (romacs-problem-beg problem)))
    (unless (buffer-live-p source) (user-error "Source buffer is gone"))
    (setq flymake-current-diagnostic-line (line-number-at-pos pos))
    (with-selected-window (display-buffer source other-window)
      (pcase-let ((`(,beg . ,end)
                   (cond (live (cons (overlay-start mark) (overlay-end mark)))
                         ((consp start) (romacs-problems-region source (car start) (cdr start)))
                         (t (cons start (romacs-problem-end problem))))))
        (unless beg (user-error "No location for this problem"))
        (goto-char beg)
        (pulse-momentary-highlight-region beg (or end (line-end-position)))))
    (setq next-error-last-buffer listing)
    source))

(defun romacs-problems-goto-diagnostic (pos)
  "From Flymake diagnostics buffer, goto source of diagnostic at POS.
POS can be a buffer position or a button"
  (interactive "d")
  (pop-to-buffer
   (romacs-problems-show-diagnostic (if (button-type pos) (button-start pos) pos))))

(defun romacs-problems--listed-before (property)
  "The order of a listing's entries by PROPERTY, a number.
One whose place is not known has none, and comes last."
  (lambda (a b)
    (< (or (romacs-problems--listed (car a) property) most-positive-fixnum)
       (or (romacs-problems--listed (car b) property) most-positive-fixnum))))

(defvar romacs-problems--columns
  `[("File" 15)
    ("Line" 4 ,(romacs-problems--listed-before :line)
     :right-align t)
    ("Col" 3 nil :right-align t)
    ("Type" 4 ,(romacs-problems--listed-before :severity))
    ("Origin" 6 t)
    ("Code" 4 t)
    ("Message" 0 t)])

(defun romacs-problems--position (problem)
  "Where PROBLEM is in a buffer showing problems, even for an empty range."
  (let ((mark (romacs-problem-overlay problem)))
    (if mark (overlay-start mark) (romacs-problem-beg problem))))

(defun romacs-problems--listing-place (diag)
  "Where DIAG is now, (LINE . COL), or nil when that is not known."
  (let* ((overlay (romacs-problem-overlay diag))
         (locus (romacs-problem-locus diag))
         (buffer (if overlay (overlay-buffer overlay) (and (buffer-live-p locus) locus))))
    (cond ((and buffer (integerp (romacs-problem-beg diag)))
           (with-current-buffer buffer
             (save-excursion
               (goto-char (romacs-problems--position diag))
               (cons (line-number-at-pos) (- (point) (line-beginning-position))))))
          ;; Not annotated, maybe foreign.
          ((car-safe (romacs-problem-beg diag)) (romacs-problem-beg diag))
          ((car-safe (car (romacs-problem-given diag))) (car (romacs-problem-given diag))))))

(defun romacs-problems--name-listed (entries)
  "Name each of ENTRIES, (PLIST CELLS), by what its diagnostic says.
An id is the file, origin, code, message and which of those alike it is
from the top.  It stays as lines come and go above.
Return `romacs-problems--listed'."
  (let ((seen (make-hash-table :test #'equal)) (listed (make-hash-table :test #'equal)))
    ;; One whose place is not known has no name.
    (dolist (entry (sort (seq-filter #'car entries)
                         :key (lambda (entry) (list (plist-get (car entry) :line) (plist-get (car entry) :col))))
                   listed)
      (let* ((diag (plist-get (car entry) :diagnostic))
             (locus (romacs-problem-locus diag))
             (says (list (or (and (bufferp locus) (buffer-file-name locus)) locus) (romacs-problem-origin diag)
                         (romacs-problem-code diag) (romacs-problem-message diag)))
             (id (cons (cl-incf (gethash says seen 0)) says)))
        (puthash id (car entry) listed)
        (setcar entry id)))))

(defun romacs-problems--row (diag root)
  "Return (METADATA CELLS) for DIAG, including its file under ROOT if given."
  (let* ((place (romacs-problems--listing-place diag))
         (type (romacs-problem-type diag))
         (locus (romacs-problem-locus diag))
         (file (if (bufferp locus) (buffer-file-name locus) locus))
         (button (lambda (text help)
                   (list text 'mouse-face 'highlight 'help-echo help 'face nil
                         'action 'flymake-goto-diagnostic 'mouse-action 'flymake-goto-diagnostic))))
    (list (and place (list :diagnostic diag :line (car place) :col (cdr place)
                           :severity (romacs-problems--severity type)))
          (vector (and root file (funcall button (file-name-nondirectory file) (file-relative-name file root)))
                  (format "%s" (car place)) (format "%s" (cdr place))
                  (propertize (format "%s" (romacs-problems--type-property type 'flymake-type-name type))
                              'face (romacs-problems--type-property type 'mode-line-face 'flymake-error))
                  (romacs-problem-origin diag) (romacs-problem-code diag)
                  (funcall button (romacs-problems-diagnostic-text diag '(oneliner))
                           "mouse-2: visit this diagnostic")))))

(defun romacs-problems--rows (diags root)
  "Set up rows for DIAGS under ROOT, dropping empty columns."
  (let ((fields (copy-tree romacs-problems--columns t))
        (rows (mapcar (lambda (diag) (romacs-problems--row diag root)) diags)))
    (cl-loop for field across fields do (setf (cadr field) nil))
    (dolist (row rows)
      (when (car row)
        (cl-loop for cell across (cadr row) for field across fields for base across romacs-problems--columns
                 for width = (length (if (stringp cell) cell (car cell)))
                 when (> width 0) do (setf (cadr field) (max width (or (cadr field) (cadr base)))))))
    (dolist (row rows)
      (setf (cadr row) (cl-loop for cell across (cadr row) for field across fields
                                when (cadr field) vconcat (vector (or cell "-")))))
    (setq romacs-problems--listed (romacs-problems--name-listed rows)
          tabulated-list-entries rows
          tabulated-list-format (cl-loop for field across fields when (cadr field) vconcat (vector field)))))

(defvar-local romacs-problems--project nil)

(defun romacs-problems--setup-list ()
  "Rebuild the rows on revert, even if an early mode hook asks before setup."
  (setq-local next-error-function #'romacs-problems--next-row)
  (add-hook 'tabulated-list-revert-hook #'romacs-problems--read-list nil t))

(defun romacs-problems--read-list ()
  "List the saved project or source buffer."
  (if romacs-problems--project
      (romacs-problems--rows (romacs-problems-project-diagnostics romacs-problems--project)
                             (project-root romacs-problems--project))
    (romacs-problems--rows (and (buffer-live-p romacs-problems--source-buffer)
                                (with-current-buffer romacs-problems--source-buffer
                                  (and flymake-mode (romacs-problems))))
                           nil))
  (tabulated-list-init-header))

(defun romacs-problems--next-row (n &optional reset)
  "`next-error-function' for flymake diagnostics buffers.
N is an integer representing how many errors to move.
If RESET is non-nil, return to the beginning of the errors before
moving."
  (romacs-problems--ensure-list)
  (let ((line (if reset 0 flymake-current-diagnostic-line))
        (total-lines (count-lines (point-min) (point-max))))
    (goto-char (point-min))
    (unless (zerop total-lines)
      (let ((target-line (+ line n)))
        (setq target-line (max 1 target-line))
        (setq target-line (min target-line total-lines))
        (forward-line (1- target-line))))
    (when-let* ((win (get-buffer-window nil t)))
      (set-window-point win (point)))
    (romacs-problems-goto-diagnostic (point))))

(define-derived-mode flymake-diagnostics-buffer-mode tabulated-list-mode
  "Flymake diagnostics"
  "A mode for listing Flymake diagnostics."
  :interactive nil
  (romacs-problems--setup-list))

(defun romacs-problems--list-name ()
  (format "*Flymake diagnostics for `%s'*" (current-buffer)))

(defun romacs-problems--fit-window (window)
  (fit-window-to-buffer window 15 8))

(defun romacs-problems--at-event ()
  "The problem at point, or at a click on the mark or its indicator, or nil.
A click selects its window, whose problems it asks for."
  (if (not (mouse-event-p last-command-event)) (car (romacs-problems (point)))
    (let* ((end (event-end last-command-event)) (at (posn-point end)))
      (when (window-live-p (posn-window end))
        (select-window (posn-window end))
        ;; A click on a header or a mode line is at no text.
        (when (integerp at)
          (save-excursion
            (goto-char at)
            (car (or (romacs-problems (point)) (romacs-problems (pos-bol) (pos-eol))))))))))

(defun romacs-problems-show-buffer-diagnostics (&optional diagnostic)
  "List this buffer's problems, highlighting DIAGNOSTIC when given."
  (interactive (list (romacs-problems--at-event)))
  (unless flymake-mode
    (user-error "Flymake mode is not enabled in the current buffer"))
  (let* ((name (romacs-problems--list-name))
         (source (current-buffer))
         (target (or (get-buffer name)
                     (with-current-buffer (get-buffer-create name)
                       (flymake-diagnostics-buffer-mode)
                       (current-buffer))))
         window)
    (with-current-buffer target
      (setq romacs-problems--source-buffer source)
      (setq next-error-last-buffer (current-buffer))
      (revert-buffer)
      (setq window
            (display-buffer (current-buffer)
                            `((display-buffer-reuse-window
                               display-buffer-below-selected)
                              (window-height . romacs-problems--fit-window))))
      (when (and window diagnostic)
        (with-selected-window window
          (cl-loop initially (goto-char (point-min))
                   until (eobp)
                   until (eq (romacs-problems--listed (tabulated-list-get-id) :diagnostic) diagnostic)
                   do (forward-line)
                   finally
                   (recenter)
                   (pulse-momentary-highlight-one-line
                    (point) 'highlight)))))))

(defvar romacs-problems-list-only nil
  "Alist of (ABSOLUTE-FILE . PROBLEMS) for project lists only.
These placeholders never paint a buffer.  Marks and foreign reports
take precedence over them.")

(defvar flymake-project-diagnostics-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map flymake-diagnostics-buffer-mode-map)
    map))

(define-derived-mode flymake-project-diagnostics-mode tabulated-list-mode
  "Flymake diagnostics"
  "A mode for listing Flymake diagnostics in a project.
A buried list can keep old rows until shown.  Lisp callers should use
`romacs-problems-project-diagnostics' for current results."
  :interactive nil
  (romacs-problems--setup-list)
  (setq-local revert-buffer-function #'romacs-problems--revert-project)
  (add-hook 'window-buffer-change-functions #'romacs-problems--ensure-list nil t)
  (add-hook 'pre-command-hook #'romacs-problems--before-list-command nil t)
  (add-hook 'kill-buffer-hook #'romacs-problems--cancel-list-refresh nil t)
  (add-hook 'change-major-mode-hook #'romacs-problems--cancel-list-refresh nil t))

(defun romacs-problems--collect-unmarked (problems keys shown files)
  "Add one source's unplaced PROBLEMS to FILES, once per finding in KEYS.
In SHOWN files a live mark already supplies the row, and a dead one
means the text was deleted.  No mark means the range could not be placed."
  (dolist (problem problems)
    (let* ((locus (romacs-problem-locus problem))
           (file (if (stringp locus) locus (and (buffer-live-p locus) (buffer-file-name locus)))))
      (when (and file (not (and (romacs-problem-overlay problem) (gethash file shown))))
        (let* ((place (if (gethash file shown)
                          (cons (romacs-problem-beg problem) (romacs-problem-end problem))
                        (romacs-problem-given problem)))
               (key (cons file (romacs-problems--key problem (car place) (cdr place)))))
          (unless (gethash key keys)
            (puthash key t keys)
            (push problem (gethash file files))))))))

(defun romacs-problems--collect-homes (buffers shown files)
  "Add unmarked findings from BUFFERS to FILES alongside marks in SHOWN."
  (let ((seen (make-hash-table :test #'eq)))
    (dolist (buffer buffers)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (dolist (source (romacs-problems-sources))
            (romacs-problems--collect-unmarked
             (romacs-problems-found source)
             (with-memoization (gethash source seen) (make-hash-table :test #'equal))
             shown files)))))))

(defun romacs-problems--project-position (problem buffer)
  "Sort PROBLEM by position in BUFFER, or by its given place if closed.
After a rename, a report for the new name can still have line and
column coordinates alongside marks that moved with the buffer."
  (if buffer
      (let ((beg (romacs-problems--position problem)))
        (if (consp beg)
            (with-current-buffer buffer
              (save-restriction (widen) (car (romacs-problems--place beg))))
          beg))
    (let ((beg (car (romacs-problem-given problem))))
      (if (consp beg) (list (car beg) (or (cdr beg) 0)) (list beg 0)))))

(cl-defun romacs-problems-project-diagnostics (&optional (project (project-current)))
  "Get diagnostics for PROJECT, listing each finding once in file order."
  (let ((root (expand-file-name (project-root project)))
        (buffers (project-buffers project))
        (shown (make-hash-table :test #'equal))
        (listed (make-hash-table :test #'equal))
        groups)
    (dolist (buffer buffers)
      (when-let* ((file (buffer-file-name buffer)) ((romacs-problems--shown-p buffer)))
        (puthash file buffer shown)
        (when-let* ((problems (with-current-buffer buffer (romacs-problems))))
          (puthash file (nreverse problems) listed))))
    (romacs-problems--collect-homes buffers shown listed)
    (maphash (lambda (file problems)
               (let ((buffer (gethash file shown)))
                 (push (sort (nreverse problems)
                             :key (lambda (problem) (romacs-problems--project-position problem buffer)))
                       groups)))
             listed)
    (pcase-dolist (`(,file . ,problems) romacs-problems-list-only)
      (when (and (string-prefix-p root file) (not (gethash file listed)))
        (push problems groups)))
    (apply #'append (nreverse (cons nil groups)))))

(defun romacs-problems--project-list-buffer (root)
  (get-buffer-create (format "*Flymake diagnostics for `%s'*" root)))

(defun romacs-problems-show-project-diagnostics ()
  "Show a list of Flymake diagnostics for the current project."
  (interactive)
  (let* ((prj (project-current t))
         (default-directory (project-root prj))
         (buffer (romacs-problems--project-list-buffer default-directory)))
    (with-current-buffer buffer
      (flymake-project-diagnostics-mode)
      (setq-local romacs-problems--project prj)
      (setq next-error-last-buffer (current-buffer))
      (revert-buffer)
      (display-buffer (current-buffer)
                      `((display-buffer-reuse-window
                         display-buffer-at-bottom)
                        (window-height . romacs-problems--fit-window))))))

(defun romacs-problems--refresh-lists (buffer &optional changed files)
  "Update lists for BUFFER, CHANGED mark buffers or list-only FILES.
One report can change marks in several buffers.  Coalesce those and
subsequent reports for the same project until its list is needed."
  (dolist (probe (buffer-list))
    (with-current-buffer probe
      (cond
       ((and romacs-problems--source-buffer
             (or (eq buffer romacs-problems--source-buffer)
                 (memq romacs-problems--source-buffer changed)))
        (with-demoted-errors "Cannot update problem list: %S" (revert-buffer)))
       ;; A window excursion can hide and restore a list between redisplays.
       ((eq romacs-problems--list-refresh t)
        (romacs-problems--queue-list-refresh))
       ((and romacs-problems--project
             (memq romacs-problems--list-refresh '(nil reading))
             (if files
                 (let ((root (expand-file-name (project-root romacs-problems--project))))
                   (seq-some (lambda (path) (string-prefix-p root path)) files))
               (let ((members (project-buffers romacs-problems--project)))
                 (or (memq buffer members) (seq-intersection changed members #'eq)))))
        (if (eq romacs-problems--list-refresh 'reading)
            (setq romacs-problems--list-refresh 'again)
          (romacs-problems--queue-list-refresh)))))))

(defun romacs-problems-set-list-only (file problems)
  "List PROBLEMS for FILE until a checker reports for its buffer.
Replace the key too, since its text properties identify the reporting server."
  (let ((entry (assoc file romacs-problems-list-only)))
    (cond ((and entry problems) (setcar entry file) (setcdr entry problems))
          (entry (setq romacs-problems-list-only (delq entry romacs-problems-list-only)))
          (problems (push (cons file problems) romacs-problems-list-only)))
    (when (or entry problems)
      (romacs-problems--refresh-lists nil nil (list file)))))

(defun romacs-problems-remove-list-only (predicate)
  "Forget list-only files matching PREDICATE and refresh affected lists once."
  (let (files)
    (setq romacs-problems-list-only
          (cl-delete-if (lambda (pair)
                          (when (funcall predicate (car pair)) (push (car pair) files)))
                        romacs-problems-list-only))
    (when files (romacs-problems--refresh-lists nil nil files))))

(provide 'romacs-problems-list)
;;; romacs-problems-list.el ends here
