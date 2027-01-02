;;; documents-places.el --- Places in documents: registers, bookmarks, sessions  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Where in a document to go back to, however it was kept: a register, a
;; bookmark or a saved session.  Each holds a file, a page and how far
;; down it the window's top was, in points.  Its commands run in a
;; document's buffer and its handlers are what registers, bookmarks and
;; sessions call.  All save the requested place until the view answers.

;;; Code:

(require 'cl-lib)
(require 'documents-viewport)

(declare-function register-read-with-preview "register" (prompt &optional pred))
(declare-function bookmark-get-filename "bookmark" (bookmark-name-or-record))
(declare-function bookmark-prop-get "bookmark" (bookmark-name-or-record prop))
(declare-function documents--title "documents" ())
(defvar desktop-buffer-mode-handlers)

;;;; Registers

(cl-defstruct (documents-register (:constructor documents--make-register))
  "A place in a document a register holds."
  file page top)

;;;###autoload
(defun documents-point-to-register (register)
  "Keep the place shown in REGISTER, for \\[jump-to-register]."
  (interactive (list (register-read-with-preview "Place to register: ")) documents-mode)
  (let ((place (documents--place)))
    (set-register register (documents--make-register :file buffer-file-name :page (car place) :top (cdr place)))))

(defun documents-visit-place (file page top)
  "Show FILE with PAGE's point TOP at the window's top."
  (switch-to-buffer (find-file-noselect file))
  (unless (derived-mode-p 'documents-mode) (user-error "%s is not viewed as a document" file))
  (documents--restore-place page top))

(with-eval-after-load 'register
  (cl-defmethod register-val-jump-to ((value documents-register) _arg)
    (documents-visit-place (documents-register-file value) (documents-register-page value)
                           (documents-register-top value)))
  (cl-defmethod register-val-describe ((value documents-register) _verbose)
    (princ (file-name-nondirectory (documents-register-file value)))
    (when-let* ((page (documents-register-page value))) (princ (format ", page %d" page)))))

;;;; Bookmarks

;;;###autoload
(defun documents-bookmark-record ()
  "A bookmark of the place shown, or of the one the view is still on its way to.
Until the document is open its file names it, for its title is long to wait for."
  (let ((place (documents--place))
        (name (if documents--pages (documents--title) (file-name-base buffer-file-name))))
    `(,(if place (format "%s, p. %d" name (car place)) name)
      (filename . ,buffer-file-name) ,@(when place `((page . ,(car place)) (top . ,(cdr place))))
      (pages . ,documents--pages)
      ;; `bookmark-make-record' appends defaults destructively. Give it a fresh tail.
      ,(cons 'handler #'documents-bookmark-jump))))

;;;###autoload
(defun documents-bookmark-jump (bookmark)
  "Show the place BOOKMARK holds."
  (documents-visit-place (bookmark-get-filename bookmark) (bookmark-prop-get bookmark 'page)
                         (bookmark-prop-get bookmark 'top)))

;;;; Saved sessions

;;;###autoload
(defun documents-restore (file _name data)
  "The buffer of FILE, a document a saved session had at DATA's place."
  (let ((buffer (find-file-noselect file t)))
    (with-current-buffer buffer
      (when (derived-mode-p 'documents-mode)
        (documents--restore-place (plist-get data :page) (plist-get data :top))))
    buffer))

;;;###autoload
(with-eval-after-load 'desktop
  (add-to-list 'desktop-buffer-mode-handlers '(documents-mode . documents-restore)))

(provide 'documents-places)
;;; documents-places.el ends here
