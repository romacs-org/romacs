;;; vc-git-change.el --- Git backend of the change view  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The backend of vc-change.el.  A change compares BASE with TARGET in the
;; worktree ROOT, each a revision, `:index' or `:worktree', BASE nil the
;; empty tree.  Every call runs git without waiting for it and returns a
;; function that stops it; its callback gets git's output.

;;; Code:

(require 'cl-lib)
(require 'vc-git)
(require 'vc-git-environment)
(require 'vc-git-change-parse)

(defun vc-git--drain (pipe)
  "Read what is left of PIPE, a process's standard error."
  (let ((tries 40))
    (while (and (process-live-p pipe) (> tries 0) (accept-process-output pipe 0.05 nil t))
      (cl-decf tries))))

(defun vc-git--async-discard (processes buffers)
  "Stop PROCESSES unheard and kill BUFFERS, each nil when never made.
Deleting a process can run another git's sentinel, whose quit must not
keep any of them."
  (cond ((null processes)
         (let ((kill-buffer-query-functions nil))
           (mapc #'kill-buffer (seq-filter #'buffer-live-p buffers))))
        ((null (car processes)) (vc-git--async-discard (cdr processes) buffers))
        (t (unwind-protect
               (progn (set-process-sentinel (car processes) #'ignore)
                      (delete-process (car processes)))
             (vc-git--async-discard (cdr processes) buffers)))))

(defun vc-git--async-answer (process out err callback okstatus)
  "Give CALLBACK what PROCESS, ended, left: its output OUT, or the error in ERR.
An output killed meanwhile, as with every other buffer, is an error too."
  (if (and (buffer-live-p out)
           (eq (process-status process) 'exit)
           (memq (process-exit-status process) (or okstatus '(0))))
      (funcall callback out nil)
    ;; Git says some failures, as "nothing to commit", on its output.
    (funcall callback nil
             (or (seq-some (lambda (buffer)
                             (when (buffer-live-p buffer)
                               (let ((text (string-trim (with-current-buffer buffer (buffer-string)))))
                                 (unless (string-empty-p text) text))))
                           (list err out))
                 (format "git ended: %s %s" (process-status process) (process-exit-status process))))))

(defun vc-git--async-done (process out err callback okstatus &optional pipe)
  "PROCESS ended: give CALLBACK its output OUT, or the error in ERR, its
standard error's buffer, whole once PIPE, its standard error, is read."
  ;; Reading PIPE can run another git's sentinel, whose quit must not lose
  ;; this one's answer.
  (unwind-protect (when pipe (vc-git--drain pipe))
    (unwind-protect (vc-git--async-answer process out err callback okstatus)
      (vc-git--async-discard (list pipe) (list out err)))))

(defconst vc-git--query-environment
  ;; Paths are paths, never pathspec patterns: `[id].tsx' is not `i.tsx'.
  '("GIT_OPTIONAL_LOCKS=0" "GIT_LITERAL_PATHSPECS=1")
  "What git runs with unless a caller says otherwise.")

(defun vc-git--async-send (process input)
  "Send INPUT, a string or a buffer's whole text, to PROCESS and end it there."
  (if (bufferp input)
      (with-current-buffer input
        (save-restriction (widen) (process-send-region process (point-min) (point-max))))
    (process-send-string process input))
  (process-send-eof process))

(defun vc-git--buffer-coding (buffer)
  "The `:coding' that sends BUFFER's text to git as its file is saved, for
git to compare with that file's; git's output is UTF-8."
  (cons 'utf-8-unix (or (buffer-local-value 'buffer-file-coding-system buffer) 'utf-8-unix)))

(cl-defun vc-git--async-process (root args callback &key input okstatus (coding 'utf-8-unix) filter joined remote
                                      (environment vc-git--query-environment))
  "Start git as `vc-git--async' does, with its arguments; return its process."
  ;; Remote processes inherit neither literal pathspecs nor editor overrides.
  (when (and (not remote) (file-remote-p root))
    (user-error "Cannot run this Git operation remotely"))
  (let* ((default-directory (file-name-as-directory root))
         (process-environment (append environment vc-git-redirecting-variables process-environment))
         (out (generate-new-buffer " *vc-git-change*" t))
         (err (unless joined (generate-new-buffer " *vc-git-change-error*" t)))
         (stderr nil) (process nil))
    (condition-case failure
        (progn
          ;; A pipe of its own, so no "Process ... finished" lands in its text.
          (unless joined
            (setq stderr (make-pipe-process :name "vc-git-change-error" :buffer err :noquery t
                                            :coding coding :sentinel #'ignore)))
          (setq process (make-process
                         :name "vc-git-change" :buffer out :stderr stderr :noquery t :file-handler remote
                         :connection-type 'pipe :coding coding
                         :command (append (list vc-git-program "--no-pager" "-c" "core.quotepath=false") args)
                         :sentinel (lambda (process _)
                                     (unless (process-live-p process)
                                       (vc-git--async-done process out err callback okstatus stderr)))))
          (process-put process 'vc-git-stderr stderr)
          ;; Set before any output is read: none is until this returns.
          (when filter (set-process-filter process filter))
          (when input (vc-git--async-send process input))
          process)
      (t
       (vc-git--async-discard (list process stderr) (list out err))
       (signal (car failure) (cdr failure))))))

(defun vc-git--async (root args callback &rest options)
  "Run git with ARGS in ROOT; return a function that stops it.
CALLBACK gets the output buffer and nil when git exits with a status in
:okstatus (default 0), else nil and git's error; the buffer dies after.
When git cannot start or starting it is quit, this signals, nothing of
it left behind.  OPTIONS are

:input, a string, or a buffer whose whole text, narrowed or not, is sent
on git's standard input before this returns;
:coding, the output's coding system, UTF-8 by default;
:filter, a process filter the output goes to instead of to the buffer;
:joined, non-nil for the standard error in the output, in order;
:remote, allow a worktree removal step independent of the local environment;
:environment, entries as in `process-environment' that win over it, in
place of `vc-git--query-environment'.  Only there can a variable of
`vc-git-redirecting-variables' be given: the inherited ones never count."
  (let ((process (apply #'vc-git--async-process root args callback options)))
    (lambda ()
      (when (process-live-p process) (delete-process process))
      (when-let* ((stderr (process-get process 'vc-git-stderr)))
        (when (process-live-p stderr) (delete-process stderr))))))

(defun vc-git--change-join (count callback)
  "A function of (INDEX VALUE ERROR) calling CALLBACK once COUNT values came.
CALLBACK gets the values in INDEX order and nil, or nil and the first error."
  ;; Not `values': a session makes it special, and a special variable is
  ;; never captured, so the function would see the global one.
  (let ((results (make-list count nil)) (left count) (failed nil))
    (lambda (index value error)
      (setf (nth index results) value)
      (setq failed (or failed error) left (1- left))
      (when (= left 0)
        (if failed (funcall callback nil failed) (funcall callback results nil))))))

(defun vc-git--steps (fail body)
  "Call BODY with RUN, for a call of several gits one after another; return a
function that stops the one under way.  (RUN FUNCTION ARGS...) starts a
step: it calls FUNCTION, which returns the step's stopper, and may answer
before it does, starting the next step.  Once stopped, RUN starts nothing
and gives FAIL an error instead."
  (let ((stop nil) (newest 0) (stopped nil))
    (funcall body (lambda (function &rest args)
                    (if stopped (funcall fail "Stopped")
                      (let* ((step (cl-incf newest)) (this (apply function args)))
                        (cond ((not stopped) (when (= step newest) (setq stop this)))
                              ;; Stopped as it started, with nothing to stop yet.
                              (this (funcall this)))))))
    (lambda ()
      (setq stopped t)
      (when stop (funcall (prog1 stop (setq stop nil)))))))

(defun vc-git--change-output (callback parse)
  "A git callback giving CALLBACK its output read by PARSE, or the error."
  (lambda (out error)
    (funcall callback (and out (with-current-buffer out (funcall parse (buffer-string)))) error)))

(defun vc-git-change-files (root base target callback)
  "Start listing the files changed from BASE to TARGET in ROOT; return a stopper.
CALLBACK gets a list of (:file :old :status :added :deleted :binary
:old-oid :new-oid) plists and nil, or nil and an error.  For a TARGET of
`:worktree' the untracked files come too, from a second git."
  (let* ((untracked (and (eq target :worktree) (not (eq base :worktree))))
         (join (vc-git--change-join (if untracked 2 1)
                                    (lambda (lists error) (funcall callback (apply #'append lists) error))))
         (stops (list (vc-git--async
                       root (append vc-git--change-diff '("--raw" "--numstat" "-z" "--no-abbrev")
                                    (vc-git--change-args base target) '("--"))
                       (vc-git--change-output (lambda (v e) (funcall join 0 v e)) #'vc-git--change-records)))))
    (when untracked
      (push (vc-git--async root '("ls-files" "-z" "--others" "--exclude-standard")
                           (vc-git--change-output (lambda (v e) (funcall join 1 v e)) #'vc-git--change-untracked))
            stops))
    (lambda () (mapc #'funcall stops))))

(defun vc-git--change-only (file callback)
  "A git callback giving CALLBACK its output cut down to FILE's patch, or
an error when FILE has none in it: never another file's patch.  A path
also matches what is below it, in a directory put in its place."
  (lambda (out error)
    (let ((span (and out (with-current-buffer out (cdr (assoc file (vc-git--patch-spans)))))))
      (cond (error (funcall callback nil error))
            ((null span) (funcall callback nil (format "%s is not in this change; refresh the view" file)))
            (t (with-current-buffer out
                 (delete-region (cdr span) (point-max))
                 (delete-region (point-min) (car span)))
               (funcall callback out nil))))))

(defun vc-git-change-patch (root base target entry callback &optional full)
  "Start the patch of ENTRY, a change-files plist, from BASE to TARGET in ROOT.
CALLBACK gets the buffer holding the patch, live while it runs, and nil,
or nil and an error.  With FULL, the patch applies whole: binary
contents too.  Return a function that stops git."
  (let* ((file (plist-get entry :file))
         (diff (append vc-git--change-diff (and full '("--binary"))))
         (callback (vc-git--change-only file callback)))
    (if (eq (plist-get entry :status) 'untracked)
        (vc-git--async root (append (list (car diff) "--no-index") (cdr diff) (list "--" null-device file))
                       callback :okstatus '(0 1))
      (vc-git--async root (append diff (vc-git--change-args base target)
                                  (list "--") (delq nil (list (plist-get entry :old) file)))
                     callback))))

(defun vc-git-change-patches (root base target callback)
  "Start every file's patch from BASE to TARGET in ROOT, in one git.
CALLBACK gets the buffer holding them, live while it runs, an alist of
\(FILE START . END) each file's patch in it, and nil; or nil, nil and an
error.  Untracked files are not in it.  Return a function that stops git."
  (vc-git--async root (append vc-git--change-diff (vc-git--change-args base target) '("--"))
                 (lambda (out error)
                   (funcall callback out (and out (with-current-buffer out (vc-git--patch-spans))) error))))

(defun vc-git--patch-header (start end)
  "The lines of the patch from START to END before its hunks or binary contents."
  (goto-char start)
  (buffer-substring-no-properties
   start (if (re-search-forward "^\\(?:@@\\|GIT binary patch$\\)" end t) (match-beginning 0) end)))

(defun vc-git--patch-spans ()
  "Each file's patch in this buffer of `git diff' output: (FILE START . END).
A file in two patches in a row, as a type change is, spans both."
  (save-excursion
    (goto-char (point-min))
    (let ((starts nil) (spans nil))
      (while (re-search-forward "^diff --git " nil t)
        (push (match-beginning 0) starts))
      (setq starts (nreverse starts))
      (while starts
        (let* ((start (pop starts)) (end (or (car starts) (point-max)))
               (file (vc-git--patch-file (vc-git--patch-header start end))))
          (if (equal file (caar spans))
              (setcdr (cdar spans) end)
            (push (cons file (cons start end)) spans))))
      (nreverse spans))))

(defun vc-git-change-merge-base (root a b callback)
  "Start finding the best common ancestor of A and B in ROOT; return a stopper.
CALLBACK gets its full name and nil, or nil and an error."
  (vc-git--async root (list "merge-base" a b)
                 (vc-git--change-output callback #'string-trim)))

(defun vc-git-change-resolve (root revisions callback)
  "Start naming REVISIONS in ROOT by their full object names; return a stopper.
CALLBACK gets the names in order, nil for a revision there is none of
\(the parent of a root commit), and nil; or nil and an error."
  (vc-git--async root '("cat-file" "--batch-check=%(objectname)")
                 (vc-git--change-output
                  callback (lambda (text)
                             (mapcar (lambda (line) (unless (string-suffix-p " missing" line) line))
                                     (split-string text "\n" t))))
                 :input (mapconcat (lambda (rev) (concat rev "\n")) revisions "")))

(defun vc-git-change-parent (root revision callback)
  "Start naming REVISION and its first parent in ROOT; return a stopper.
CALLBACK gets (ID PARENT), PARENT nil for a root commit, and nil; or nil
and an error."
  (vc-git-change-resolve root (list revision (concat revision "^")) callback))

(defun vc-git-change-head-revision ()
  "The revision the worktree's files were checked out from: HEAD."
  "HEAD")

(defun vc-git--change-ref-name (line)
  "The short name in LINE, a full ref and that, its kind its `vc-ref-kind'."
  (pcase-let ((`(,ref ,name) (split-string line " ")))
    (propertize name 'vc-ref-kind (cond ((string-prefix-p "refs/heads/" ref) 'branch)
                                        ((string-prefix-p "refs/tags/" ref) 'tag)
                                        (t 'remote)))))

(defun vc-git-change-revisions (root callback)
  "Start listing the revision names of ROOT for prompts; return a stopper.
CALLBACK gets HEAD, then its branches, tags and remote refs, most
recently committed first, and nil; or nil and an error.  The property
`vc-ref-kind' of each says which it is, as `vc-ref-tag' names the kinds."
  (vc-git--async root '("for-each-ref" "--sort=-committerdate" "--format=%(refname) %(refname:short)"
                        "refs/heads" "refs/tags" "refs/remotes")
                 (vc-git--change-output
                  callback (lambda (text) (cons (propertize "HEAD" 'vc-ref-kind 'head)
                                                (mapcar #'vc-git--change-ref-name (split-string text "\n" t)))))))

(defun vc-git--selected-patch (patch reverse)
  "Recount the result positions in PATCH, backward if REVERSE.
Git searches at the result line.  Only the hunks of the same file
actually applied above this one shift it.  A zero-length range names the
line before the gap."
  (let ((offset 0))
    (replace-regexp-in-string
     "^\\(?:@@ -\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? \\+\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? @@\\|diff --git \\)"
     (lambda (header)
       (if (not (match-beginning 1))
           (progn (setq offset 0) header)
         (let* ((source (if reverse 3 1)) (result (if reverse 1 3))
                (start (string-to-number (match-string source header)))
                (before (string-to-number (or (match-string (1+ source) header) "1")))
                (after (string-to-number (or (match-string (1+ result) header) "1")))
                (line (+ start offset (if (zerop before) 1 0) (if (zerop after) -1 0))))
           (cl-incf offset (- after before))
           (replace-match (number-to-string line) t t header result))))
     patch t t)))

(cl-defun vc-git-apply-patch (root patch callback &key reverse cached index)
  "Start applying PATCH, a string or a buffer, to ROOT's working tree; return
a stopper.  REVERSE takes it back out; CACHED applies it to the index
instead, INDEX to both.  A buffer is read before this returns.
CALLBACK gets nil, or git's error when the patch does not apply."
  (vc-git--async root (append '("apply" "--whitespace=nowarn")
                              (and reverse '("--reverse")) (and cached '("--cached")) (and index '("--index")))
                 (lambda (_out error) (funcall callback error))
                 :input (if (stringp patch) (vc-git--selected-patch patch reverse) patch)))

(defun vc-git-change-file-content (root endpoint file callback)
  "Start reading FILE as ENDPOINT, a revision or `:index', has it in ROOT.
CALLBACK gets the buffer holding it, live while it runs, and nil, or nil
and an error.  Return a function that stops git."
  (vc-git--async root (list "cat-file" "blob" (concat (if (eq endpoint :index) "" endpoint) ":" file))
                 callback :coding 'undecided))

(provide 'vc-git-change)
;;; vc-git-change.el ends here
