;;; romacs-replace-file.el --- Write a whole file in one step -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; For a small file Lisp keeps something in and rewrites whole: a crash
;; while it is written must not lose what it held.  A visited buffer is
;; saved so by romacs-save.el.

;;; Code:

(defun romacs-replace-file (file insert)
  "Make FILE hold what INSERT, called in an empty buffer, puts there.
It is replaced in one step: a crash, an error or a quit leaves it as it
was, and no temporary file unless Romacs itself died.  A symbolic link
stays, the file it leads to is replaced, and that keeps its mode.  Text
is written in `coding-system-for-write', UTF-8 when that is nil."
  (let* ((target (file-truename file))
         (modes (or (file-modes target) (logand #o666 (default-file-modes))))
         ;; Not `make-temp-file', which lets other turns run.
         (temporary (format "%s.%d-%x.tmp" target (emacs-pid) (random most-positive-fixnum)))
         (ours (not (file-attributes temporary)))
         (coding-system-for-write (or coding-system-for-write 'utf-8-unix))
         (write-region-inhibit-fsync nil) (create-lockfiles nil))
    (when (file-directory-p target) (signal 'file-error (list "Is a directory" target)))
    (unwind-protect
        (progn
          (condition-case err (write-region "" nil temporary nil 'silent nil 'excl)
            (file-already-exists (setq ours nil) (signal (car err) (cdr err))))
          ;; Nobody reads it before it has the mode it is to have.
          (set-file-modes temporary #o600)
          (with-temp-file temporary (funcall insert))
          (set-file-modes temporary modes)
          (rename-file temporary target t)
          (setq ours nil))
      (when ours (ignore-errors (delete-file temporary))))))

(provide 'romacs-replace-file)
;;; romacs-replace-file.el ends here
