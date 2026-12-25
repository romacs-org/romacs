;;; romacs-agent-changes.el --- What a worktree changes, as Git says  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A worktree's own work is what differs from where it left the trunk,
;; committed or not.  The trunk is the nearest of origin's default branch,
;; main, master and what the main checkout has checked out, so commits the
;; worktree only merged are not its own.  Those of another unlanded branch
;; it was made from are, as Git alone cannot say whose they were.  Files
;; Git does not track yet are left out: finding them walks the whole tree.
;;
;; Git runs in the background, one process at a time, with a deadline.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'vc-git-environment)

(cl-defstruct (romacs-agent-changes (:constructor romacs-agent-changes--make) (:copier nil))
  "A worktree's changes at TIME.  COMMON is its repository's Git directory.
FILES maps a path to (STATUS BLOB TO): STATUS ?A, ?M or ?D, BLOB what it
is now (nil while not committed), TO where a moved file went.  It is nil
when Git failed."
  common branch files (time (float-time)))

(defvar romacs-agent-changes--known (make-hash-table :test #'equal)
  "Each scanned worktree's root to its `romacs-agent-changes'.")

(defconst romacs-agent-changes--deadline 20
  "The most seconds Git may take for one worktree.")

(defconst romacs-agent-changes--script
  (concat "exec 2>/dev/null
" vc-git-environment-unset "
export GIT_OPTIONAL_LOCKS=0
cd \"$1\" && own=$(git rev-parse --path-format=absolute --git-dir) &&
common=$(git rev-parse --path-format=absolute --git-common-dir) || exit 1
trunk=$(git for-each-ref --format='%(objectname)' refs/remotes/origin/HEAD refs/heads/main refs/heads/master)
if [ \"$own\" != \"$common\" ] || ! git symbolic-ref -q HEAD >/dev/null; then
  trunk=\"$trunk $(git --git-dir=\"$common\" rev-parse -q --verify HEAD)\"
fi
base=$(git merge-base HEAD $trunk) || base=$(git rev-parse HEAD)
merged=$(git merge-base \"$(git rev-parse -q --verify MERGE_HEAD)\" $trunk) &&
  git merge-base --is-ancestor \"$base\" \"$merged\" && base=$merged
printf '%s\\n' \"$common\" \"$(git symbolic-ref -q --short HEAD)\"
git diff --raw -z --abbrev=40 -M -l1000 --no-ext-diff --ignore-submodules=dirty \"$base\" --")
  "Say worktree $1's repository and branch, a line each, then its changes.
The main checkout's own branch is no trunk to itself.  What an unfinished
merge brings of the trunk is not the worktree's either.")

(defun romacs-agent-changes--git (root then)
  "Run the script in ROOT and call THEN with what it says, or nil when it
fails or passes `romacs-agent-changes--deadline'."
  (let* ((output (generate-new-buffer " *romacs-agent-changes*")) (timer nil)
         (finish (lambda (good)
                   (when timer (cancel-timer timer))
                   ;; The start of a change too large to read whole says enough.
                   (let ((text (and good (with-current-buffer output
                                           (buffer-substring 1 (min (point-max) 1000000))))))
                     (kill-buffer output)
                     ;; Never from the sentinel: the next one's start could run
                     ;; its own sentinel, one inside the other for each worktree.
                     (run-at-time 0 nil then text))))
         (default-directory temporary-file-directory))
    (condition-case nil
        (let ((process (make-process
                        :name "romacs-agent-changes" :buffer output :noquery t :connection-type 'pipe
                        :coding 'utf-8-unix :command (list "sh" "-c" romacs-agent-changes--script "sh" root)
                        :sentinel (lambda (process _)
                                    (unless (process-live-p process)
                                      (funcall finish (and (eq (process-status process) 'exit)
                                                           (eql 0 (process-exit-status process)))))))))
          (setq timer (run-at-time romacs-agent-changes--deadline nil #'delete-process process)))
      (error (funcall finish nil)))))

(defun romacs-agent-changes--read (text)
  "The `romacs-agent-changes' the script's TEXT says."
  (string-match "\\`\\(.*\\)\n\\(.*\\)\n" text)
  (let ((common (match-string 1 text)) (branch (match-string 2 text))
        (fields (split-string (substring text (match-end 0)) "\0")) (files (make-hash-table :test #'equal)))
    (while (and (cddr fields) (string-prefix-p ":" (car fields)))
      (pcase-let* ((`(,_ ,_ ,_ ,new ,status) (split-string (pop fields) " ")) (path (pop fields))
                   (blob (unless (string-match-p "\\`0+\\'" new) new)))
        (pcase (aref status 0)
          (?R (let ((to (pop fields)))
                (puthash path (list ?D nil to) files)
                (puthash to (list ?A blob) files)))
          ((and kind (or ?A ?D)) (puthash path (list kind blob) files))
          (_ (puthash path (list ?M blob) files)))))
    (romacs-agent-changes--make :common common :branch (unless (string-empty-p branch) branch) :files files)))

(defun romacs-agent-changes-of (root)
  "What worktree ROOT was last seen to change, or nil."
  (when-let* ((changes (gethash root romacs-agent-changes--known)) ((romacs-agent-changes-files changes)))
    changes))

(defun romacs-agent-changes-stale-p (root marked)
  "Whether to scan ROOT: never scanned, MARKED as worked in since, or
scanned long ago, which its landing elsewhere asks for.  One where Git
failed waits as long."
  (let ((changes (gethash root romacs-agent-changes--known)))
    (or (null changes) (and marked (romacs-agent-changes-files changes))
        (> (- (float-time) (romacs-agent-changes-time changes)) 600))))

(defun romacs-agent-changes-scan (roots then &optional scanned)
  "Scan ROOTS one after another in the background, then call THEN.
What was known stays until the last is SCANNED, so a reader meanwhile
never sees some old and some new."
  (if roots
      (romacs-agent-changes--git
       (car roots)
       (lambda (text)
         (let ((changes (or (and text (ignore-errors (romacs-agent-changes--read text))) (romacs-agent-changes--make))))
           (romacs-agent-changes-scan (cdr roots) then (cons (cons (car roots) changes) scanned)))))
    (maphash (lambda (root changes)
               (when (> (- (float-time) (romacs-agent-changes-time changes)) 86400)
                 (remhash root romacs-agent-changes--known)))
             romacs-agent-changes--known)
    (pcase-dolist (`(,root . ,changes) scanned) (puthash root changes romacs-agent-changes--known))
    (funcall then)))

(defun romacs-agent-changes-meet (path here there)
  "How the changes HERE and THERE meet at PATH, which both change: (HOW . TO).
HOW is `deleted-there' or `deleted-here' when only that side deletes PATH
or moves it, TO where to, else `changed'.  Nil when both did the same."
  (pcase-let ((`(,mine ,new ,to) (gethash path (romacs-agent-changes-files here)))
              (`(,theirs ,their-new ,their-to) (gethash path (romacs-agent-changes-files there))))
    (cond ((and (eq mine ?D) (eq theirs ?D)) nil)
          ((eq theirs ?D) (cons 'deleted-there their-to))
          ((eq mine ?D) (cons 'deleted-here to))
          ((not (and new (equal new their-new))) (list 'changed)))))

(provide 'romacs-agent-changes)
;;; romacs-agent-changes.el ends here
