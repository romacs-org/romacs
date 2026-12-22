;;; warm-restart-paths.el --- Locate session images and hand them to the next server  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Derived from warm-restart.el (a GNU Emacs package for the same hand-off
;; between two Emacs processes) by Thanos Apollo, version 0.4.1.

;;; Commentary:
;; The old process publishes an image for a named server.  The new
;; process claims the image when it starts, then removes the pending file.

;;; Code:

(defvar warm-restart-directory)

;; A file name operation, on an absolute local name too, goes to the host
;; of a remote `default-directory'.
(defmacro warm-restart-locally (&rest body)
  "Run BODY where a local file name names a local file.
From a buffer whose directory is remote that is a temporary buffer: the
image records each buffer's own directory, so none is bound."
  (declare (indent 0) (debug t))
  (let ((run (make-symbol "run")))
    `(let ((,run (lambda () ,@body)))
       (if (not (and default-directory (file-remote-p default-directory)))
           (funcall ,run)
         (with-temp-buffer
           (setq default-directory "/")
           (funcall ,run))))))

(defun warm-restart--base-directory ()
  "Return the image directory without creating it or loading warm restart."
  (warm-restart-locally
    (file-name-as-directory
     (expand-file-name (or (bound-and-true-p warm-restart-directory)
                           (expand-file-name "romacs/warm-restart/" (or (getenv "XDG_STATE_HOME") "~/.local/state")))))))

(defun warm-restart--directory ()
  "The image directory, made private when new."
  (warm-restart-locally
    (let ((dir (warm-restart--base-directory)))
      (unless (file-directory-p dir)
        (with-file-modes #o700 (make-directory dir t)))
      dir)))

(defun warm-restart--image-name ()
  "A new image's file name, which names one attempt at a restart alone, to
the microsecond: a successor taken back looks for its own image or plan
until this session ends, and must not find the next attempt's.  Names sort
by time and end in a digit, as `romacs-restart-record' has them."
  (expand-file-name (format "%s-%d.image" (format-time-string "%Y%m%dT%H%M%S%6N") (emacs-pid))
                    (warm-restart--directory)))

(defun warm-restart--pending-path (server &optional directory)
  "Return SERVER's pending image pointer in DIRECTORY without creating it."
  (expand-file-name (format "pending-%s" server)
                    (or directory (warm-restart--base-directory))))

(defun warm-restart-pending-file (server)
  "The file naming the image server SERVER's successor restores, while a
restart of it is under way."
  (warm-restart--pending-path server (warm-restart--directory)))

(defun warm-restart--pending-image (server)
  "The image SERVER's pending record names, or nil: once that image is
claimed, its text is its claim's, which crash recovery finds."
  (warm-restart-locally
    (let ((record (warm-restart--pending-path server)))
      (when (file-readable-p record)
        (let ((image (with-temp-buffer (insert-file-contents record) (buffer-string))))
          (and (file-regular-p image) image))))))

(defun warm-restart--publish-pending (image server)
  "Name IMAGE as what the next server SERVER restores.  Beside IMAGE,
its .server file names SERVER, so its restore removes just this record."
  (with-temp-file (concat (file-name-sans-extension image) ".server") (insert server))
  (with-temp-file (warm-restart-pending-file server) (insert (expand-file-name image))))

(defun warm-restart--withdraw-pending (image server)
  (dolist (file (list (warm-restart-pending-file server) (concat (file-name-sans-extension image) ".server")))
    (ignore-errors (delete-file file))))

(defun warm-restart--claim-pending (file)
  "Remove the pending record naming image FILE, which this process claimed."
  (let ((sidecar (concat (file-name-sans-extension file) ".server")))
    (when (file-readable-p sidecar)
      (let ((record (warm-restart-pending-file (with-temp-buffer (insert-file-contents sidecar) (buffer-string)))))
        (when (equal (ignore-errors (with-temp-buffer (insert-file-contents record) (buffer-string)))
                     (expand-file-name file))
          (delete-file record)))
      (delete-file sidecar))))

(provide 'warm-restart-paths)
;;; warm-restart-paths.el ends here
