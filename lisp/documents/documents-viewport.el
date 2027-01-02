;;; documents-viewport.el --- Where a document view is  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; The view reports its actual page and offset.  Navigation and saves
;; use the requested place while a jump is pending.  Only the answer
;; to that jump or a scroll can settle it, never a layout report.

;;; Code:

(declare-function romacs-document--goto "prims/document.rs" (id page y center &optional sequence))

(defvar-local documents--viewport-function nil "Called after requests affecting a staged viewport.")
(defvar-local documents--id nil "The view's surface id, or nil.")
(defvar-local documents--pages nil "How many pages it has, once open.")
(defvar-local documents--page nil "The page reached, or nil until the reader or the stored page gives one.")
(defvar-local documents--top 0 "How far down that page the window starts, in points.")
(defvar-local documents--pending nil "Requested (PAGE . TOP) until the view lands, even before it opens.")
(defvar-local documents--sequence 0 "Last goto sent to this view.  Zero denotes its initial layout.")

(defun documents--live ()
  "This buffer's view, which must be open."
  (or (and documents--pages documents--id) (user-error "The document is still opening")))

(defun documents--place ()
  "The reader's (PAGE . TOP), or nil while it is unknown.
It belongs to the buffer and outlives every edition shown there."
  (or documents--pending (and documents--page (cons documents--page documents--top))))

(defun documents--goto (page y center)
  "Request PAGE at Y with CENTER and remember it until the view answers."
  (let ((id (documents--live)) (target (max 1 (min page documents--pages)))
        (sequence (1+ (mod documents--sequence #xffffffff))))
    (romacs-document--goto id target y center sequence)
    (when documents--viewport-function (funcall documents--viewport-function))
    (setq documents--sequence sequence
          documents--pending (cons target (or (and (not center) y) 0)))))

(defun documents--report-place (plist)
  "Record the viewport in PLIST.  A scroll or the latest jump settles it.
A first layout says nothing of where the reader was."
  (let ((sequence (plist-get plist :goto)))
    (when (or documents--page (null sequence) (> sequence 0))
      (setq documents--page (plist-get plist :page) documents--top (plist-get plist :top)))
    (when (or (null sequence) (and (> sequence 0) (eql sequence documents--sequence)))
      (setq documents--pending nil))))

(defun documents--resume-place (stored)
  "Go where the reader asked to be.  STORED speaks only while that is unknown."
  (cond (documents--pending
         (pcase-let ((`(,page . ,top) documents--pending))
           (documents--goto page (and (> top 0) top) nil)))
        (documents--page)
        (stored (documents--goto stored nil nil))
        (t (setq documents--page 1))))

(defun documents--restore-place (page top)
  "Go to PAGE at TOP, once the view is ready."
  (when page
    (if documents--pages
        (documents--goto page (and top (> top 0) top) nil)
      (setq documents--pending (cons page (or top 0))))))

(defun documents--desktop-data (_directory)
  "What a saved session keeps of this buffer."
  (when-let* ((place (documents--place)))
    (list :page (car place) :top (cdr place))))

(defvar-local documents--back nil "Pages left by a jump, latest first.")
(defvar-local documents--forward nil "Pages left by going back, latest first.")
(defun documents-current-page ()
  "Return the requested or shown physical page in this document, from 1."
  (or (car (documents--place)) 1))

;;;; Going about

(defun documents--navigation-page ()
  "Return the last requested page or the reported viewport page."
  (documents-current-page))

(defun documents--goto-page (page &optional y center)
  "Go to PAGE, its number in the file, Y points down it; `documents-back' returns.
CENTER shows Y a third of the way down the window rather than at its top."
  (if (not documents--pages)
      (setq documents--pending (cons page (or y 0)))
    (setq page (max 1 (min page documents--pages)))
    (unless (= page (documents--navigation-page))
      (push (documents--navigation-page) documents--back)
      (setq documents--forward nil))
    (documents--goto page y center)))

(defun documents-back ()
  "Go to the page the last jump left."
  (interactive)
  (let ((page (or (pop documents--back) (user-error "No jump to go back from"))))
    (push (documents--navigation-page) documents--forward)
    (documents--goto page nil nil)))

(defun documents-forward ()
  "Go to the page `documents-back' left."
  (interactive)
  (let ((page (or (pop documents--forward) (user-error "No jump to go forward to"))))
    (push (documents--navigation-page) documents--back)
    (documents--goto page nil nil)))

(defun documents--set-pages (pages)
  "Record the view's count of PAGES."
  (setq documents--pages pages))

(defun documents--accept-place (id place)
  "Start view ID at its drawn PLACE, or take the reader's place along."
  (setq documents--sequence 0 documents--back nil documents--forward nil)
  (documents--set-pages (and id (if place (plist-get place :pages) documents--pages)))
  (if (and place (documents--place))
      (documents--report-place place)
    (setq documents--pending (documents--place)))
  (setq documents--id id))

(provide 'documents-viewport)
;;; documents-viewport.el ends here
