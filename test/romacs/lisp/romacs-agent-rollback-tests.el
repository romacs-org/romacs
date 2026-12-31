;;; romacs-agent-rollback-tests.el --- A session back to before one of its turns -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'romacs-agent-test-stored)
(require 'romacs-agent-test-attached)
(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-agent)
(require 'romacs-agent-ui)
;; It puts its notes host in this editor's place.  These tests bind it as
;; they run; a file that wants it in place loads it again.
(let ((features features) (romacs-agent--notes-host romacs-agent--notes-host))
  (require 'romacs-test-notes))

(defun romacs-agent-rollback-tests--git (directory &rest args)
  (with-temp-buffer
    (let ((default-directory (file-name-as-directory directory))
          (process-environment (append vc-git-redirecting-variables process-environment)))
      (unless (zerop (apply #'call-process "git" nil t nil args)) (error "git %S: %s" args (buffer-string)))
      (string-trim (buffer-string)))))

(defun romacs-agent-rollback-tests--read (file)
  (and (file-exists-p file) (with-temp-buffer (insert-file-contents file) (buffer-string))))

(defun romacs-agent-rollback-tests--journal (session &rest records)
  "Write RECORDS, objects without their seq, as SESSION's journal."
  (let ((seq 0) (coding-system-for-write 'utf-8-unix))
    (write-region (mapconcat (lambda (record)
                               (puthash "seq" (cl-incf seq) record)
                               (puthash "t" (float seq) record)
                               (concat (romacs-agent--json record) "\n"))
                             records "")
                  nil (expand-file-name "journal.jsonl" (romacs-agent-dir session)) nil 'silent)
    (setf (romacs-agent-seq session) seq)))

(defun romacs-agent-rollback-tests--prompt (request text)
  (romacs-mcp--object "in" (romacs-mcp--object "type" "user" "romacsRequest" request
                                               "message" (romacs-mcp--object "role" "user" "content" text))))

(defun romacs-agent-rollback-tests--assistant (uuid &optional parent)
  (romacs-mcp--object "out" (romacs-mcp--object "type" "assistant" "uuid" uuid "parent_tool_use_id" (or parent :null)
                                                "message" (romacs-mcp--object "id" uuid "content" []))))

(defun romacs-agent-rollback-tests--apart (function)
  "Call FUNCTION with a state root, tables, hooks and notes host of its own.
A session the tests are run in keeps its own as they are, and no timer is
left in it."
  (let* ((root (make-temp-file "romacs-rollback-state-" t))
         (process-environment (cons (concat "XDG_STATE_HOME=" root) process-environment))
         (romacs-agent-event-functions nil) (romacs-agent-caught-up-functions nil) (romacs-agent-echo-functions nil)
         (romacs-agent-loaded-functions nil) (romacs-agent-input-functions nil) (romacs-agent-dequeued-functions nil)
         (romacs-agent-worker-rows-functions nil) (romacs-agent-ui-changed-hook nil)
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent--children (make-hash-table :test #'equal))
         (romacs-agent--summaries (make-hash-table :test #'equal))
         (romacs-agent--contacts (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--held nil)
         (romacs-agent--held-notes (make-hash-table :test #'equal))
         (romacs-agent--notes-host #'romacs-test-notes-host)
         (romacs-agent--turn-uuids (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--turns-partial (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--segments (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent-renew--written (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent-diff--queues (make-hash-table :test #'equal))
         (romacs-agent-diff--turns (make-hash-table :test #'equal))
         (romacs-agent-crew--versions romacs-agent-crew--versions)
         (romacs-agent-ui--announced (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent-ui--children-changed (make-hash-table :test #'eq))
         (romacs-agent-ui--children-timer nil) (romacs-mcp--catalog-cache nil)
         ;; Non-nil, no boundary timer is started.
         (undo-auto-current-boundary-timer t) (undo-auto--undoably-changed-buffers nil))
    (unwind-protect (funcall function)
      (delete-directory root t))))

(defun romacs-agent-rollback-tests--only (session function stub)
  "FUNCTION, but STUB for SESSION and what is in its directory or project."
  (lambda (what &rest args)
    (let ((roots (and (stringp what) (list (romacs-agent-dir session) (romacs-agent-cwd session)))))
      (apply (if (or (eq what session) (cl-some (lambda (root) (and root (file-in-directory-p what root))) roots)) stub function)
             what args))))

(defmacro romacs-agent-rollback-tests--stub (session stubs &rest body)
  "BODY with each (NAME STUB) of STUBS in place of the function NAME, for
SESSION alone: another turn that runs meanwhile calls the function."
  (declare (indent 2))
  `(cl-letf ,(cl-loop for (name stub) in stubs
                      collect `((symbol-function ',name)
                                (romacs-agent-rollback-tests--only ,session (symbol-function ',name) ,stub)))
     ,@body))

(defmacro romacs-agent-rollback-tests--with (fields &rest body)
  "BODY with `session', an idle Claude session of FIELDS recorded in a
private state root, its writes to its harness in `written'
\(`romacs-agent-rollback-tests--apart')."
  (declare (indent 1))
  `(romacs-agent-rollback-tests--apart
    (lambda ()
      (let* ((written nil)
             (session (romacs-agent--create ,@fields :id (romacs-agent--uuid) :harness 'claude :provider "claude"
                                            :title "t" :state 'idle :turns 2)))
        (romacs-agent--manifest session nil)
        ;; Its harness answers a rollback at once, as told: (refuse . WHY)
        ;; refuses it.
        (romacs-agent-rollback-tests--stub session ((romacs-agent--line
                                                     (lambda (s object &rest _)
                                                       (push object written)
                                                       (when (hash-table-p object)
                                                         (romacs-agent--raise s (if (gethash "refuse" object) (list :type 'reverted :error (gethash "refuse" object))
                                                                                  '(:type reverted)))))))
          ,@body)))))

(defun romacs-agent-rollback-tests--run (session request &rest options)
  "`romacs-agent-rollback''s outcome, waited for."
  (let ((outcome nil) (end (+ (float-time) 30)))
    (apply #'romacs-agent-rollback session request (lambda (result) (setq outcome result)) options)
    (while (and (not outcome) (< (float-time) end)) (accept-process-output nil 0.05))
    outcome))

(defun romacs-agent-rollback-tests--checkpoint (session turn edge)
  "Checkpoint SESSION's project as TURN's EDGE, waited for."
  (let ((done nil) (end (+ (float-time) 30)))
    (romacs-agent-diff--snapshot session turn edge (lambda (&rest _) (setq done t)))
    (while (and (not done) (< (float-time) end)) (accept-process-output nil 0.05))))

(defmacro romacs-agent-rollback-tests--project (&rest body)
  "BODY with `session' working in `repo', a git project of a.txt and
b.txt, through two turns, 10 and 20: turn 10 changes a.txt and makes
new.txt, turn 20 changes a.txt again; each checkpointed.  Its harness
rolls back by the line (revert REQUEST)."
  (declare (indent 0))
  `(let* ((root (make-temp-file "romacs-rollback-" t)) (repo (expand-file-name "p" root)))
     (unwind-protect
         (romacs-agent-rollback-tests--with (:cwd repo)
           (make-directory repo)
           (cl-flet ((put (name text) (write-region text nil (expand-file-name name repo) nil 'silent))
                     (file (name) (romacs-agent-rollback-tests--read (expand-file-name name repo))))
             (ignore #'file)
             (put "a.txt" "one\n") (put "b.txt" "keep\n")
             (romacs-agent-rollback-tests--git repo "init" "-q")
             (romacs-agent-rollback-tests--git repo "add" ".")
             (romacs-agent-rollback-tests--git repo "-c" "commit.gpgsign=false" "-c" "user.name=t" "-c" "user.email=t@t"
                                               "commit" "-q" "-m" "first")
             (romacs-agent-rollback-tests--journal
              session (romacs-agent-rollback-tests--prompt 10 "make it two") (romacs-agent-rollback-tests--assistant "u1")
              (romacs-agent-rollback-tests--prompt 20 "make it three") (romacs-agent-rollback-tests--assistant "u2"))
             (romacs-agent-rollback-tests--checkpoint session 10 'start)
             (put "a.txt" "two\n") (put "new.txt" "made\n")
             (romacs-agent-rollback-tests--checkpoint session 10 'end)
             (romacs-agent-rollback-tests--checkpoint session 20 'start)
             (put "a.txt" "three\n")
             (romacs-agent-rollback-tests--checkpoint session 20 'end)
             (romacs-agent-rollback-tests--stub session ((romacs-agent--claude-rollback (lambda (_session _records request) (romacs-mcp--object "revert" request))))
               ,@body)))
       (delete-directory root t))))

(ert-deftest romacs-agent-rollback-restores-what-the-turns-changed ()
  (romacs-agent-rollback-tests--project
    ;; Something else changed b.txt since: not the turns', not restored.
    (put "b.txt" "mine\n")
    (should (equal (romacs-agent-rollback-tests--run session 10 :files t) '(:done 2)))
    (should (equal (file "a.txt") "one\n"))
    (should-not (file "new.txt"))
    (should (equal (file "b.txt") "mine\n"))
    ;; The harness was told; the user's index and branch were not touched.
    (should (equal (gethash "revert" (car written)) 10))
    (should (equal (romacs-agent-rollback-tests--git repo "status" "--porcelain" "--" "a.txt") ""))
    ;; Those turns are no longer the conversation's.
    (should-error (romacs-agent-rollback-tests--run session 20 :files t) :type 'user-error)))

(ert-deftest romacs-agent-rollback-names-files-changed-meanwhile ()
  (romacs-agent-rollback-tests--project
    ;; The user edited a file the turns changed, after them.
    (put "a.txt" "the user's\n")
    (should (equal (romacs-agent-rollback-tests--run session 20 :files t) '(:clobbered ("a.txt"))))
    ;; Nothing done: the file, the journal, the harness.
    (should (equal (file "a.txt") "the user's\n"))
    (should-not written)
    (should-not (cl-some #'romacs-agent--rollback-note-p (romacs-agent--journal-records session)))
    ;; Said so, it goes.
    (should (equal (romacs-agent-rollback-tests--run session 20 :files t :force t) '(:done 1)))
    (should (equal (file "a.txt") "two\n"))
    (should (equal (file "new.txt") "made\n"))))

(ert-deftest romacs-agent-rollback-a-turn-with-no-end-checkpoint-asks-first ()
  ;; Its end snapshot failed: what changed since its start may be the
  ;; user's too, so it is restored only when asked (:force).
  (cl-letf (((symbol-function 'romacs-agent-rollback--changed)
             (lambda (_root from to) (and (equal from "start-tree") (equal to "now-tree") '("a.txt")))))
    (let ((plan (romacs-agent-rollback--files '((20 start "start-tree" "/r")) '(20) "now-tree")))
      (should (equal (plist-get plan :touched) '("a.txt")))
      (should (equal (plist-get plan :clobbered) '("a.txt")))))
  ;; Cut short, ended by the next turn's start: the same.
  (cl-letf (((symbol-function 'romacs-agent-rollback--changed)
             (lambda (_root from to) (and (equal from "s20") (equal to "s30") '("b.txt")))))
    (let ((plan (romacs-agent-rollback--files '((20 start "s20" "/r") (30 start "s30" "/r") (30 end "e30" "/r"))
                                              '(20 30) "now-tree")))
      (should (member "b.txt" (plist-get plan :clobbered))))))

(ert-deftest romacs-agent-rollback-refusals ()
  (romacs-agent-rollback-tests--with (:state 'running)
    (romacs-agent-rollback-tests--journal session (romacs-agent-rollback-tests--prompt 3 "x"))
    (should-error (romacs-agent-rollback session 3 #'ignore) :type 'user-error))
  ;; No checkpoint (a project git does not keep): the files cannot go back.
  (romacs-agent-rollback-tests--with (:cwd "/")
    (romacs-agent-rollback-tests--journal session (romacs-agent-rollback-tests--prompt 3 "x"))
    (should (string-match-p "No checkpoint"
                            (cadr (should-error (romacs-agent-rollback session 3 #'ignore :files t) :type 'user-error))))
    (should-not written)
    (should-error (romacs-agent-rollback session 99 #'ignore) :type 'user-error)))

(ert-deftest romacs-agent-rollback-live-records ()
  ;; A rollback note drops its prompt and what follows, up to the note.
  (let* ((records (list (romacs-agent-rollback-tests--prompt 1 "a") (romacs-agent-rollback-tests--assistant "u1")
                        (romacs-agent-rollback-tests--prompt 2 "b") (romacs-agent-rollback-tests--assistant "u2")
                        (romacs-mcp--object "note" (romacs-mcp--object "type" "rollback" "to" 2))
                        (romacs-agent-rollback-tests--prompt 3 "c")))
         (live (romacs-agent--live-records records)))
    (should (equal (delq nil (mapcar #'romacs-agent--record-request live)) '(1 3)))
    (should (romacs-agent--rollback-note-p (nth 2 live)))))

(ert-deftest romacs-agent-rollback-claude-stops-old-conversation-after-worktree-removal ()
  (romacs-agent-rollback-tests--with ()
    (let ((gone (expand-file-name "gone" (romacs-agent-dir session))) then outcome)
      (setf (romacs-agent-cwd session) gone
            (romacs-agent-options session) (list :worktree gone))
      (romacs-agent-rollback-tests--journal session (romacs-agent-rollback-tests--prompt 5 "a"))
      (romacs-agent-test-attach session t)
      (romacs-agent--apply-driver-state session '(:initialized t))
      (romacs-agent-rollback-tests--stub session ((romacs-agent--note (lambda (s note) (romacs-agent--record s (romacs-mcp--object "seq" 2 "note" note))))
                                                  (romacs-agent--stop-then (lambda (_ next) (setq then next))))
        (romacs-agent-rollback session 5 (lambda (result) (setq outcome result)))
        (should (romacs-agent-harness-session session))
        (should (equal outcome '(:done 1)))
        (should then)
        (should (romacs-agent--held-p session))
        (delete-process (romacs-agent-connection session))
        (funcall then)
        (should-not (romacs-agent--held-p session))
        (should-not written)))))

(ert-deftest romacs-agent-rollback-claude-resumes-before-the-turn ()
  (romacs-agent-rollback-tests--with ()
    (romacs-agent-rollback-tests--journal
     session (romacs-agent-rollback-tests--prompt 5 "a") (romacs-agent-rollback-tests--assistant "u1")
     (romacs-agent-rollback-tests--prompt 9 "b") (romacs-agent-rollback-tests--assistant "sub" "toolu_1")
     (romacs-agent-rollback-tests--assistant "u2")
     (romacs-mcp--object "note" (romacs-mcp--object "type" "rollback" "to" 9)))
    (romacs-agent-rollback-tests--stub session ((romacs-agent--write-json #'ignore))
      (let ((argv (romacs-agent--claude-argv session t)))
        (should (equal (cadr (member "--resume" argv)) (romacs-agent-id session)))
        (should (equal (cadr (member "--resume-session-at" argv)) "u1")))
      ;; Spoken since: the conversation goes on from there by itself.
      (romacs-agent-rollback-tests--journal
       session (romacs-agent-rollback-tests--prompt 5 "a") (romacs-agent-rollback-tests--assistant "u1")
       (romacs-mcp--object "note" (romacs-mcp--object "type" "rollback" "to" 5))
       (romacs-agent-rollback-tests--prompt 12 "c"))
      (should-not (member "--resume-session-at" (romacs-agent--claude-argv session t))))))

(ert-deftest romacs-agent-rollback-claude-resume-reads-no-journal-when-spoken-since ()
  ;; Its records folded as they came: a resume after a prompt reads none of
  ;; them; after a rollback with nothing said since it reads them; a kept
  ;; state from before knows nothing, and is read once to know.
  (romacs-agent-rollback-tests--with ()
    (let ((reads 0) (records (symbol-function 'romacs-agent--journal-records)))
      (romacs-agent-rollback-tests--stub session ((romacs-agent--journal-records (lambda (s) (cl-incf reads) (funcall records s)))
                                                  (romacs-agent--write-json #'ignore))
        (dolist (record (list (romacs-agent-rollback-tests--prompt 5 "a") (romacs-agent-rollback-tests--assistant "u1")))
          (puthash "seq" (1+ (romacs-agent-seq session)) record)
          (romacs-agent--record session record))
        (should-not (member "--resume-session-at" (romacs-agent--claude-argv session t)))
        (should (= reads 0))
        (romacs-agent-rollback-tests--journal
         session (romacs-agent-rollback-tests--prompt 5 "a") (romacs-agent-rollback-tests--assistant "u1")
         (romacs-agent-rollback-tests--prompt 9 "b") (romacs-agent-rollback-tests--assistant "u2"))
        (setf (romacs-agent-seq session) 4)
        (romacs-agent--record session (romacs-mcp--object "seq" 5 "note" (romacs-mcp--object "type" "rollback" "to" 9)))
        (write-region (concat (romacs-agent--json (romacs-mcp--object "seq" 5 "t" 5.0 "note" (romacs-mcp--object "type" "rollback" "to" 9))) "\n")
                      nil (expand-file-name "journal.jsonl" (romacs-agent-dir session)) t 'silent)
        (should (equal (cadr (member "--resume-session-at" (romacs-agent--claude-argv session t))) "u1"))
        (should (= reads 1))
        ;; A kept state from before: read once, then known.
        (setf (romacs-agent-driver-state session) (romacs-agent--without (romacs-agent-driver-state session) '(:rolled-back)))
        (romacs-agent--record session (romacs-mcp--object "seq" 6 "out" (romacs-mcp--object "type" "system" "subtype" "status")))
        (setf (romacs-agent-driver-state session) (romacs-agent--without (romacs-agent-driver-state session) '(:rolled-back)))
        (romacs-agent--claude-argv session t)
        (romacs-agent--claude-argv session t)
        (should (= reads 3))
        ;; Spoken to, then its harness ending and starting again: still
        ;; known across the runs, nothing read.
        (romacs-agent--record session (let ((p (romacs-agent-rollback-tests--prompt 12 "c"))) (puthash "seq" 7 p) p))
        (romacs-agent--record session (romacs-mcp--object "seq" 8 "exit" 0))
        (romacs-agent--record session (romacs-mcp--object "seq" 9 "note" (romacs-mcp--object "type" "run")))
        (should (plist-member (romacs-agent-driver-state session) :rolled-back))
        (romacs-agent--claude-argv session t)
        (should (= reads 3))))))

(ert-deftest romacs-agent-rollback-claude-to-its-start-is-a-conversation-anew ()
  (romacs-agent-rollback-tests--with ()
    (romacs-agent-rollback-tests--journal session (romacs-agent-rollback-tests--prompt 5 "a")
                                          (romacs-agent-rollback-tests--assistant "u1"))
    (let ((records (romacs-agent--journal-records session)))
      (let ((how (romacs-agent--claude-rollback session records 5)))
        (should (eq (car how) 'relaunch))
        ;; Its new name is taken only once the rollback is journaled.
        (should-not (romacs-agent-harness-session session))
        (funcall (cadr how))))
    (let ((native (romacs-agent-harness-session session)))
      (should-not (equal native (romacs-agent-id session)))
      (should (equal (gethash "harnessSession" (romacs-agent--read-json (expand-file-name "manifest.json" (romacs-agent-dir session))))
                     native))
      (romacs-agent-rollback-tests--journal session (romacs-agent-rollback-tests--prompt 5 "a")
                                            (romacs-agent-rollback-tests--assistant "u1")
                                            (romacs-mcp--object "note" (romacs-mcp--object "type" "rollback" "to" 5)))
      (romacs-agent-rollback-tests--stub session ((romacs-agent--write-json #'ignore))
        (let ((argv (romacs-agent--claude-argv session t)))
          (should (equal (cadr (member "--session-id" argv)) native))
          (should-not (member "--resume" argv)))))))

(ert-deftest romacs-agent-rollback-claude-resume-reads-the-journal-tail ()
  "A resume that reads the records asks only the journal's last prompt or
rollback: a long history before them is not parsed."
  (romacs-agent-rollback-tests--with ()
    (apply #'romacs-agent-rollback-tests--journal session
           (append (cl-loop for n from 1 to 3000
                            append (list (romacs-agent-rollback-tests--prompt n (make-string 200 ?x))
                                         (romacs-agent-rollback-tests--assistant (format "u%d" n))))
                   (list (romacs-mcp--object "note" (romacs-mcp--object "type" "rollback" "to" 3000)))
                   (list (romacs-agent-rollback-tests--prompt 3001 "again"))))
    (let ((parsed 0))
      (cl-letf* ((parse (symbol-function 'json-parse-string))
                 ((symbol-function 'json-parse-string) (lambda (&rest args) (cl-incf parsed) (apply parse args))))
        (should-not (romacs-agent--claude-head-read session)))
      (should (< 0 parsed 10)))
    ;; The rollback last: the whole journal, for where it went back to.
    (romacs-agent-rollback-tests--journal session (romacs-agent-rollback-tests--prompt 1 "a")
                                          (romacs-agent-rollback-tests--assistant "u1")
                                          (romacs-agent-rollback-tests--prompt 2 (make-string 300000 ?y))
                                          (romacs-agent-rollback-tests--assistant "u2")
                                          (romacs-mcp--object "note" (romacs-mcp--object "type" "rollback" "to" 2)))
    (should (equal (romacs-agent--claude-head-read session) "u1"))))

(defun romacs-agent-rollback-tests--claude (body)
  "Call BODY with an idle Claude session recorded in a private state root,
its relay's config not written."
  (romacs-agent-rollback-tests--apart
   (lambda ()
     (let ((session (romacs-agent--create :id (romacs-agent--uuid) :harness 'claude :provider "claude"
                                          :title "t" :state 'idle :turns 2)))
       (romacs-agent--manifest session nil)
       (romacs-agent-rollback-tests--stub session ((romacs-agent--write-json #'ignore))
         (funcall body session))))))

(defun romacs-agent-rollback-tests--live (session spec)
  "Journal and fold SPEC's records for SESSION, one at a time, as they come
live: (prompt N), (assistant UUID [PARENT]), (rollback N) (its note made as
a rollback makes it, from the live records then), (renew).  After each,
the fold's head and the records' are compared: a list of (HEAD . READ)."
  (let ((records nil) (seen nil))
    (dolist (item spec (nreverse seen))
      (let ((record (pcase item
                      (`(prompt ,n) (romacs-agent-rollback-tests--prompt n "p"))
                      (`(assistant ,uuid . ,parent) (romacs-agent-rollback-tests--assistant uuid (car parent)))
                      (`(rollback ,n) (romacs-mcp--object
                                       "note" (romacs-agent-rollback--note
                                               session (romacs-agent--live-records (reverse records)) n 1 "p" nil)))
                      (`(renew) (romacs-mcp--object "note" (romacs-mcp--object "type" "renew"))))))
        (puthash "seq" (1+ (romacs-agent-seq session)) record)
        (puthash "t" 1.0 record)
        (push record records)
        (write-region (concat (romacs-agent--json record) "\n") nil
                      (expand-file-name "journal.jsonl" (romacs-agent-dir session)) t 'silent)
        (romacs-agent--record session record)
        (push (cons (romacs-agent--claude-head session) (romacs-agent--claude-head-read session)) seen)))))

(ert-deftest romacs-agent-rollback-claude-head-is-folded-as-records-read-it ()
  "romacs#270: the head a resume takes from the fold is the one the
records give, through rollbacks, renewals and what follows them."
  (dolist (spec '(((prompt 1) (assistant "u1") (prompt 2) (assistant "s" "toolu_1") (assistant "u2") (rollback 2))
                  ((prompt 1) (assistant "u1") (rollback 1))
                  ((prompt 1) (assistant "u1") (renew))
                  ((prompt 1) (assistant "u1") (renew) (assistant "late"))
                  ((prompt 1) (assistant "u1") (renew) (prompt 3) (assistant "u3") (prompt 4) (assistant "u4") (rollback 4))
                  ((prompt 1) (assistant "u1") (renew) (prompt 3) (assistant "u3") (rollback 3))
                  ((prompt 1) (assistant "u1") (prompt 2) (assistant "u2") (prompt 3) (assistant "u3") (rollback 3)
                   (prompt 4) (assistant "u4") (rollback 4) (prompt 5) (assistant "u5") (rollback 2))))
    (romacs-agent-rollback-tests--claude
     (lambda (session)
       (dolist (pair (romacs-agent-rollback-tests--live session spec))
         (should (equal (car pair) (cdr pair))))))))

(ert-deftest romacs-agent-rollback-claude-resume-reads-no-records ()
  "romacs#270: a resume after a rollback or a renewal with nothing said
since takes where its conversation goes on from the fold: none of its
records is read, however long its journal."
  (romacs-agent-rollback-tests--claude
   (lambda (session)
     (let ((reads 0) (read (symbol-function 'romacs-agent--read-journal)))
       (romacs-agent-rollback-tests--stub session ((romacs-agent--read-journal (lambda (&rest args) (cl-incf reads) (apply read args))))
         (romacs-agent-rollback-tests--live session '((prompt 5) (assistant "u1") (prompt 9) (assistant "u2") (rollback 9)))
         (setq reads 0)
         (let ((argv (romacs-agent--claude-argv session t)))
           (should (equal (cadr (member "--resume-session-at" argv)) "u1")))
         (romacs-agent-rollback-tests--live session '((renew)))
         (setq reads 0)
         (let ((argv (romacs-agent--claude-argv session t)))
           (should (member "--session-id" argv))
           (should-not (member "--resume" argv)))
         ;; Across runs of its harness, still known.
         (romacs-agent--record session (romacs-mcp--object "seq" (1+ (romacs-agent-seq session)) "exit" 0))
         (romacs-agent--record session (romacs-mcp--object "seq" (1+ (romacs-agent-seq session))
                                                           "note" (romacs-mcp--object "type" "run")))
         (should (member "--session-id" (romacs-agent--claude-argv session t)))
         (should (= reads 0)))))))

(ert-deftest romacs-agent-rollback-claude-renewed-kept-from-before-reads-its-tail ()
  "romacs#270: a renewal folded by an earlier build, which kept no place,
is read from the journal's end only as far back as its note."
  (romacs-agent-rollback-tests--claude
   (lambda (session)
     (apply #'romacs-agent-rollback-tests--journal session
            (append (cl-loop for n from 1 to 3000
                             append (list (romacs-agent-rollback-tests--prompt n (make-string 200 ?x))
                                          (romacs-agent-rollback-tests--assistant (format "u%d" n))))
                    (list (romacs-mcp--object "note" (romacs-mcp--object "type" "renew")))))
     (setf (romacs-agent-driver-state session) (list :rolled-back t))
     (let ((parsed 0))
       (cl-letf* ((parse (symbol-function 'json-parse-string))
                  ((symbol-function 'json-parse-string) (lambda (&rest args) (cl-incf parsed) (apply parse args))))
         (should (eq (romacs-agent--claude-head session) 'fresh)))
       (should (< 0 parsed 10)))
     ;; Its harness said more after the note: resumed there.
     (write-region (concat (romacs-agent--json (let ((r (romacs-agent-rollback-tests--assistant "late")))
                                                 (puthash "seq" 6002 r) (puthash "t" 1.0 r) r))
                           "\n")
                   nil (expand-file-name "journal.jsonl" (romacs-agent-dir session)) t 'silent)
     (should (equal (romacs-agent--claude-head session) "late")))))

(ert-deftest romacs-agent-rollback-resume-reads-on-from-the-last-record-seen ()
  "romacs#270: a resume's attach reads on what its last run journaled from
the last record seen, not from where that run began."
  (romacs-agent-rollback-tests--claude
   (lambda (session)
     (romacs-agent-rollback-tests--journal session (romacs-agent-rollback-tests--prompt 1 "a")
                                           (romacs-agent-rollback-tests--assistant "u1"))
     (setf (romacs-agent-journal-start session) 0)
     (romacs-agent--read-on-from-seen session)
     (should (= (romacs-agent-journal-start session)
                (file-attribute-size (file-attributes (expand-file-name "journal.jsonl" (romacs-agent-dir session)))))))))

(ert-deftest romacs-agent-rollback-claude-head-survives-a-restart ()
  "Where a renewed or rolled-back Claude conversation resumes survives a restart."
  (dolist (spec '(((prompt 1) (assistant "u1") (renew))
                  ((prompt 1) (assistant "u1") (prompt 2) (assistant "u2") (rollback 2))))
    (romacs-agent-rollback-tests--claude
     (lambda (session)
       (romacs-agent-rollback-tests--live session spec)
       (let* ((head (romacs-agent--claude-head session))
              (dir (romacs-agent-dir session))
              (romacs-agent--sessions (make-hash-table :test #'equal))
              (again (romacs-agent--load dir)))
         (should again)
         (should (equal (romacs-agent--claude-head again) head)))))))

(ert-deftest romacs-agent-rollback-codex-reverts-the-turn ()
  (let* ((session (romacs-agent--make :id "c" :harness 'codex :harness-session "th"))
         (records (list (romacs-mcp--object "in" (romacs-mcp--object "id" "turn/start:4" "method" "turn/start" "romacsRequest" 7))
                        (romacs-mcp--object "out" (romacs-mcp--object "id" "turn/start:4"
                                                                      "result" (romacs-mcp--object "turn" (romacs-mcp--object "id" "T7"))))
                        (romacs-mcp--object "in" (romacs-mcp--object "id" "turn/steer:5" "method" "turn/steer" "romacsRequest" 8)))))
    (romacs-agent-rollback-tests--stub session ((romacs-agent--harness-live-p (lambda (_) t))
                                                (romacs-agent--ready-p (lambda (_) t)))
      (let ((line (romacs-agent--codex-rollback session records 7)))
        (should (equal (gethash "method" line) "thread/revert"))
        (should (equal (gethash "threadId" (gethash "params" line)) "th"))
        (should (equal (gethash "beforeTurnId" (gethash "params" line)) "T7")))
      (should (string-match-p "steered" (cadr (should-error (romacs-agent--codex-rollback session records 8) :type 'user-error)))))
    (romacs-agent-rollback-tests--stub session ((romacs-agent--harness-live-p #'ignore))
      (should-error (romacs-agent--codex-rollback session records 7) :type 'user-error))))

(ert-deftest romacs-agent-rollback-holds-messages-sent-meanwhile ()
  ;; A message sent while the rollback reads the project waits in the
  ;; queue: it is never accepted and then rolled back.  The turns' end
  ;; checkpoints are read once the snapshots before it are done.
  (romacs-agent-rollback-tests--project
    (let ((outcome nil) (end (+ (float-time) 30)) (released nil))
      (romacs-agent-rollback session 20 (lambda (result) (setq outcome result)) :files t)
      (should (plist-get (romacs-agent-driver-state session) :rolling-back))
      (romacs-agent-send session "meanwhile")
      (should (equal (car (car (romacs-agent-queue session))) "meanwhile"))
      (should-not written)
      ;; Once released, what waited goes on as usual.
      (romacs-agent-rollback-tests--stub session ((romacs-agent--dispatch (lambda (s &rest _) (push s released))))
        (while (and (not outcome) (< (float-time) end)) (accept-process-output nil 0.05)))
      (should (equal outcome '(:done 1)))
      (should-not (plist-get (romacs-agent-driver-state session) :rolling-back))
      (should (equal released (list session)))
      (should (equal (file "a.txt") "two\n")))))

(defun romacs-agent-rollback-tests--attached (session function)
  "Call FUNCTION with SESSION attached and ready, then let its pipe go."
  (let ((pipe (romacs-agent-connection (romacs-agent-test-attach session t))))
    (romacs-agent--apply-driver-state session '(:initialized t))
    (unwind-protect (funcall function)
      (delete-process pipe)
      (when (buffer-live-p (process-buffer pipe)) (kill-buffer (process-buffer pipe))))))

(defun romacs-agent-rollback-tests--reading (session during)
  "Roll SESSION back to its prompt 20, calling DURING as its journal is first read.
Return the rollback's outcome, or the error it was refused with."
  (let ((read (symbol-function 'romacs-agent--journal-records)) (outcome nil))
    ;; SMELL(test-stub): stands for a read slow enough that another turn runs in it.
    (romacs-agent-rollback-tests--stub session ((romacs-agent--journal-records
                                                 (lambda (one)
                                                   (when during (funcall (prog1 during (setq during nil))))
                                                   (funcall read one))))
      (condition-case err (romacs-agent-rollback session 20 (lambda (result) (setq outcome result)))
        ((error quit) (setq outcome err))))
    outcome))

(ert-deftest romacs-agent-rollback-holds-before-it-reads-the-journal ()
  "A message sent, or a rollback asked, while the journal is read waits or
is refused: neither is accepted and then rolled back."
  (romacs-agent-rollback-tests--with ()
    (romacs-agent-rollback-tests--journal
     session (romacs-agent-rollback-tests--prompt 10 "one") (romacs-agent-rollback-tests--assistant "u1")
     (romacs-agent-rollback-tests--prompt 20 "two") (romacs-agent-rollback-tests--assistant "u2"))
    (romacs-agent-rollback-tests--attached
     session
     (lambda ()
       (let ((second nil) (queued nil) (early nil))
         ;; SMELL(test-stub): a harness that refuses, told apart from one asked twice.
         (romacs-agent-rollback-tests--stub session ((romacs-agent--claude-rollback (lambda (&rest _) (romacs-mcp--object "refuse" "no such turn"))))
           (should (equal (romacs-agent-rollback-tests--reading
                           session (lambda ()
                                     (romacs-agent-send session "meanwhile")
                                     (setq second (condition-case err (romacs-agent-rollback session 20 #'ignore)
                                                    (user-error (car err)))
                                           queued (mapcar #'car (romacs-agent-queue session)) early (length written))))
                          '(:error "no such turn"))))
         (should (equal (list second queued early) '(user-error ("meanwhile") 0)))
         ;; The harness was asked once, and given what waited once it refused.
         (should-not (romacs-agent-rollback--holder session))
         (should-not (romacs-agent-queue session))
         (should (= (length written) 2))
         (should (gethash "refuse" (cadr written))))))))

(ert-deftest romacs-agent-rollback-that-cannot-go-on-lets-its-hold-go ()
  "What ends the read of the journal, or of the prompt, ends the hold, and
the messages that waited go on."
  (dolist (case '(prompt error quit moved exited interrupted))
    (romacs-agent-rollback-tests--with ()
      (romacs-agent-rollback-tests--journal
       session (romacs-agent-rollback-tests--prompt 10 "one") (romacs-agent-rollback-tests--prompt 20 "two"))
      (let ((released 0) (held nil) (text (symbol-function 'romacs-agent--prompt-text)))
        ;; SMELL(test-stub): what waited is let go once.
        (romacs-agent-rollback-tests--stub session ((romacs-agent--dispatch (lambda (_) (cl-incf released)))
                                                    ;; SMELL(test-stub): a record its driver cannot read.
                                                    (romacs-agent--prompt-text (lambda (&rest args) (if (eq case 'prompt) (error "Unreadable") (apply text args)))))
          (ert-info ((format "%s" case))
            (should (memq (car (romacs-agent-rollback-tests--reading
                                session (lambda ()
                                          (setq held (romacs-agent-rollback--holder session))
                                          (pcase case
                                            ('error (error "Journal gone"))
                                            ('quit (signal 'quit nil))
                                            ('moved (romacs-agent--set-run-state session 'running))
                                            ;; Its driver starts anew, the hold with it.
                                            ('exited (setf (romacs-agent-driver-state session) nil))
                                            ('interrupted (setf (romacs-agent-interrupted session) t))))))
                          (pcase case ('quit '(quit)) ((or 'error 'prompt) '(error)) (_ '(user-error)))))
            (should-not (romacs-agent-rollback--holder session))
            (should held)
            (should (= released (if (eq case 'exited) 0 1)))
            (should-not written)
            (should-not (cl-some #'romacs-agent--rollback-note-p (romacs-agent--journal-records session)))))))))

(ert-deftest romacs-agent-rollback-waits-for-a-pending-start-checkpoint ()
  ;; A turn so quick that its start checkpoint is still being taken: the
  ;; rollback is not refused, and finds the start behind it.
  (romacs-agent-rollback-tests--project
    (romacs-agent-rollback-tests--journal
     session (romacs-agent-rollback-tests--prompt 10 "make it two") (romacs-agent-rollback-tests--assistant "u1")
     (romacs-agent-rollback-tests--prompt 20 "make it three") (romacs-agent-rollback-tests--assistant "u2")
     (romacs-agent-rollback-tests--prompt 30 "make it four") (romacs-agent-rollback-tests--assistant "u3"))
    (romacs-agent-diff--snapshot session 30 'start)
    (should-not (romacs-agent-diff--settled-p session))
    (should (equal (romacs-agent-rollback-tests--run session 30 :files t) '(:done 1)))
    (should (equal (file "a.txt") "three\n"))))

(ert-deftest romacs-agent-rollback-a-failure-leaves-it-to-try-again ()
  ;; Files that will not come back: nothing journaled, the harness untold.
  (romacs-agent-rollback-tests--project
    (romacs-agent-rollback-tests--stub session ((romacs-agent-rollback--restore (lambda (&rest _) (error "checkout-index failed"))))
      (should (equal (romacs-agent-rollback-tests--run session 20 :files t) '(:error "checkout-index failed"))))
    (should-not written)
    (should-not (cl-some #'romacs-agent--rollback-note-p (romacs-agent--journal-records session)))
    ;; The harness refusing: no note either.
    (romacs-agent-rollback-tests--stub session ((romacs-agent--claude-rollback (lambda (&rest _) (romacs-mcp--object "refuse" "no such turn"))))
      (should (equal (romacs-agent-rollback-tests--run session 20) '(:error "no such turn"))))
    (should-not (cl-some #'romacs-agent--rollback-note-p (romacs-agent--journal-records session)))
    ;; A note that will not be written: no waiter left, and a second try
    ;; goes once.
    (let ((hooks romacs-agent-event-functions))
      (romacs-agent-rollback-tests--stub session ((romacs-agent--note (lambda (&rest _) (error "journal full"))))
        (should (equal (romacs-agent-rollback-tests--run session 20) '(:error "journal full"))))
      (romacs-agent--raise session '(:type status :text "x"))
      (should (equal romacs-agent-event-functions hooks)))
    ;; One at a time, the first's left alone.
    (let ((token (list 20)))
      (setf (romacs-agent-driver-state session) (list :rolling-back token))
      (should-error (romacs-agent-rollback-tests--run session 20) :type 'user-error)
      (should (eq (plist-get (romacs-agent-driver-state session) :rolling-back) token))
      (setf (romacs-agent-driver-state session) nil))
    (setq written nil)
    (should (equal (romacs-agent-rollback-tests--run session 20) '(:done 1)))
    (should (= (length written) 1))))

(ert-deftest romacs-agent-rollback-an-inherited-start-is-refused ()
  ;; Before a fork's first prompt here is its source's conversation.
  (romacs-agent-rollback-tests--with (:options '(:fork "src"))
    (romacs-agent-rollback-tests--journal session (romacs-agent-rollback-tests--prompt 3 "x"))
    (should (string-match-p "began before"
                            (cadr (should-error (romacs-agent--claude-rollback session (romacs-agent--journal-records session) 3)
                                                :type 'user-error))))))

(ert-deftest romacs-agent-rollback-prompt-text-uses-driver-decode ()
  (let ((claude (romacs-agent--make :id "c" :harness 'claude))
        (codex (romacs-agent--make :id "x" :harness 'codex))
        (agy (romacs-agent--make :id "a" :harness 'agy)))
    (should (equal (romacs-agent--prompt-text claude (romacs-agent-rollback-tests--prompt 1 "fix bug"))
                   "fix bug"))
    (should (equal (romacs-agent--prompt-text
                    codex (romacs-mcp--object
                           "in" (romacs-mcp--object "method" "turn/start" "id" "turn/start:1"
                                                    "params" (romacs-mcp--object
                                                              "input" (vector (romacs-mcp--object "type" "text" "text" "ship it"))))))
                   "ship it"))
    (should (equal (romacs-agent--prompt-text
                    agy (romacs-mcp--object
                         "in" (romacs-mcp--object "method" "session/prompt" "id" "session/prompt:1"
                                                  "params" (romacs-mcp--object
                                                            "prompt" (vector (romacs-mcp--object "type" "text" "text" "review it"))))))
                   "review it"))))

(defun romacs-agent-rollback-tests--at (session where function body)
  "Call BODY, and FUNCTION as its rollback of SESSION first gets to WHERE.
That is `read', when the journal is read for the second time, or the git
command it names, once that has run."
  (let ((read (symbol-function 'romacs-agent--journal-records)) (git (symbol-function 'romacs-agent-rollback--git)) (reads 0))
    (cl-flet ((come-to (here) (when (eq where here) (funcall (prog1 function (setq where nil))))))
      ;; SMELL(test-stub): each stands for one slow enough that another turn runs in it.
      (romacs-agent-rollback-tests--stub session ((romacs-agent--journal-records (lambda (_) (prog1 (funcall read session) (when (= (cl-incf reads) 2) (come-to 'read)))))
                                                  ;; SMELL(test-stub): the same.
                                                  (romacs-agent-rollback--git (lambda (&rest args) (prog1 (apply git args) (come-to (intern (nth 2 args)))))))
        (funcall body)))))

(ert-deftest romacs-agent-rollback-restores-no-file-once-its-hold-is-lost ()
  "A run that ends, or a turn that begins, as the project is read takes the
session from the rollback: its files stay, and no note says otherwise."
  (dolist (where '(read read-tree))
    (dolist (what '(exit running other))
      (ert-info ((format "%s %s" where what))
        (romacs-agent-rollback-tests--project
          (let ((other (list 20)))
            (should (equal (romacs-agent-rollback-tests--at
                            session where
                            (lambda ()
                              (pcase what
                                ('exit (romacs-agent--raise session '(:type exit :seq 9 :status 1)))
                                ('running (romacs-agent--set-run-state session 'running))
                                ('other (romacs-agent-rollback--hold session other))))
                            (lambda () (romacs-agent-rollback-tests--run session 20 :files t)))
                           '(:error "The session moved on meanwhile: roll it back again")))
            ;; Another's hold is not this one's to end.
            (should (eq (romacs-agent-rollback--holder session) (and (eq what 'other) other))))
          (should (equal (file "a.txt") "three\n"))
          (should-not written)
          (should-not (cl-some #'romacs-agent--rollback-note-p (romacs-agent--journal-records session))))))))

(ert-deftest romacs-agent-rollback-deletes-no-file-once-its-hold-is-lost ()
  "A run that begins as git puts files back, or as one is deleted, may have
made the next itself.  With none to delete, no note is written either."
  (pcase-dolist (`(,request ,text) '((10 "one\n") (20 "two\n")))
    (romacs-agent-rollback-tests--project
      (should (equal (romacs-agent-rollback-tests--at
                      session 'checkout-index
                      (lambda ()
                        (romacs-agent--raise session '(:type exit :seq 9 :status 1))
                        (put "new.txt" "the next run's\n"))
                      (lambda () (romacs-agent-rollback-tests--run session request :files t)))
                     '(:error "The session moved on meanwhile: roll it back again")))
      ;; Git had put back what it does.
      (should (equal (file "a.txt") text))
      (should (equal (file "new.txt") "the next run's\n"))
      (should-not written)
      (should-not (cl-some #'romacs-agent--rollback-note-p (romacs-agent--journal-records session)))))
  (romacs-agent-rollback-tests--project
    (put "more.txt" "the next run's\n")
    (let ((token (list 10)) (delete (symbol-function 'delete-file)))
      (romacs-agent-rollback--hold session token)
      ;; SMELL(test-stub): a delete slow enough that another turn runs in it.
      (romacs-agent-rollback-tests--stub session ((delete-file
                                                   (lambda (name &rest args)
                                                     (apply delete name args)
                                                     (when (equal (file-name-nondirectory name) "new.txt") (romacs-agent-rollback--hold session nil)))))
        (should-error (romacs-agent-rollback--restore
                       session (list :root repo :start (nth 2 (car (romacs-agent-diff--checkpoints session)))
                                     :touched '("new.txt" "more.txt"))
                       token)
                      :type 'user-error)))
    (should-not (file "new.txt"))
    (should (equal (file "more.txt") "the next run's\n"))))

(ert-deftest romacs-agent-rollback-quit-as-it-reads-the-project-ends-its-hold ()
  (dolist (where '(snapshot read read-tree))
    (ert-info ((format "%s" where))
      (romacs-agent-rollback-tests--project
        (let* ((released 0) (reached nil)
               (quit (lambda (&rest _) (setq reached (or reached (romacs-agent-rollback--holder session))) (signal 'quit nil)))
               (snapshot (symbol-function 'romacs-agent-diff--snapshot)))
          ;; SMELL(test-stub): what waited is let go once.
          (romacs-agent-rollback-tests--stub session ((romacs-agent--dispatch (lambda (_) (cl-incf released)))
                                                      ;; SMELL(test-stub): quit as its process is made.
                                                      (romacs-agent-diff--snapshot (if (eq where 'snapshot) quit snapshot)))
            (romacs-agent-rollback-tests--at
             session where quit
             (lambda ()
               (condition-case nil (romacs-agent-rollback session 20 #'ignore :files t) (quit nil))
               ;; The next in line comes once the rollback's has been told.
               (condition-case nil (romacs-agent-rollback-tests--checkpoint session 20 'now) (quit nil)))))
          (should reached)
          (should-not (romacs-agent-rollback--holder session))
          (should (= released 1)))
        (should (equal (file "a.txt") "three\n"))
        (should-not written)
        ;; It can be asked again.
        (should (equal (romacs-agent-rollback-tests--run session 20 :files t) '(:done 1)))
        (should (equal (file "a.txt") "two\n"))))))

(ert-deftest romacs-agent-rollback-quit-as-it-is-noted-ends-with-its-note ()
  "The harness has rolled back: quit before its note is held, the hold ends;
after, the note is still to be journaled, and ends it as ever."
  (dolist (held '(nil t))
    (ert-info ((format "%s" held))
      (romacs-agent-rollback-tests--with ()
        (romacs-agent-rollback-tests--journal session (romacs-agent-rollback-tests--prompt 20 "two"))
        (let ((outcome nil) (romacs-agent--held-notes (make-hash-table :test #'equal))
              (romacs-agent--notes-host (lambda (_) (signal 'quit nil))) (note (symbol-function 'romacs-agent--note)))
          ;; SMELL(test-stub): a harness that answers later.
          (romacs-agent-rollback-tests--stub session ((romacs-agent--line (lambda (_ object &rest _) (push object written)))
                                                      ;; SMELL(test-stub): what it is asked is nothing here.
                                                      (romacs-agent--claude-rollback (lambda (&rest _) (romacs-mcp--object)))
                                                      ;; SMELL(test-stub): quit in it first or last.
                                                      (romacs-agent--note (if held note (lambda (&rest _) (signal 'quit nil)))))
            (romacs-agent-rollback session 20 (lambda (result) (setq outcome result)))
            (should (romacs-agent-rollback--holder session))
            (should (eq (condition-case nil (romacs-agent--raise session '(:type reverted)) (quit 'quit)) 'quit)))
          (should-not outcome)
          (should (eq (and (romacs-agent-rollback--holder session) t) held))
          (when held
            (romacs-test-notes-host session)
            (should (equal outcome '(:done 1)))
            (should-not (romacs-agent-rollback--holder session))))))))

(ert-deftest romacs-agent-rollback-asked-again-ends-by-its-own-note ()
  "A run that ends leaves a rollback's note waiting for a host.  The hold of
one asked again ends as it is refused or quit, or by its own note, not the first's."
  (pcase-dolist (`(,how ,end) '((refused user-error) (read quit) (noted quit) (accepted nil)))
    (ert-info ((format "%s" how))
      (romacs-agent-rollback-tests--with ()
        (romacs-agent-rollback-tests--journal
         session (romacs-agent-rollback-tests--prompt 10 "one") (romacs-agent-rollback-tests--prompt 20 "two"))
        ;; SMELL(test-stub): the harness is asked by the line, which answers.
        (romacs-agent-rollback-tests--stub session ((romacs-agent--claude-rollback (lambda (&rest _) (romacs-mcp--object))))
          (let ((romacs-agent--notes-host #'ignore) (outcome nil) (first nil))
            (romacs-agent-rollback session 20 #'ignore)
            (should (romacs-agent-rollback--holder session))
            (romacs-agent--raise session '(:type exit :seq 9 :status 1))
            (should (setq first (car (gethash (romacs-agent-id session) romacs-agent--held-notes))))
            (should (eq end (pcase how
                              ('refused (car (should-error (romacs-agent-rollback session 20 #'ignore :files t) :type 'user-error)))
                              ('read (car (romacs-agent-rollback-tests--reading session (lambda () (signal 'quit nil)))))
                              ;; SMELL(test-stub): quit before the second's note is held.
                              ('noted (romacs-agent-rollback-tests--stub session ((romacs-agent--note (lambda (&rest _) (signal 'quit nil))))
                                        (condition-case err (romacs-agent-rollback session 20 #'ignore) (quit (car err)))))
                              ('accepted (romacs-agent-rollback session 20 (lambda (result) (setq outcome result))) nil))))
            (should (eq (and (romacs-agent-rollback--holder session) t) (eq how 'accepted)))
            ;; The first's comes back late: the second's still waits.
            (romacs-agent--record session (romacs-mcp--object "seq" 3 "t" 1.0 "note" first))
            (should (eq (and (romacs-agent-rollback--holder session) t) (eq how 'accepted)))
            (should-not outcome)
            (romacs-test-notes-host session)
            (should (equal outcome (and (eq how 'accepted) '(:done 1)))))
          (should-not (romacs-agent-rollback--holder session))
          (should (eq (car (romacs-agent-rollback-tests--run session 10)) :done)))))))

(provide 'romacs-agent-rollback-tests)
;;; romacs-agent-rollback-tests.el ends here
