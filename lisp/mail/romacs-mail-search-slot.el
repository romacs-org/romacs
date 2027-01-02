;;; romacs-mail-search-slot.el --- Where the daemon keeps a list's rows -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The daemon keeps the rows of most searches in a slot of its index, a place
;; (CONNECTION . NUMBER) here, until it is told that nobody shows them.  Each slot
;; has one owner, a list or a preview of one, and `romacs-mail-search-slot-set' is
;; all that changes whose it is: what a list had before is released there, and so
;; as it is killed or gets another mode.  An answer that no list takes is released
;; as it comes.  Nobody waits for that, and nothing is said to another daemon than
;; the one that keeps the rows: a new one starts with none, and one that goes on
;; drops those of a connection as that ends.

;;; Code:

(require 'romacs-mail)
(require 'romacs-mail-find)
(require 'romacs-mail-view)

(defvar-local romacs-mail-search--slot nil
  "(CONNECTION . NUMBER) of the slot the daemon keeps this list's rows in, or nil.")

(defun romacs-mail-search-slot-of (result)
  "The slot that RESULT, a `search' just answered or nil, has its rows in, or nil."
  (when-let* ((number (and result (gethash "search" result))) ((integerp number)))
    (cons romacs-mail--conn number)))

(defun romacs-mail-search-slot-number ()
  "The number of this list's slot for the daemon asked now, or nil."
  (and (eq (car romacs-mail-search--slot) romacs-mail--conn) (cdr romacs-mail-search--slot)))

(defun romacs-mail-search-slot--same-p (one other)
  "Whether ONE and OTHER are the same slot, or both nil."
  (and (eq (car one) (car other)) (eql (cdr one) (cdr other))))

(defun romacs-mail-search-slot--release (slot)
  "Have the daemon that keeps rows in SLOT, or nil, drop them."
  (when (and slot (eq (car slot) romacs-mail--conn) (romacs-mail-connected-p) (romacs-mail-find-capable-p "release"))
    (romacs-mail-request "release" (romacs-rpc-object "search" (cdr slot)))))

(defun romacs-mail-search-slot-set (slot)
  "Have this list own SLOT, or none if nil, and no more what it had."
  (let ((before romacs-mail-search--slot))
    (setq romacs-mail-search--slot slot)
    (unless (romacs-mail-search-slot--same-p before slot) (romacs-mail-search-slot--release before))))

(defun romacs-mail-search-slot-give (list)
  "The slot of LIST, a buffer, which has none from now on: the caller's to set."
  (with-current-buffer list
    (prog1 romacs-mail-search--slot (setq romacs-mail-search--slot nil))))

(defun romacs-mail-search-slot-untaken (replaced result)
  "Release a new slot in a discarded RESULT.
The slot REPLACED by the request may already have moved to another list
or been released when its owner ended."
  (let ((slot (romacs-mail-search-slot-of result)))
    (unless (romacs-mail-search-slot--same-p slot replaced)
      (romacs-mail-search-slot--release slot))))

(defun romacs-mail-search-slot-end ()
  "Release this list's slot, and give up what it asked: it ends."
  (romacs-mail-view-end-search)
  (romacs-mail-search-slot-set nil))

(defun romacs-mail-search-slot-track ()
  "Release this list's slot as it is killed or gets another mode."
  (add-hook 'kill-buffer-hook #'romacs-mail-search-slot-end nil t)
  (add-hook 'change-major-mode-hook #'romacs-mail-search-slot-end nil t))

(provide 'romacs-mail-search-slot)
;;; romacs-mail-search-slot.el ends here
