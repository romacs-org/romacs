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

(declare-function documents--live "documents" ())
(declare-function romacs-document--goto "prims/document.rs" (id page y center &optional sequence))
(declare-function register-read-with-preview "register" (prompt &optional pred))
(declare-function bookmark-get-filename "bookmark" (bookmark-name-or-record))
(declare-function bookmark-prop-get "bookmark" (bookmark-name-or-record prop))
(declare-function documents--title "documents" ())
(defvar documents--pages)
(defvar desktop-buffer-mode-handlers)

;;;; View

(defvar-local documents--page 1 "The page the view reports.")
(defvar-local documents--top 0 "How far down that page the window starts, in points.")
(defvar-local documents--pending nil "Requested (PAGE . TOP) until the view lands, even before it opens.")
(defvar-local documents--sequence 0 "Last goto sent to this view.  Zero denotes its initial layout.")

(defun documents--place ()
  "The (PAGE . TOP) to keep if we leave the document now."
  (or documents--pending (cons documents--page documents--top)))

(defun documents--goto (page y center)
  "Request PAGE at Y with CENTER and remember it until the view answers."
  (let ((id (documents--live)) (target (max 1 (min page documents--pages)))
        (sequence (1+ (mod documents--sequence #xffffffff))))
    (romacs-document--goto id target y center sequence)
    (setq documents--sequence sequence
          documents--pending (cons target (or (and (not center) y) 0)))))

(defun documents--report-place (plist)
  "Record the viewport in PLIST.  A scroll or the latest jump settles it."
  (let ((sequence (plist-get plist :goto)))
    (setq documents--page (plist-get plist :page) documents--top (plist-get plist :top))
    (when (or (null sequence) (and (> sequence 0) (eql sequence documents--sequence)))
      (setq documents--pending nil))))

(defun documents--restore-place (page top)
  "Go to PAGE at TOP, once the view is ready."
  (if documents--pages
      (documents--goto page (and top (> top 0) top) nil)
    (setq documents--pending (cons page (or top 0)))))

;;;; Registers

(cl-defstruct (documents-register (:constructor documents--make-register))
  "A place in a document a register holds."
  file page top)

;;;###autoload
(defun documents-point-to-register (register)
  "Keep the place shown in REGISTER, for \\[jump-to-register]."
  (interactive (list (register-read-with-preview "Place to register: ")) documents-mode)
  (pcase-let ((`(,page . ,top) (documents--place)))
    (set-register register (documents--make-register :file buffer-file-name :page page :top top))))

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
    (princ (format "%s, page %d" (file-name-nondirectory (documents-register-file value))
                   (documents-register-page value)))))

;;;; Bookmarks

;;;###autoload
(defun documents-bookmark-record ()
  "A bookmark of the place shown, or of the one the view is still on its way to."
  (pcase-let ((`(,page . ,top) (documents--place)))
    `(,(format "%s, p. %d" (documents--title) page)
      (filename . ,buffer-file-name) (page . ,page) (top . ,top) (pages . ,documents--pages)
      (handler . documents-bookmark-jump))))

;;;###autoload
(defun documents-bookmark-jump (bookmark)
  "Show the place BOOKMARK holds."
  (documents-visit-place (bookmark-get-filename bookmark) (or (bookmark-prop-get bookmark 'page) 1)
                         (bookmark-prop-get bookmark 'top)))

;;;; Saved sessions

(defun documents--desktop-data (_directory)
  "What a saved session keeps of this buffer."
  (pcase-let ((`(,page . ,top) (documents--place)))
    (list :page page :top top)))

;;;###autoload
(defun documents-restore (file _name data)
  "The buffer of FILE, a document a saved session had at DATA's place."
  (let ((buffer (find-file-noselect file t)))
    (with-current-buffer buffer
      (when (derived-mode-p 'documents-mode)
        (documents--restore-place (or (plist-get data :page) 1) (plist-get data :top))))
    buffer))

;;;###autoload
(with-eval-after-load 'desktop
  (add-to-list 'desktop-buffer-mode-handlers '(documents-mode . documents-restore)))

(provide 'documents-places)
;;; documents-places.el ends here
