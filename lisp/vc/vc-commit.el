;;; vc-commit.el --- Structured commit messages, trailers and inspector  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Display a commit's message and file rows.  RET on a file opens the
;; change at that file.  A log can pass its buffer for parent links.
;; Shared message formatting lives in vc-commit-message.el.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'vc)
(require 'vc-request)
(require 'romacs-desktop-view)
(require 'vc-file-row)
(require 'romacs-list)
(require 'button)
(require 'romacs-ui)
(require 'vc-icon)
(require 'romacs-icons)
(require 'romacs-truncate)
(require 'romacs-key-hint)
(require 'romacs-quantity)

(require 'vc-commit-message)
(require 'vc-change)

(defun vc-commit-type (subject &optional parents)
  "The icon role explicitly named by SUBJECT, or a merge from PARENTS."
  (cond ((cdr parents) 'commit-merge)
        ((and subject (string-match "\\`\\([A-Za-z]+\\)\\(?:([^)]*)\\)?!?[: ]" subject))
         (pcase (downcase (match-string 1 subject))
           ("fix" 'commit-fix)
           ((or "feat" "feature") 'commit-feature)
           ((or "doc" "docs") 'commit-docs)
           ((or "test" "tests") 'commit-test)
           ("perf" 'commit-perf)
           ("refactor" 'commit-refactor)
           ("revert" 'commit-revert)
           ("release" 'commit-release)))))

(defun vc-commit--file-row (file rows)
  "Fit FILE to ROWS, retaining the exact path for RET and copy."
  (let ((text (vc-file-row file rows t)))
    (vc-file-row-fit file rows 0 0 (length text) text)
    (when-let* ((drawn (vc-file-row-drawn-status file (substring text 0 1))))
      (put-text-property 0 1 'display drawn text))
    (propertize text 'vc-commit-file (plist-get file :file) 'romacs-tiles (list :min 1 :max 1))))

(defun vc-commit--files (files width &optional count)
  "Preview FILES in WIDTH columns.  COUNT is their total when known."
  (when files
    (let ((more (if count (- count (length files)) 0))
          (rows (vc-file-rows files)))
      (setf (vc-file-rows-layout rows) (vc-file-rows-layout-in rows width))
      (concat (mapconcat (lambda (file) (vc-commit--file-row file rows)) files "\n")
              (when (> more 0)
                (propertize (format "\n%d more %s" more (if (= more 1) "file" "files"))
                            'face 'link 'help-echo "Open the full change"))))))

(defun vc-commit--summary (info width)
  "Summarize INFO in WIDTH columns, including files beyond the preview."
  (when-let* ((count (plist-get info :file-count)))
    (let* ((label (format "%d %s" count (if (= count 1) "file" "files")))
           (room (- width (length label) 2))
           (stats (and (> count 0) (vc-file-row-stats info nil room)))
           (note "  vs first parent"))
      (concat label
              (when (and stats (<= (length stats) room)) (concat "  " stats))
              ;; Leave an extra cell per block for fonts with wide squares.
              (when (and (cdr (plist-get info :parents))
                         (<= (+ (length stats) (max 2 vc-change-bar-width) (length note)) room))
                (propertize note 'face 'vc-commit-stat))
              "\n"))))

(defun vc-commit--byline (info now width)
  "Show INFO's author and age at NOW, adding detail when it fits WIDTH."
  (let* ((full (vc-commit-format-meta info now))
         (age (when-let* ((time (plist-get info :time))) (concat "  " (romacs-age time now))))
         (name (romacs-truncate (or (plist-get info :author) "") (max 1 (- width (length age))))))
    (propertize (if (<= (string-width full) width) (substring-no-properties full)
                  (concat name age))
                'face 'vc-commit-date)))

(defvar-local vc-commit--log nil "The log this inspector follows.")

(defun vc-commit--visit-parent (id)
  "Select the loaded row of ID in the originating log."
  (let ((window (and (buffer-live-p vc-commit--log) (get-buffer-window vc-commit--log))))
    (unless window (user-error "The log has closed"))
    (select-window window)
    (unless (romacs-list-goto id) (user-error "Parent is no longer shown"))
    (romacs-list-highlight)))

(defvar-local vc-commit-parent-loaded-function nil
  "Function in a log that checks whether a parent ID has a visible row.")

(defun vc-commit--parent (id)
  "A link to ID only when the log has its row."
  (let ((short (propertize (vc-change-short id) 'face 'vc-commit-stat)))
    (if (and (buffer-live-p vc-commit--log)
             (with-current-buffer vc-commit--log
               (and vc-commit-parent-loaded-function (funcall vc-commit-parent-loaded-function id))))
        (buttonize short #'vc-commit--visit-parent id "Go to parent in log")
      short)))

(defun vc-commit-format-view (info now &optional highlight width)
  "Show INFO in WIDTH columns with its message, author and diffstat.
NOW is the listing time.  HIGHLIGHT marks matching message text."
  (let* ((width (or width 78))
         (subject (or (plist-get info :subject) ""))
         (parents (plist-get info :parents))
         (role (vc-commit-type subject parents))
         (icon (and role (romacs-icons-for-role role)))
         (body (vc-commit-format-body (plist-get info :body) highlight nil t))
         (files (vc-commit--files (plist-get info :files) width (plist-get info :file-count))))
    (concat (and icon (romacs-icons-cell icon 'vc))
            (vc-commit--highlight (propertize subject 'face 'vc-commit-subject) highlight) "\n"
            (vc-commit--byline info now width) "\n"
            (vc-commit--summary info width)
            (unless (string-empty-p body) (concat "\n" body "\n"))
            (when files (concat "\n" (propertize "Files\n" 'face 'vc-commit-stat) files "\n"))
            (when-let* ((id (plist-get info :id)))
              (propertize (concat "\n" id "\n") 'face 'vc-commit-stat))
            (when parents
              (concat (propertize (if (cdr parents) "Parents  " "Parent  ") 'face 'vc-commit-stat)
                      (mapconcat #'vc-commit--parent parents "  ") "\n")))))

;;;; Commit inspector mode

(defvar-local vc-commit--root nil "Worktree root of the inspected commit.")
(defvar-local vc-commit--backend nil "VC backend of the inspected commit.")
(defvar-local vc-commit--id nil "Full commit id being inspected.")
(defvar-local vc-commit--info nil "Last fetched commit-info plist.")
(defvar-local vc-commit--highlight nil "Active search regexp highlighted in the message.")
(defvar-local vc-commit--pending nil "Requested (ID HIGHLIGHT LOG), separate from the displayed commit.")
(defvar-local vc-commit--reading nil "The read of the commit, while it is awaited (`vc-request').")
(defvar-local vc-commit--error nil "Error string from the last fetch, or nil.")

(defconst vc-commit--hints
  '((vc-commit-open-change . "change")
    (vc-commit-copy-id . "copy id")
    (vc-commit-refresh . "refresh")
    (quit-window . "close view"))
  "Commands shown in the commit inspector header line.")

(defun vc-commit--header-line ()
  "Show the displayed commit's id, read status and live key hints."
  (let* ((id (or vc-commit--id (car vc-commit--pending)))
         (short (if id (vc-change-short id) ""))
         ;; Embedded headers trim ordinary leading spaces.
         (mark (if (and vc-commit--reading vc-commit--id)
                   (propertize "…" 'face 'vc-commit-date)
                 "\u00a0"))
         (title (concat mark " " (vc-icon-space 'commit) (propertize short 'face 'vc-commit-subject)
                        (when vc-commit--error (propertize "  failed" 'face 'error)) "  ")))
    (romacs-key-hints-after title vc-commit--hints 'shadow)))

(defvar-local vc-commit--width nil "The width of the last inspector layout.")

(defun vc-commit--fit (window)
  "Refit the inspector in WINDOW when its width changes."
  (with-current-buffer (window-buffer window)
    (when (and vc-commit--info (not (eql vc-commit--width (window-body-width window))))
      (vc-commit--render))))

(defun vc-commit--render ()
  "Render the current state into the commit inspector buffer."
  (let ((inhibit-read-only t)
        (pos (point))
        (width (window-body-width (get-buffer-window (current-buffer)))))
    (setq vc-commit--width width)
    (erase-buffer)
    (cond
     (vc-commit--error
      (insert (propertize (concat vc-commit--error "\n") 'face 'error)))
     (vc-commit--info
      (insert (vc-commit-format-view vc-commit--info (float-time) vc-commit--highlight (max 18 (- width 4)))))
     (t
      (insert (propertize (cond (vc-commit--reading "Reading commit…\n")
                                (vc-commit--pending "Read stopped.\n")
                                (t "No commit.\n"))
                          'face 'vc-commit-date))))
    (goto-char (min pos (point-max)))
    (force-mode-line-update)))

(defun vc-commit--refresh-icons ()
  "Refit commit headers and file rows using the metadata already read."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (and (derived-mode-p 'vc-commit-mode) vc-commit--info)
        (vc-commit--render)))))

(add-hook 'romacs-icons-refresh-hook #'vc-commit--refresh-icons)

(defun vc-commit--resume (window)
  "Resume an interrupted first read when WINDOW shows the inspector again."
  (when (and (window-live-p window) (eq (window-buffer window) (current-buffer)))
    (remove-hook 'window-buffer-change-functions #'vc-commit--resume t)
    (when (and vc-commit--pending (not vc-commit--reading))
      (vc-commit-refresh))))

(defun vc-commit--stop ()
  "Keep the displayed commit, or the interrupted first request for retry."
  (vc-request-drop 'vc-commit--reading)
  (cond (vc-commit--id (setq vc-commit--pending nil))
        (vc-commit--pending
         ;; The quit hook runs while the window still shows this buffer.
         (add-hook 'window-buffer-change-functions #'vc-commit--resume nil t)
         (vc-commit--render))))

(defun vc-commit--align (log)
  "Use LOG's left edge from the first line of the read onward."
  (unless (eq log vc-commit--log)
    (setq-local line-prefix (and (buffer-live-p log) (buffer-local-value 'line-prefix log))
                wrap-prefix line-prefix
                vc-commit--log log)))

(defun vc-commit--present (id highlight log info error)
  "Replace the pane and its command targets with ID's INFO or ERROR.
HIGHLIGHT and LOG belong to the same selection as the message."
  (let ((inhibit-quit t))
    (unless (equal id vc-commit--id) (goto-char (point-min)))
    (vc-commit--align log)
    (setq vc-commit--id id vc-commit--highlight highlight
          vc-commit--info info vc-commit--error error)
    (vc-commit--render)))

(defun vc-commit--read (id highlight log)
  "Request ID with HIGHLIGHT and links into LOG, leaving the old pane usable."
  (let ((request (list id highlight log)))
    (setq vc-commit--pending request)
    (cl-labels ((finish (info error)
                  ;; A restored log may still be waiting for its rows.
                  (if (and (not (romacs-desktop-view-recipe))
                           (eq log (window-buffer (selected-window)))
                           (not (equal id (with-current-buffer log
                                            (get-text-property (pos-bol) 'romacs-list-id)))))
                      ;; Until the first commit is shown, refresh retries this request.
                      (when vc-commit--id (setq vc-commit--pending nil))
                    (setq vc-commit--pending nil)
                    (vc-commit--present id highlight log info error)
                    (when info (romacs-desktop-view-settle)))))
      (condition-case failure
          (vc-request 'vc-commit--reading #'finish vc-commit--backend 'commit-info vc-commit--root id)
        (error
         (if (eq vc-commit--pending request)
             (finish nil (error-message-string failure))
           (signal (car failure) (cdr failure)))))))
  (when (and vc-commit--reading (not vc-commit--id))
    (vc-commit--align log)
    (vc-commit--render)))

(defun vc-commit-refresh ()
  "Read the displayed commit again, even if another selection is pending."
  (interactive nil vc-commit-mode)
  (cond ((romacs-desktop-view-refill))
        (vc-commit--id (vc-commit--read vc-commit--id vc-commit--highlight vc-commit--log))
        (vc-commit--pending (apply #'vc-commit--read vc-commit--pending))
        (t (user-error "No commit loaded"))))

(defun vc-commit-open-change ()
  "Open the inspected commit's full diff in `vc-change-show'."
  (interactive nil vc-commit-mode)
  (unless vc-commit--info (user-error "No commit loaded"))
  (let* ((parent (car (plist-get vc-commit--info :parents)))
         (subject (or (plist-get vc-commit--info :subject) ""))
         (title (string-trim (concat (vc-change-short vc-commit--id) " " subject))))
    (if-let* ((file (get-text-property (pos-bol) 'vc-commit-file)))
        (vc-change-show-file vc-commit--root parent vc-commit--id file title)
      (vc-change-show vc-commit--root parent vc-commit--id title))))

(defun vc-commit-copy-id ()
  "Copy the inspected commit's full id to the kill ring."
  (interactive nil vc-commit-mode)
  (unless vc-commit--info (user-error "No commit loaded"))
  (kill-new vc-commit--id)
  (message "Copied %s" vc-commit--id))

(defvar-keymap vc-commit-mode-map
  :doc "Keymap for `vc-commit-mode'."
  :parent special-mode-map
  "RET" #'vc-commit-open-change
  "w" #'vc-commit-copy-id
  "g" #'vc-commit-refresh)

(define-derived-mode vc-commit-mode special-mode "Commit"
  "Inspect a single commit's full message, trailers and diffstat.
\\{vc-commit-mode-map}"
  :interactive nil
  (romacs-set-page-default 160) ; Match the log above this pane.
  (add-hook 'quit-window-hook #'vc-commit--stop nil t)
  (add-hook 'window-size-change-functions #'vc-commit--fit nil t)
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              header-line-format '((:eval (vc-commit--header-line)))
              revert-buffer-function (lambda (&rest _) (vc-commit-refresh))
              truncate-lines nil
              word-wrap t))

(romacs-desktop-view-define 'vc-commit-mode
  :save (lambda ()
          (pcase-let ((`(,id ,highlight ,log)
                       (or vc-commit--pending (list vc-commit--id vc-commit--highlight vc-commit--log))))
            (when id
              `((,vc-commit--root ,vc-commit--backend ,id)
                :highlight ,highlight :log ,(and (buffer-live-p log) (buffer-name log))))))
  :fill (pcase-lambda (`(,root ,backend ,id) how)
          (vc-change-check-root root backend)
          (setq default-directory root vc-commit--root root vc-commit--backend backend)
          (let ((log (when-let* ((name (plist-get how :log))
                                 (buffer (get-buffer name))
                                 ((buffer-local-value 'vc-commit-parent-loaded-function buffer))
                                 ((equal root (buffer-local-value 'default-directory buffer))))
                       buffer)))
            (vc-commit--read id (plist-get how :highlight) log)))
  :refresh #'vc-commit-refresh)

(defun vc-commit-root (buffer)
  "Return the repository of inspector BUFFER, even before its first read."
  (with-current-buffer buffer (or vc-commit--root (caar (romacs-desktop-view-recipe)))))

(defun vc-commit-buffer-name (root)
  "Reuse the inspector of worktree ROOT regardless of its buffer name."
  (or (cl-loop for buffer in (buffer-list)
               when (and (eq (buffer-local-value 'major-mode buffer) 'vc-commit-mode)
                         (equal (vc-commit-root buffer) root))
               return (buffer-name buffer))
      (let ((name (concat "Commit · " (file-name-nondirectory (directory-file-name root)))))
        (if (get-buffer name)
            (generate-new-buffer-name (format "%s <%s>" name (abbreviate-file-name root)))
          name))))

(defun vc-commit-preview-height ()
  "Height to split off below the selected log, or nil for a side pane."
  (when (< (window-total-width) 150)
    (min 14 (round (* (window-total-height) 0.4)))))

(defun vc-commit--display (buffer)
  "Display BUFFER beside a wide log and below a narrower one."
  (or (get-buffer-window buffer)
      (let* ((window (selected-window))
             (height (vc-commit-preview-height))
             (size (or height (min 68 (/ (window-total-width window) 3)))))
        (when-let* ((pane (split-window-no-error window (- size) (if height 'below 'right))))
          (window--display-buffer buffer pane 'window '((dedicated . preview)))
          (with-selected-window window
            (unless (pos-visible-in-window-p (point) window) (recenter)))
          pane))
      (display-buffer buffer '((display-buffer-reuse-window display-buffer-below-selected)
                               (window-height . 0.35)))))

(defun vc-commit-show (root backend id &optional highlight select log)
  "Display commit ID in ROOT from BACKEND in a `vc-commit-mode' buffer.
HIGHLIGHT is an optional regexp highlighted in the commit message.
When SELECT is non-nil, select the displayed window; otherwise leave focus
in the caller's window.  LOG supplies parent links.  Return the buffer."
  (let* ((root (file-name-as-directory (expand-file-name root)))
         (buffer (get-buffer-create (vc-commit-buffer-name root))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'vc-commit-mode)
        (vc-commit-mode))
      (setq default-directory root vc-commit--root root vc-commit--backend backend)
      (cond
       ((and vc-commit--info (equal vc-commit--id id))
        (vc-commit--stop)
        (unless (and (eq log vc-commit--log) (equal vc-commit--highlight highlight))
          (vc-commit--present id highlight log vc-commit--info nil)))
       ((not (and vc-commit--reading (equal vc-commit--pending (list id highlight log))))
        ;; A new choice supersedes the recipe, a repeated request does not.
        (when (romacs-desktop-view-recipe)
          (romacs-desktop-view-claim)
          (romacs-desktop-view-settle))
        (vc-commit--read id highlight log))))
    (if select
        (pop-to-buffer buffer)
      (vc-commit--display buffer))
    buffer))

(provide 'vc-commit)
;;; vc-commit.el ends here
