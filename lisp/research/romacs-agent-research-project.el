;;; romacs-agent-research-project.el --- Local journal bindings  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A checkout's local identity locates a journal.  The portable project
;; ID in its records survives restoration onto a different file system.
;; Never infer continuity from a reused path or a shared remote URL.

;;; Code:

(defun romacs-agent-research-project--locator (project)
  "Identify PROJECT across renames, including replacement of its Git metadata."
  (let* ((dot (expand-file-name ".git" project))
         (owner (if (file-exists-p dot) dot project))
         (process-environment (cons "TZ=UTC0" (cons "LC_ALL=C" process-environment)))
         (stamp (condition-case nil
                    (car (if (eq system-type 'darwin)
                             (process-lines "/usr/bin/stat" "-f" "%d:%i:%B" owner)
                           (process-lines "stat" "-c" "%d:%i:%w" owner)))
                  (error nil))))
    (unless (and stamp (string-match-p "\\`[0-9]+:[0-9]+:[1-9]" stamp))
      (user-error "Cannot establish research project identity"))
    (secure-hash 'sha256 stamp)))

(put 'romacs-agent-research-project--locator 'romacs-lint-cost
     '(wait . "reads filesystem creation time in the journal worker"))

(defun romacs-agent-research-project--id (file)
  "Read an explicit restoration binding from FILE."
  (unless (and (not (file-symlink-p file)) (file-regular-p file)
               (= 64 (file-attribute-size (file-attributes file))))
    (user-error "Invalid research project binding"))
  (with-temp-buffer
    (insert-file-contents-literally file)
    (let ((case-fold-search nil))
      (unless (string-match-p "\\`[0-9a-f]\\{64\\}\\'" (buffer-string))
        (user-error "Invalid research project ID"))
      (buffer-string))))

(defun romacs-agent-research-project--restored (root id)
  "Require the first portable record for ID before opening its directory."
  (let* ((case-fold-search nil)
         (dir (and (string-match-p "\\`[0-9a-f]\\{64\\}\\'" id)
                   (expand-file-name id root)))
         (first (and dir (expand-file-name "000000000001.org" dir))))
    (unless (and first (not (file-symlink-p dir)) (not (file-symlink-p first))
                 (file-regular-p first))
      (user-error "Restored research journal unavailable"))
    dir))

(defun romacs-agent-research-project-directory (root project)
  "Return the journal directory under ROOT for the local canonical PROJECT.
An explicit local binding can reattach restored records to a new checkout."
  (let* ((locator (romacs-agent-research-project--locator project))
         (binding (expand-file-name (concat locator ".binding") root)))
    (if (or (file-exists-p binding) (file-symlink-p binding))
        (romacs-agent-research-project--restored root (romacs-agent-research-project--id binding))
      (expand-file-name locator root))))

(defun romacs-agent-research-project-attach (root project id)
  "Attach restored journal ID under ROOT to canonical PROJECT while offline.
Call only with journal clients stopped.  Refuse an existing binding or
published local journal.  The store validates records on first use."
  (let* ((locator (romacs-agent-research-project--locator (file-truename project)))
         (local (expand-file-name locator root))
         (binding (concat local ".binding")))
    (romacs-agent-research-project--restored root id)
    (when (or (file-symlink-p binding) (file-exists-p binding))
      (user-error "Local project already has a journal binding"))
    (when (or (file-symlink-p local)
              (and (file-directory-p local) (directory-files local nil "\\.org\\'" t 1)))
      (user-error "Local project already has research records"))
    (let ((temporary (make-temp-file (expand-file-name ".binding-" root))))
      (unwind-protect
          (progn
            (write-region id nil temporary nil 'silent)
            (add-name-to-file temporary binding))
        (delete-file temporary)))))

(put 'romacs-agent-research-project-attach 'romacs-lint-cost
     '(write . "binds a restored journal to a local checkout"))

(provide 'romacs-agent-research-project)
;;; romacs-agent-research-project.el ends here
