;;; romacs-agent-changes.el --- What a worktree changes, as Git says  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A worktree's own work is what differs from where it left the trunk,
;; committed or not.  The trunk is the nearest of origin's default branch,
;; main, master and what the main checkout has checked out, so commits the
;; worktree only merged are not its own.  Those of another unlanded branch
;; it was made from or merged are, as Git alone cannot say whose they
;; were.  Files Git does not track yet are left out: finding them walks
;; the whole tree.
;;
;; Git runs in the background, one process at a time, with a deadline.
;; What it said is kept until the worktree is scanned again.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(cl-defstruct (romacs-agent-changes (:constructor romacs-agent-changes--make) (:copier nil))
  "A worktree's changes.  COMMON is its repository's Git directory, TRUNK
the commits its BASE was chosen from.  FILES maps a path to (STATUS OLD
NEW TO): STATUS ?A, ?M or ?D, OLD and NEW its blobs (NEW nil while not
committed), TO where a moved file went.  HUNKS maps a path to the lines
of OLD changed, as (FIRST . LAST).  FAILED is when a scan failed."
  common branch trunk base (files (make-hash-table :test #'equal))
  (hunks (make-hash-table :test #'equal)) failed)

(defvar romacs-agent-changes--known (make-hash-table :test #'equal)
  "Each scanned worktree's root to its `romacs-agent-changes'.")

(defconst romacs-agent-changes--deadline 20
  "The most seconds one Git job may take.")

(defconst romacs-agent-changes--retry 600
  "How many seconds a worktree whose scan failed is left alone.")

(defconst romacs-agent-changes--scan-script
  "own=$(git rev-parse --path-format=absolute --git-dir) &&
common=$(git rev-parse --path-format=absolute --git-common-dir) || exit 1
trunk=$(git for-each-ref --format='%(objectname)' refs/remotes/origin/HEAD refs/heads/main refs/heads/master)
main=$(git --git-dir=\"$common\" rev-parse -q --verify HEAD)
all=\"$trunk $main\"
if [ \"$own\" != \"$common\" ] || ! git symbolic-ref -q HEAD >/dev/null; then trunk=$all; fi
base=$(git merge-base HEAD $trunk 2>/dev/null) || base=$(git rev-parse HEAD)
merged=$(git merge-base \"$(git rev-parse -q --verify MERGE_HEAD)\" $trunk) &&
  git merge-base --is-ancestor \"$base\" \"$merged\" && base=$merged
printf '%s\\n' \"$common\" \"$(git symbolic-ref -q --short HEAD)\" \"$(echo $all)\" \"$base\"
git diff --raw -z --abbrev=40 -M -l1000 --no-ext-diff --ignore-submodules=dirty \"$base\" -- | head -c 1000000"
  "Say a worktree's repository, branch, trunk and base, a line each, then
its changes.  The main checkout's own branch is no trunk to itself.  What
an unfinished merge brings of the trunk is not the worktree's either.")

(defconst romacs-agent-changes--hunks-script
  "base=$1; shift
git -c core.quotePath=false diff -U0 --no-color --no-ext-diff --no-textconv --no-renames \\
  --src-prefix=a/ --dst-prefix=b/ \"$base\" -- \"$@\" | grep -a -E '^(--- a/|@@ )' | head -c 1000000"
  "Say which lines since commit $1 the other arguments' files change.")

(defun romacs-agent-changes--git (root script arguments then)
  "Run SCRIPT with ARGUMENTS in ROOT and call THEN with its output.
THEN gets nil when it fails or passes `romacs-agent-changes--deadline'."
  (let* ((output (generate-new-buffer " *romacs-agent-changes*")) (timer nil)
         (command (concat "exec 2>/dev/null\nunset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE\n"
                          "export GIT_OPTIONAL_LOCKS=0\ncd \"$1\" || exit 1\nshift\n" script))
         (finish (lambda (status)
                   (when timer (cancel-timer timer))
                   (let ((text (and (buffer-live-p output) (with-current-buffer output (buffer-string)))))
                     (when (buffer-live-p output) (kill-buffer output))
                     ;; Never from the sentinel: the next job's start could run
                     ;; its own sentinel, one inside the other for each worktree.
                     (run-at-time 0 nil then (and (eql status 0) text)))))
         (default-directory temporary-file-directory))
    (condition-case nil
        (let ((process (make-process
                        :name "romacs-agent-changes" :buffer output :noquery t :connection-type 'pipe
                        :coding 'utf-8-unix
                        :command (cl-list* "sh" "-c" command "sh" root arguments)
                        :sentinel (lambda (process _)
                                    (unless (process-live-p process)
                                      (funcall finish (and (eq (process-status process) 'exit)
                                                           (process-exit-status process))))))))
          (setq timer (run-at-time romacs-agent-changes--deadline nil
                                   (lambda () (when (process-live-p process) (delete-process process))))))
      (error (funcall finish nil)))))

;;; Reading Git's answers

(defun romacs-agent-changes--blob (id)
  "Blob ID, or nil for the zeros Git writes when it has none."
  (unless (string-match-p "\\`0+\\'" id) id))

(defun romacs-agent-changes--read-files (fields files)
  "Put the changes in FIELDS, the parts of `git diff --raw -z', into FILES."
  (while (and (cddr fields) (string-prefix-p ":" (car fields)))
    (pcase-let* ((`(,_ ,_ ,old ,new ,status) (split-string (pop fields) " "))
                 (old (romacs-agent-changes--blob old)) (new (romacs-agent-changes--blob new))
                 (path (pop fields)))
      (pcase (aref status 0)
        (?R (when-let* ((to (pop fields)))
              (puthash path (list ?D old nil to) files)
              (puthash to (list ?A nil new) files)))
        (?A (puthash path (list ?A nil new) files))
        (?D (puthash path (list ?D old nil) files))
        (_ (puthash path (list ?M old new) files)))))
  files)

(defun romacs-agent-changes--read (text)
  "The `romacs-agent-changes' the scan script's TEXT says."
  (string-match "\\`\\(.*\\)\n\\(.*\\)\n\\(.*\\)\n\\(.*\\)\n" text)
  (let ((branch (match-string 2 text)) (raw (substring text (match-end 0))))
    (romacs-agent-changes--make
     :common (match-string 1 text) :branch (unless (string-empty-p branch) branch)
     :trunk (match-string 3 text) :base (match-string 4 text)
     :files (romacs-agent-changes--read-files (split-string raw "\0") (make-hash-table :test #'equal)))))

(defun romacs-agent-changes--read-hunks (text hunks)
  "Put the changed lines TEXT, the hunk script's answer, says into HUNKS."
  (let ((path nil))
    (dolist (line (split-string text "\n" t))
      (cond ((string-prefix-p "--- a/" line) (setq path (string-trim-right (substring line 6) "\t")))
            ((and path (string-match "\\`@@ -\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)?" line))
             (let ((first (string-to-number (match-string 1 line)))
                   (count (if (match-string 2 line) (string-to-number (match-string 2 line)) 1)))
               (push (cons first (+ first (max 0 (1- count)))) (gethash path hunks))))))))

;;; Scanning

(defun romacs-agent-changes-of (root)
  "What worktree ROOT was last seen to change, or nil."
  (when-let* ((changes (gethash root romacs-agent-changes--known)))
    (unless (romacs-agent-changes-failed changes) changes)))

(defun romacs-agent-changes-resting-p (root)
  "Whether ROOT's scan failed too recently to try again."
  (when-let* ((changes (gethash root romacs-agent-changes--known))
              (failed (romacs-agent-changes-failed changes)))
    (< (- (float-time) failed) romacs-agent-changes--retry)))

(defun romacs-agent-changes-forget (keep)
  "Forget the worktrees whose root KEEP, a predicate, does not accept."
  (dolist (root (hash-table-keys romacs-agent-changes--known))
    (unless (funcall keep root) (remhash root romacs-agent-changes--known))))

(defun romacs-agent-changes-scan (roots then)
  "Scan ROOTS one after another in the background, then call THEN."
  (if (null roots) (funcall then)
    (romacs-agent-changes--git
     (car roots) romacs-agent-changes--scan-script nil
     (lambda (text)
       (puthash (car roots)
                (or (and text (ignore-errors (romacs-agent-changes--read text)))
                    (romacs-agent-changes--make :failed (float-time)))
                romacs-agent-changes--known)
       (romacs-agent-changes-scan (cdr roots) then)))))

(defun romacs-agent-changes-read-lines (wanted then)
  "Learn which lines changed in WANTED, a list of (ROOT . PATHS), then
call THEN."
  (if-let* ((next (car wanted)))
      (let ((changes (gethash (car next) romacs-agent-changes--known)))
        (romacs-agent-changes--git
         (car next) romacs-agent-changes--hunks-script (cons (romacs-agent-changes-base changes) (cdr next))
         (lambda (text)
           (let ((hunks (romacs-agent-changes-hunks changes)))
             (dolist (path (cdr next)) (puthash path nil hunks))
             (when text (ignore-errors (romacs-agent-changes--read-hunks text hunks))))
           (romacs-agent-changes-read-lines (cdr wanted) then))))
    (funcall then)))

;;; Comparing

(defun romacs-agent-changes--lines-known-p (path changes)
  "Whether CHANGES has the lines of PATH it changes."
  (not (eq (gethash path (romacs-agent-changes-hunks changes) :unknown) :unknown)))

(defun romacs-agent-changes--same-lines-p (path here there)
  "Whether HERE and THERE change the same lines of PATH."
  ;; Both run from the file's end to its start, as they were read.
  (let ((mine (gethash path (romacs-agent-changes-hunks here)))
        (theirs (gethash path (romacs-agent-changes-hunks there)))
        (same nil))
    (while (and mine theirs (not same))
      (cond ((> (caar mine) (cdar theirs)) (pop mine))
            ((> (caar theirs) (cdar mine)) (pop theirs))
            (t (setq same t))))
    same))

(defun romacs-agent-changes-meet (path here there)
  "How the changes HERE and THERE meet at PATH, which both change.
`deleted-there' and `deleted-here' when only that side deletes or moves
it, `same-lines', `same-file', `unread' when their lines are not known
yet, or nil when both did the same."
  (pcase-let ((`(,mine ,old ,new) (gethash path (romacs-agent-changes-files here)))
              (`(,theirs ,their-old ,their-new) (gethash path (romacs-agent-changes-files there))))
    (cond ((and (eq mine ?D) (eq theirs ?D)) nil)
          ((eq theirs ?D) 'deleted-there)
          ((eq mine ?D) 'deleted-here)
          ((and new (equal new their-new)) nil)
          ((and (eq mine ?A) (eq theirs ?A)) 'same-lines)
          ;; Lines of different originals cannot be compared.
          ((not (equal old their-old)) 'same-file)
          ((not (and (romacs-agent-changes--lines-known-p path here)
                     (romacs-agent-changes--lines-known-p path there)))
           'unread)
          ((romacs-agent-changes--same-lines-p path here there) 'same-lines)
          (t 'same-file))))

(provide 'romacs-agent-changes)
;;; romacs-agent-changes.el ends here
