;;; grep-edit.el --- Edit grep results in their files  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Copyright (C) 1985-1987, 1993-1999, 2001-2026 Free Software
;; Foundation, Inc.

;;; Commentary:
;; An edit of a hit in a Grep buffer is one of its file's line, as in an
;; Occur buffer.  Split from grep.el, which loads this.

;;; Code:

(require 'compile)
(require 'romacs-quantity)

(defvar-local grep-edit--lines nil
  "Each row's marker with the line of its file as the row last had it.")

(defun grep-edit--source-line (marker)
  "The whole line of MARKER in its file's buffer, nil when that is gone."
  (when (buffer-live-p (marker-buffer marker))
    (with-current-buffer (marker-buffer marker)
      (save-excursion
        (without-restriction
          (goto-char marker)
          (buffer-substring-no-properties (pos-bol) (pos-eol)))))))

(defun grep-edit--of-source-p (start marker)
  "Whether the row's text from START is still the line of MARKER."
  (let ((text (save-excursion (goto-char start) (buffer-substring-no-properties start (pos-eol)))))
    (equal (string-remove-suffix "\r" text) (grep-edit--source-line marker))))

(defun grep-edit--after-change (beg end length)
  "Write the row changed from BEG to END, LENGTH before, to its file.
A line that has changed there since the row was read is left alone."
  (without-restriction
    (when-let* ((marker (caar (get-text-property (save-excursion (goto-char beg) (pos-bol)) 'occur-target))))
      (let ((line (grep-edit--source-line marker))
            (rows (current-buffer)))
        (if (not (and line (equal line (gethash marker grep-edit--lines))))
            (message "Not written: the line has changed in its file since")
          (with-current-buffer (marker-buffer marker)
            (without-restriction
              (with-current-buffer rows (occur-after-change-function beg end length))))
          (puthash marker (grep-edit--source-line marker) grep-edit--lines))))))

(defun grep-edit--prepare-buffer ()
  "Leave only the text of hits to edit, and give those their occur properties.
The end of a row is read-only too: joined to the next, that would be written.
So is a row that is not its file's line, as after a change there.  Return how
many such rows there are."
  (save-excursion
    (without-restriction
      (goto-char (point-min))
      (setq grep-edit--lines (make-hash-table :test 'eq))
      (let ((inhibit-read-only t)
            (dummy (make-marker))
            (kept 0) match)
        ;; What an earlier edit left: its targets and its read-only rows.
        (remove-list-of-text-properties (point-min) (point-max) '(occur-target read-only front-sticky))
        (add-text-properties (point-min) (point-max) '(read-only t front-sticky t))
        (while (setq match (text-property-search-forward 'compilation-message))
          (add-text-properties (prop-match-beginning match) (prop-match-end match)
                               '( read-only t occur-prefix t
                                  ;; Allow insertion of text right
                                  ;; after prefix, but not before.
                                  front-sticky t
                                  rear-nonsticky t))
          (let ((loc (compilation--message->loc (prop-match-value match)))
                (end (pos-eol))
                m)
            ;; Update the markers if necessary.
            (unless (and (compilation--loc->marker loc)
                         (marker-buffer (compilation--loc->marker loc)))
              (compilation--update-markers loc dummy compilation-error-screen-columns compilation-first-column))
            ;; A marker of its own: two rows can show one line, as of a file named twice.
            (setq m (copy-marker (compilation--loc->marker loc)))
            (if (grep-edit--of-source-p (prop-match-end match) m)
                (progn
                  (puthash m (grep-edit--source-line m) grep-edit--lines)
                  (put-text-property (prop-match-beginning match) end 'occur-target `((,m . ,m)))
                  (remove-list-of-text-properties (prop-match-end match) end '(read-only front-sticky))
                  ;; Text can still be added before the end of the row.
                  (remove-list-of-text-properties end (min (point-max) (1+ end)) '(front-sticky)))
              (cl-incf kept))))
        kept))))

(defvar-keymap grep-edit-mode-map
  :doc "Keymap for `grep-edit-mode'."
  :parent text-mode-map
  "C-c C-c" #'grep-edit-save-changes)

(defvar grep-edit-mode-hook nil
  "Hooks run when changing to Grep-Edit mode.")

(defvar grep-edit-original-mode-map nil)

(defun grep-edit-mode ()
  "Major mode for editing *grep* buffers.
In this mode, changes to the *grep* buffer are applied to the
originating files.
\\<grep-edit-mode-map>
Type \\[grep-edit-save-changes] to exit Grep-Edit mode, return to Grep
mode.

The only editable texts in a Grep-Edit buffer are the match results."
  (interactive)
  (error "This mode can be enabled only by `grep-change-to-grep-edit-mode'"))
(put 'grep-edit-mode 'mode-class 'special)

(defun grep-change-to-grep-edit-mode ()
  "Switch to `grep-edit-mode' to edit *grep* buffer."
  (interactive)
  (unless (derived-mode-p 'grep-mode)
    (error "Not a Grep buffer"))
  (when (get-buffer-process (current-buffer))
    (error "Cannot switch when grep is running"))
  (setq-local grep-edit-original-mode-map (current-local-map))
  (use-local-map grep-edit-mode-map)
  (let ((kept (grep-edit--prepare-buffer)))
    (setq buffer-read-only nil)
    (setq major-mode 'grep-edit-mode)
    (setq mode-name "Grep-Edit")
    (buffer-enable-undo)
    (set-buffer-modified-p nil)
    (setq buffer-undo-list nil)
    (add-hook 'after-change-functions #'grep-edit--after-change nil t)
    (setq-local query-replace-skip-read-only t)
    (run-mode-hooks 'grep-edit-mode-hook)
    (message "%s%s" (substitute-command-keys
                     "Editing: Type \\[grep-edit-save-changes] to return to Grep mode")
             (if (zerop kept) ""
               (format ".  %s not as in the file: read-only" (romacs-counted kept "row"))))))

(defun grep-edit-save-changes ()
  "Switch back to Grep mode."
  (interactive)
  (unless (derived-mode-p 'grep-edit-mode)
    (error "Not a Grep-Edit buffer"))
  (remove-hook 'after-change-functions #'grep-edit--after-change t)
  (kill-local-variable 'query-replace-skip-read-only)
  ;; What is copied from the rows is not protected with them.
  (with-silent-modifications
    (without-restriction
      (remove-list-of-text-properties (point-min) (point-max) '(read-only front-sticky rear-nonsticky))))
  (use-local-map grep-edit-original-mode-map)
  (setq buffer-read-only t)
  (setq major-mode 'grep-mode)
  (setq mode-name "Grep")
  (force-mode-line-update)
  (buffer-disable-undo)
  (setq buffer-undo-list t)
  (message "Switching to Grep mode"))

(provide 'grep-edit)
;;; grep-edit.el ends here
