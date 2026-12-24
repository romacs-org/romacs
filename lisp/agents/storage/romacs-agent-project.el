;;; romacs-agent-project.el --- The project a session works in  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Sessions of one repository work in its checkout, in directories under it
;; and in its linked worktrees, some removed since.  All are one project.
;; Read from files, no process.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defun romacs-agent-project--main-checkout (gitfile)
  "The main checkout of the linked worktree whose .git file is GITFILE, or
nil when GITFILE names no worktree of a non-bare repository."
  (with-temp-buffer
    (insert-file-contents gitfile)
    (when (re-search-forward "^gitdir: \\(.*\\)$" nil t)
      (let* ((gitdir (file-name-as-directory
                      (expand-file-name (match-string 1) (file-name-directory gitfile))))
             (pointer (expand-file-name "commondir" gitdir)))
        (when (file-regular-p pointer)
          (erase-buffer)
          (insert-file-contents pointer)
          (let ((common (directory-file-name
                         (expand-file-name (string-trim (buffer-string)) gitdir))))
            (when (equal (file-name-nondirectory common) ".git")
              (directory-file-name (file-name-directory common)))))))))

(defun romacs-agent-project--git-top (dir)
  "The nearest of DIR and its parents holding a .git, or nil."
  (let (top)
    (while (and dir (not top))
      (if (file-exists-p (expand-file-name ".git" dir))
          (setq top dir)
        (let ((up (directory-file-name (file-name-directory dir))))
          (setq dir (and (not (equal up dir)) up)))))
    top))

(defun romacs-agent-project-of (cwd)
  "The project CWD belongs to: its git repository's top, the main checkout
for a linked worktree; else CWD itself; nil when CWD is a local directory
no longer there.  A remote CWD is CWD, never touched."
  (if (file-remote-p cwd)
      cwd
    (let ((cwd (directory-file-name (expand-file-name cwd))))
      (when (file-directory-p cwd)
        (let* ((top (romacs-agent-project--git-top cwd))
               (dot (and top (expand-file-name ".git" top))))
          (cond ((null top) cwd)
                ((file-regular-p dot) (or (romacs-agent-project--main-checkout dot) top))
                (t top)))))))

(defconst romacs-agent-project--worktrees-asked 16
  "How many entries of a directory say whether it keeps worktrees.
One that does keeps little else, and one of a session gone may be /tmp.")

(defun romacs-agent-project--of-worktrees (dir)
  "The repository whose linked worktrees DIR keeps side by side, or nil:
one named as DIR is, as `romacs-agent-worktree-directory' lays them out."
  (when (file-directory-p dir)
    (cl-loop for child in (directory-files dir t directory-files-no-dot-files-regexp t romacs-agent-project--worktrees-asked)
             for dot = (expand-file-name ".git" child)
             for main = (and (file-regular-p dot) (romacs-agent-project--main-checkout dot))
             when main
             return (and (equal (file-name-nondirectory main) (file-name-nondirectory dir)) main))))

(defvar romacs-agent-project--homes (make-hash-table :test #'equal)
  "The project of each directory asked of (`romacs-agent-project-home').")

(defun romacs-agent-project--find-home (cwd)
  "CWD's project, for a view: a worktree removed since, or the directory
of them all, is still its repository's."
  (let ((project (romacs-agent-project-of cwd)))
    (cond ((and project (not (equal project cwd))) project)
          ((and project (file-exists-p (expand-file-name ".git" cwd))) project)
          (t (or (romacs-agent-project--of-worktrees (if project cwd (directory-file-name (file-name-directory cwd))))
                 cwd)))))

(defun romacs-agent-project-home (cwd)
  "The directory of the project CWD belongs to, found once and kept: a
view asks at every draw.  `romacs-agent-project-forget' has it found anew."
  (if (file-remote-p cwd) cwd
    (let ((cwd (directory-file-name (expand-file-name cwd))))
      (with-memoization (gethash cwd romacs-agent-project--homes)
        (condition-case nil (romacs-agent-project--find-home cwd) (file-error cwd))))))

(defun romacs-agent-project-forget ()
  "Have each directory's project found anew: repositories come and go."
  (clrhash romacs-agent-project--homes))

(provide 'romacs-agent-project)
;;; romacs-agent-project.el ends here
