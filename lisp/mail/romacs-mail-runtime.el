;;; romacs-mail-runtime.el --- Where mail's daemon listens and its files wait -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The `romacs-mail' daemon's socket and the files that need not outlast a
;; login: in `$XDG_RUNTIME_DIR', else in directories in /tmp checked to be
;; this user's alone, as other services' are (romacs-service-socket.el).

;;; Code:

(require 'romacs-service-socket)

(defun romacs-mail-runtime--dirs ()
  "Return Romacs's runtime directory and the one of its sockets in it.
Without a login's own they are in /tmp, by the user's number.
An empty or relative `$XDG_RUNTIME_DIR' counts as unset, as the daemon has it
too, in `runtime_dir' of its schema.rs."
  (romacs-service-core-private-ancestors (xdg-runtime-dir) (user-uid)))

(defun romacs-mail-ensure-runtime-dirs ()
  "Make the directories in /tmp the user's own, or signal why they are not.
Those of a login are private already, and the daemon makes them."
  (unless (xdg-runtime-dir)
    (mapc #'romacs-service-ensure-private-dir (romacs-mail-runtime--dirs))))

(defun romacs-mail-runtime-file (name)
  "Return the file or directory NAME of mail's in Romacs's runtime directory."
  (expand-file-name name (expand-file-name "mail" (car (romacs-mail-runtime--dirs)))))

(defun romacs-mail-socket-path ()
  "Return the Unix socket path of the `romacs-mail' daemon."
  (expand-file-name "mail.sock" (cadr (romacs-mail-runtime--dirs))))

(defun romacs-mail-make-runtime-dir (name)
  "Make mail's directory NAME in Romacs's runtime directory, private.
Return it, or signal when another user owns where it would be."
  (let ((dir (romacs-mail-runtime-file name)))
    (if (xdg-runtime-dir)
        (progn (make-directory dir t) (set-file-modes dir #o700))
      (romacs-mail-ensure-runtime-dirs)
      (romacs-service-ensure-private-dir (file-name-directory dir))
      (romacs-service-ensure-private-dir dir))
    dir))

(provide 'romacs-mail-runtime)
;;; romacs-mail-runtime.el ends here
