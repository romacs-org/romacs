;;; romacs-agent-colleagues.el --- Which sessions change the same files  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Sessions at work in one repository know where they meet, as colleagues
;; do.  This only tells: nothing is asked of a session, held or refused,
;; and none is woken.  What it does with it is its own business.
;;
;; A worktree is whose tools go there most (romacs-agent-places.el), so
;; reading a colleague's does not claim it.  What is changed there is
;; Git's to say (romacs-agent-changes.el).  A delegated task's work is also its lead's,
;; the independent session it came from, and only leads are colleagues.
;;
;; A tool call marks its worktree.  Soon after, marked ones are scanned in
;; the background and compared.  Task records then show what a session
;; changes and shares with their reader, and a session that shares a file
;; one side deletes, or lines both change, reads so once in the answer to
;; its next romacs_* call.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'romacs-mcp)
(require 'romacs-agent-core)
(require 'romacs-agent-state)
(require 'romacs-agent-summary)
(require 'romacs-agent-changes)
(require 'romacs-agent-places)

(defcustom romacs-agent-colleagues t
  "Whether sessions are told which others change the same files.
It is knowledge only, so `romacs-agent-contact' does not affect it."
  :type 'boolean :group 'romacs-agent)

(defconst romacs-agent-colleagues--uses 3
  "How many tool calls in a worktree make it one a session works in.")

(defconst romacs-agent-colleagues--shown 8
  "The most files, or worktrees, named in one list.")

(defvar romacs-agent-colleagues--leads (make-hash-table :test #'equal)
  "Worktree roots to the ids of the leads who work there, as last compared.")
(defvar romacs-agent-colleagues--roots (make-hash-table :test #'equal)
  "Lead ids to the worktrees they work in, as last compared.")
(defvar romacs-agent-colleagues--shared (make-hash-table :test #'equal)
  "Lead ids to what they share, as last compared: a list of (LEAD HERE
THERE HOW PATH TO), a colleague, the worktree on each side, how the
changes meet (`romacs-agent-changes-meet', or `same-checkout') and where
a moved file went.")

;;; Whose a worktree is

(defun romacs-agent-colleagues--lead (id)
  "The independent session that session ID works for: itself, or the one
its parents lead to."
  (let ((seen nil) (parent id))
    (while (and parent (not (member parent seen)))
      (setq id parent)
      (push id seen)
      (setq parent (when-let* ((summary (romacs-agent-summary id))) (romacs-agent-summary-parent summary))))
    id))

(defun romacs-agent-colleagues--made (id)
  "The worktree made for delegated session ID, or nil."
  (when-let* ((summary (romacs-agent-summary id)) (made (romacs-agent-summary-worktree summary)))
    (directory-file-name made)))

(defun romacs-agent-colleagues--present-p (id)
  "Whether session ID is still at work: neither settled nor cancelled."
  (when-let* ((summary (romacs-agent-summary id)))
    (not (or (romacs-agent-summary-cancelled summary) (eq (romacs-agent-summary-state-key summary) 'settled)))))

(defun romacs-agent-colleagues--count-calls ()
  "Each worktree root to ((LEAD . CALLS)...), of the leads at work.
CALLS is t for the lead whose delegated task the worktree was made for.
A worktree none used of late is no one's."
  (let ((present (make-hash-table :test #'equal)) (roots (make-hash-table :test #'equal)))
    (dolist (id (hash-table-keys romacs-agent--sessions))
      (let ((lead (romacs-agent-colleagues--lead id))
            (made (romacs-agent-colleagues--made id)))
        (when (eq t (with-memoization (gethash lead present)
                      (or (romacs-agent-colleagues--present-p lead) 'gone)))
          (pcase-dolist (`(,root . ,calls) (romacs-agent-places-recent id))
            (let ((before (alist-get lead (gethash root roots) 0 nil #'equal)))
              (setf (alist-get lead (gethash root roots) nil nil #'equal)
                    (or (eq before t) (equal root made) (+ before calls))))))))
    roots))

(defun romacs-agent-colleagues--workers (counts)
  "The leads COUNTS, ((LEAD . CALLS)...), says a worktree is the work of."
  (if-let* ((owner (rassq t counts))) (list (car owner))
    (let ((least (max romacs-agent-colleagues--uses (/ (apply #'max 0 (mapcar #'cdr counts)) 2.0))))
      (cl-loop for (lead . calls) in counts when (>= calls least) collect lead))))

(defun romacs-agent-colleagues--leave-main (leads)
  "LEADS without those a main checkout is only a place to look around for:
who has a linked worktree of the repository works there."
  (let ((linked (make-hash-table :test #'equal)))
    (cl-flet ((common (root) (when-let* ((changes (romacs-agent-changes-of root))) (romacs-agent-changes-common changes)))
              (main-p (root common) (equal common (expand-file-name ".git" root))))
      (dolist (root (hash-table-keys leads))
        (when-let* ((common (common root)) ((not (main-p root common))))
          (setf (gethash common linked) (append (gethash root leads) (gethash common linked)))))
      (dolist (root (hash-table-keys leads) leads)
        (when-let* ((common (common root)) ((main-p root common)))
          (if-let* ((left (cl-set-difference (gethash root leads) (gethash common linked) :test #'equal)))
              (puthash root left leads)
            (remhash root leads)))))))

(defun romacs-agent-colleagues--assign ()
  "Say again which leads work in each worktree."
  (let ((leads (make-hash-table :test #'equal)))
    (maphash (lambda (root counts)
               (when-let* ((workers (romacs-agent-colleagues--workers counts))) (puthash root workers leads)))
             (romacs-agent-colleagues--count-calls))
    (setq romacs-agent-colleagues--leads (romacs-agent-colleagues--leave-main leads))))

;;; Comparing

(defun romacs-agent-colleagues--by-path ()
  "Each path changed in several worktrees of a repository to their roots,
as a list of (PATH . ROOTS)."
  (let ((repositories (make-hash-table :test #'equal)) (met nil))
    (dolist (root (hash-table-keys romacs-agent-colleagues--leads))
      (when-let* ((changes (romacs-agent-changes-of root)))
        (let ((paths (with-memoization (gethash (romacs-agent-changes-common changes) repositories)
                       (make-hash-table :test #'equal))))
          (dolist (path (hash-table-keys (romacs-agent-changes-files changes)))
            (push root (gethash path paths))))))
    (dolist (paths (hash-table-values repositories) met)
      (maphash (lambda (path roots) (when (cdr roots) (push (cons path roots) met))) paths))))

(defun romacs-agent-colleagues--apart-p (one other)
  "Whether worktrees ONE and OTHER are the work of different leads."
  (not (cl-intersection (gethash one romacs-agent-colleagues--leads) (gethash other romacs-agent-colleagues--leads)
                        :test #'equal)))

(defconst romacs-agent-colleagues--crowd 16
  "A file changed in more worktrees than this is news only when deleted.")

(defun romacs-agent-colleagues--pairs (path roots)
  "The pairs of ROOTS to compare at PATH, as (HERE . THERE) both ways.
Of a crowd, those where one side deletes it: all of them would cost
their square, and that everyone changes it says little."
  (let* ((deleted (and (length> roots romacs-agent-colleagues--crowd)
                       (cl-remove-if-not (lambda (root)
                                           (eq ?D (car (gethash path (romacs-agent-changes-files
                                                                      (romacs-agent-changes-of root))))))
                                         roots)))
         (sides (if (length> roots romacs-agent-colleagues--crowd) deleted roots)))
    (cl-loop for here in sides
             nconc (cl-loop for there in roots
                            when (and (not (equal here there)) (romacs-agent-colleagues--apart-p here there))
                            collect (cons here there)
                            and when deleted collect (cons there here)))))

(defun romacs-agent-colleagues--meetings (met)
  "Where the worktrees of MET (`romacs-agent-colleagues--by-path') meet:
a list of (HERE THERE HOW PATH TO), each pair both ways."
  (cl-loop for (path . roots) in met
           nconc (cl-loop
                  for (here . there) in (romacs-agent-colleagues--pairs path roots)
                  for how = (romacs-agent-changes-meet path (romacs-agent-changes-of here)
                                                 (romacs-agent-changes-of there))
                  for deleted = (pcase how ('deleted-there there) ('deleted-here here))
                  when how collect
                  (list here there how path
                        (and deleted (nth 3 (gethash path (romacs-agent-changes-files
                                                           (romacs-agent-changes-of deleted)))))))))

(defun romacs-agent-colleagues--checkouts ()
  "The worktrees with changes that several leads work in, as meetings."
  (let ((found nil))
    (maphash (lambda (root leads)
               (when-let* (((cdr leads))
                           (changes (romacs-agent-changes-of root))
                           ((not (hash-table-empty-p (romacs-agent-changes-files changes)))))
                 (push (list root root 'same-checkout root nil) found)))
             romacs-agent-colleagues--leads)
    found))

(defun romacs-agent-colleagues--unread (meetings)
  "The files of MEETINGS whose changed lines must be read, as (ROOT . PATHS)."
  (let ((wanted nil))
    (pcase-dolist (`(,here ,_ ,how ,path ,_) meetings)
      (when (eq how 'unread) (push path (alist-get here wanted nil nil #'equal))))
    ;; What does not fit one command stays `same-file'.
    (mapcar (lambda (entry) (cons (car entry) (seq-take (delete-dups (cdr entry)) 300))) wanted)))

(defun romacs-agent-colleagues--keep (meetings)
  "Keep MEETINGS by the leads who meet, and where each lead works."
  (let ((shared (make-hash-table :test #'equal)) (roots (make-hash-table :test #'equal)))
    (maphash (lambda (root leads) (dolist (lead leads) (push root (gethash lead roots))))
             romacs-agent-colleagues--leads)
    (pcase-dolist (`(,here ,there ,how . ,rest) meetings)
      (dolist (mine (gethash here romacs-agent-colleagues--leads))
        (dolist (theirs (gethash there romacs-agent-colleagues--leads))
          (unless (equal mine theirs)
            (push (cl-list* theirs here there (if (eq how 'unread) 'same-file how) rest) (gethash mine shared))))))
    (setq romacs-agent-colleagues--roots roots
          romacs-agent-colleagues--shared shared)))

;;; Rounds

(defconst romacs-agent-colleagues--gap 20
  "The fewest seconds between two rounds of scans.")

(defconst romacs-agent-colleagues--settling 4
  "How many seconds after a tool call its worktree is scanned.")

(defvar romacs-agent-colleagues--timer nil "The next round's timer.")
(defvar romacs-agent-colleagues--running nil "Whether a round is under way.")
(defvar romacs-agent-colleagues--last 0 "When the last round began.")

(defun romacs-agent-colleagues--stale ()
  "The worktrees at work to scan: marked, never scanned, or scanned
before their repository's trunk moved."
  (let ((trunks (make-hash-table :test #'equal)) (marked romacs-agent-places-marked))
    (dolist (root (hash-table-keys romacs-agent-colleagues--leads))
      (when-let* ((changes (romacs-agent-changes-of root)))
        (cl-pushnew (romacs-agent-changes-trunk changes) (gethash (romacs-agent-changes-common changes) trunks)
                    :test #'equal)))
    (cl-remove-if-not
     (lambda (root)
       (and (not (romacs-agent-changes-resting-p root))
            (or (member root marked)
                (let ((changes (romacs-agent-changes-of root)))
                  (or (null changes) (cdr (gethash (romacs-agent-changes-common changes) trunks)))))))
     (hash-table-keys romacs-agent-colleagues--leads))))

(defun romacs-agent-colleagues--soon ()
  "Have a round run soon, if none is due or under way."
  (unless (or romacs-agent-colleagues--timer romacs-agent-colleagues--running)
    (setq romacs-agent-colleagues--timer
          (run-at-time (max romacs-agent-colleagues--settling
                            (- (+ romacs-agent-colleagues--last romacs-agent-colleagues--gap) (float-time)))
                       nil #'romacs-agent-colleagues--round))))

(defun romacs-agent-colleagues--on-event (session event)
  "Note where SESSION's tool call EVENT works, for the next round.
One replayed as an editor attaches was made before, and maybe counted."
  (when (and romacs-agent-colleagues (eq (plist-get event :type) 'tool)
             (romacs-agent--event-live-p session event))
    (romacs-agent-places-note (romacs-agent-id session) event)
    (romacs-agent-colleagues--soon)))

(add-hook 'romacs-agent-event-functions #'romacs-agent-colleagues--on-event)

(defun romacs-agent-colleagues--round ()
  "Scan the worktrees that may have changed, then compare them."
  (setq romacs-agent-colleagues--timer nil
        romacs-agent-colleagues--running t
        romacs-agent-colleagues--last (float-time))
  (romacs-agent-colleagues--step
   (lambda ()
     (romacs-agent-places-count)
     (romacs-agent-colleagues--assign)
     (romacs-agent-changes-forget (lambda (root) (gethash root romacs-agent-colleagues--leads)))
     (let ((stale (romacs-agent-colleagues--stale)))
       (setq romacs-agent-places-marked nil)
       (romacs-agent-changes-scan
        stale (lambda () (romacs-agent-colleagues--step #'romacs-agent-colleagues--compare)))))))

(defun romacs-agent-colleagues--step (function)
  "Call FUNCTION, a step of a round, ending the round should it fail."
  (condition-case err (funcall function)
    ((error quit)
     (setq romacs-agent-colleagues--running nil)
     (message "romacs-agent-colleagues: %s" (error-message-string err)))))

(defun romacs-agent-colleagues--compare (&optional read)
  "Say again what sessions share.  Unless READ, first read the changed
lines that needs."
  (romacs-agent-colleagues--leave-main romacs-agent-colleagues--leads)
  (let* ((meetings (romacs-agent-colleagues--meetings (romacs-agent-colleagues--by-path)))
         (unread (and (not read) (romacs-agent-colleagues--unread meetings))))
    (if unread
        (romacs-agent-changes-read-lines
         unread (lambda () (romacs-agent-colleagues--step (lambda () (romacs-agent-colleagues--compare t)))))
      (romacs-agent-colleagues--keep (nconc (romacs-agent-colleagues--checkouts) meetings))
      (romacs-agent-places-save)
      (setq romacs-agent-colleagues--running nil)
      (when (romacs-agent-places-pending-p) (romacs-agent-colleagues--soon)))))

;;; What a session reads

(defun romacs-agent-colleagues--worktrees (id lead)
  "The worktrees session ID works in, LEAD its lead: a lead's are its
tasks' too."
  (let ((roots (gethash lead romacs-agent-colleagues--roots)))
    (if (equal id lead) roots
      (let ((made (romacs-agent-colleagues--made id)) (used (romacs-agent-places-recent id)))
        (cl-loop for root in roots
                 when (or (equal root made)
                          (>= (alist-get root used 0 nil #'equal) romacs-agent-colleagues--uses))
                 collect root)))))

(defun romacs-agent-colleagues--sharing (id &optional with)
  "What session ID shares with session WITH, or with every colleague:
as `romacs-agent-colleagues--shared' keeps it, a file once for each
colleague and each way they meet."
  (let* ((lead (romacs-agent-colleagues--lead id)) (here (romacs-agent-colleagues--worktrees id lead))
         (other (and with (romacs-agent-colleagues--lead with)))
         (there (and with (romacs-agent-colleagues--worktrees with other)))
         (seen (make-hash-table :test #'equal)))
    (cl-loop for item in (gethash lead romacs-agent-colleagues--shared)
             for key = (list (car item) (nth 3 item) (nth 4 item))
             when (and (not (gethash key seen)) (member (nth 1 item) here)
                       (or (null with) (and (equal (car item) other) (member (nth 2 item) there))))
             do (puthash key t seen) and collect item)))

(defun romacs-agent-colleagues--files (items how)
  "The files of ITEMS that meet as HOW, by name, a moved one with where it went."
  (sort (cl-loop for (_ _ _ this path to) in items when (eq this how)
                 collect (if to (format "%s (now %s)" path to) path))
        #'string<))

(defun romacs-agent-colleagues--short (names)
  "NAMES, the first few and how many more there are."
  (let ((more (- (length names) romacs-agent-colleagues--shown)))
    (if (> more 0)
        (append (seq-take names romacs-agent-colleagues--shown) (list (format "and %d more" more)))
      names)))

(defun romacs-agent-colleagues--strong (items)
  "Those of ITEMS likely to matter, all but a file changed apart, each as
the (HOW . PATH) a session's place keeps once it was told."
  (cl-loop for (_ _ _ how path) in items unless (eq how 'same-file) collect (cons how path)))

(defun romacs-agent-colleagues--work-json (root)
  "What is changed in worktree ROOT, or nil for nothing."
  (when-let* ((changes (romacs-agent-changes-of root))
              (count (hash-table-count (romacs-agent-changes-files changes)))
              ((> count 0)))
    (romacs-mcp--object "worktree" root "branch" (or (romacs-agent-changes-branch changes) :null)
                        "changedFiles" count)))

(defun romacs-agent-colleagues--shared-json (items)
  "ITEMS, what a reader shares with a session, as an object."
  (let ((object (romacs-mcp--object)))
    (pcase-dolist (`(,key . ,how) '(("sameCheckout" . same-checkout) ("deletedThere" . deleted-there)
                                    ("deletedHere" . deleted-here) ("sameLines" . same-lines)
                                    ("sameFiles" . same-file)))
      (when-let* ((files (romacs-agent-colleagues--files items how)))
        (puthash key (vconcat (romacs-agent-colleagues--short files)) object)))
    object))

(defun romacs-agent-colleagues-describe (task id reader)
  "Add to TASK, session ID's record, what ID changes (work) and shares
with session READER (sharedWithYou), each only when there is any."
  (when romacs-agent-colleagues
    (when-let* ((work (delq nil (mapcar #'romacs-agent-colleagues--work-json
                                        (romacs-agent-colleagues--worktrees id (romacs-agent-colleagues--lead id))))))
      (setq work (sort work (lambda (a b) (> (gethash "changedFiles" a) (gethash "changedFiles" b)))))
      (puthash "work" (vconcat (seq-take work romacs-agent-colleagues--shown)) task))
    (when-let* ((items (and reader (not (equal reader id)) (romacs-agent-colleagues--sharing reader id))))
      (puthash "sharedWithYou" (romacs-agent-colleagues--shared-json items) task)
      (romacs-agent-colleagues--told reader (romacs-agent-colleagues--lead id) items))))

(defun romacs-agent-colleagues--untold (reader lead items)
  "What matters of ITEMS, which READER shares with LEAD, as (NEW . KNOWN):
the meetings it was not told of and those it was."
  (let ((told (make-hash-table :test #'equal)))
    (dolist (meeting (cdr (assoc lead (romacs-agent-places-told (romacs-agent-places-of reader)))))
      (puthash meeting t told))
    (let ((groups (seq-group-by (lambda (meeting) (gethash meeting told)) (romacs-agent-colleagues--strong items))))
      (cons (alist-get nil groups) (alist-get t groups)))))

(defun romacs-agent-colleagues--told (reader lead items)
  "Session READER now knows of ITEMS, what it shares with LEAD."
  (when-let* ((new (car (romacs-agent-colleagues--untold reader lead items)))
              (place (romacs-agent-places-of reader)))
    (setf (alist-get lead (romacs-agent-places-told place) nil nil #'equal)
          (append new (cdr (assoc lead (romacs-agent-places-told place))))
          (romacs-agent-places-unsaved place) t)))

(defun romacs-agent-colleagues--news (reader)
  "What session READER shares and should be told, as ((LEAD . ITEMS)...):
where as much is new as was told and still holds."
  (cl-loop for (lead . items) in (seq-group-by #'car (romacs-agent-colleagues--sharing reader))
           for (new . known) = (romacs-agent-colleagues--untold reader lead items)
           when (and new (>= (length new) (length known)) (romacs-agent-colleagues--present-p lead))
           collect (cons lead items)))

(defun romacs-agent-colleagues--sentence (lead items)
  "Say what the reader of ITEMS shares with colleague LEAD."
  (let* ((summary (romacs-agent-summary lead)) (objective (romacs-agent-summary-objective summary))
         (apart (length (romacs-agent-colleagues--files items 'same-file))))
    (concat
     (format "\"%s\"%s is also at work in this repository." (romacs-agent-summary-title summary)
             (if objective (format " (now: %s)" objective) ""))
     (cl-loop for (how . words) in '((same-checkout . "You both work in the checkout")
                                     (deleted-there . "Deleted or moved there, changed here:")
                                     (deleted-here . "Deleted or moved here, changed there:")
                                     (same-lines . "Same lines changed on both sides:"))
              for files = (romacs-agent-colleagues--files items how)
              when files concat (format " %s %s." words (string-join (romacs-agent-colleagues--short files) ", ")))
     (if (> apart 0) (format " Changed on both sides in different places: %d." apart) "")
     (format " Its work is in %s (task %s)."
             (string-join (romacs-agent-colleagues--short (delete-dups (mapcar (lambda (item) (nth 2 item)) items))) ", ")
             lead))))

(defun romacs-agent-colleagues-line (reader)
  "What session READER should know of its colleagues now, or nil.
It is news once: asking again gives nil until more is shared."
  (when-let* ((romacs-agent-colleagues)
              (news (romacs-agent-colleagues--news reader)))
    (pcase-dolist (`(,lead . ,items) news)
      (romacs-agent-colleagues--told reader lead items))
    (mapconcat (lambda (entry) (romacs-agent-colleagues--sentence (car entry) (cdr entry))) news "\n")))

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
