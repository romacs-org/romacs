;;; romacs-mail-bridge.el --- Public programmatic interface for Romacs mail -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public entry points into the `mail' subsystem for external callers such
;; as `romacs-agent-mail': account maildir resolution, cached folders,
;; body/crypto decoding, and read-only inspection of open mail views.

;;; Code:

(require 'cl-lib)
(require 'romacs-mail)

(declare-function romacs-mail-show--compute-body-data "romacs-mail-message" (msg))
(declare-function romacs-mail-show-flat "romacs-mail-show" (thread-id &optional keep-unread terms))
(declare-function romacs-mail-show "romacs-mail-show" (thread-id &optional query single terms))

(defvar romacs-mail--folders)

(defun romacs-mail-account-maildir (name maildir &optional root)
  "Return normalized MAILDIR path for account NAME relative to ROOT."
  (romacs-mail--normalize-maildir name maildir (or root romacs-mail-root)))

(defun romacs-mail-account-get (plist key &optional fallback)
  "Return KEY from account PLIST, falling back to its `:provider' defaults."
  (romacs-mail--plist-get-or
   plist key (romacs-mail--provider-defaults (plist-get plist :provider)) fallback))

(defun romacs-mail-known-folders ()
  "Return cached daemon mail folders list, or nil when not fetched yet."
  (and (boundp 'romacs-mail--folders) romacs-mail--folders))

(defun romacs-mail-decode-body (msg)
  "Return (:text :sig-status :sig-info) for daemon `show' message MSG."
  (require 'romacs-mail-message)
  (romacs-mail-show--compute-body-data msg))

(defun romacs-mail-view-context (buffer)
  "Return a read-only plist describing mail BUFFER, or nil if not a mail view."
  (when-let* (((buffer-live-p buffer)) (context (buffer-local-value 'romacs-mail-context-function buffer)))
    (with-current-buffer buffer (funcall context))))

(defun romacs-mail-find-view-buffer (thread &optional message)
  "Find a live mail view buffer of the mails THREAD or MESSAGE, or nil."
  (cl-find-if
   (lambda (buf)
     (when-let* ((ctx (romacs-mail-view-context buf))
                 ((member (plist-get ctx :kind) '("show" "tree"))))
       (or (and thread (equal (plist-get ctx :thread) thread))
           (and message (equal (plist-get ctx :message) message)))))
   (buffer-list)))

(defun romacs-mail-open-thread-buffer (thread &optional query keep-unread)
  "Open the thread of the mail THREAD and return its buffer.
No window changes.  QUERY marks matches in tree view; KEEP-UNREAD leaves
unread messages unread."
  (require 'romacs-mail-show)
  (save-window-excursion
    (if keep-unread
        (romacs-mail-show-flat thread t)
      (romacs-mail-show thread query))
    (current-buffer)))

(provide 'romacs-mail-bridge)
;;; romacs-mail-bridge.el ends here
