;;; romacs-agent-complete.el --- Complete agent drafts at point  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Find a token at point and recheck the selected row before editing the draft.

;;; Code:

(require 'romacs-agent-complete-engine)
(require 'romacs-agent-log-core)

(autoload 'romacs-agent-complete-slash "romacs-agent-complete-slash")

(defvar romacs-agent-complete-sources
  '((?/ . romacs-agent-complete-slash)
    (?$ . romacs-agent-complete-skills)
    (?@ . (lambda (session query) (romacs-agent-complete--discover session ?@ query)))
    (?# . (lambda (session query) (romacs-agent-complete--discover session ?# query))))
  "Alist of trigger characters and draft completion functions.
Each function receives the local session and query without its trigger.
Return rows (TEXT DESCRIPTION &optional ACTION), including the trigger
in TEXT.  ACTION takes the session and token bounds instead of inserting
TEXT.  Call `romacs-agent-complete-refresh' when new results arrive.")

(defun romacs-agent-complete--token ()
  "Return (START TRIGGER QUERY) for a complete word ending at point."
  (when (and (not (buffer-narrowed-p)) (or (eobp) (memq (char-after) '(?\s ?\t ?\n))))
    (save-excursion
      (let ((end (point)))
        (skip-chars-backward "^ \t\n" (max (point-min) (- end 512)))
        (when (and (< (point) end) (or (bobp) (memq (char-before) '(?\s ?\t ?\n))))
          (let ((trigger (char-after))
                (query (buffer-substring-no-properties (1+ (point)) end)))
            (when (pcase trigger
                    (?/ (and (bolp) (string-match-p "\\`[[:alnum:]-]*\\'" query)))
                    (?$ (string-match-p "\\`\\(?:[[:alnum:]_][[:alnum:]_.:-]*\\)?\\'" query))
                    (?# (string-match-p "\\`[[:alnum:]_-]*\\'" query))
                    (_ (assq trigger romacs-agent-complete-sources)))
              (list (point) trigger query))))))))

(defun romacs-agent-complete--session (trigger)
  "Return the local session accepting TRIGGER at point."
  (when (buffer-live-p romacs-agent-composer--chat)
    (with-current-buffer romacs-agent-composer--chat
      (and (romacs-agent-log--commands-p)
           (not (and (eq trigger ?/) romacs-agent-log-queue--editing))
           romacs-agent-log--session))))

(defvar-local romacs-agent-complete--state nil)
(defvar-local romacs-agent-complete--reported nil)

(defun romacs-agent-complete--dispose ()
  (when romacs-agent-complete--state
    (romacs-agent-complete-dispose romacs-agent-complete--state)
    (setq romacs-agent-complete--state nil
          romacs-agent-complete--reported nil)))

(defun romacs-agent-complete--state ()
  "Return the current composer's discovery state."
  (or romacs-agent-complete--state
      (let ((buffer (current-buffer)))
        (add-hook 'kill-buffer-hook #'romacs-agent-complete--dispose nil t)
        (add-hook 'change-major-mode-hook #'romacs-agent-complete--dispose nil t)
        (setq romacs-agent-complete--state
              (romacs-agent-complete-state-create
               (lambda ()
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer (romacs-agent-complete-refresh))))
               (list buffer romacs-agent-composer--chat))))))

(defun romacs-agent-complete--fetch (session beg end)
  (let ((state (romacs-agent-complete--state)))
    (setf (alist-get ?# romacs-agent-complete--reported) nil)
    (romacs-agent-complete-fetch session state)
    (when-let* ((failure (romacs-agent-complete-error state ?#)))
      (user-error "%s" failure)))
  (delete-region (1+ beg) end)
  (message "Fetching GitHub issues and pull requests..."))

(defun romacs-agent-complete--editor-row (row)
  "Adapt a discovery action in ROW to a composer edit."
  (pcase (nth 2 row)
    ('nil row)
    ('fetch (list (car row) (cadr row) #'romacs-agent-complete--fetch))
    (resolve
     (list (car row) (cadr row)
           (lambda (_session beg end)
             (let ((text (funcall resolve)))
               (atomic-change-group
                 (delete-region beg end)
                 (insert text)
                 (when (eobp) (insert " ")))))))))

(defun romacs-agent-complete--discover (session trigger query)
  (let* ((state (romacs-agent-complete--state))
         (rows (romacs-agent-complete-discover session trigger query state)))
    (when (romacs-agent-complete-pending-p state trigger)
      (setf (alist-get trigger romacs-agent-complete--reported) nil))
    (or (mapcar #'romacs-agent-complete--editor-row rows)
        (when (and (eq trigger ?@) (romacs-agent-complete-pending-p state trigger))
          (list (list (concat "@" query) "Indexing files…" #'ignore))))))

(defun romacs-agent-complete-candidates (&optional token)
  "Return completion rows for the current draft token."
  (when-let* ((token (or token (romacs-agent-complete--token)))
              (trigger (cadr token))
              (source (alist-get trigger romacs-agent-complete-sources))
              (session (romacs-agent-complete--session trigger))
              (query (nth 2 token)))
    (romacs-agent-complete--rank (funcall source session query) trigger query)))

(defun romacs-agent-complete--insert (beg text)
  "Replace the token from BEG to point with TEXT, leaving directories open."
  (atomic-change-group
    (delete-region beg (point))
    (insert text)
    (unless (and (string-prefix-p "@" text) (string-suffix-p "/" text))
      (cond ((eobp) (insert " "))
            ((eq (char-after) ?\s) (forward-char))))))

(defun romacs-agent-complete-accept (row)
  "Accept a current ROW or refresh the choices if it changed."
  (when-let* ((token (romacs-agent-complete--token))
              (session (romacs-agent-complete--session (cadr token))))
    (let ((current (assoc (car row) (romacs-agent-complete-candidates)))
          (beg (car token))
          (action (nth 2 row)))
      (cond ((or (null current) (not (equal (cadr row) (cadr current)))
                 (not (eq (null action) (null (nth 2 current)))))
             (romacs-agent-complete-refresh))
            (action (funcall action session beg (point)))
            (t (romacs-agent-complete--insert beg (car current)))))))

(defun romacs-agent-complete-at-point ()
  "Offer textual draft references through completion at point."
  (when-let* ((token (romacs-agent-complete--token))
              (rows (cl-remove-if (lambda (row) (nth 2 row)) (romacs-agent-complete-candidates))))
    (list (car token) (point) (mapcar #'car rows)
          :annotation-function (lambda (text) (concat "  " (cadr (assoc text rows))))
          :exclusive 'no)))

(defvar-local romacs-agent-complete-refresh-function nil
  "Function to refresh active draft completion after discovery.")

(defun romacs-agent-complete-refresh ()
  "Refresh completion in the originating composer after discovery."
  (when romacs-agent-complete-refresh-function
    (funcall romacs-agent-complete-refresh-function))
  (when romacs-agent-complete--state
    (dolist (trigger '(?@ ?#))
      (let ((failure (romacs-agent-complete-error romacs-agent-complete--state trigger)))
        (unless (eq failure (alist-get trigger romacs-agent-complete--reported))
          (setf (alist-get trigger romacs-agent-complete--reported) failure)
          (when failure (message "%s" failure)))))))

(defun romacs-agent-complete-skills (session _query)
  "Return enabled skills for SESSION.  The composer filters by QUERY."
  (romacs-agent-complete-skill-rows
   (romacs-agent-skills-discover session #'romacs-agent-complete-refresh)))

(provide 'romacs-agent-complete)
;;; romacs-agent-complete.el ends here
