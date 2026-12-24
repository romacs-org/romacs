;;; vc-git-bisect.el --- Git backend of the bisect popup  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The backend of vc-ops-bisect.el.  A bisect's state is read from the
;; log git keeps of it (BISECT_LOG), no process; its steps run as the
;; operations do, their output kept: it says what is left to test, or
;; which commit is the first bad one.

;;; Code:

(require 'vc-git)

(defun vc-git-bisect-parse (text)
  "TEXT, a BISECT_LOG, as a plist: :good and :skip, the commits marked
so, oldest first; :bad, the commit last marked bad; :first-bad, the
first bad commit once found.  Each commit is (ID . SUBJECT).  Commits
marked with the terms new and old count as bad and good."
  (let ((state (list :good nil :bad nil :skip nil :first-bad nil)))
    (dolist (line (split-string text "\n" t))
      (when (string-match "\\`# \\([a-z' ]+\\): \\[\\([0-9a-f]+\\)\\] ?\\(.*\\)\\'" line)
        (let ((commit (cons (match-string 2 line) (match-string 3 line))))
          (pcase (string-replace "'" "" (match-string 1 line))
            ((or "good" "old") (plist-put state :good (append (plist-get state :good) (list commit))))
            ((or "bad" "new") (plist-put state :bad commit))
            ("skip" (plist-put state :skip (append (plist-get state :skip) (list commit))))
            ((or "first bad commit" "first new commit") (plist-put state :first-bad commit))))))
    state))

(defun vc-git-ops-bisect-state (root)
  "The bisect in progress in ROOT as `vc-git-bisect-parse' reads its log,
with :expected, the commit git checked out to test while the first bad
one is not found (HEAD may be another since); nil when none is in
progress, whatever other operation is.  From files, no process."
  (let* ((git-dir (vc-git--status-git-dir root))
         (log (vc-git--review-file (expand-file-name "BISECT_LOG" git-dir))))
    (when log
      (let ((state (vc-git-bisect-parse log)))
        (plist-put state :expected
                   (and (not (plist-get state :first-bad))
                        (vc-git--review-file (expand-file-name "BISECT_EXPECTED_REV" git-dir))))))))

(defun vc-git--bisect-run (root args callback)
  "Run git ARGS in ROOT and give CALLBACK the step's text and error."
  (let (chunks)
    (vc-git--ops-run root args
                     (lambda (error)
                       (funcall callback (unless error (string-trim (apply #'concat (nreverse chunks)))) error))
                     nil (lambda (text) (push text chunks)))))

(defun vc-git-ops-bisect (root action args callback)
  "Start ACTION of a bisect in ROOT: `start' with ARGS (BAD GOOD...),
`good', `bad' or `skip' with ARGS (ID), the commit marked (nil: the one
checked out), or `reset', back to where it started.  CALLBACK gets
git's output and nil, or nil and git's output when it failed.  Return a
stopper."
  (vc-git--bisect-run root (append (list "bisect" (symbol-name action)) args) callback))

(defun vc-git-ops-bisect-run (root command output callback)
  "Start bisecting ROOT's commits with shell COMMAND, run at each: exit
status 0 good, 125 skip, other bad.  OUTPUT gets the output as it comes;
CALLBACK nil, or the output when it failed.  Return a stopper."
  (vc-git--ops-run root (list "bisect" "run" shell-file-name shell-command-switch command)
                   callback nil output))

(provide 'vc-git-bisect)
;;; vc-git-bisect.el ends here
