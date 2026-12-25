;;; romacs-agent-colleagues.el --- Which sessions change the same files  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Sessions at work in one repository know where they meet, as colleagues
;; do.  This only tells: nothing is asked of a session, held or refused,
;; and none is woken.  What it does with it is its own business.
;;
;; A session works where its commands and edits go, not in its recorded
;; directory, which often stays at the main checkout.  A worktree is whose
;; tools go there most, so reading a colleague's does not claim it, nor
;; does a second session in one checkout.  A delegated task's work is its
;; lead's, the independent session it came from, and only leads are
;; colleagues.
;;
;; Soon after a tool call its worktree is scanned (romacs-agent-changes.el).
;; Task records then show what a session changes and shares with their
;; reader, and the answer to a session's next romacs_* call says once that
;; a colleague changes the same files.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'romacs-mcp)
(require 'romacs-agent-core)
(require 'romacs-agent-state)
(require 'romacs-agent-summary)
(require 'romacs-agent-changes)

(defcustom romacs-agent-colleagues t
  "Whether sessions are told which others change the same files.
It is knowledge only, so `romacs-agent-contact' does not affect it."
  :type 'boolean :group 'romacs-agent)

(defconst romacs-agent-colleagues--uses 3
  "How many tool calls in a worktree make it one a session works in.")

(defconst romacs-agent-colleagues--common 3
  "A file more leads than this change is no news, unless deleted.
Every branch touches a few, such as generated ones.")

(defconst romacs-agent-colleagues--shown 8
  "The most files, or worktrees, named in one list.")

(defconst romacs-agent-colleagues--delay 10
  "How many seconds after a tool call the worktrees are scanned.")

(defvar romacs-agent-colleagues--places nil
  "Session ids to (USED . TOLD), kept across restarts; nil until read.
USED is ((ROOT CALLS TIME)...), its tool calls in each worktree and when
the last was, latest first.  TOLD is ((LEAD . PATHS)...), the colleagues
it knows of and the files it knows one side deleted.")

(defvar romacs-agent-colleagues--marked nil "Worktrees used since the last round.")
(defvar romacs-agent-colleagues--timer nil "The next round's timer, or t during a round.")

;; What the last round found.
(defvar romacs-agent-colleagues--owners (make-hash-table :test #'equal)
  "Worktree roots to the lead who works there.")
(defvar romacs-agent-colleagues--roots (make-hash-table :test #'equal)
  "Leads to the worktree roots they work in.")
(defvar romacs-agent-colleagues--changed (make-hash-table :test #'equal)
  "(REPOSITORY . PATH) to the worktree roots that change it.")
(defvar romacs-agent-colleagues--shared (make-hash-table :test #'equal)
  "Session ids to (SHARING . UNTOLD) since the last comparison: what each
shares (`romacs-agent-colleagues--sharing'), and the part of it not yet
looked at for news (`romacs-agent-colleagues-line').")

;;; Where sessions work

(defun romacs-agent-colleagues--file ()
  "The file keeping `romacs-agent-colleagues--places'."
  (expand-file-name "colleagues" (romacs-agent--state-root)))

(defun romacs-agent-colleagues--all ()
  "The table `romacs-agent-colleagues--places', read when first asked for."
  (with-memoization romacs-agent-colleagues--places
    (let ((kept (ignore-errors (with-temp-buffer (insert-file-contents (romacs-agent-colleagues--file))
                                                 (read (current-buffer))))))
      (if (hash-table-p kept) kept (make-hash-table :test #'equal)))))

(defun romacs-agent-colleagues--place (id)
  "Session ID's (USED . TOLD)."
  (with-memoization (gethash id (romacs-agent-colleagues--all)) (list nil)))

(defun romacs-agent-colleagues--save ()
  "Keep where sessions worked in the last day, and what those still at
work were told."
  (let ((since (- (float-time) 86400)) (print-length nil) (print-level nil))
    (maphash (lambda (id place)
               (unless (or (setcar place (cl-remove-if (lambda (use) (< (nth 2 use) since)) (car place)))
                           (romacs-agent-colleagues--present-p id))
                 (remhash id (romacs-agent-colleagues--all))))
             (romacs-agent-colleagues--all))
    (with-demoted-errors "romacs-agent-colleagues: %S"
      (romacs-mcp-write-private (romacs-agent-colleagues--file)
                                (lambda () (prin1 (romacs-agent-colleagues--all) (current-buffer)))))))

(defconst romacs-agent-colleagues--directory-regexp
  "\\(?:\\`\\|[ \t\n;&|('\"]\\)\\(?:cd\\|pushd\\|-C\\)[ \t]+\\\\?[\"']?\\([~/][^] \t\n\"';&|()\\]*\\)"
  "A command's change to an absolute directory.")

(defun romacs-agent-colleagues--directories (name input)
  "Where tool NAME called with INPUT works: a list of directories and
files, empty when it does not say, or `none' for a tool that only reads."
  (let ((command (gethash "command" input)) (changes (gethash "changes" input)) (from 0) (found nil))
    (cond ((and (equal name "Bash") (stringp command))
           (setq command (substring command 0 (min 4000 (length command))))
           (while (string-match romacs-agent-colleagues--directory-regexp command from)
             (setq from (match-end 0))
             (push (match-string 1 command) found))
           (or found (ensure-list (gethash "cwd" input))))
          ((not (member name '("Edit" "Write" "MultiEdit" "NotebookEdit"))) 'none)
          ((vectorp changes) (delq nil (mapcar (lambda (change) (gethash "path" change)) changes)))
          (t (ensure-list (gethash "file_path" input))))))

(defun romacs-agent-colleagues--root (directory)
  "The root of the Git worktree holding DIRECTORY, or nil."
  (when-let* (((not (file-remote-p directory))) (root (locate-dominating-file directory ".git")))
    (directory-file-name (file-truename root))))

(defun romacs-agent-colleagues--note (session event)
  "Count SESSION's tool call EVENT where it works.
Its end marks the worktree again, which the call may have changed."
  (let ((place (romacs-agent-colleagues--place (romacs-agent-id session))) (input (plist-get event :input)))
    (if (not (eq (plist-get event :state) 'started))
        (when (car place) (cl-pushnew (caaar place) romacs-agent-colleagues--marked :test #'equal))
      (when-let* (((hash-table-p input))
                  (where (or (romacs-agent-colleagues--directories (plist-get event :name) input)
                             (ensure-list (romacs-agent-cwd session))))
                  ((consp where))
                  (roots (delete-dups (delq nil (mapcar #'romacs-agent-colleagues--root where)))))
        (dolist (root roots)
          (let ((calls (1+ (or (cadr (assoc root (car place))) 0))))
            (setcar place (cons (list root calls (float-time)) (assoc-delete-all root (car place))))))
        (setq romacs-agent-colleagues--marked (delete-dups (append roots romacs-agent-colleagues--marked)))))))

;;; Rounds

(defun romacs-agent-colleagues--lead (id)
  "The independent session that session ID works for, maybe itself."
  (cl-loop repeat 20
           for parent = (when-let* ((summary (romacs-agent-summary id))) (romacs-agent-summary-parent summary))
           while parent do (setq id parent))
  id)

(defun romacs-agent-colleagues--present-p (id)
  "Whether session ID is still at work: neither settled nor cancelled."
  (when-let* ((summary (romacs-agent-summary id)))
    (not (or (romacs-agent-summary-cancelled summary) (eq (romacs-agent-summary-state-key summary) 'settled)))))

(defun romacs-agent-colleagues--count ()
  "Leads to ((ROOT . CALLS)...), where they and their tasks work."
  (let ((counts (make-hash-table :test #'equal)))
    (maphash (lambda (id place)
               (let ((lead (romacs-agent-colleagues--lead id)))
                 (pcase-dolist (`(,root ,calls ,_) (car place))
                   (cl-incf (alist-get root (gethash lead counts) 0 nil #'equal) calls))))
             (romacs-agent-colleagues--all))
    counts))

(defun romacs-agent-colleagues--looked-at-p (root counts)
  "Whether ROOT of COUNTS, one lead's, is a main checkout it only looks
around in, having a linked worktree of the repository too."
  (cl-flet ((common (root)
              (when-let* ((changes (romacs-agent-changes-of root))) (romacs-agent-changes-common changes))))
    (and (equal (common root) (expand-file-name ".git" root))
         (cl-loop for (other . calls) in counts
                  thereis (and (>= calls romacs-agent-colleagues--uses) (not (equal other root))
                               (equal (common other) (common root)))))))

(defun romacs-agent-colleagues--assign ()
  "Say again which lead works where: who made most calls there.
One no longer at work leaves it no one's, not a later reader's."
  (let ((most (make-hash-table :test #'equal))
        (owners (make-hash-table :test #'equal)) (roots (make-hash-table :test #'equal)))
    (maphash (lambda (lead counts)
               (pcase-dolist (`(,root . ,calls) counts)
                 (when (and (>= calls romacs-agent-colleagues--uses) (> calls (cdr (gethash root most '(nil . 0))))
                            (not (romacs-agent-colleagues--looked-at-p root counts)))
                   (puthash root (cons lead calls) most))))
             (romacs-agent-colleagues--count))
    (maphash (lambda (root best)
               (when (romacs-agent-colleagues--present-p (car best))
                 (puthash root (car best) owners)
                 (push root (gethash (car best) roots))))
             most)
    (setq romacs-agent-colleagues--owners owners romacs-agent-colleagues--roots roots)))

(defun romacs-agent-colleagues--compare ()
  "Say again which worktrees change each file."
  (romacs-agent-colleagues--assign)
  (clrhash romacs-agent-colleagues--changed)
  (clrhash romacs-agent-colleagues--shared)
  (dolist (root (hash-table-keys romacs-agent-colleagues--owners))
    (when-let* ((changes (romacs-agent-changes-of root)))
      (dolist (path (hash-table-keys (romacs-agent-changes-files changes)))
        (push root (gethash (cons (romacs-agent-changes-common changes) path) romacs-agent-colleagues--changed))))))

(defun romacs-agent-colleagues--round ()
  "Scan the worktrees that may have changed, then compare them."
  (setq romacs-agent-colleagues--timer nil)
  (romacs-agent-colleagues--assign)
  (let ((stale (cl-remove-if-not
                (lambda (root) (romacs-agent-changes-stale-p root (member root romacs-agent-colleagues--marked)))
                (hash-table-keys romacs-agent-colleagues--owners))))
    (setq romacs-agent-colleagues--marked nil romacs-agent-colleagues--timer t)
    (romacs-agent-changes-scan stale (lambda ()
                                       (setq romacs-agent-colleagues--timer nil)
                                       (romacs-agent-colleagues--compare)
                                       (romacs-agent-colleagues--save)
                                       (when romacs-agent-colleagues--marked (romacs-agent-colleagues--soon))))))

(defun romacs-agent-colleagues--soon ()
  "Have a round run soon, if none is due or under way."
  (unless romacs-agent-colleagues--timer
    (setq romacs-agent-colleagues--timer
          (run-at-time romacs-agent-colleagues--delay nil #'romacs-agent-colleagues--round))))

(defun romacs-agent-colleagues--on-event (session event)
  "Note where SESSION's tool call EVENT works, for the next round.
One replayed as an editor attaches was made before, and maybe counted."
  (when (and romacs-agent-colleagues (eq (plist-get event :type) 'tool)
             (romacs-agent--event-live-p session event))
    (romacs-agent-colleagues--note session event)
    (when romacs-agent-colleagues--marked (romacs-agent-colleagues--soon))))

(add-hook 'romacs-agent-event-functions #'romacs-agent-colleagues--on-event)

;;; What a session reads

(defun romacs-agent-colleagues--worktrees (id)
  "The worktrees session ID works in: a lead's are its tasks' too."
  (let ((lead (romacs-agent-colleagues--lead id)))
    (if (equal id lead) (gethash lead romacs-agent-colleagues--roots)
      (cl-loop for (root calls _) in (car (romacs-agent-colleagues--place id))
               when (and (>= calls romacs-agent-colleagues--uses)
                         (equal lead (gethash root romacs-agent-colleagues--owners)))
               collect root))))

(defun romacs-agent-colleagues--common-p (roots)
  "Whether more leads than a few work in ROOTS, which change one file."
  (and (length> roots romacs-agent-colleagues--common)
       (length> (delete-dups (mapcar (lambda (root) (gethash root romacs-agent-colleagues--owners)) roots))
                romacs-agent-colleagues--common)))

(defun romacs-agent-colleagues--meetings (here lead)
  "Where worktree HERE of LEAD meets those of others: (LEAD THERE HOW
PATH TO)..., HOW as `romacs-agent-changes-meet' says it, or `common' for
a file many change."
  (when-let* ((changes (romacs-agent-changes-of here)))
    (cl-loop
     for path in (hash-table-keys (romacs-agent-changes-files changes))
     for roots = (gethash (cons (romacs-agent-changes-common changes) path) romacs-agent-colleagues--changed)
     for changed = (if (romacs-agent-colleagues--common-p roots) 'common 'changed)
     append (cl-loop
             for there in roots for theirs = (gethash there romacs-agent-colleagues--owners)
             for met = (and theirs (not (equal theirs lead))
                            (romacs-agent-changes-meet path changes (romacs-agent-changes-of there)))
             when met collect (list theirs there (if (eq (car met) 'changed) changed (car met)) path (cdr met))))))

(defun romacs-agent-colleagues--shared-of (id)
  "Session ID's (SHARING . UNTOLD) of `romacs-agent-colleagues--shared'."
  (with-memoization (gethash id romacs-agent-colleagues--shared)
    (let* ((lead (romacs-agent-colleagues--lead id))
           (sharing (seq-group-by #'car (cl-loop for here in (romacs-agent-colleagues--worktrees id)
                                                 append (romacs-agent-colleagues--meetings here lead)))))
      (cons sharing sharing))))

(defun romacs-agent-colleagues--sharing (id)
  "What session ID shares with its colleagues: ((LEAD . ITEMS)...), ITEMS
as `romacs-agent-colleagues--meetings' says them."
  (car (romacs-agent-colleagues--shared-of id)))

(defun romacs-agent-colleagues--files (items &rest hows)
  "The files of ITEMS that meet as one of HOWS, a moved one with where to:
the first few and how many more there are."
  (let* ((files (sort (delete-dups (cl-loop for (_ _ how path to) in items when (memq how hows)
                                            collect (if to (format "%s (now %s)" path to) path)))
                      #'string<))
         (more (- (length files) romacs-agent-colleagues--shown)))
    (if (> more 0) (append (seq-take files romacs-agent-colleagues--shown) (list (format "and %d more" more))) files)))

(defun romacs-agent-colleagues--tell (reader lead items)
  "Session READER now knows of ITEMS, what it shares with LEAD.
Return whether that is news: a colleague it did not know of, met over
more than common files, or a file newly deleted on one side."
  (let* ((place (romacs-agent-colleagues--place reader)) (known (assoc lead (cdr place)))
         (deleted (cl-loop for (_ _ how path _) in items when (memq how '(deleted-there deleted-here)) collect path))
         (new (cl-set-difference deleted (cdr known) :test #'equal)))
    (when (or new (and (not known) (cl-some (lambda (item) (not (eq (nth 2 item) 'common))) items)))
      (setcdr place (cons (cons lead (append new (cdr known))) (assoc-delete-all lead (cdr place))))
      t)))

(defun romacs-agent-colleagues--work-json (root)
  "What is changed in worktree ROOT, or nil for nothing."
  (when-let* ((changes (romacs-agent-changes-of root))
              (count (hash-table-count (romacs-agent-changes-files changes))) ((> count 0)))
    (romacs-mcp--object "worktree" root "branch" (or (romacs-agent-changes-branch changes) :null)
                        "changedFiles" count)))

(defun romacs-agent-colleagues-describe (task id reader)
  "Add to TASK, session ID's record, what ID changes (work) and shares
with session READER (sharedWithYou), each only when there is any."
  (when romacs-agent-colleagues
    (let* ((roots (romacs-agent-colleagues--worktrees id)) (lead (romacs-agent-colleagues--lead id))
           (work (delq nil (mapcar #'romacs-agent-colleagues--work-json roots)))
           (items (and reader (cl-remove-if-not (lambda (item) (member (nth 1 item) roots))
                                                (cdr (assoc lead (romacs-agent-colleagues--sharing reader))))))
           (shared (romacs-mcp--object)))
      (when work (puthash "work" (vconcat (seq-take work romacs-agent-colleagues--shown)) task))
      (when items
        (pcase-dolist (`(,key . ,hows) '(("deletedThere" deleted-there) ("deletedHere" deleted-here)
                                         ("sameFiles" changed common)))
          (when-let* ((files (apply #'romacs-agent-colleagues--files items hows))) (puthash key (vconcat files) shared)))
        (puthash "sharedWithYou" shared task)
        (romacs-agent-colleagues--tell reader lead items)))))

(defun romacs-agent-colleagues--sentence (lead items)
  "Say what the reader of ITEMS shares with colleague LEAD."
  (let* ((summary (romacs-agent-summary lead)) (objective (romacs-agent-summary-objective summary)))
    (concat
     (format "\"%s\"%s is also at work in this repository." (romacs-agent-summary-title summary)
             (if objective (format " (now: %s)" objective) ""))
     (cl-loop for (how . words) in '((deleted-there . "Deleted or moved there, changed here:")
                                     (deleted-here . "Deleted or moved here, changed there:")
                                     (changed . "Changed on both sides:"))
              for files = (romacs-agent-colleagues--files items how)
              when files concat (format " %s %s." words (string-join files ", ")))
     (format " Its work is in %s (task %s)."
             (string-join (seq-take (delete-dups (mapcar #'cadr items)) romacs-agent-colleagues--shown) ", ") lead))))

(defun romacs-agent-colleagues-line (reader)
  "What session READER should know of its colleagues now, or nil.
It is news once: asking again gives nil until a file is newly deleted.
More than three colleagues wait for the next answer.
Every tool's answer asks, so what was looked at once is not again: only a
comparison can make it news."
  (when romacs-agent-colleagues
    (let ((shared (romacs-agent-colleagues--shared-of reader)) (lines nil) (untold nil))
      (pcase-dolist ((and group `(,lead . ,items)) (cdr shared))
        (cond ((or (length> lines 2) (not (romacs-agent-colleagues--present-p lead))) (push group untold))
              ((romacs-agent-colleagues--tell reader lead items)
               (push (romacs-agent-colleagues--sentence lead items) lines))))
      (setcdr shared (nreverse untold))
      (and lines (string-join (nreverse lines) "\n")))))

(defun romacs-agent-colleagues-add (reader tool answer)
  "ANSWER of TOOL to session READER, with what it should know of its
colleagues when there is news and ANSWER is an object of Romacs's own."
  (if-let* (((and (hash-table-p answer) (string-prefix-p "romacs_" tool)))
            (line (with-demoted-errors "romacs-agent-colleagues: %S" (romacs-agent-colleagues-line reader)))
            ;; ANSWER may be one its handler keeps.
            (told (copy-hash-table answer)))
      (progn (puthash "colleagues" line told) told)
    answer))

(provide 'romacs-agent-colleagues)
;;; romacs-agent-colleagues.el ends here
