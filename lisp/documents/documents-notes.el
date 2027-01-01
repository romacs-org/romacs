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

(declare-function documents-query "documents" (query))
(declare-function documents-current-page "documents" ())
(declare-function documents-kept-notes "documents" ())
(declare-function documents-goto-page "documents" (page &optional y center))
(declare-function documents-note-target "documents-lifecycle" (page))
(declare-function documents-keep-note "documents" (page &rest note))
(declare-function documents--clear-marks "documents-lifecycle" ())
(declare-function documents--follow "documents" (plist))
(defvar documents--selection)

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

;;;###autoload
(defun documents-goto-note ()
  "Choose one of the document's notes and go to it."
  (interactive nil documents-mode)
  (let* ((notes (cl-loop for note in (documents-kept-notes)
                         collect (cons (format "%d  %s  %s" (plist-get note :page) (or (plist-get note :note) "")
                                               (truncate-string-to-width
                                                (string-replace "\n" " " (or (plist-get note :quote) "")) 60 nil nil t))
                                       note)))
         (note (cdr (assoc (completing-read "Note: " (or notes (user-error "It has no notes")) nil t) notes))))
    (documents-goto-page (plist-get note :page) (nth 1 (car (plist-get note :areas))) t)))

(provide 'documents-notes)
;;; documents-notes.el ends here
