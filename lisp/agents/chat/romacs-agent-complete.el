;;; romacs-agent-complete.el --- Complete agent drafts at point  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Find a token at point and recheck the selected row before editing the draft.

;;; Code:

(require 'romacs-orderless)
(require 'romacs-agent-log-core)

(autoload 'romacs-agent-complete-slash "romacs-agent-complete-slash")
(autoload 'romacs-agent-complete-skills "romacs-agent-complete-skills")
(autoload 'romacs-agent-complete-paths "romacs-agent-complete-paths")
(autoload 'romacs-agent-complete-issues "romacs-agent-complete-issues")

(defvar romacs-agent-complete-sources
  '((?/ . romacs-agent-complete-slash)
    (?$ . romacs-agent-complete-skills)
    (?@ . romacs-agent-complete-paths)
    (?# . romacs-agent-complete-issues))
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

(defun romacs-agent-complete-flex (query table)
  "Match QUERY as a single case-insensitive abbreviation in TABLE."
  (let ((orderless-matching-styles '(orderless-flex))
        (orderless-style-dispatchers nil)
        (orderless-smart-case nil)
        (completion-ignore-case t))
    (orderless-filter query table)))

(defun romacs-agent-complete--filter (rows trigger query)
  "Prefer prefixes in ROWS, then match QUERY in order for TRIGGER."
  (if (or (eq trigger ?@) (string-empty-p query))
      rows
    (let ((matches (romacs-agent-complete-flex query (mapcar #'car rows)))
          prefixes others)
      (dolist (row rows)
        (cond ((string-prefix-p query (substring (car row) 1) t) (push row prefixes))
              ((or (member (car row) matches)
                   (and (eq trigger ?#) (not (nth 2 row))
                        (string-search (downcase query) (downcase (cadr row)))))
               (push row others))))
      (nconc (nreverse prefixes) (nreverse others)))))

(defun romacs-agent-complete-candidates ()
  "Return completion rows for the current draft token."
  (when-let* ((token (romacs-agent-complete--token))
              (trigger (cadr token))
              (source (alist-get trigger romacs-agent-complete-sources))
              (session (romacs-agent-complete--session trigger))
              (query (nth 2 token)))
    (let* ((rows (romacs-agent-complete--filter (funcall source session query) trigger query))
           (text (concat (char-to-string trigger) query))
           (exact (assoc text rows)))
      (cond (exact (cons exact (remq exact rows)))
            ((and rows (eq trigger ?#) (string-match-p "\\`[0-9]+\\'" query))
             (cons (list text "Keep this issue number") rows))
            (t rows)))))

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
    (funcall romacs-agent-complete-refresh-function)))

(provide 'romacs-agent-complete)
;;; romacs-agent-complete.el ends here
