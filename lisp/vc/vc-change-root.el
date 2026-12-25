;;; vc-change-root.el --- The repository a view is of, and its revisions  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What every view of a repository starts from: its root, whether that is
;; still there after a restart, and a revision of it read with completion.

;;; Code:

(require 'vc)
(require 'romacs-desktop-view)

(defun vc-change-cancel (handle)
  "Stop HANDLE, a backend call's stopper; a call already over is left alone."
  (when (functionp handle) (funcall handle)))

(defun vc-change--root ()
  "The repository root of `default-directory', or a user error."
  (let ((backend (vc-responsible-backend default-directory t)))
    (or (and backend (vc-call-backend backend 'root default-directory))
        (user-error "Not in a version-controlled directory"))))

(defun vc-change-path (file root)
  "The absolute name of FILE, a path in the repository at ROOT as the
backend names it: one starting with a tilde is no home directory."
  (expand-file-name (concat "./" file) root))

(defun vc-change-unlinked-path (file root)
  "FILE's path under ROOT, a true name; refused once a link leads there."
  (let* ((path (vc-change-path file root)) (parent (file-name-directory path)))
    (unless (equal (file-truename parent) parent) (error "%s is behind a link now" file))
    path))

(defvar vc-change-revision-history nil
  "Revisions read for change views.")

(defun vc-change-read-revision (prompt root)
  "Read a revision of ROOT with PROMPT, completing its names.
The names come from the backend as the prompt shows, without waiting."
  (let* ((names nil)
         (stop (vc-call-backend (vc-responsible-backend root) 'change-revisions root
                                (lambda (list _error) (setq names list)))))
    (unwind-protect
        (completing-read prompt (lambda (string predicate action)
                                  (complete-with-action action names string predicate))
                         nil nil nil 'vc-change-revision-history)
      (vc-change-cancel stop))))

(defun vc-change-check-root (root backend)
  "Signal why ROOT is no more the root of the BACKEND repository it was when
a view of it was saved, if it is not: gone, or just inside another one."
  (let ((name (abbreviate-file-name (directory-file-name root)))
        (now (and (file-directory-p root) (vc-responsible-backend root t))))
    (cond ((not (file-directory-p root)) (error "%s no longer exists" name))
          ((not now) (error "%s is no longer under version control" name))
          ((not (and (eq now backend) (file-equal-p (vc-call-backend now 'root root) root)))
           (error "%s is no longer a %s repository of its own" name backend)))))

(defun vc-change-read-changed ()
  "Read this view again, its repository or what it shows of it having
changed: a restored one from the start, whatever it was reading."
  (or (romacs-desktop-view-supersede) (funcall revert-buffer-function nil t)))

(provide 'vc-change-root)
;;; vc-change-root.el ends here
