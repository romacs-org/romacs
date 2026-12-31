;;; romacs-mail-bridge.el --- Public programmatic interface for Romacs mail -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public entry points into the `mail' subsystem for external callers such
;; as `romacs-agent-mail': account maildir resolution, the connection, cached folders,
;; body/crypto decoding, and opening and inspecting mail views.

;;; Code:

(require 'cl-lib)
(require 'romacs-mail)
(require 'romacs-mail-view)

(declare-function romacs-mail-show--compute-body-data "romacs-mail-message" (msg &optional no-decrypt))
(declare-function romacs-mail-show--body-key "romacs-mail-message" (msg))
(declare-function romacs-mail-show--open "romacs-mail-show" (thread &optional one))
(declare-function romacs-mail-show--render "romacs-mail-show" (&optional keep state))
(declare-function romacs-mail-show--take "romacs-mail-show" (msgs err mark-read))
(declare-function romacs-mail-show-mode "romacs-mail-show" ())
(declare-function romacs-mail-show-flat "romacs-mail-show" (thread-id &optional keep-unread terms))
(declare-function romacs-mail-show "romacs-mail-show" (thread-id &optional query single terms))

(defvar romacs-mail--folders)
(defvar romacs-mail--tag-counts)
(defvar romacs-mail--tags-conn)
(defvar romacs-mail--tags-read)
(defvar romacs-mail--tags-old)
(defvar romacs-mail-show--message-id)
(defvar romacs-mail-show--messages)
(defvar romacs-mail-show--tree)
(defvar romacs-mail-show--rendering)
(defvar romacs-mail-show--expanded)
(defvar romacs-mail-show--body-cache)

(defun romacs-mail-account-maildir (name maildir &optional root)
  "Return normalized MAILDIR path for account NAME relative to ROOT."
  (romacs-mail--normalize-maildir name maildir (or root romacs-mail-root)))

(defun romacs-mail-account-get (plist key &optional fallback)
  "Return KEY from account PLIST, falling back to its `:provider' defaults."
  (romacs-mail--plist-get-or
   plist key (romacs-mail--provider-defaults (plist-get plist :provider)) fallback))

(defun romacs-mail-connection ()
  "The connection to the daemon that takes requests now, or nil.
Compare it by `eq': what a daemon numbers is its own, and another's differs."
  (and (romacs-mail-connected-p) romacs-mail--conn))

(defun romacs-mail-folders-current-p ()
  "Non-nil when the daemon there is now said the folders, and no mail changed.
What changed while there was none is not told once it is there again."
  (and (boundp 'romacs-mail--folders) (> romacs-mail--tags-read romacs-mail--tags-old)
       (eq romacs-mail--tags-conn (romacs-mail-connection))))

(defun romacs-mail-tags-and-folders ()
  "Return (TAGS FOLDERS) as last read, each tag as (TAG . THREADS)."
  (list romacs-mail--tag-counts romacs-mail--folders))

(defun romacs-mail-known-folders ()
  "Return cached daemon mail folders list, or nil when not fetched yet.
Nil too when mail changed since, or the daemon was gone, until they were read
anew: it can be in a folder that is new."
  (and (romacs-mail-folders-current-p) romacs-mail--folders))

(defun romacs-mail-decode-body (msg &optional no-decrypt)
  "Return :text, :html and signature data for daemon `show' message MSG.
With NO-DECRYPT, return only the daemon text and :sealed t for protected mail."
  (require 'romacs-mail-message)
  (romacs-mail-show--compute-body-data msg no-decrypt))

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
       (or (and thread (equal (plist-get ctx :thread) thread)
                (not (buffer-local-value 'romacs-mail-show--message-id buf)))
           (and message (equal (plist-get ctx :message) message)))))
   (buffer-list)))

(defun romacs-mail--standalone-buffer (msg body)
  "Find a standalone view showing MSG with exactly BODY, nil for sealed mail."
  (let ((name (romacs-mail-name msg)))
    (cl-find-if
     (lambda (buf)
       (with-current-buffer buf
         (and (eq major-mode 'romacs-mail-show-mode)
              (equal name romacs-mail-show--message-id)
              (not romacs-mail-show--tree)
              (not romacs-mail-show--rendering)
              romacs-mail-show--messages
              (eq (null body) (not (gethash name romacs-mail-show--expanded)))
              (equal body (gethash (romacs-mail-show--body-key msg) romacs-mail-show--body-cache))
              (cl-every (lambda (key)
                          (equal (gethash key msg) (gethash key (car romacs-mail-show--messages))))
                        '("digest" "path" "thread" "tags")))))
     (buffer-list))))

(defun romacs-mail--new-message-buffer (msg body wanted-p)
  "Render MSG with BODY, folded if nil.  Discard it if WANTED-P lapses."
  (let ((buf (generate-new-buffer "*romacs-mail-message: loading*"))
        (name (romacs-mail-name msg)) keep)
    (unwind-protect
        (with-current-buffer buf
          (romacs-mail-show-mode)
          (romacs-mail-show--open name name)
          (if body
              (puthash (romacs-mail-show--body-key msg) body romacs-mail-show--body-cache)
            (setq romacs-mail-show--expanded (make-hash-table :test #'equal)))
          (when (funcall wanted-p)
            (romacs-mail-show--take (list msg) nil nil)
            (when (and (eq msg (car romacs-mail-show--messages)) (funcall wanted-p))
              (setq keep buf))))
      (unless keep (kill-buffer buf)))))

(defun romacs-mail-open-message-buffer (msg data wanted-p)
  "Show MSG using DATA from `romacs-mail-decode-body' while WANTED-P holds.
Return its buffer without changing windows or unread tags.  Sealed bodies
remain folded until the user explicitly opens them."
  (require 'romacs-mail-show)
  (let ((name (romacs-mail-name msg))
        (body (unless (plist-get data :sealed) data)))
    (unless (and (stringp name) (not (equal name (romacs-mail-message-id name))))
      (user-error "Mail reply has no stamped name"))
    (when (funcall wanted-p)
      ;; Signature details can refill the cache without redrawing the body.
      (if-let* ((buf (romacs-mail--standalone-buffer msg body))
                ((with-current-buffer buf (romacs-mail-show--render))))
          (and (funcall wanted-p) buf)
        (when (funcall wanted-p)
          (romacs-mail--new-message-buffer msg body wanted-p))))))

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
