;;; romacs-agent-colleagues-tests.el --- Sessions that change the same files -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Sessions of each harness work through their own tool records in real
;; worktrees of one repository, and call real MCP tools.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (require 'romacs-agent-test-stored))
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-tools))

(defun romacs-agent-colleagues-tests--git (directory &rest arguments)
  "Run Git with ARGUMENTS in DIRECTORY."
  (let ((default-directory (file-name-as-directory directory)) (process-environment (copy-sequence process-environment)))
    (dolist (name '("GIT_DIR" "GIT_WORK_TREE" "GIT_INDEX_FILE")) (setenv name))
    (with-temp-buffer
      (unless (eql 0 (apply #'call-process "git" nil t nil "-c" "user.name=t" "-c" "user.email=t@t"
                            "-c" "commit.gpgsign=false" "-c" "core.hooksPath=/dev/null" arguments))
        (error "git %S: %s" arguments (buffer-string))))))

(defun romacs-agent-colleagues-tests--write (root file &rest lines)
  "Write LINES to FILE of worktree ROOT."
  (write-region (mapconcat (lambda (line) (concat line "\n")) lines "") nil (expand-file-name file root) nil 'silent))

(defun romacs-agent-colleagues-tests--tool (harness command)
  "The record HARNESS writes as its shell tool starts COMMAND."
  (json-parse-string
   (json-serialize
    (pcase harness
      ('claude `(:type "assistant" :parent_tool_use_id "toolu_sub" :message
                       (:id "m" :content [(:type "tool_use" :id "t" :name "Bash" :input (:command ,command))])))
      ('codex `(:method "item/started" :params
                        (:threadId "c" :item (:type "commandExecution" :id "t" :cwd "/"
                                                    :command ,(format "/usr/bin/bash -lc '%s'" command)))))
      ('agy `(:method "session/update" :params
                      (:sessionId "c" :update (:sessionUpdate "tool_call" :toolCallId "t" :name "run_command"
                                                              :status "in_progress" :rawInput (:CommandLine ,command))))))
    :null-object :null)
   :false-object :false :null-object :null))

(defun romacs-agent-colleagues-tests--session (id harness title cwd)
  "A session ID of HARNESS at work, with TITLE, recorded in CWD."
  (let* ((dir (expand-file-name id (romacs-agent--state-root)))
         (session (romacs-agent--make :id id :harness harness :provider (symbol-name harness) :dir dir :title title
                                      :harness-session "c" :state 'running :cwd cwd :caught-up t)))
    (make-directory dir t)
    (puthash id session romacs-agent--sessions)
    session))

(defun romacs-agent-colleagues-tests--works (session root)
  "SESSION runs a few commands in ROOT, seen as its harness records them."
  (dotimes (_ 3)
    (dolist (event (romacs-agent--decode-driver-record
                    session 'out (romacs-agent-colleagues-tests--tool
                                  (romacs-agent-harness session) (format "cd %s && make" root))))
      (romacs-agent-colleagues--on-event session event))))

(defun romacs-agent-colleagues-tests--round ()
  "Run the round that is due and wait for it."
  (when (timerp romacs-agent-colleagues--timer) (cancel-timer romacs-agent-colleagues--timer))
  (romacs-agent-colleagues--round)
  (with-timeout (30 (error "The round did not end"))
    (while (eq t romacs-agent-colleagues--timer) (accept-process-output nil 0.02)))
  (when (timerp romacs-agent-colleagues--timer) (cancel-timer romacs-agent-colleagues--timer))
  (setq romacs-agent-colleagues--timer nil))

(defun romacs-agent-colleagues-tests--call (session name &rest arguments)
  "What SESSION gets for calling tool NAME with ARGUMENTS."
  (let* ((peer (make-pipe-process :name "peer" :noquery t))
         (romacs-mcp-call-function #'romacs-agent-tools--call)
         (romacs-mcp--active (list :peer peer :message (romacs-mcp--object "id" 1))))
    (process-put peer 'romacs-agent-session (romacs-agent-id session))
    (unwind-protect
        (json-parse-string
         (gethash "text" (aref (gethash "content" (romacs-mcp--call
                                                   (romacs-mcp--object "name" name "arguments" (apply #'romacs-mcp--object arguments))
                                                   nil))
                               0))
         :null-object nil :false-object nil)
      (delete-process peer))))

(defmacro romacs-agent-colleagues-tests--with (&rest body)
  "Run BODY with `main', a checkout of a new repository, and `one' and
`two', worktrees of it, in an editor that has no session yet."
  (declare (indent 0))
  `(romacs-agent-test-with-store
     (let* ((base (file-truename (make-temp-file "romacs-colleagues-" t)))
            (main (expand-file-name "main" base)) (one (expand-file-name "one" base)) (two (expand-file-name "two" base))
            (romacs-agent--sessions (make-hash-table :test #'equal)) (romacs-agent--children (make-hash-table :test #'equal))
            (romacs-agent--summaries (make-hash-table :test #'equal)) (romacs-mcp-full-access t)
            (romacs-agent-changes--known (make-hash-table :test #'equal))
            (romacs-agent-colleagues--places (make-hash-table :test #'equal))
            (romacs-agent-colleagues--owners (make-hash-table)) (romacs-agent-colleagues--roots (make-hash-table))
            (romacs-agent-colleagues--marked nil) (romacs-agent-colleagues--timer nil))
       (unwind-protect
           (progn
             (make-directory main)
             (romacs-agent-colleagues-tests--git main "init" "-q" "-b" "master")
             (dolist (file '("widget.el" "both.el" "old.el"))
               (apply #'romacs-agent-colleagues-tests--write main file
                      (mapcar (lambda (n) (format "%s line %d" file n)) (number-sequence 1 20))))
             (romacs-agent-colleagues-tests--git main "add" ".")
             (romacs-agent-colleagues-tests--git main "commit" "-qm" "first")
             (dolist (root (list one two)) (romacs-agent-colleagues-tests--git main "worktree" "add" "-q" "-b" (file-name-nondirectory root) root))
             ,@body)
         ;; A round still due would run within the next test's.
         (cancel-function-timers #'romacs-agent-colleagues--round)
         (delete-directory base t)))))

(defun romacs-agent-colleagues-tests--edit (root file line)
  "Change LINE of FILE in ROOT."
  (with-temp-file (expand-file-name file root)
    (insert-file-contents (expand-file-name file root))
    (forward-line (1- line))
    (insert (file-name-nondirectory root) " ")))

(defconst romacs-agent-colleagues-tests--a "c0113a90-0000-4000-8000-000000000001")
(defconst romacs-agent-colleagues-tests--b "c0113a90-0000-4000-8000-000000000002")

(ert-deftest romacs-agent-colleagues-learn-of-a-file-the-other-deleted ()
  "A sweep and a deletion in two worktrees, by sessions both recorded in
the main checkout, one committed and one not: each hears of it once."
  (dolist (harness '(claude codex agy))
    (romacs-agent-colleagues-tests--with
      (let ((sweep (romacs-agent-colleagues-tests--session romacs-agent-colleagues-tests--a harness "Sweep" main))
            (widgets (romacs-agent-colleagues-tests--session romacs-agent-colleagues-tests--b harness "Widgets" main)))
        (dolist (file '("widget.el" "both.el")) (romacs-agent-colleagues-tests--edit one file 3))
        (romacs-agent-colleagues-tests--edit two "both.el" 3)
        (romacs-agent-colleagues-tests--git two "rm" "-q" "widget.el")
        (romacs-agent-colleagues-tests--git two "commit" "-qam" "delete")
        (romacs-agent-colleagues-tests--works sweep one)
        (romacs-agent-colleagues-tests--works widgets two)
        (romacs-agent-colleagues-tests--round)
        ;; Alongside an answer it asked for anyway, once.
        (let ((line (gethash "colleagues" (romacs-agent-colleagues-tests--call sweep "romacs_task_objective" "objective" "x"))))
          (should (string-search "Widgets" line))
          (should (string-search "widget.el" line)))
        (should-not (gethash "colleagues" (romacs-agent-colleagues-tests--call sweep "romacs_task_objective" "objective" "y")))
        ;; Whenever it looks.
        (let* ((rows (gethash "tasks" (romacs-agent-colleagues-tests--call sweep "romacs_task_list" "independent" t)))
               (row (cl-find romacs-agent-colleagues-tests--b rows :test #'equal :key (lambda (row) (gethash "taskId" row))))
               (shared (gethash "sharedWithYou" row)))
          (should (equal (gethash "worktree" (aref (gethash "work" row) 0)) two))
          (should (equal (gethash "deletedThere" shared) ["widget.el"]))
          (should (equal (gethash "sameFiles" shared) ["both.el"])))
        ;; A look tells it too: the other side is not told again after one.
        (should (gethash "deletedHere" (gethash "sharedWithYou" (romacs-agent-colleagues-tests--call
                                                                 widgets "romacs_task_status" "taskId" romacs-agent-colleagues-tests--a))))
        (should-not (gethash "colleagues" (romacs-agent-colleagues-tests--call widgets "romacs_task_objective" "objective" "z")))
        ;; Nor after a restart.
        (romacs-agent-colleagues--save)
        (setq romacs-agent-colleagues--places nil)
        (romacs-agent-colleagues-tests--round)
        (should-not (romacs-agent-colleagues-line romacs-agent-colleagues-tests--a))
        ;; Nor once its own tools have not run for long.
        (setcar (romacs-agent-colleagues--place romacs-agent-colleagues-tests--a) nil)
        (romacs-agent-colleagues--save)
        (should (assoc romacs-agent-colleagues-tests--b (cdr (romacs-agent-colleagues--place romacs-agent-colleagues-tests--a))))
        ;; One more file changed on both sides is no news; one deleted is.
        (romacs-agent-colleagues-tests--edit one "old.el" 3)
        (romacs-agent-colleagues-tests--edit two "old.el" 9)
        (romacs-agent-colleagues-tests--works sweep one)
        (romacs-agent-colleagues-tests--works widgets two)
        (romacs-agent-colleagues-tests--round)
        (should-not (romacs-agent-colleagues-line romacs-agent-colleagues-tests--a))
        (romacs-agent-colleagues-tests--git two "checkout" "-q" "old.el")
        (romacs-agent-colleagues-tests--git two "rm" "-q" "old.el")
        (romacs-agent-colleagues-tests--works sweep one)
        (romacs-agent-colleagues-tests--works widgets two)
        (romacs-agent-colleagues-tests--round)
        (should (string-search "old.el" (or (romacs-agent-colleagues-line romacs-agent-colleagues-tests--a) "")))))))

(ert-deftest romacs-agent-colleagues-say-nothing-of-landed-or-read-work ()
  "What the trunk brought is no one's work, a merge of it still open or
not.  Nor is a worktree its reader's, or the main checkout, where the user
edits, of those who work elsewhere."
  (romacs-agent-colleagues-tests--with
    (let ((sweep (romacs-agent-colleagues-tests--session romacs-agent-colleagues-tests--a 'claude "Sweep" main))
          (reader (romacs-agent-colleagues-tests--session romacs-agent-colleagues-tests--b 'claude "Reader" main)))
      ;; Landed since ONE left, and merged into TWO.
      (romacs-agent-colleagues-tests--edit main "old.el" 3)
      (romacs-agent-colleagues-tests--git main "rm" "-q" "widget.el")
      (romacs-agent-colleagues-tests--git main "commit" "-qam" "land")
      (romacs-agent-colleagues-tests--edit one "widget.el" 3)
      (romacs-agent-colleagues-tests--edit one "old.el" 3)
      (romacs-agent-colleagues-tests--git two "merge" "-q" "--no-edit" "master")
      (romacs-agent-colleagues-tests--git main "rm" "-q" "both.el")
      (romacs-agent-colleagues-tests--git main "commit" "-qam" "land more")
      (romacs-agent-colleagues-tests--git two "merge" "-q" "--no-ff" "--no-commit" "master")
      (romacs-agent-colleagues-tests--edit main "old.el" 9)
      (dotimes (_ 3) (romacs-agent-colleagues-tests--works sweep one))
      (dolist (root (list one main main)) (romacs-agent-colleagues-tests--works reader root))
      (romacs-agent-colleagues-tests--works sweep main)
      (romacs-agent-colleagues-tests--works reader two)
      (romacs-agent-colleagues-tests--round)
      (should (= 2 (hash-table-count (romacs-agent-changes-files (romacs-agent-changes-of one)))))
      (should (= 0 (hash-table-count (romacs-agent-changes-files (romacs-agent-changes-of two)))))
      (should-not (romacs-agent-colleagues--sharing romacs-agent-colleagues-tests--a))
      (should-not (romacs-agent-colleagues--sharing romacs-agent-colleagues-tests--b))
      ;; Who looks around there most does not hide who works there.
      (let ((user (romacs-agent-colleagues-tests--session "c0113a90-0000-4000-8000-000000000003" 'claude "User" main)))
        (romacs-agent-colleagues-tests--works user main)
        (romacs-agent-colleagues-tests--round)
        (should (equal (romacs-agent-colleagues--worktrees (romacs-agent-id user)) (list main))))
      ;; Nor does ONE become the reader's once its author is gone.
      (romacs-agent-colleagues-tests--works reader one)
      (setf (romacs-agent-cancelled sweep) t)
      (romacs-agent--changed sweep)
      (should-not (romacs-agent-colleagues--present-p romacs-agent-colleagues-tests--a))
      (romacs-agent-colleagues-tests--round)
      (should-not (member one (romacs-agent-colleagues--worktrees romacs-agent-colleagues-tests--b))))))

(ert-deftest romacs-agent-colleagues-a-file-every-branch-touches-is-no-news ()
  "Sessions that share only such a file hear nothing, until one deletes it."
  (romacs-agent-colleagues-tests--with
    (let ((roots (cl-loop for name in '("three" "four") for root = (expand-file-name name base)
                          do (romacs-agent-colleagues-tests--git main "worktree" "add" "-q" "-b" name root) collect root)))
      (cl-loop for root in (append (list one two) roots) for i from 1
               do (romacs-agent-colleagues-tests--edit root "both.el" i)
               (romacs-agent-colleagues-tests--works
                (romacs-agent-colleagues-tests--session (format "c0113a90-0000-4000-8000-00000000000%d" i) 'claude root main)
                root))
      (romacs-agent-colleagues-tests--round)
      (should-not (romacs-agent-colleagues-line romacs-agent-colleagues-tests--a))
      (romacs-agent-colleagues-tests--git two "rm" "-qf" "both.el")
      (romacs-agent-colleagues-tests--works (gethash romacs-agent-colleagues-tests--b romacs-agent--sessions) two)
      (romacs-agent-colleagues-tests--round)
      (should (string-search "both.el" (or (romacs-agent-colleagues-line romacs-agent-colleagues-tests--a) ""))))))

(ert-deftest romacs-agent-colleagues-untold-news-waits-for-a-later-answer ()
  "Past three colleagues an answer leaves the rest to the next, and one
settled then until it is back, for each reader of one comparison."
  (romacs-agent-colleagues-tests--with
    (let* ((titles '("Ada" "Bea" "Cyd" "Dov" "Eve" "Fay")) (away nil)
           (ids (cl-loop for i from 1 to 6 collect (format "c0113a90-0000-4000-8000-00000000000%d" i)))
           (present (symbol-function 'romacs-agent-colleagues--present-p)))
      (cl-loop for title in titles for id in ids for root = (expand-file-name (concat "w" title) base)
               do (romacs-agent-colleagues-tests--git main "worktree" "add" "-q" "-b" title root)
               (if (equal title "Ada") (romacs-agent-colleagues-tests--git root "rm" "-q" "both.el")
                 (romacs-agent-colleagues-tests--edit root "both.el" 3))
               (if (equal title "Bea") (romacs-agent-colleagues-tests--git root "rm" "-q" "old.el")
                 (romacs-agent-colleagues-tests--edit root "old.el" 3))
               (romacs-agent-colleagues-tests--works (romacs-agent-colleagues-tests--session id 'claude title main) root))
      (romacs-agent-colleagues-tests--round)
      (cl-letf (((symbol-function 'romacs-agent-colleagues--present-p)
                 (lambda (id) (and (not (equal id away)) (funcall present id))))
                ((symbol-function 'romacs-agent-colleagues--compare) (lambda () (error "Compared again"))))
        (cl-flet ((told (reader)
                    (let ((line (or (romacs-agent-colleagues-line reader) "")))
                      (cl-remove-if-not (lambda (title) (string-search (format "\"%s\" is also" title) line)) titles))))
          (pcase-dolist (`(,reader . ,others) `((,(nth 0 ids) . ,(remove "Ada" titles)) (,(nth 1 ids) . ,(remove "Bea" titles))))
            (setq away (nth 5 ids))
            (let ((first (told reader)) (second (told reader)))
              (should (= 3 (length first)))
              (should (= 1 (length second)))
              (should-not (told reader))
              (setq away nil)
              (should (equal (told reader) '("Fay")))
              (should-not (told reader))
              (should (equal (sort (append first second (list "Fay")) #'string<) others)))))))))

(ert-deftest romacs-agent-colleagues-a-look-during-a-round-is-answered ()
  "While worktrees are scanned, one of them gone, a look has the last round's."
  (romacs-agent-colleagues-tests--with
    (let ((sweep (romacs-agent-colleagues-tests--session romacs-agent-colleagues-tests--a 'claude "Sweep" main))
          (widgets (romacs-agent-colleagues-tests--session romacs-agent-colleagues-tests--b 'claude "Widgets" main)))
      (cl-loop for (session . root) in (list (cons sweep one) (cons widgets two))
               do (romacs-agent-colleagues-tests--edit root "both.el" 3)
               (romacs-agent-colleagues-tests--works session root))
      (romacs-agent-colleagues-tests--round)
      (delete-directory two t)
      (dolist (session (list sweep widgets)) (romacs-agent-colleagues-tests--works session one))
      (romacs-agent-colleagues-tests--works widgets two)
      (setq romacs-agent-colleagues--marked (list one two))
      (romacs-agent-colleagues--round)
      (with-timeout (30 (error "The round did not end"))
        (while (eq t romacs-agent-colleagues--timer)
          (clrhash romacs-agent-colleagues--shared)
          (should (equal (gethash "taskId" (romacs-agent-colleagues-tests--call
                                            sweep "romacs_task_status" "taskId" romacs-agent-colleagues-tests--b))
                         romacs-agent-colleagues-tests--b))
          (accept-process-output nil 0.005))))))

(ert-deftest romacs-agent-colleagues-a-stuck-git-holds-nothing ()
  "A Git that never answers is ended with its children, its worktree left
alone for a while, and calls are answered meanwhile."
  (romacs-agent-colleagues-tests--with
    (let* ((sweep (romacs-agent-colleagues-tests--session romacs-agent-colleagues-tests--a 'claude "Sweep" main))
           (bin (expand-file-name "bin" base)) (pid (expand-file-name "pid" base))
           (romacs-agent-changes--deadline 1)
           (exec-path (cons bin exec-path))
           (process-environment (cons (format "PATH=%s:%s" bin (getenv "PATH")) process-environment)))
      (make-directory bin)
      (with-temp-file (expand-file-name "git" bin) (insert (format "#!/bin/sh\necho $$ > %s\nexec sleep 60\n" pid)))
      (set-file-modes (expand-file-name "git" bin) #o755)
      (romacs-agent-colleagues-tests--works sweep one)
      (let ((start (float-time)))
        (romacs-agent-colleagues--round)
        (should (eq t romacs-agent-colleagues--timer))
        (should (romacs-agent-colleagues-tests--call sweep "romacs_task_list" "independent" t))
        (should (< (- (float-time) start) 0.9)))
      (with-timeout (10 (error "The round did not end"))
        (while (eq t romacs-agent-colleagues--timer) (accept-process-output nil 0.02)))
      (should-not (romacs-agent-changes-stale-p one t))
      (let ((git (string-to-number (with-temp-buffer (insert-file-contents pid) (buffer-string)))))
        (with-timeout (5 (error "Git still runs"))
          (while (process-attributes git) (sleep-for 0.02)))))))

(provide 'romacs-agent-colleagues-tests)
;;; romacs-agent-colleagues-tests.el ends here
