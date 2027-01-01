;;; documents-notes.el --- A document's text, links and notes as commands  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Commands of `documents-mode' on what a page says: copy its text or the
;; selection, read it in a buffer, follow its links, keep a note on it and
;; go to one.  The notes are documents-store.el's, kept through
;; `documents-keep-note'.  They run in a document's buffer, so they are
;; autoloaded from documents.el's keys rather than required.

;;; Code:

(require 'cl-lib)
(require 'documents-store)

(declare-function documents-query "documents-lifecycle" (query))
(declare-function documents-current-page "documents-viewport" ())
(declare-function documents-kept-notes "documents-lifecycle" ())
(declare-function documents-goto-page "documents" (page &optional y center))
(declare-function documents-note-target "documents-lifecycle" (page))
(declare-function documents-keep-note "documents-lifecycle" (page &rest note))
(declare-function documents--note-saved "documents-lifecycle" (buffer identity))
(declare-function documents--note-error "documents-lifecycle" (err text))
(declare-function documents--clear-marks "documents-lifecycle" ())
(declare-function documents--follow "documents-lifecycle" (plist))
(declare-function documents--paint-marks "documents-lifecycle" ())
(defvar documents--selection)
(defvar documents--identity)
(defvar-local documents--notes nil "This view's cached notes.")

;;;###autoload
(defun documents-copy ()
  "Copy the text selected with the pointer, else the page's text."
  (interactive nil documents-mode)
  (kill-new (or (plist-get documents--selection :text) (documents-query (list 'text (documents-current-page)))))
  (message (if documents--selection "Copied the selection" "Copied the page's text")))

;;;###autoload
(defun documents-page-text ()
  "Show the page's text in a buffer of its own, to read or copy from."
  (interactive nil documents-mode)
  (let* ((page (documents-current-page))
         (text (documents-query (list 'text page)))
         (origin (current-buffer)))
    (with-current-buffer (get-buffer-create "*Document text*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (if (string-blank-p text) "The page has no text: it is a scan." text)))
      (special-mode)
      (setq header-line-format (format " %s, page %d" (buffer-name origin) page))
      (goto-char (point-min))
      (pop-to-buffer (current-buffer)))))

;;;###autoload
(defun documents-follow-link ()
  "Choose a link of the page and follow it."
  (interactive nil documents-mode)
  (let* ((links (cl-loop for (_rect . target) in (documents-query (list 'links (documents-current-page)))
                         collect (cons (or (plist-get target :uri) (format "Page %d" (plist-get target :page))) target)))
         (chosen (completing-read "Link: " (or links (user-error "The page has no links")) nil t)))
    (documents--follow (cdr (assoc chosen links)))))

;;;###autoload
(defun documents-add-note (&optional note)
  "Keep NOTE on the text selected with the pointer, or on the page."
  (interactive nil documents-mode)
  (let* ((buffer (current-buffer))
         (selection documents--selection)
         (target (documents-note-target (or (plist-get selection :page) (documents-current-page))))
         (note (or note (read-string "Note: "))))
    (when (and (not selection) (string-blank-p note))
      (user-error "Write a note or select a passage first"))
    (documents-keep-note target :quote (plist-get selection :text) :areas (plist-get selection :rects)
                         :note (unless (string-blank-p note) note))
    (when (and (eq buffer (current-buffer)) (eq selection documents--selection))
      (documents--clear-marks))))

(defun documents--note-choices (notes &optional page)
  "Completion entries for NOTES, optionally restricted to PAGE."
  (cl-loop for note in notes
           when (or (null page) (equal page (plist-get note :page)))
           collect (cons (format "%d  #%d  %s  %s" (plist-get note :page) (plist-get note :id)
                                 (string-replace "\n" " " (or (plist-get note :note) ""))
                                 (truncate-string-to-width
                                  (string-replace "\n" " " (or (plist-get note :quote) "")) 60 nil nil t))
                         note)))

;;;###autoload
(defun documents-cache-notes (notes)
  "Set this view's cached NOTES without changing its marks."
  (setq documents--notes notes))

;;;###autoload
(defun documents-refresh-notes (&optional identity)
  "Read notes for IDENTITY or this document once and repaint all its open views."
  (let* ((id (or identity documents--identity (user-error "No document identified")))
         (file documents-database)
         (notes (documents-store-notes id)))
    (dolist (buffer (buffer-list))
      (when (and (buffer-live-p buffer) (equal id (buffer-local-value 'documents--identity buffer))
                 (equal file (buffer-local-value 'documents-database buffer)))
        (with-current-buffer buffer
          (documents-cache-notes notes)
          (documents--paint-marks))))))

(defun documents--change-note (action id file note)
  "Perform ACTION on NOTE as chosen in document ID in database FILE."
  (if (eq action 'edit)
      (let* ((buffer (current-buffer))
             (text (read-string "Edit note: " (plist-get note :note)))
             (documents-database file))
        (when (and (string-blank-p text) (not (plist-get note :quote)))
          (user-error "Write a note or delete it"))
        (condition-case err
            (documents-store-edit-note id note (unless (string-blank-p text) text))
          ((error quit)
           (ignore-errors (documents-refresh-notes id))
           (documents--note-error err text)))
        (documents--note-saved buffer id))
    (unless (and (equal id documents--identity) (equal file documents-database))
      (user-error "Document changed.  Choose a note again"))
    (unwind-protect
        (pcase action
          ('delete (documents-store-delete-note id note)
                   (message "%s" (substitute-command-keys "Note deleted.  Restore with \\[documents-restore-note]")))
          ('restore (documents-store-restore-note id note)))
      (documents-refresh-notes id))))

(defvar documents--note-action nil "Action of the current note chooser.")

(defun documents--accept-note (action)
  "Accept the highlighted completion for ACTION if the reader would exit."
  ;; RET can also leave the reader open, e.g. for an incomplete match.
  (unless (catch 'exit (call-interactively (key-binding (kbd "RET"))) 'stay)
    (setq documents--note-action action)
    (exit-minibuffer)))

(defun documents--edit-selected-note ()
  "Edit the note selected in the chooser."
  (interactive)
  (documents--accept-note 'edit))

(defun documents--delete-selected-note ()
  "Delete the note selected in the chooser."
  (interactive)
  (documents--accept-note 'delete))

(defvar-keymap documents-note-chooser-map
  :doc "Additional actions when choosing a note to visit."
  "C-c C-e" #'documents--edit-selected-note
  "C-c C-d" #'documents--delete-selected-note)

(defun documents--read-note (prompt choices)
  "Read one of CHOICES with PROMPT, allowing alternate actions when visiting."
  (if (eq documents--note-action 'goto)
      (minibuffer-with-setup-hook
          (:append (lambda ()
                     (use-local-map (make-composed-keymap documents-note-chooser-map (current-local-map)))))
        (completing-read (substitute-command-keys prompt) choices nil t))
    (completing-read prompt choices nil t)))

(defun documents--choose-note (action prompt &optional page)
  "Choose a note for ACTION with PROMPT, optionally on PAGE only."
  (let* ((notes (documents-kept-notes))
         (id documents--identity)
         (file documents-database)
         (choices (documents--note-choices
                   (if (eq action 'restore) (documents-store-notes id t) notes) page)))
    (unless choices
      (user-error "%s" (cond (page "This page has no notes")
                             ((eq action 'restore) "No deleted notes to restore")
                             (t "This document has no notes"))))
    (let* ((documents--note-action action)
           (answer (documents--read-note prompt choices))
           (note (or (cdr (assoc answer choices)) (user-error "No note selected"))))
      (if (eq documents--note-action 'goto)
          (documents-goto-page (plist-get note :page) (nth 1 (car (plist-get note :areas))) t)
        (documents--change-note documents--note-action id file note)))))

;;;###autoload
(defun documents-edit-note ()
  "Choose a note on this page and correct its text."
  (interactive nil documents-mode)
  (documents--choose-note 'edit "Edit note on page: " (documents-current-page)))

;;;###autoload
(defun documents-delete-note ()
  "Choose a note on this page to delete.
Recover it with \\[documents-restore-note]."
  (interactive nil documents-mode)
  (documents--choose-note 'delete "Delete note on page: " (documents-current-page)))
(put 'documents-delete-note 'romacs-danger t)

;;;###autoload
(defun documents-restore-note ()
  "Choose a deleted note of this document to restore at its original place."
  (interactive nil documents-mode)
  (documents--choose-note 'restore "Restore note: "))

;;;###autoload
(defun documents-goto-note ()
  "Choose a note to visit, edit or delete.
In the chooser, the following actions are available.
\\<documents-note-chooser-map>\\[documents--edit-selected-note] edits a note.
\\[documents--delete-selected-note] deletes it."
  (interactive nil documents-mode)
  (documents--choose-note
   'goto "\\<documents-note-chooser-map>Note (\\[documents--edit-selected-note] edit, \\[documents--delete-selected-note] delete): "))

(provide 'documents-notes)
;;; documents-notes.el ends here
