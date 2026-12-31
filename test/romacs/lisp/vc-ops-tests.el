;;; vc-ops-tests.el --- Branch, history, stash and remote operations  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; Every command runs real git in a repository made under a scratch
;; directory, its remote a bare repository beside it (file paths, no
;; network); HOME and the global config point there too.

(require 'ert)
(require 'cl-lib)
(require 'vc-git)
(require 'vc-ops)
(require 'vc-status)
(require 'vc-log-graph)
(require 'vc-review)
(require 'vc-reflog)

(defvar vc-ops-tests--scratch nil "The scratch directory of the test running.")

(defun vc-ops-tests--drain (before)
  "Let processes started since BEFORE finish before killing their buffers.
An operation can leave view refreshes running after it releases the repository."
  (let ((deadline (+ (float-time) 20)))
    (while (and (seq-difference (process-list) before) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (should-not (seq-difference (process-list) before))))

(defmacro vc-ops-tests--with-repo (&rest body)
  "BODY in `root', a clone of `origin', a bare repository; `root' has one
pushed commit (a.txt) on main, tracking origin/main.  `default-directory'
is `root'; buffers made are killed after."
  (declare (indent 0))
  `(let* ((scratch (file-name-as-directory (file-truename (make-temp-file "vc-ops-" t))))
          (vc-ops-tests--scratch scratch)
          (origin (expand-file-name "origin.git" scratch))
          (root (file-name-as-directory (expand-file-name "repo" scratch)))
          (process-environment
           (append (list (concat "HOME=" scratch)
                         (concat "GIT_CONFIG_GLOBAL=" (expand-file-name "gitconfig" scratch))
                         "GIT_CONFIG_NOSYSTEM=1")
                   process-environment))
          (before (buffer-list))
          (processes (process-list)))
     (unwind-protect
         (save-window-excursion
           (vc-ops-tests--git scratch "config" "--global" "user.name" "t")
           (vc-ops-tests--git scratch "config" "--global" "user.email" "t@t")
           (vc-ops-tests--git scratch "config" "--global" "commit.gpgsign" "false")
           (vc-ops-tests--git scratch "config" "--global" "tag.gpgsign" "false")
           (vc-ops-tests--git scratch "config" "--global" "init.defaultBranch" "main")
           (vc-ops-tests--git scratch "init" "-q" "--bare" origin)
           (vc-ops-tests--git scratch "clone" "-q" origin root)
           (vc-ops-tests--commit root "a.txt" "one\n" "one")
           (vc-ops-tests--git root "push" "-q" "-u" "origin" "main")
           (unwind-protect
               (let ((default-directory root)) ,@body)
             (vc-ops-tests--drain processes)))
       (clrhash vc-ops--running)
       (dolist (buffer (buffer-list))
         (unless (or (memq buffer before) (not (buffer-live-p buffer)))
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (let ((kill-buffer-query-functions nil)) (kill-buffer buffer))))
       (delete-directory scratch t))))

(defun vc-ops-tests--git (directory &rest args)
  "Run git ARGS in DIRECTORY; return its output trimmed, or fail the test."
  (with-temp-buffer
    (let ((default-directory (file-name-as-directory directory)))
      (unless (zerop (apply #'call-process "git" nil t nil args))
        (ert-fail (format "git %S: %s" args (buffer-string))))
      (string-trim (buffer-string)))))

(defun vc-ops-tests--commit (directory file text message)
  "Write TEXT to FILE in DIRECTORY and commit it with MESSAGE."
  (write-region text nil (expand-file-name file directory) nil 'silent)
  (vc-ops-tests--git directory "add" file)
  (vc-ops-tests--git directory "commit" "-q" "-m" message))

(defun vc-ops-tests--write (directory file text)
  "Write TEXT to FILE in DIRECTORY."
  (write-region text nil (expand-file-name file directory) nil 'silent))

(defun vc-ops-tests--read (directory file)
  "FILE's text in DIRECTORY."
  (with-temp-buffer (insert-file-contents (expand-file-name file directory)) (buffer-string)))

(defun vc-ops-tests--wait (root)
  "Wait until no operation runs in ROOT's repository."
  (let ((deadline (+ (float-time) 30)))
    (while (and (vc-ops-busy-p root) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (should-not (vc-ops-busy-p root))))

(defvar vc-ops-tests--questions nil "The questions the last `vc-ops-tests--do' asked.")

(defun vc-ops-tests--do (answer command &rest args)
  "Call COMMAND with ARGS here and return its failure message or nil.
Answer each question with ANSWER or, for a function, its result on the question.
Wait on the main worktree since COMMAND may remove this one.
Refuse to run outside the test's scratch directory."
  (should (string-prefix-p vc-ops-tests--scratch (expand-file-name default-directory)))
  (setq vc-ops-tests--questions nil)
  (let* ((root (vc-ops-root)) (repository (vc-ops-repository root)) failed)
    (should (string-prefix-p vc-ops-tests--scratch root))
    (should (string-prefix-p vc-ops-tests--scratch repository))
    (cl-letf (((symbol-function 'y-or-n-p)
               (lambda (question)
                 (push question vc-ops-tests--questions)
                 (if (functionp answer) (funcall answer question) answer)))
              ((symbol-function 'message)
               (lambda (format &rest args)
                 (when format
                   (let ((text (apply #'format-message format args)))
                     (when (string-prefix-p "Not " text) (setq failed text)))))))
      (apply command args)
      (vc-ops-tests--wait repository))
    failed))

(defun vc-ops-tests--stash (n)
  "Stash N of `default-directory' as the stash commands take it."
  (list :name (format "stash@{%d}" n) :id (vc-ops-tests--head default-directory (format "stash@{%d}" n))))

(defun vc-ops-tests--head (directory &optional revision)
  "The commit REVISION (default HEAD) names in DIRECTORY."
  (vc-ops-tests--git directory "rev-parse" (or revision "HEAD")))

(defun vc-ops-tests--branch (directory)
  "The branch checked out in DIRECTORY."
  (vc-ops-tests--git directory "symbolic-ref" "--short" "HEAD"))

(defun vc-ops-tests--branches (directory)
  "DIRECTORY's local branches."
  (split-string (vc-ops-tests--git directory "for-each-ref" "--format=%(refname:short)" "refs/heads") "\n" t))

;;;; The machinery

(ert-deftest vc-ops-popups-offer-stop-only-while-an-operation-runs ()
  (vc-ops-tests--with-repo
    (let ((keymap-popup-backend #'keymap-popup-backend-side-window)
          (finish nil))
      (with-temp-buffer
        (setq default-directory root)
        (cl-flet ((rows () (vc-ops-dispatch)
                    (prog1 (with-current-buffer (keymap-popup--popup-buffer) (buffer-string))
                      (keymap-popup-dismiss))))
          (should-not (string-match-p "Stop it" (rows)))
          (vc-ops-run root "Waiting" "waited" (lambda (f) (setq finish f)))
          (unwind-protect (should (string-match-p "Stop it" (rows)))
            (funcall finish nil)))))))

(ert-deftest vc-ops-runs-one-operation-per-repository ()
  (vc-ops-tests--with-repo
    (let ((finish nil))
      (vc-ops-run root "Waiting" "waited" (lambda (f) (setq finish f)))
      (should (equal (vc-ops-busy-p root) "Waiting"))
      ;; Another worktree of the same repository is the same repository.
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "side" (expand-file-name "side" scratch))
      (should (vc-ops-busy-p (expand-file-name "side/" scratch)))
      (should-error (vc-ops-run root "Again" "again" #'ignore) :type 'user-error)
      (funcall finish nil)
      (should-not (vc-ops-busy-p root))
      ;; A START that signals frees the repository.
      (vc-ops-run root "Failing" "failed" (lambda (_) (error "Boom")))
      (should-not (vc-ops-busy-p root)))))

(ert-deftest vc-ops-backend-reads-branches ()
  (should (equal (vc-git-ops-parse-branches
                  (concat "refs/heads/main\0origin/main\0/w\0*\0 0 0\0a1\n"
                          "refs/remotes/origin/HEAD\0\0\0 \0\0a1\n"
                          "refs/remotes/origin/main\0\0\0 \0\0a1\n"
                          "refs/heads/x\0\0\0 \0003 1\0b2\n"))
                 '((:name "main" :id "a1" :remote nil :upstream "origin/main" :worktree "/w" :current t :ahead 0)
                   (:name "origin/main" :id "a1" :remote t :upstream nil :worktree nil :current nil :ahead 0)
                   (:name "x" :id "b2" :remote nil :upstream nil :worktree nil :current nil :ahead 3)))))

;;;; Branches and worktrees

(ert-deftest vc-ops-checkout-a-branch-and-a-remote-one ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--git root "branch" "local")
    (should-not (vc-ops-tests--do t #'vc-ops-checkout "local"))
    (should (equal (vc-ops-tests--branch root) "local"))
    ;; A branch only the remote has becomes a local one tracking it.
    (let ((other (expand-file-name "other" scratch)))
      (vc-ops-tests--git scratch "clone" "-q" origin other)
      (vc-ops-tests--git other "push" "-q" "origin" "HEAD:refs/heads/theirs")
      (vc-ops-tests--git root "fetch" "-q")
      (should-not (vc-ops-tests--do t #'vc-ops-checkout "origin/theirs"))
      (should (equal (vc-ops-tests--branch root) "theirs"))
      (should (equal (vc-ops-tests--git root "rev-parse" "--abbrev-ref" "@{upstream}") "origin/theirs")))))

(ert-deftest vc-ops-create-branches ()
  (vc-ops-tests--with-repo
    (let ((first (vc-ops-tests--head root)))
      (vc-ops-tests--commit root "a.txt" "two\n" "two")
      (should-not (vc-ops-tests--do t #'vc-ops-branch-create "old" first))
      (should (equal (vc-ops-tests--head root "old") first))
      (should (equal (vc-ops-tests--branch root) "main"))
      (should-not (vc-ops-tests--do t #'vc-ops-branch-create-checkout "new" "main"))
      (should (equal (vc-ops-tests--branch root) "new")))))

(ert-deftest vc-ops-rename-a-branch ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--git root "branch" "before")
    (should-not (vc-ops-tests--do t #'vc-ops-branch-rename "before" "after"))
    (should (member "after" (vc-ops-tests--branches root)))
    (should-not (member "before" (vc-ops-tests--branches root)))))

(ert-deftest vc-ops-delete-branches ()
  (vc-ops-tests--with-repo
    ;; Merged: deleted without a question.
    (vc-ops-tests--git root "branch" "merged")
    (should-not (vc-ops-tests--do t #'vc-ops-branch-delete "merged"))
    (should-not vc-ops-tests--questions)
    (should-not (member "merged" (vc-ops-tests--branches root)))
    ;; Unmerged: asked, kept on no, deleted on yes.
    (vc-ops-tests--git root "checkout" "-q" "-b" "ahead")
    (vc-ops-tests--commit root "b.txt" "b\n" "b")
    (vc-ops-tests--git root "checkout" "-q" "main")
    (vc-ops-tests--do nil #'vc-ops-branch-delete "ahead")
    (should (string-match-p "ahead has 1 commit HEAD lacks" (car vc-ops-tests--questions)))
    (should (member "ahead" (vc-ops-tests--branches root)))
    ;; Moved on while asked: kept, with the commit nobody was asked about.
    (should (string-match-p "cannot lock ref"
                            (vc-ops-tests--do (lambda (_)
                                                (vc-ops-tests--git root "branch" "-f" "ahead"
                                                                   (vc-ops-tests--git root "commit-tree" "-p" "ahead" "-m" "c" "ahead^{tree}"))
                                                t)
                                              #'vc-ops-branch-delete "ahead")))
    (should (equal (vc-ops-tests--git root "log" "-1" "--format=%s" "ahead") "c"))
    (should-not (vc-ops-tests--do t #'vc-ops-branch-delete "ahead"))
    (should-not (member "ahead" (vc-ops-tests--branches root)))
    ;; Checked out in a worktree: refused, pointing at the worktree.
    (vc-ops-tests--git root "worktree" "add" "-q" "-b" "busy" (expand-file-name "busy" scratch))
    (should (string-match-p "remove that worktree first" (vc-ops-tests--do t #'vc-ops-branch-delete "busy")))
    (should (member "busy" (vc-ops-tests--branches root)))))

(ert-deftest vc-ops-delete-a-symbolic-branch-not-its-target ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature")
      (vc-ops-tests--git root "symbolic-ref" "refs/heads/alias" "refs/heads/feat")
      (let ((head (vc-ops-tests--head tree)))
        ;; What it stands for moves while asked: kept.
        (should (string-match-p "cannot lock ref"
                                (vc-ops-tests--do (lambda (_) (vc-ops-tests--commit tree "c.txt" "c\n" "more") t)
                                                  #'vc-ops-branch-delete "alias")))
        (should (member "alias" (vc-ops-tests--branches root)))
        (vc-ops-tests--git tree "reset" "-q" "--hard" head)
        (should-not (vc-ops-tests--do t #'vc-ops-branch-delete "alias"))
        (should-not (member "alias" (vc-ops-tests--branches root)))
        (should (equal (vc-ops-tests--head tree) head))))))

(ert-deftest vc-ops-set-a-branch-upstream ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--git root "branch" "loose")
    (should-not (vc-ops-tests--do t #'vc-ops-branch-set-upstream "loose" "origin/main"))
    (should (equal (vc-ops-tests--git root "rev-parse" "--abbrev-ref" "loose@{upstream}") "origin/main"))))

(ert-deftest vc-ops-add-visit-and-remove-worktrees ()
  (vc-ops-tests--with-repo
    (let ((fresh (expand-file-name "fresh" scratch)) (old (expand-file-name "old" scratch)))
      (should-not (vc-ops-tests--do t #'vc-ops-worktree-add fresh "fresh" t))
      (should (equal (vc-ops-tests--branch fresh) "fresh"))
      (vc-ops-tests--git root "branch" "existing")
      (should-not (vc-ops-tests--do t #'vc-ops-worktree-add old "existing"))
      (should (equal (vc-ops-tests--branch old) "existing"))
      (let ((status (save-current-buffer (vc-ops-worktree-visit old))))
        (should (eq (buffer-local-value 'major-mode status) 'vc-status-mode))
        (should (equal (buffer-local-value 'default-directory status) (file-name-as-directory old)))
        ;; Never the worktree the command runs in.
        (with-current-buffer status
          (should (string-match-p "is the worktree this runs in" (vc-ops-tests--do t #'vc-ops-worktree-remove old)))
          (should-not vc-ops-tests--questions)))
      ;; A clean one: asked saying the ignored files go.  A changed one:
      ;; asked with its count too.
      (should-not (vc-ops-tests--do t #'vc-ops-worktree-remove fresh))
      (should (equal vc-ops-tests--questions
                     (list (format "Remove worktree %s with every ignored file (build outputs)? "
                                   (abbreviate-file-name fresh)))))
      (should-not (file-exists-p fresh))
      (vc-ops-tests--write old "a.txt" "changed\n")
      (vc-ops-tests--write old "new.txt" "new\n")
      (should-not (vc-ops-tests--do nil #'vc-ops-worktree-remove old))
      (should (string-match-p "with 2 changed or untracked files and every ignored file (build outputs)"
                              (car vc-ops-tests--questions)))
      (should (file-exists-p old))
      (should-not (vc-ops-tests--do t #'vc-ops-worktree-remove old))
      (should-not (file-exists-p old))
      (should (string-match-p "is the main worktree" (vc-ops-tests--do t #'vc-ops-worktree-remove root))))))

;;;; Merge, rebase, pick, revert

(ert-deftest vc-ops-merge-fast-forward-no-ff-and-squash ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--git root "checkout" "-q" "-b" "feat")
    (vc-ops-tests--commit root "b.txt" "b\n" "b")
    (vc-ops-tests--git root "checkout" "-q" "main")
    (should-not (vc-ops-tests--do t #'vc-ops-merge "feat"))
    (should (equal (vc-ops-tests--head root) (vc-ops-tests--head root "feat")))
    (vc-ops-tests--git root "reset" "-q" "--hard" "HEAD~1")
    (let ((vc-ops-merge-no-ff t))
      (should-not (vc-ops-tests--do t #'vc-ops-merge "feat")))
    (should (= 3 (length (split-string (vc-ops-tests--git root "rev-list" "--parents" "-1" "HEAD")))))
    (vc-ops-tests--git root "reset" "-q" "--hard" "HEAD~1")
    (should-not (vc-ops-tests--do t #'vc-ops-merge-squash "feat"))
    (should (equal (vc-ops-tests--git root "diff" "--cached" "--name-only") "b.txt"))))

(defun vc-ops-tests--diverge (root)
  "Make branch side in ROOT change a.txt one way, main another."
  (vc-ops-tests--git root "checkout" "-q" "-b" "side")
  (vc-ops-tests--commit root "a.txt" "side\n" "side")
  (vc-ops-tests--git root "checkout" "-q" "main")
  (vc-ops-tests--commit root "a.txt" "main\n" "main"))

(ert-deftest vc-ops-merge-conflict-shows-in-status-then-continue-and-abort ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--diverge root)
    (should (string-match-p "output" (vc-ops-tests--do t #'vc-ops-merge "side")))
    ;; Its whole output, both streams, in a buffer of its own.
    (should (string-match-p "CONFLICT" (with-current-buffer (format "*vc-ops: %s*" (abbreviate-file-name (directory-file-name root)))
                                         (buffer-string))))
    (should (eq (vc-ops-operation root) 'merge))
    (let ((status (vc-status root)))
      (with-current-buffer status
        (let ((deadline (+ (float-time) 20)))
          (while (and (or (vc-change-busy-p) (not vc-status--data)) (< (float-time) deadline)) (accept-process-output nil 0.05)))
        (goto-char (point-min))
        (should (search-forward "Merge in progress" nil t))
        (should-not (string-match-p "m c continue" (buffer-substring-no-properties (pos-bol) (pos-eol))))))
    (should-not (vc-ops-tests--do t #'vc-ops-abort))
    (should-not (vc-ops-operation root))
    (should (equal (vc-ops-tests--read root "a.txt") "main\n"))
    (vc-ops-tests--do t #'vc-ops-merge "side")
    (vc-ops-tests--write root "a.txt" "both\n")
    (vc-ops-tests--git root "add" "a.txt")
    (should-not (vc-ops-tests--do t #'vc-ops-continue))
    (should-not (vc-ops-operation root))
    (should (= 3 (length (split-string (vc-ops-tests--git root "rev-list" "--parents" "-1" "HEAD")))))
    (should-error (vc-ops-continue) :type 'user-error)))

(ert-deftest vc-ops-rebase-onto-upstream-and-skip ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--git root "checkout" "-q" "-b" "feat")
    (vc-ops-tests--commit root "b.txt" "b\n" "b")
    (vc-ops-tests--git root "checkout" "-q" "main")
    (vc-ops-tests--commit root "c.txt" "c\n" "c")
    (vc-ops-tests--git root "checkout" "-q" "feat")
    (should-not (vc-ops-tests--do t #'vc-ops-rebase "main"))
    (should (equal (vc-ops-tests--git root "rev-parse" "HEAD~1") (vc-ops-tests--head root "main")))
    ;; Onto the upstream: main tracks origin/main, which moved on.
    (vc-ops-tests--git root "checkout" "-q" "main")
    (vc-ops-tests--git root "push" "-q" "origin" "main")
    (vc-ops-tests--git root "reset" "-q" "--hard" "HEAD~1")
    (vc-ops-tests--commit root "d.txt" "d\n" "d")
    (should-not (vc-ops-tests--do t #'vc-ops-rebase-upstream))
    (should (equal (vc-ops-tests--git root "rev-parse" "HEAD~1") (vc-ops-tests--head root "origin/main")))
    ;; A conflict stops it; skip drops the commit.
    (vc-ops-tests--git root "checkout" "-q" "-b" "clash" "HEAD~1")
    (vc-ops-tests--commit root "a.txt" "clash\n" "clash")
    (vc-ops-tests--git root "checkout" "-q" "main")
    (vc-ops-tests--commit root "a.txt" "mine\n" "mine")
    (vc-ops-tests--git root "checkout" "-q" "clash")
    (should (vc-ops-tests--do t #'vc-ops-rebase "main"))
    (should (eq (vc-ops-operation root) 'rebase))
    (should-not (vc-ops-tests--do t #'vc-ops-skip))
    (should-not (vc-ops-operation root))
    (should (equal (vc-ops-tests--head root) (vc-ops-tests--head root "main")))))

(ert-deftest vc-ops-rebase-folds-fixups ()
  (vc-ops-tests--with-repo
    (let ((base (vc-ops-tests--head root)))
      (vc-ops-tests--commit root "b.txt" "b\n" "add b")
      (vc-ops-tests--commit root "c.txt" "c\n" "add c")
      (vc-ops-tests--write root "b.txt" "b fixed\n")
      (vc-ops-tests--git root "commit" "-q" "-a" "--fixup" "HEAD~1")
      (should-not (vc-ops-tests--do t #'vc-ops-rebase-autosquash base))
      (should (equal (vc-ops-tests--git root "log" "--format=%s" (concat base "..HEAD")) "add c\nadd b"))
      (should (equal (vc-ops-tests--git root "show" "HEAD~1:b.txt") "b fixed")))))

(ert-deftest vc-ops-cherry-pick-a-commit-and-a-range ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--git root "checkout" "-q" "-b" "feat")
    (vc-ops-tests--commit root "b.txt" "b\n" "b")
    (vc-ops-tests--commit root "c.txt" "c\n" "c")
    (vc-ops-tests--commit root "d.txt" "d\n" "d")
    (vc-ops-tests--git root "checkout" "-q" "main")
    (should-not (vc-ops-tests--do t #'vc-ops-cherry-pick (vc-ops-tests--head root "feat~2")))
    (should (equal (vc-ops-tests--git root "log" "-1" "--format=%s") "b"))
    ;; A marked range: the commits after its base up to its tip.
    (should-not (vc-ops-tests--do t #'vc-ops-cherry-pick (vc-ops-tests--head root "feat") (vc-ops-tests--head root "feat~2")))
    (should (equal (vc-ops-tests--git root "log" "-3" "--format=%s") "d\nc\nb"))))

;; Its conflict committed by hand: git's own state of the one pick is gone, the rest of the range waits.
(ert-deftest vc-ops-a-range-goes-on-after-its-conflict-is-committed ()
  (vc-ops-tests--with-repo
    (let ((base (vc-ops-tests--head root)))
      (vc-ops-tests--git root "checkout" "-q" "-b" "side")
      (vc-ops-tests--commit root "a.txt" "side\n" "conflicting")
      (vc-ops-tests--commit root "b.txt" "b\n" "after it")
      (vc-ops-tests--git root "checkout" "-q" "main")
      (vc-ops-tests--commit root "a.txt" "main\n" "ours")
      (vc-ops-tests--do t #'vc-ops-cherry-pick "side" base)
      (vc-ops-tests--write root "a.txt" "both\n")
      (vc-ops-tests--git root "commit" "-q" "-a" "-m" "resolved")
      (should (eq (vc-ops-operation root) 'cherry-pick))
      (should-not (vc-ops-tests--do t #'vc-ops-continue))
      (should-not (vc-ops-operation root))
      (should (equal (vc-ops-tests--read root "b.txt") "b\n"))
      ;; A range of reverts, newest first: b.txt goes, then a.txt conflicts.
      (vc-ops-tests--commit root "a.txt" "late\n" "late")
      (vc-ops-tests--do t #'vc-ops-revert "HEAD~1" "HEAD~4")
      (vc-ops-tests--write root "a.txt" "both again\n")
      (vc-ops-tests--git root "commit" "-q" "-a" "-m" "resolved")
      (should (eq (vc-ops-operation root) 'revert)))))

(ert-deftest vc-ops-revert-a-commit ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--commit root "b.txt" "b\n" "b")
    (should-not (vc-ops-tests--do t #'vc-ops-revert (vc-ops-tests--head root)))
    (should-not (file-exists-p (expand-file-name "b.txt" root)))
    (should (string-prefix-p "Revert" (vc-ops-tests--git root "log" "-1" "--format=%s")))))

(ert-deftest vc-ops-pick-and-revert-take-the-log-s-point-and-range ()
  (vc-ops-tests--with-repo
    (with-temp-buffer
      (setq default-directory root)
      (setq-local vc-ops-revision-function (lambda () "abc"))
      (should (equal (vc-ops--picked "Pick: ") '("abc" nil)))
      (setq-local vc-ops-range-function (lambda () '("base" . "tip")))
      (should (equal (vc-ops--picked "Pick: ") '("tip" "base"))))))

;;;; Reset and tags

(ert-deftest vc-ops-reset-soft-mixed-and-hard ()
  (vc-ops-tests--with-repo
    (let ((first (vc-ops-tests--head root)))
      (vc-ops-tests--commit root "b.txt" "b\n" "b")
      (should-not (vc-ops-tests--do t #'vc-ops-reset-soft first))
      (should (equal (vc-ops-tests--head root) first))
      (should (equal (vc-ops-tests--git root "diff" "--cached" "--name-only") "b.txt"))
      (vc-ops-tests--git root "commit" "-q" "-m" "b again")
      (should-not (vc-ops-tests--do t #'vc-ops-reset-mixed first))
      (should (equal (vc-ops-tests--git root "status" "--porcelain") "?? b.txt"))
      (vc-ops-tests--git root "add" "b.txt")
      (vc-ops-tests--git root "commit" "-q" "-m" "b third")
      (vc-ops-tests--write root "a.txt" "dirty\n")
      ;; Hard: asked with the files that lose their changes; no keeps them.
      (should-not (vc-ops-tests--do nil #'vc-ops-reset-hard first))
      (should (string-match-p "losing the changes of 1 file" (car vc-ops-tests--questions)))
      (should (equal (vc-ops-tests--read root "a.txt") "dirty\n"))
      (should-not (vc-ops-tests--do t #'vc-ops-reset-hard first))
      (should (equal (vc-ops-tests--head root) first))
      (should (equal (vc-ops-tests--read root "a.txt") "one\n")))))

(ert-deftest vc-ops-tag-annotate-and-delete ()
  (vc-ops-tests--with-repo
    (should-not (vc-ops-tests--do t #'vc-ops-tag "light" "HEAD"))
    (should (equal (vc-ops-tests--git root "cat-file" "-t" "light") "commit"))
    (should-not (vc-ops-tests--do t #'vc-ops-tag-annotated "heavy" "HEAD" "A release"))
    (should (equal (vc-ops-tests--git root "cat-file" "-t" "heavy") "tag"))
    (should-not (vc-ops-tests--do t #'vc-ops-tag-delete "light"))
    (should (equal (vc-ops-tests--git root "tag") "heavy"))))

;;;; Stashes

(ert-deftest vc-ops-stash-push-variants ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--write root "a.txt" "changed\n")
    (vc-ops-tests--write root "new.txt" "new\n")
    (should-not (vc-ops-tests--do t #'vc-ops-stash "plain"))
    (should (equal (vc-ops-tests--git root "status" "--porcelain") "?? new.txt"))
    (let ((vc-ops-stash-untracked t))
      (should-not (vc-ops-tests--do t #'vc-ops-stash nil)))
    (should (equal (vc-ops-tests--git root "status" "--porcelain") ""))
    ;; Only the staged; then all but the staged, which stay.
    (vc-ops-tests--commit root "b.txt" "b\n" "b")
    (vc-ops-tests--write root "a.txt" "staged\n")
    (vc-ops-tests--git root "add" "a.txt")
    (vc-ops-tests--write root "b.txt" "b unstaged\n")
    (should-not (vc-ops-tests--do t #'vc-ops-stash-staged "staged only"))
    (should (equal (vc-ops-tests--read root "a.txt") "one\n"))
    (should (equal (vc-ops-tests--read root "b.txt") "b unstaged\n"))
    (vc-ops-tests--write root "a.txt" "again\n")
    (vc-ops-tests--git root "add" "a.txt")
    (should-not (vc-ops-tests--do t #'vc-ops-stash-unstaged "keep index"))
    (should (equal (vc-ops-tests--git root "diff" "--cached" "--name-only") "a.txt"))
    (should (equal (vc-ops-tests--read root "a.txt") "again\n"))
    (should (equal (vc-ops-tests--read root "b.txt") "b\n"))
    (should (= 4 (length (split-string (vc-ops-tests--git root "stash" "list") "\n" t))))))

(ert-deftest vc-ops-stash-pop-apply-drop-and-show ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--write root "a.txt" "first\n")
    (vc-ops-tests--git root "stash" "push" "-q" "-m" "first")
    (vc-ops-tests--write root "a.txt" "second\n")
    (vc-ops-tests--git root "stash" "push" "-q" "-m" "second")
    (should-not (vc-ops-tests--do t #'vc-ops-stash-apply (vc-ops-tests--stash 1)))
    (should (equal (vc-ops-tests--read root "a.txt") "first\n"))
    (should (= 2 (length (split-string (vc-ops-tests--git root "stash" "list") "\n" t))))
    (vc-ops-tests--git root "checkout" "--" "a.txt")
    (should-not (vc-ops-tests--do t #'vc-ops-stash-pop (vc-ops-tests--stash 0)))
    (should (equal (vc-ops-tests--read root "a.txt") "second\n"))
    (should (string-match-p "first" (vc-ops-tests--git root "stash" "list")))
    (should-not (vc-ops-tests--do t #'vc-ops-stash-drop (vc-ops-tests--stash 0)))
    (should (equal (vc-ops-tests--git root "stash" "list") ""))
    ;; Show: the change view of the stash from the commit it was made on.
    (vc-ops-tests--git root "stash" "push" "-q" "-m" "shown")
    (let ((shown nil))
      (cl-letf (((symbol-function 'vc-change-show) (lambda (root base target &optional title) (setq shown (list root base target title)))))
        (vc-ops-stash-show (vc-ops-tests--stash 0))
        (let ((deadline (+ (float-time) 20)))
          (while (and (not shown) (< (float-time) deadline)) (accept-process-output nil 0.05))))
      (should (equal (nth 2 shown) (vc-ops-tests--head root "stash@{0}")))
      (should (equal (nth 1 shown) (vc-ops-tests--head root "stash@{0}^"))))))

(ert-deftest vc-ops-stash-at-point-in-status ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--write root "a.txt" "first\n")
    (vc-ops-tests--git root "stash" "push" "-q" "-m" "first")
    (let ((status (vc-status root)))
      (with-current-buffer status
        (let ((deadline (+ (float-time) 20)))
          (while (and (or (vc-change-busy-p) (not vc-status--data)) (< (float-time) deadline)) (accept-process-output nil 0.05)))
        (goto-char (romacs-section-start (car (romacs-section-children (vc-status--find 'stashes)))))
        (should (equal (vc-ops--read-stash "Pop: ") (append (vc-ops-tests--stash 0) '(:subject "On main: first"))))
        ;; A stash is no commit to merge, reset or rebase onto.
        (should-not (vc-ops-revision-at-point))))))

(defun vc-ops-tests--choose (choice)
  "A `completing-read' answering CHOICE once the names offered, which
come from the backend as the prompt shows, hold it."
  (lambda (_prompt collection &optional _predicate _require-match _initial-input _hist _def _inherit-input-method)
    (let ((deadline (+ (float-time) 20)))
      (while (and (not (member choice (all-completions "" collection))) (< (float-time) deadline))
        (accept-process-output nil 0.05)))
    (should (member choice (all-completions "" collection)))
    choice))

(ert-deftest vc-ops-prompts-complete-names-as-they-come ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--git root "branch" "gone")
    (vc-ops-tests--git root "checkout" "-q" "-b" "feat")
    (vc-ops-tests--commit root "b.txt" "b\n" "b")
    (vc-ops-tests--git root "checkout" "-q" "main")
    (cl-letf (((symbol-function 'completing-read) (vc-ops-tests--choose "gone")))
      (should-not (vc-ops-tests--do t #'call-interactively #'vc-ops-branch-delete)))
    (should-not (member "gone" (vc-ops-tests--branches root)))
    (cl-letf (((symbol-function 'completing-read) (vc-ops-tests--choose "feat")))
      (should-not (vc-ops-tests--do t #'call-interactively #'vc-ops-merge)))
    (should (equal (vc-ops-tests--head root) (vc-ops-tests--head root "feat")))
    (vc-ops-tests--write root "a.txt" "stashed\n")
    (vc-ops-tests--git root "stash" "push" "-q")
    (cl-letf (((symbol-function 'completing-read) (vc-ops-tests--choose "stash@{0}")))
      (should-not (vc-ops-tests--do t #'call-interactively #'vc-ops-stash-pop)))
    (should (equal (vc-ops-tests--read root "a.txt") "stashed\n"))))

(ert-deftest vc-ops-an-open-prompt-shows-the-names-once-they-come ()
  "Without a key, and one left before they come never shows them to the next."
  (require 'romacs-complete)
  (vc-ops-tests--with-repo
    (let* ((romacs-complete-map (copy-keymap romacs-complete-map)) (executing-kbd-macro t)
           (default-directory root) (answers nil) (seen nil)
           (named (lambda (name kind) (propertize name 'vc-ref-kind kind)))
           (offered (lambda () (romacs-complete--update) (append romacs-complete--candidates nil))) signs)
      (define-key romacs-complete-map [f7]
        (lambda () (interactive)
          (push (funcall offered) seen)
          (funcall (car answers) (list (funcall named "HEAD" 'head) (funcall named "main" 'branch) (funcall named "v1.0.0" 'tag)) nil)
          (push (funcall offered) seen)
          (setq signs (mapcar #'cadr (romacs-complete--affixate (car seen))))))
      (define-key romacs-complete-map [f8]
        (lambda () (interactive)
          (funcall (cadr answers) '("stale") nil)
          (push (funcall offered) seen)))
      (unwind-protect
          (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame)
                    ((symbol-function 'vc-git-change-revisions)
                     (lambda (_root callback) (push callback answers) #'ignore)))
            (romacs-complete-mode 1)
            (dolist (keys '((f7 ?\C-g) (f8 ?\C-g)))
              (let ((unread-command-events (copy-sequence keys)))
                (condition-case nil (call-interactively #'vc-ops-checkout) (quit nil)))))
        (romacs-complete-mode -1))
      ;; What is checked out is no place to go to.
      (should (equal (nreverse seen) '(nil ("main" "v1.0.0") nil)))
      (should (equal signs (list (vc-ref-tag-words 'branch "") (vc-ref-tag-words 'tag "")))))))

(ert-deftest vc-ops-a-prompt-signs-only-names-that-have-a-kind ()
  "Other names keep the annotations of the user, and the name read is plain."
  (dolist (kind '(nil tag))
    (cl-letf* ((name (if kind (propertize "one" 'vc-ref-kind kind) (propertize "one" 'face 'bold))) (signed nil)
               ((symbol-function 'vc-responsible-backend) (lambda (_root) 'Git))
               ((symbol-function 'vc-call-backend)
                (lambda (_backend _fn _root callback) (funcall callback (list name) nil) #'ignore))
               ((symbol-function 'completing-read)
                (lambda (_prompt table &rest _)
                  (setq signed (completion-metadata-get (completion-metadata "" table nil) 'affixation-function))
                  (car (all-completions "" table)))))
      (should (equal-including-properties (vc-change-read-name "Name: " "/" 'change-names #'identity) "one"))
      (should (eq signed (and kind #'vc-ref-tag-affixate))))))

(ert-deftest vc-ops-merge-and-rebase-ask-offering-the-branch-at-point ()
  (vc-ops-tests--with-repo
    (with-temp-buffer
      (setq default-directory root)
      (setq-local vc-ops-revision-function (lambda () "abc1234")
                  vc-ops-name-function (lambda () "feat"))
      (let (offered)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt _collection &optional _predicate _require-match _initial-input _hist def _inherit)
                     (setq offered def) def)))
          (should (equal (vc-ops-ask-revision "Merge") "feat"))
          (should (equal offered "feat"))
          (setq-local vc-ops-name-function nil)
          (should (equal (vc-ops-ask-revision "Rebase onto") "abc1234")))))))

(ert-deftest vc-ops-cancel-stops-what-runs ()
  (vc-ops-tests--with-repo
    ;; A remote whose connection hangs.
    (vc-ops-tests--git root "remote" "add" "slow" "ssh://example.invalid/x.git")
    (let ((hang (expand-file-name "hang" scratch)))
      (write-region "#!/bin/sh\nexec sleep 5\n" nil hang nil 'silent)
      (set-file-modes hang #o755)
      (vc-ops-tests--git root "config" "core.sshCommand" hang))
    (should-error (vc-ops-cancel) :type 'user-error)
    (let ((failed nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args)
                   (when format (let ((text (apply #'format-message format args)))
                                  (when (string-prefix-p "Not " text) (setq failed text)))))))
        (vc-ops-act root "Fetching" "fetched" 'ops-fetch '("slow") nil t)
        (accept-process-output nil 0.3)
        (should (vc-ops-busy-p root))
        (vc-ops-cancel)
        (vc-ops-tests--wait root))
      (should failed))))

;; Git killed in a checkout leaves index.lock, and every later command fails.
(ert-deftest vc-ops-cancel-leaves-the-repository-unlocked ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--git root "checkout" "-q" "-b" "other")
    (vc-ops-tests--commit root ".gitattributes" "a.txt filter=slow\n" "attributes")
    (vc-ops-tests--commit root "a.txt" "other\n" "other")
    (vc-ops-tests--git root "checkout" "-q" "main")
    (vc-ops-tests--git root "config" "filter.slow.smudge" "sleep 20")
    (let ((lock (expand-file-name ".git/index.lock" root)) (deadline (+ (float-time) 10)))
      (vc-ops-checkout "other")
      (while (and (not (file-exists-p lock)) (< (float-time) deadline)) (accept-process-output nil 0.02))
      (should (file-exists-p lock))
      (vc-ops-cancel)
      (vc-ops-tests--wait root)
      (should-not (file-exists-p lock)))))

;; A bisect's test can ignore TERM: git ends, and the test would run on.
(ert-deftest vc-ops-cancel-ends-what-git-ran-too ()
  (vc-ops-tests--with-repo
    (let ((pid-file (expand-file-name "pid" scratch)) (deadline (+ (float-time) 10)) (pid nil))
      (vc-ops-tests--git root "checkout" "-q" "-b" "other")
      (vc-ops-tests--commit root ".gitattributes" "a.txt filter=slow\n" "attributes")
      (vc-ops-tests--commit root "a.txt" "other\n" "other")
      (vc-ops-tests--git root "checkout" "-q" "main")
      (vc-ops-tests--git root "config" "filter.slow.smudge"
                         (format "trap '' TERM; echo $$ > %s; sleep 15" (shell-quote-argument pid-file)))
      (vc-ops-checkout "other")
      (while (and (not (and (file-exists-p pid-file) (setq pid (string-to-number (vc-ops-tests--read scratch "pid"))) (> pid 0)))
                  (< (float-time) deadline))
        (accept-process-output nil 0.02))
      (vc-ops-cancel)
      (vc-ops-tests--wait root)
      (setq deadline (+ (float-time) 5))
      (while (and (eql (signal-process pid 0) 0) (< (float-time) deadline)) (accept-process-output nil 0.05))
      (should-not (eql (signal-process pid 0) 0)))))

;;;; Remotes

(ert-deftest vc-ops-fetch-prune-and-pull ()
  (vc-ops-tests--with-repo
    (let ((other (expand-file-name "other" scratch)))
      (vc-ops-tests--git scratch "clone" "-q" origin other)
      (vc-ops-tests--git other "push" "-q" "origin" "HEAD:refs/heads/gone")
      (vc-ops-tests--commit other "b.txt" "b\n" "theirs")
      (vc-ops-tests--git other "push" "-q" "origin" "main")
      (should-not (vc-ops-tests--do t #'vc-ops-fetch))
      (should (equal (vc-ops-tests--head root "origin/main") (vc-ops-tests--head other)))
      (should (member "origin/gone" (split-string (vc-ops-tests--git root "branch" "-r" "--format=%(refname:short)"))))
      (vc-ops-tests--git other "push" "-q" "origin" ":gone")
      (let ((vc-ops-fetch-prune t))
        (should-not (vc-ops-tests--do t #'vc-ops-fetch-all)))
      (should-not (member "origin/gone" (split-string (vc-ops-tests--git root "branch" "-r" "--format=%(refname:short)"))))
      (should-not (vc-ops-tests--do t #'vc-ops-pull))
      (should (equal (vc-ops-tests--head root) (vc-ops-tests--head other))))))

(ert-deftest vc-ops-push-sets-upstream-forces-with-lease-and-fails-visibly ()
  (vc-ops-tests--with-repo
    ;; First push of a new branch: to the only remote, tracking it after.
    (vc-ops-tests--git root "checkout" "-q" "-b" "feat")
    (vc-ops-tests--commit root "b.txt" "b\n" "b")
    ;; Nothing to force over yet: refused, the switch off again.
    (setq-local vc-ops-push-force t)
    (should (vc-ops-tests--do t #'vc-ops-push))
    (should (string-match-p "no upstream to force over"
                            (with-current-buffer (format "*vc-ops: %s*" (abbreviate-file-name (directory-file-name root)))
                              (buffer-string))))
    (should-not vc-ops-push-force)
    (should-not (vc-ops-tests--do t #'vc-ops-push))
    (should (equal (vc-ops-tests--git root "rev-parse" "--abbrev-ref" "@{upstream}") "origin/feat"))
    (should (equal (vc-ops-tests--git origin "rev-parse" "feat") (vc-ops-tests--head root)))
    ;; Rewritten: refused plainly, with the whole output shown.
    (vc-ops-tests--git root "commit" "-q" "--amend" "-m" "b amended")
    (should (vc-ops-tests--do t #'vc-ops-push))
    (should (string-match-p "rejected" (with-current-buffer (format "*vc-ops: %s*" (abbreviate-file-name (directory-file-name root)))
                                         (buffer-string))))
    ;; With a lease: replaced, and the switch is off again.
    (setq-local vc-ops-push-force t)
    (should-not (vc-ops-tests--do t #'vc-ops-push))
    (should-not vc-ops-push-force)
    (should (equal (vc-ops-tests--git origin "rev-parse" "feat") (vc-ops-tests--head root)))
    (kill-local-variable 'vc-ops-push-force)))

(ert-deftest vc-ops-push-tags-to-a-remote ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--git root "tag" "v1")
    (should-not (vc-ops-tests--do t #'vc-ops-push-tags "origin"))
    (should (equal (vc-ops-tests--git origin "tag") "v1"))))

(ert-deftest vc-ops-an-unreachable-remote-fails-and-never-prompts ()
  (should (member "GIT_TERMINAL_PROMPT=0" vc-git--ops-environment))
  (should (member "GIT_EDITOR=true" vc-git--ops-environment))
  (vc-ops-tests--with-repo
    (vc-ops-tests--git root "remote" "add" "locked" "http://127.0.0.1:9/nothing.git")
    (should (vc-ops-tests--do t #'vc-ops-push-tags "locked"))
    (should (string-match-p "127.0.0.1" (with-current-buffer (format "*vc-ops: %s*" (abbreviate-file-name (directory-file-name root)))
                                          (buffer-string))))))

;;;; The review list's actions

(defun vc-ops-tests--review (root)
  "ROOT's review list, its work read."
  (let ((buffer (let ((default-directory root)) (vc-review) (current-buffer)))
        (deadline (+ (float-time) 20)))
    (with-current-buffer buffer
      (while (and (or (not vc-review--work) vc-review--loading) (< (float-time) deadline)) (accept-process-output nil 0.05)))
    buffer))

(ert-deftest vc-ops-review-lands-and-drops-work ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature")
      (with-current-buffer (vc-ops-tests--review root)
        (setq-local vc-review-trunk "main")
        (vc-review-refresh)
        (let ((deadline (+ (float-time) 20)))
          (while (and vc-review--loading (< (float-time) deadline)) (accept-process-output nil 0.05)))
        (should (romacs-list-goto (list 'worktree tree)))
        ;; Main is checked out in the main worktree: a fast-forward there.
        (should-not (vc-ops-tests--do t #'vc-review-land))
        (should (equal (vc-ops-tests--head root) (vc-ops-tests--head tree)))
        ;; Main checked out nowhere: the ref moves; behind it: refused.
        (vc-ops-tests--git root "checkout" "-q" "--detach")
        (vc-ops-tests--commit tree "c.txt" "c\n" "more")
        (vc-review-refresh)
        (let ((deadline (+ (float-time) 20)))
          (while (and vc-review--loading (< (float-time) deadline)) (accept-process-output nil 0.05)))
        (should (romacs-list-goto (list 'worktree tree)))
        (should-not (vc-ops-tests--do t #'vc-review-land))
        (should (equal (vc-ops-tests--head root "main") (vc-ops-tests--head tree)))
        (should-error (cl-letf (((symbol-function 'vc-review--row)
                                        (lambda () (list :kind 'worktree :target "feat" :ahead 1 :behind 2))))
                               (vc-review-land))
                      :type 'user-error)
        ;; Drop: one question listing the worktree, its changes and the
        ;; branch.  Landed, it is settled work, shown on asking.
        (vc-ops-tests--write tree "dirty.txt" "x\n")
        (vc-review-toggle-settled)
        (should (romacs-list-goto (list 'worktree tree)))
        (vc-ops-tests--do nil #'vc-review-drop)
        (should (equal (length vc-ops-tests--questions) 1))
        (should (string-match-p (concat "Drop worktree .*tree with 1 changed or untracked files and every ignored file"
                                        " (build outputs), and branch feat")
                                (car vc-ops-tests--questions)))
        (should (file-exists-p tree))
        (should (romacs-list-goto (list 'worktree tree)))
        (should-not (vc-ops-tests--do t #'vc-review-drop))
        (should-not (file-exists-p tree))
        (should-not (member "feat" (vc-ops-tests--branches root)))))))

(ert-deftest vc-ops-review-removes-a-worktree-and-deletes-a-branch ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature")
      (with-current-buffer (vc-ops-tests--review root)
        (setq-local vc-review-trunk "main")
        (should (romacs-list-goto (list 'worktree tree)))
        (should (eq (buffer-local-value 'major-mode (vc-review-status)) 'vc-status-mode)))
      (with-current-buffer (vc-ops-tests--review root)
        (should (romacs-list-goto (list 'worktree tree)))
        (should-not (vc-ops-tests--do t #'vc-review-remove-worktree))
        (should-not (file-exists-p tree))
        (should (member "feat" (vc-ops-tests--branches root)))
        (let ((deadline (+ (float-time) 20)))
          (while (and vc-review--loading (< (float-time) deadline)) (accept-process-output nil 0.05)))
        (should (romacs-list-goto (list 'branch "feat")))
        (should-not (vc-ops-tests--do t #'vc-review-delete-branch))
        (should-not (member "feat" (vc-ops-tests--branches root)))))))

;;;; Reviewing from the change view

(defun vc-ops-tests--open-row (list id)
  "Open the change of LIST's row ID as RET does; return its view, listed."
  (let ((deadline (+ (float-time) 20)) (view nil))
    (with-current-buffer list
      (should (romacs-list-goto id))
      (cl-letf (((symbol-function 'vc-change-show)
                 (let ((show (symbol-function 'vc-change-show)))
                   (lambda (&rest args) (setq view (apply show args))))))
        (vc-review-show)
        (while (and (not view) (< (float-time) deadline)) (accept-process-output nil 0.05))))
    (with-current-buffer view
      (while (and (vc-change-busy-p) (< (float-time) deadline)) (accept-process-output nil 0.05)))
    view))

(defun vc-ops-tests--reviewing (root)
  "ROOT's review list against main, its work read anew."
  (with-current-buffer (vc-ops-tests--review root)
    (setq-local vc-review-trunk "main")
    (vc-review-refresh)
    (let ((deadline (+ (float-time) 20)))
      (while (and vc-review--loading (< (float-time) deadline)) (accept-process-output nil 0.05)))
    (current-buffer)))

(ert-deftest vc-ops-review-lands-from-the-change-view-saying-what-is-unreviewed ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature b")
      (vc-ops-tests--commit tree "c.txt" "c\n" "feature c")
      (let* ((list (vc-ops-tests--reviewing root))
             (view (vc-ops-tests--open-row list (list 'worktree tree))))
        (with-current-buffer view
          (should vc-review-change-mode)
          (should (string-match-p "b land or drop .*\\] next to review" (vc-change--hints)))
          (goto-char (romacs-section-start (car (romacs-sections-roots))))
          (vc-change-toggle-reviewed)
          (vc-ops-tests--do nil #'vc-review-change-land)
          (should (string-match-p "Land 2 commits of feat into main, 1 of its 2 files unreviewed"
                                  (car vc-ops-tests--questions)))
          (should-not (equal (vc-ops-tests--head root) (vc-ops-tests--head tree)))
          (vc-ops-tests--commit tree "d.txt" "d\n" "feature d")
          (vc-ops-tests--reviewing root)
          (should-error (vc-review-change-land) :type 'user-error)
          (vc-change-refresh)
          (let ((deadline (+ (float-time) 20)))
            (while (and (vc-change-busy-p) (< (float-time) deadline)) (accept-process-output nil 0.05)))
          (should-error (vc-review-change-land) :type 'user-error)
          (should (eq view (vc-ops-tests--open-row list (list 'worktree tree))))
          (should-not (vc-ops-tests--do t #'vc-review-change-land))
          (should (string-match-p "2 of its 3 files unreviewed" (car vc-ops-tests--questions)))
          (should (equal (vc-ops-tests--head root) (vc-ops-tests--head tree))))))))

(defun vc-ops-tests--status-on-worktree (root)
  "ROOT's status, point on its one other worktree, once that is counted."
  (let ((deadline (+ (float-time) 20)) (buffer (vc-status root)))
    (with-current-buffer buffer
      (while (and (or (vc-change-busy-p) (vc-status-worktrees-busy-p)) (< (float-time) deadline))
        (accept-process-output nil 0.05))
      (goto-char (point-min))
      (while (not (or (vc-status-worktrees-at-point) (eobp))) (forward-line 1))
      (should (vc-status-worktrees-at-point)))
    buffer))

(ert-deftest vc-ops-status-and-review-list-land-with-one-question ()
  "Both name the files not reviewed, and refuse in the same words."
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)) (vc-review-trunk "main"))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature b")
      (let* ((list (vc-ops-tests--reviewing root)) (view (vc-ops-tests--open-row list (list 'worktree tree))))
        (with-current-buffer view (vc-change-record-progress))
        (with-current-buffer list
          (vc-review--draw)
          (should (romacs-list-goto (list 'worktree tree)))
          (vc-ops-tests--do nil #'vc-review-land))
        (let ((question (car vc-ops-tests--questions)))
          (should (string-match-p "Land 1 commit of feat into main, 1 of its 1 file unreviewed" question))
          (with-current-buffer (vc-ops-tests--status-on-worktree root)
            (vc-ops-tests--do nil #'vc-status-worktrees-land)
            (should (equal vc-ops-tests--questions (list question)))
            (vc-ops-tests--commit root "a.txt" "more\n" "trunk goes on")
            (vc-status-refresh)
            (vc-ops-tests--status-on-worktree root)
            (should (equal (cadr (should-error (vc-status-worktrees-land) :type 'user-error))
                           "feat lacks 1 commit of main: rebase it onto main first"))))))))

(ert-deftest vc-ops-lists-land-only-on-the-trunk-they-showed ()
  "Reset backward, or moved along the branch itself, since it was listed.
One landing in each repository: a refused one refreshes both views, which
then show where the trunk is and may land."
  (pcase-dolist (`(,moved ,view) '(("main~1" list) ("main~1" status) ("feat~1" list) ("feat~1" status)))
    (vc-ops-tests--with-repo
      (let ((tree (expand-file-name "tree" scratch)) (vc-review-trunk "main"))
        (vc-ops-tests--commit root "a.txt" "two\n" "two")
        (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
        (vc-ops-tests--commit tree "b.txt" "b\n" "feature b")
        (vc-ops-tests--commit tree "c.txt" "c\n" "feature c")
        (with-current-buffer (if (eq view 'list) (vc-ops-tests--reviewing root) (vc-ops-tests--status-on-worktree root))
          (vc-ops-tests--git root "reset" "-q" "--hard" moved)
          (when (eq view 'list) (should (romacs-list-goto (list 'worktree tree))))
          (let ((at (vc-ops-tests--head root)))
            (should (string-match-p "the trunk changed"
                                    (or (vc-ops-tests--do t (if (eq view 'list) #'vc-review-land #'vc-status-worktrees-land))
                                        "landed")))
            (should (equal (vc-ops-tests--head root) at))))
        (with-current-buffer (vc-ops-tests--reviewing root)
          (should (romacs-list-goto (list 'worktree tree)))
          (should-not (vc-ops-tests--do t #'vc-review-land)))
        (should (equal (vc-ops-tests--head root) (vc-ops-tests--head tree)))))))

(ert-deftest vc-ops-review-landing-keeps-the-view-s-unfolded-files ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature b")
      (vc-ops-tests--commit tree "c.txt" "c\n" "feature c")
      (with-current-buffer (vc-ops-tests--open-row (vc-ops-tests--reviewing root) (list 'worktree tree))
        (set-window-buffer (selected-window) (current-buffer))
        (romacs-sections-expand (cadr (romacs-sections-roots)))
        (let ((deadline (+ (float-time) 20)))
          (while (and (vc-change-busy-p) (< (float-time) deadline)) (accept-process-output nil 0.05)))
        (should (equal (vc-change--open-files) '("c.txt")))
        (should-not (vc-ops-tests--do t #'vc-review-change-land))
        (should (equal (vc-ops-tests--head root) (vc-ops-tests--head tree)))
        (should (equal (vc-change--open-files) '("c.txt")))))))

(ert-deftest vc-ops-review-drops-from-the-change-view ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature b")
      (with-current-buffer (vc-ops-tests--open-row (vc-ops-tests--reviewing root) (list 'worktree tree))
        (should-not (vc-ops-tests--do t #'vc-review-change-drop))
        (should-not (vc-ops-busy-p root))
        (should-not (file-exists-p tree))
        (should-not (member "feat" (vc-ops-tests--branches root)))))))

(ert-deftest vc-ops-review-change-view-acts-only-on-its-branch ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature b")
      (let ((view (vc-ops-tests--open-row (vc-ops-tests--reviewing root) (list 'worktree tree))))
        ;; The worktree switched to another branch at the same commit.
        (vc-ops-tests--git tree "checkout" "-q" "-b" "different")
        (vc-ops-tests--reviewing root)
        (with-current-buffer view
          (should (string-match-p "no longer on branch feat" (cadr (should-error (vc-review-change-drop) :type 'user-error))))
          (should (string-match-p "no longer on branch feat" (cadr (should-error (vc-review-change-land) :type 'user-error)))))
        (should (file-exists-p tree))
        (should (member "different" (vc-ops-tests--branches root)))
        (should (member "feat" (vc-ops-tests--branches root)))))))

(ert-deftest vc-ops-review-change-view-lands-only-against-its-trunk ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--commit root "a.txt" "two\n" "two")
      (vc-ops-tests--git root "branch" "release" "HEAD~1")
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature b")
      (let* ((list (vc-ops-tests--reviewing root))
             (view (vc-ops-tests--open-row list (list 'worktree tree))))
        ;; The list compares with another trunk now: refused.
        (with-current-buffer list
          (setq-local vc-review-trunk "release")
          (vc-review-refresh)
          (let ((deadline (+ (float-time) 20)))
            (while (and vc-review--loading (< (float-time) deadline)) (accept-process-output nil 0.05))))
        (with-current-buffer view
          (should (string-match-p "trunk changed" (cadr (should-error (vc-review-change-land) :type 'user-error)))))
        (should (equal (vc-ops-tests--head root "release") (vc-ops-tests--head root "main~1")))
        ;; The same trunk, moved back under the view's base: refused too.
        (vc-ops-tests--reviewing root)
        (vc-ops-tests--git root "reset" "-q" "--hard" "HEAD~1")
        (vc-ops-tests--reviewing root)
        (with-current-buffer view
          (should (string-match-p "the trunk changed; refresh or reopen the view" (vc-ops-tests--do t #'vc-review-change-land))))
        (should-not (equal (vc-ops-tests--head root) (vc-ops-tests--head tree)))))))

(ert-deftest vc-ops-land-names-the-trunk-by-its-branch-and-carries-its-id ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature b")
      (let* ((view (vc-ops-tests--open-row (vc-ops-tests--reviewing root) (list 'worktree tree)))
             (head (vc-ops-tests--head tree))
             (old (vc-ops-tests--head root)))
        ;; A tag named as the trunk, elsewhere: the branch is what lands.
        (vc-ops-tests--git root "tag" "main" head)
        (cl-flet ((land-at (old)
                    (let ((got 'waiting))
                      (vc-git--ops-land-at root head "main" old (lambda (error) (setq got error)))
                      (let ((deadline (+ (float-time) 20)))
                        (while (and (eq got 'waiting) (< (float-time) deadline)) (accept-process-output nil 0.05)))
                      got)))
          ;; Found at another commit than the one checked: refused, checked out or not.
          (should (string-match-p "main moved since" (land-at (vc-ops-tests--head root "HEAD^{tree}"))))
          (vc-ops-tests--git root "checkout" "-q" "--detach")
          (should (land-at (vc-ops-tests--head root "HEAD^{tree}")))
          (should (equal (vc-ops-tests--head root "refs/heads/main") old))
          (vc-ops-tests--git root "checkout" "-q" "main"))
        (with-current-buffer view
          (should-not (vc-ops-tests--do t #'vc-review-change-land)))
        (should (equal (vc-ops-tests--head root "refs/heads/main") head))))))

(ert-deftest vc-ops-review-goes-on-to-the-next-work ()
  (vc-ops-tests--with-repo
    (let ((one (expand-file-name "one" scratch))
          (two (expand-file-name "two" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "first" one)
      (vc-ops-tests--commit one "b.txt" "b\n" "first work")
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "second" two)
      (vc-ops-tests--commit two "c.txt" "c\n" "second work")
      (let* ((list (vc-ops-tests--reviewing root))
             (rows (with-current-buffer list (vc-review--all-rows)))
             (first-id (plist-get (seq-find (lambda (r) (eq (plist-get r :kind) 'worktree)) rows) :id))
             (view (vc-ops-tests--open-row list first-id))
             (next nil))
        (cl-letf (((symbol-function 'vc-change-show)
                   (let ((show (symbol-function 'vc-change-show)))
                     (lambda (&rest args) (setq next (apply show args))))))
          (with-current-buffer view (vc-review-next))
          (let ((deadline (+ (float-time) 20)))
            (while (and (not next) (< (float-time) deadline)) (accept-process-output nil 0.05))))
        (should next)
        (should-not (eq next view))
        (with-current-buffer next
          (should vc-review-change-mode)
          (should-not (equal (plist-get vc-review--origin :id) first-id))
          (should (equal (vc-change-target vc-change--change) (vc-ops-tests--head (if (equal first-id (list 'worktree one)) two one)))))
        (with-current-buffer list
          (should (equal (plist-get (romacs-list-row) :id) (plist-get (buffer-local-value 'vc-review--origin next) :id))))))))

(defun vc-ops-tests--next (view)
  "Go on from VIEW to the next work to review; return its view, listed."
  (let ((next nil) (show (symbol-function 'vc-change-show)) (deadline (+ (float-time) 20)))
    (cl-letf (((symbol-function 'vc-change-show) (lambda (&rest args) (setq next (apply show args)))))
      (with-current-buffer view (vc-review-next))
      (while (and (not next) (< (float-time) deadline)) (accept-process-output nil 0.05)))
    (with-current-buffer next
      (while (and (vc-change-busy-p) (< (float-time) deadline)) (accept-process-output nil 0.05)))
    next))

(defun vc-ops-tests--done-then-next (command)
  "COMMAND, run on one of two works from its view, leaves only the other next.
The view is the only window: the review list it acts on is hidden."
  (vc-ops-tests--with-repo
    (let ((a (expand-file-name "a" scratch)) (b (expand-file-name "b" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat-a" a)
      (vc-ops-tests--commit a "b.txt" "b\n" "work a")
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat-b" b)
      (vc-ops-tests--commit b "c.txt" "c\n" "work b")
      (let* ((list (vc-ops-tests--reviewing root))
             (view (vc-ops-tests--open-row list (list 'worktree a))))
        (delete-other-windows)
        (set-window-buffer (selected-window) view)
        (should-not (get-buffer-window list t))
        (with-current-buffer view (should-not (vc-ops-tests--do t command)))
        (let ((deadline (+ (float-time) 20)))
          (while (and (buffer-local-value 'vc-review--loading list) (< (float-time) deadline))
            (accept-process-output nil 0.05)))
        (let ((next (vc-ops-tests--next view)))
          (should (equal (plist-get (buffer-local-value 'vc-review--origin next) :id) (list 'worktree b)))
          (delete-other-windows)
          (set-window-buffer (selected-window) next)
          (with-current-buffer next
            (should (equal (cadr (should-error (vc-review-next) :type 'user-error)) "Nothing else to review"))))))))

(ert-deftest vc-ops-review-lands-then-goes-on-with-its-list-hidden ()
  (vc-ops-tests--done-then-next #'vc-review-change-land))

(ert-deftest vc-ops-review-drops-then-goes-on-with-its-list-hidden ()
  (vc-ops-tests--done-then-next #'vc-review-change-drop))

;;;; Views refresh after an operation

(ert-deftest vc-ops-refresh-the-repository-s-status-and-log ()
  (vc-ops-tests--with-repo
    (let ((status (vc-status root))
          (log (vc-log-graph-show root nil "head")))
      (delete-other-windows)
      (set-window-buffer (selected-window) status)
      (set-window-buffer (split-window) log)
      (let ((deadline (+ (float-time) 20)))
        (while (and (vc-change-busy-p status) (< (float-time) deadline)) (accept-process-output nil 0.05)))
      (let ((feed (buffer-local-value 'vc-log-graph--feed log))
            (generation (buffer-local-value 'vc-change--generation status)))
        (should-not (vc-ops-tests--do t #'vc-ops-tag "seen" "HEAD"))
        (should-not (eq feed (buffer-local-value 'vc-log-graph--feed log)))
        (should-not (= generation (buffer-local-value 'vc-change--generation status)))))))

(defun vc-ops-tests--show (buffer)
  "Show BUFFER in the selected window and run what redisplay then does."
  (set-window-buffer (selected-window) buffer)
  (dolist (function (buffer-local-value 'window-buffer-change-functions buffer))
    (when (functionp function) (funcall function (selected-window)))))

(ert-deftest vc-ops-hidden-logs-are-listed-once-shown ()
  "Operations start no listing for a hidden log; showing it starts one."
  (vc-ops-tests--with-repo
    (dotimes (i 4) (vc-ops-tests--commit root (format "f%d.txt" i) "x\n" (format "c%d" i)))
    (let* ((log (vc-log-graph-show root nil "head"))
           (picked (vc-ops-tests--head root "HEAD~2"))
           (listings 0)
           (counter (lambda (&rest _) (cl-incf listings))))
      (delete-other-windows)
      (set-window-buffer (selected-window) log)
      (vc-ops-tests--settle-log log)
      (with-current-buffer log (should (romacs-list-goto picked)))
      (advice-add 'vc-git-log-graph :before counter)
      (unwind-protect
          (progn
            (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
            (should-not (vc-ops-tests--do t #'vc-ops-tag "one" "HEAD"))
            (should-not (vc-ops-tests--do t #'vc-ops-tag "two" "HEAD"))
            (should (= listings 0))
            (vc-ops-tests--show log)
            (should (= listings 1))
            (vc-ops-tests--settle-log log)
            (with-current-buffer log
              (should (string-match-p "two" (buffer-string)))
              (should (equal (vc-log-graph--commit-at-point) picked)))
            ;; Shown again with nothing changed since, it stays.
            (vc-ops-tests--show log)
            (should (= listings 1)))
        (advice-remove 'vc-git-log-graph counter)))))

(defun vc-ops-tests--read-once-shown (view read)
  "Check that operations leave VIEW unread while hidden, and one show reads it.
READ is the backend function reading it."
  (let* ((reads 0) (counter (lambda (&rest _) (cl-incf reads)))
         (settle (lambda ()
                   (let ((deadline (+ (float-time) 20)))
                     (with-current-buffer view
                       (while (and vc-reflog--reading (< (float-time) deadline))
                         (accept-process-output nil 0.02)))))))
    (funcall settle)
    (delete-other-windows)
    (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
    (advice-add read :before counter)
    (unwind-protect
        (progn
          (should-not (vc-ops-tests--do t #'vc-ops-tag "one" "HEAD"))
          (should (= reads 0))
          (vc-ops-tests--show view)
          (funcall settle)
          (should (= reads 1))
          (vc-ops-tests--show view)
          (should (= reads 1))
          ;; On show, an operation reads it at once.
          (should-not (vc-ops-tests--do t #'vc-ops-tag "two" "HEAD"))
          (funcall settle)
          (should (= reads 2)))
      (advice-remove read counter))))

(ert-deftest vc-ops-hidden-reflogs-are-read-once-shown ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--read-once-shown (vc-reflog-show root "HEAD") 'vc-git-reflog)))

(ert-deftest vc-ops-view-changed-ignores-a-buffer-that-is-no-view ()
  (save-window-excursion
    (with-temp-buffer
      (vc-ops-view-changed (current-buffer))
      (should-not vc-ops-stale)
      (set-window-buffer (selected-window) (current-buffer))
      (vc-ops-view-changed (current-buffer))
      (should-not vc-ops-stale))))

(defun vc-ops-tests--settle-log (buffer)
  "Wait until BUFFER's log has its rows as text."
  (let ((deadline (+ (float-time) 20)))
    (with-current-buffer buffer
      (while (and (< (float-time) deadline)
                  (or (not (vc-log-graph--feed-done vc-log-graph--feed)) romacs-list-rows--ticket
                      romacs-list-rows--due (romacs-list-rows--wants)))
        (accept-process-output nil 0.02)
        (romacs-list-rows-grow)))))

(ert-deftest vc-ops-log-keeps-its-commit-at-point-over-an-operation ()
  (vc-ops-tests--with-repo
    (dotimes (i 6) (vc-ops-tests--commit root (format "f%d.txt" i) "x\n" (format "c%d" i)))
    (let ((picked (vc-ops-tests--head root "HEAD~3")))
      (vc-ops-tests--settle-log (vc-log-graph-show root nil "head"))
      (should (romacs-list-goto picked))
      ;; A new commit lands on top: point stays on its commit.
      (should-not (vc-ops-tests--do t #'vc-ops-revert (vc-ops-tests--head root "HEAD~5")))
      (vc-ops-tests--settle-log (current-buffer))
      (should (equal (vc-log-graph--commit-at-point) picked))
      (let* ((menu (cl-letf (((symbol-function 'keymap-popup) #'identity)) (call-interactively (key-binding "?"))))
             (rows (plist-get (keymap-popup--state-for-keymap menu) :descriptions)))
        (dolist (command '(vc-ops-branch-map-popup vc-ops-push-map-popup))
          (let* ((key (where-is-internal command nil t))
                 (entry (keymap-popup--find-entry-by-key rows (key-description key))))
            (should (eq (plist-get entry :command) command))
            (should (eq (lookup-key menu key) command))))))))

;;;; What an operation acts on stays what was chosen

(ert-deftest vc-ops-stash-acts-on-its-id-wherever-it-moved ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--write root "a.txt" "kept\n")
    (vc-ops-tests--git root "stash" "push" "-q" "-m" "kept")
    (vc-ops-tests--write root "a.txt" "chosen\n")
    (vc-ops-tests--git root "stash" "push" "-q" "-m" "chosen")
    (let ((chosen (vc-ops-tests--stash 0)))
      ;; Stashed meanwhile: the chosen one is stash@{1} now.
      (vc-ops-tests--write root "a.txt" "new\n")
      (vc-ops-tests--git root "stash" "push" "-q" "-m" "new")
      (should-not (vc-ops-tests--do t #'vc-ops-stash-drop chosen))
      (should (equal (vc-ops-tests--git root "stash" "list" "--format=%s") "On main: new\nOn main: kept"))
      ;; Gone: refused, nothing touched.
      (should (string-match-p "no longer stashed" (vc-ops-tests--do t #'vc-ops-stash-apply chosen)))
      (should (equal (vc-ops-tests--git root "status" "--porcelain") "")))))

(ert-deftest vc-ops-reset-hard-names-its-target-once-and-counts-what-it-overwrites ()
  (vc-ops-tests--with-repo
    (let ((first (vc-ops-tests--head root)))
      (vc-ops-tests--git root "checkout" "-q" "-b" "target")
      (vc-ops-tests--commit root "c.txt" "theirs\n" "c")
      (make-directory (expand-file-name "d" root))
      (vc-ops-tests--commit root "d/x.txt" "theirs\n" "d")
      (let ((target (vc-ops-tests--head root)))
        (vc-ops-tests--git root "checkout" "-q" "main")
        ;; In the way: c.txt; d/x.txt is not there, d/ holding another file.
        (vc-ops-tests--write root "c.txt" "mine, untracked\n")
        (make-directory (expand-file-name "d" root) t)
        (vc-ops-tests--write root "d/y.txt" "mine too\n")
        (should-not (vc-ops-tests--do nil #'vc-ops-reset-hard "target"))
        (should (equal vc-ops-tests--questions
                       (list (format "Reset hard to %s, overwriting 1 untracked path in its way? " (substring target 0 7)))))
        (should (equal (vc-ops-tests--read root "c.txt") "mine, untracked\n"))
        ;; The name moves while asked: the reset goes where it was asked to.
        (should-not (vc-ops-tests--do (lambda (_) (vc-ops-tests--git root "branch" "-f" "target" first) t)
                                      #'vc-ops-reset-hard "target"))
        (should (equal (vc-ops-tests--head root) target))
        (should (equal (vc-ops-tests--read root "c.txt") "theirs\n"))))))

;; An agent works on in the checkout while the question waits.
(ert-deftest vc-ops-reset-hard-loses-only-what-it-asked-about ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--commit root "a.txt" "two\n" "two")
    (let ((head (vc-ops-tests--head root)))
      (should (string-match-p "changed meanwhile"
                              (vc-ops-tests--do (lambda (_) (vc-ops-tests--write root "a.txt" "work\n") t)
                                                #'vc-ops-reset-hard "HEAD^")))
      (should (equal (vc-ops-tests--read root "a.txt") "work\n"))
      (vc-ops-tests--git root "checkout" "-q" "--" "a.txt")
      (should (string-match-p "changed meanwhile"
                              (vc-ops-tests--do (lambda (_) (vc-ops-tests--git root "checkout" "-q" "-b" "other") t)
                                                #'vc-ops-reset-hard "HEAD^")))
      (should (equal (vc-ops-tests--head root "other") head))
      ;; Asked again, about what is there now.
      (should-not (vc-ops-tests--do t #'vc-ops-reset-hard "HEAD^"))
      (should (equal (vc-ops-tests--read root "a.txt") "one\n")))))

;; The same files, but another change in them than the one asked about.
(ert-deftest vc-ops-reset-hard-loses-no-later-edit-of-a-changed-file ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--commit root "a.txt" "two\n" "two")
    (vc-ops-tests--write root "a.txt" "work\n")
    (cl-flet ((refused-after (change)
                (should (string-match-p "changed meanwhile"
                                        (or (vc-ops-tests--do (lambda (_) (funcall change) t) #'vc-ops-reset-hard "HEAD^") "")))))
      (refused-after (lambda () (vc-ops-tests--write root "a.txt" "more\n")))
      (should (equal (vc-ops-tests--read root "a.txt") "more\n"))
      ;; Staged as something else, the file on disk the same.
      (vc-ops-tests--git root "add" "a.txt")
      (vc-ops-tests--write root "a.txt" "disk\n")
      (refused-after (lambda ()
                       (let ((id (with-temp-buffer
                                   (insert "staged\n")
                                   (let ((default-directory root))
                                     (call-process-region nil nil "git" t t nil "hash-object" "-w" "--stdin"))
                                   (string-trim (buffer-string)))))
                         (vc-ops-tests--git root "update-index" "--cacheinfo" (format "100644,%s,a.txt" id)))))
      (should (equal (vc-ops-tests--git root "show" ":a.txt") "staged")))))

(ert-deftest vc-ops-occupied-names-what-is-in-the-way ()
  (pcase-dolist (`(,tracked ,others ,there ,expected)
                 '((("a") ("a" "b") nil ("a"))
                   ;; A file where a directory goes, named once.
                   (("d/x" "d/y") ("d") nil ("d"))
                   (("d/e/x") ("d/e") nil ("d/e"))
                   ;; A directory where a file goes, or untracked files in it.
                   (("d") ("d/") nil ("d/"))
                   (("d") ("d/e/" "d/mine") nil ("d/e/" "d/mine"))
                   ;; Inside an untracked directory, only what is there.
                   (("a/b/c") ("a/") (("a/b" . file)) ("a/b"))
                   (("a/b/c") ("a/") (("a/b" . directory)) nil)
                   (("a/b/c") ("a/") (("a/b" . directory) ("a/b/c" . file)) ("a/b/c"))
                   (("a/b") ("a/") (("a/b" . directory)) ("a/b"))
                   (("d/x" "dd") ("d/y" "o/") nil nil)))
    (should (equal (vc-git-ops-occupied tracked others (lambda (path) (cdr (assoc path there)))) expected))))

(ert-deftest vc-ops-reset-hard-counts-files-and-directories-that-clash ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--git root "checkout" "-q" "-b" "target")
    (make-directory (expand-file-name "d" root))
    (vc-ops-tests--commit root "d/x.txt" "theirs\n" "d")
    (vc-ops-tests--commit root "f" "theirs\n" "f")
    (vc-ops-tests--git root "checkout" "-q" "main")
    (vc-ops-tests--write root "d" "mine\n")
    (make-directory (expand-file-name "f" root))
    (vc-ops-tests--write root "f/mine" "mine\n")
    (should-not (vc-ops-tests--do nil #'vc-ops-reset-hard "target"))
    (should (string-match-p ", overwriting 2 untracked paths in its way\\?" (car vc-ops-tests--questions)))
    (should (equal (vc-ops-tests--read root "d") "mine\n"))
    ;; What the question warned of is what git does.
    (should-not (vc-ops-tests--do t #'vc-ops-reset-hard "target"))
    (should (file-directory-p (expand-file-name "d" root)))
    (should (equal (vc-ops-tests--read root "f") "theirs\n"))))

(ert-deftest vc-ops-reset-hard-counts-a-file-where-a-submodule-goes ()
  (vc-ops-tests--with-repo
    (let ((sub (expand-file-name "sub" root)))
      (vc-ops-tests--git root "checkout" "-q" "-b" "link")
      (vc-ops-tests--git root "init" "-q" sub)
      (vc-ops-tests--commit sub "s.txt" "s\n" "s")
      (vc-ops-tests--git root "add" "sub")
      (vc-ops-tests--git root "commit" "-q" "-m" "link")
      (vc-ops-tests--git root "checkout" "-q" "main")
      (delete-directory sub t)
      (vc-ops-tests--write root "sub" "mine\n")
      (should-not (vc-ops-tests--do nil #'vc-ops-reset-hard "link"))
      (should (string-match-p "overwriting 1 untracked path" (car vc-ops-tests--questions)))
      (should (equal (vc-ops-tests--read root "sub") "mine\n"))
      ;; The other way, one not there is an empty directory: nothing to lose.
      (delete-file sub)
      (vc-ops-tests--commit root "sub" "theirs\n" "file")
      (vc-ops-tests--git root "checkout" "-q" "link")
      (should-not (vc-ops-tests--do nil #'vc-ops-reset-hard "main"))
      (should-not (string-match-p "overwriting" (car vc-ops-tests--questions))))))

(ert-deftest vc-ops-remove-sees-every-untracked-file-and-looks-at-head-last ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)) (asked nil) (steps nil) (step (symbol-function 'vc-ops-step)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (make-directory (expand-file-name "d" tree))
      (vc-ops-tests--write tree "d/one.txt" "1\n")
      (dolist (shown '("normal" "no"))
        (vc-ops-tests--git root "config" "status.showUntrackedFiles" shown)
        (should (string-match-p "its changed files are not as they were"
                                (vc-ops-tests--do (lambda (_) (vc-ops-tests--write tree (concat "d/" shown) "2\n") t)
                                                  #'vc-ops-worktree-remove tree)))
        (should (file-exists-p (expand-file-name (concat "d/" shown) tree))))
      (cl-letf (((symbol-function 'vc-ops-step)
                 (lambda (finish root fn &rest args) (when asked (push fn steps)) (apply step finish root fn args))))
        (should-not (vc-ops-tests--do (lambda (_) (setq asked t)) #'vc-ops-worktree-remove tree)))
      (should (string-match-p "3 changed or untracked files" (car vc-ops-tests--questions)))
      (should (equal (seq-take steps 2) '(ops-worktree-remove ops-worktrees)))
      (should-not (file-exists-p tree)))))

(ert-deftest vc-ops-remove-refuses-a-worktree-with-another-file-changed ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--write tree "one.txt" "1\n")
      (should (string-match-p "its changed files are not as they were"
                              (vc-ops-tests--do (lambda (_) (vc-ops-tests--write tree "second.txt" "2\n") t)
                                                #'vc-ops-worktree-remove tree)))
      (should (equal (vc-ops-tests--read tree "second.txt") "2\n"))
      ;; Asked again, of both files, and as asked: gone.
      (should-not (vc-ops-tests--do t #'vc-ops-worktree-remove tree))
      (should (string-match-p "2 changed or untracked files" (car vc-ops-tests--questions)))
      (should-not (file-exists-p tree)))))

(ert-deftest vc-ops-drop-and-remove-refuse-a-worktree-that-changed ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature")
      (let ((head (vc-ops-tests--head tree)))
        ;; An agent switches it to another branch while asked.
        (should (string-match-p "changed: it now has other out"
                                (vc-ops-tests--do (lambda (_) (vc-ops-tests--git tree "checkout" "-q" "-b" "other") t)
                                                  #'vc-ops-drop root tree "feat" head 1)))
        (should (file-exists-p tree))
        (should (member "feat" (vc-ops-tests--branches root)))
        ;; Changed before: refused before any question.
        (should (string-match-p "changed" (vc-ops-tests--do t #'vc-ops-drop root tree "feat" head 1)))
        (should (string-match-p "changed" (vc-ops-tests--do t #'vc-ops-worktree-remove tree (list :branch "feat" :head head))))
        (should-not vc-ops-tests--questions)
        ;; As it is: gone, ignored files and all, its branch too.
        (vc-ops-tests--write root ".git/info/exclude" "build/\n")
        (make-directory (expand-file-name "build" tree))
        (vc-ops-tests--write tree "build/out.o" "x\n")
        (should-not (vc-ops-tests--do t #'vc-ops-drop root tree "other" head 0))
        (should (string-match-p "every ignored file (build outputs), and branch other" (car vc-ops-tests--questions)))
        (should-not (file-exists-p tree))
        (should-not (member "other" (vc-ops-tests--branches root)))
        (should (member "feat" (vc-ops-tests--branches root)))))))

;; Its reflog goes with it: nothing names a detached worktree's own commits after.
(ert-deftest vc-ops-drop-and-remove-name-the-commits-no-branch-has ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "--detach" tree)
      (let ((name (abbreviate-file-name tree)))
        (vc-ops-tests--do nil #'vc-ops-worktree-remove tree)
        (should (equal vc-ops-tests--questions
                       (list (format "Remove worktree %s with every ignored file (build outputs)? " name))))
        (vc-ops-tests--commit tree "b.txt" "b\n" "alone")
        (vc-ops-tests--do nil #'vc-ops-worktree-remove tree)
        (should (equal vc-ops-tests--questions
                       (list (format "Remove worktree %s with 1 commit no branch has and every ignored file (build outputs)? "
                                     name))))
        (vc-ops-tests--write tree "c.txt" "c\n")
        (vc-ops-tests--do nil #'vc-ops-drop root tree nil (vc-ops-tests--head tree) nil)
        (should (equal vc-ops-tests--questions
                       (list (format "Drop worktree %s with 1 commit no branch has, 1 changed or untracked files and every ignored file (build outputs)? "
                                     name))))))))

(ert-deftest vc-ops-worktree-remove-loses-no-later-edit-of-a-changed-file ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "--detach" tree)
      (vc-ops-tests--write tree "a.txt" "work\n")
      (should (string-match-p "left alone"
                              (or (vc-ops-tests--do (lambda (_) (vc-ops-tests--write tree "a.txt" "more\n") t)
                                                    #'vc-ops-worktree-remove tree)
                                  "")))
      (should (equal (vc-ops-tests--read tree "a.txt") "more\n"))
      ;; Asked again, about what is there now.
      (should-not (vc-ops-tests--do t #'vc-ops-worktree-remove tree))
      (should-not (file-exists-p tree)))))

(ert-deftest vc-ops-worktree-remove-refused-once-it-would-lose-commits ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "--detach" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "work")
      (vc-ops-tests--git tree "branch" "keeps")
      (should (string-match-p "left alone"
                              (or (vc-ops-tests--do (lambda (_) (vc-ops-tests--git root "branch" "-D" "keeps") t)
                                                    #'vc-ops-worktree-remove tree)
                                  "")))
      (should (file-exists-p tree)))))

(ert-deftest vc-ops-drop-deletes-a-branch-only-from-the-commit-chosen ()
  (vc-ops-tests--with-repo
    (let ((first (vc-ops-tests--head root)))
      (vc-ops-tests--git root "checkout" "-q" "-b" "feat")
      (vc-ops-tests--commit root "b.txt" "b\n" "feature")
      (vc-ops-tests--git root "push" "-q" "-u" "origin" "feat")
      (let ((chosen (vc-ops-tests--head root)))
        (vc-ops-tests--git root "checkout" "-q" "main")
        ;; Moved since it was chosen: refused, kept.
        (vc-ops-tests--git root "branch" "-f" "feat" first)
        (should (string-match-p "but expected" (vc-ops-tests--do t #'vc-ops-drop root nil "feat" chosen 1)))
        (should (member "feat" (vc-ops-tests--branches root)))
        ;; Checked out somewhere: refused before git is asked.
        (vc-ops-tests--git root "branch" "-f" "feat" chosen)
        (vc-ops-tests--git root "checkout" "-q" "feat")
        (should (string-match-p "is checked out in" (vc-ops-tests--do t #'vc-ops-drop root nil "feat" chosen 1)))
        (vc-ops-tests--git root "checkout" "-q" "main")
        ;; As chosen: gone, its upstream setting too.
        (should-not (vc-ops-tests--do t #'vc-ops-drop root nil "feat" chosen 1))
        (should-not (member "feat" (vc-ops-tests--branches root)))
        (should (equal (with-temp-buffer
                         (let ((default-directory root)) (call-process "git" nil t nil "config" "branch.feat.remote"))
                         (buffer-string))
                       ""))))))

;; Git lists that worktree with no branch out, so the branch looks free.
(ert-deftest vc-ops-delete-leaves-a-branch-a-stopped-rebase-needs ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "a.txt" "feature\n" "feature")
      (vc-ops-tests--commit root "a.txt" "main\n" "main")
      (let ((default-directory tree)) (should-not (zerop (call-process "git" nil nil nil "rebase" "-q" "main"))))
      (should (string-match-p "rebase or bisect needs feat" (vc-ops-tests--do t #'vc-ops-branch-delete "feat")))
      (should (member "feat" (vc-ops-tests--branches root))))))

(ert-deftest vc-ops-review-never-removes-the-worktree-it-was-opened-from ()
  (vc-ops-tests--with-repo
    (let* ((tree (expand-file-name "tree" scratch)) (sub (expand-file-name "sub/" tree)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature")
      (make-directory sub)
      (with-current-buffer (vc-ops-tests--review sub)
        (setq-local vc-review-trunk "main")
        (should (equal (vc-ops-root) root))
        (should (romacs-list-goto (list 'worktree tree)))
        (should (string-match-p "is the worktree this runs in" (vc-ops-tests--do t #'vc-review-drop)))
        (should (string-match-p "is the worktree this runs in" (vc-ops-tests--do t #'vc-review-remove-worktree)))
        (should-not vc-ops-tests--questions)
        (should (file-exists-p tree))
        (should (member "feat" (vc-ops-tests--branches root)))))))

(ert-deftest vc-ops-review-lands-the-commit-it-shows-by-id ()
  (vc-ops-tests--with-repo
    (let ((tree (expand-file-name "tree" scratch)) (first (vc-ops-tests--head root)))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-ops-tests--commit tree "b.txt" "b\n" "feature")
      ;; A tag named like the branch, on an older commit.
      (vc-ops-tests--git root "tag" "feat" first)
      (let ((reviewed (vc-ops-tests--head tree)))
        (with-current-buffer (vc-ops-tests--review root)
          (setq-local vc-review-trunk "main")
          (vc-review-refresh)
          (let ((deadline (+ (float-time) 20)))
            (while (and vc-review--loading (< (float-time) deadline)) (accept-process-output nil 0.05)))
          (should (romacs-list-goto (list 'worktree tree)))
          ;; The work goes on after it was read: what was shown lands.
          (vc-ops-tests--commit tree "c.txt" "c\n" "later")
          (should-not (vc-ops-tests--do t #'vc-review-land))
          (should (equal (vc-ops-tests--head root "refs/heads/main") reviewed)))))))

(ert-deftest vc-ops-push-names-the-upstream-whatever-push-settings-say ()
  (vc-ops-tests--with-repo
    (let ((fork (expand-file-name "fork.git" scratch)) (other (expand-file-name "other" scratch)))
      (vc-ops-tests--git scratch "init" "-q" "--bare" fork)
      (vc-ops-tests--git root "remote" "add" "fork" fork)
      (vc-ops-tests--git root "config" "remote.pushDefault" "fork")
      (vc-ops-tests--git root "config" "push.default" "current")
      (vc-ops-tests--git root "config" "remote.origin.push" "+refs/heads/*:refs/heads/*")
      ;; A branch of another name, tracking origin/main.
      (vc-ops-tests--git root "checkout" "-q" "-b" "local" "--track" "origin/main")
      (vc-ops-tests--commit root "b.txt" "b\n" "b")
      (should-not (vc-ops-tests--do t #'vc-ops-push))
      (should (equal (vc-ops-tests--git origin "rev-parse" "main") (vc-ops-tests--head root)))
      (should (equal (vc-ops-tests--git origin "for-each-ref" "--format=%(refname)") "refs/heads/main"))
      (should (equal (vc-ops-tests--git fork "for-each-ref") ""))
      ;; Rewritten: the configured `+' forces nothing.
      (vc-ops-tests--git root "commit" "-q" "--amend" "-m" "b amended")
      (should (vc-ops-tests--do t #'vc-ops-push))
      ;; Pushed to since the last fetch: the lease refuses; fetched, it holds.
      (vc-ops-tests--git scratch "clone" "-q" origin other)
      (vc-ops-tests--commit other "c.txt" "c\n" "theirs")
      (vc-ops-tests--git other "push" "-q" "origin" "main")
      (setq-local vc-ops-push-force t)
      (should (vc-ops-tests--do t #'vc-ops-push))
      (should (equal (vc-ops-tests--git origin "rev-parse" "main") (vc-ops-tests--head other)))
      (vc-ops-tests--git root "fetch" "-q" "origin")
      (setq-local vc-ops-push-force t)
      (should-not (vc-ops-tests--do t #'vc-ops-push))
      (should (equal (vc-ops-tests--git origin "rev-parse" "main") (vc-ops-tests--head root)))
      (kill-local-variable 'vc-ops-push-force))))

(ert-deftest vc-ops-a-popup-acts-on-what-was-at-point-as-it-opened ()
  (vc-ops-tests--with-repo
    (dotimes (i 4) (vc-ops-tests--commit root (format "f%d.txt" i) "x\n" (format "c%d" i)))
    (let ((log (vc-log-graph-show root nil "head"))
          (keymap-popup-backend #'keymap-popup-backend-side-window)
          (chosen (vc-ops-tests--head root "HEAD~1")))
      (set-window-buffer (selected-window) log)
      (vc-ops-tests--settle-log log)
      (with-current-buffer log
        (should (romacs-list-goto chosen))
        (vc-ops-revert-map-popup)
        ;; A refresh moves point while the popup shows.
        (should (romacs-list-goto (vc-ops-tests--head root "HEAD~2")))
        (execute-kbd-macro (kbd "V"))
        (vc-ops-tests--wait root)
        (should (equal (vc-ops-tests--git root "log" "-1" "--format=%s") "Revert \"c2\""))
        ;; Not from a popup: point as it is.
        (vc-ops-tests--settle-log log)
        (should (romacs-list-goto chosen))
        (should (equal (vc-ops-revision-at-point) chosen))
        ;; Its commit gone from the log meanwhile: refused.
        (let ((gone (vc-ops-tests--head root)))
          (should (romacs-list-goto gone))
          (vc-ops-revert-map-popup)
          (vc-ops-tests--git root "reset" "-q" "--hard" "HEAD~1")
          (vc-log-graph-refresh t)
          (vc-ops-tests--settle-log log)
          (should (string-match-p "no longer shown" (cadr (should-error (execute-kbd-macro (kbd "V")) :type 'user-error))))
          (should (equal (vc-ops-tests--git root "log" "-1" "--format=%s") "c3"))
          ;; A live command loop forgets the press after an error; a macro does not.
          (execute-kbd-macro (kbd "C-e")))))))

(ert-deftest vc-ops-the-review-popup-acts-on-the-row-it-opened-on ()
  (vc-ops-tests--with-repo
    (let ((a (expand-file-name "a" scratch)) (b (expand-file-name "b" scratch))
          (keymap-popup-backend #'keymap-popup-backend-side-window)
          (asked nil))
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "wa" a)
      (vc-ops-tests--git root "worktree" "add" "-q" "-b" "wb" b)
      (vc-ops-tests--commit a "x.txt" "a\n" "work a")
      (vc-ops-tests--commit b "x.txt" "b\n" "work b")
      (let ((review (vc-ops-tests--review root)))
        (set-window-buffer (selected-window) review)
        (with-current-buffer review
          (should (romacs-list-goto (list 'worktree a)))
          (vc-review-work-map-popup)
          ;; The list redraws and point lands elsewhere while it shows.
          (should (romacs-list-goto (list 'worktree b)))
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (question) (push question asked) nil)))
            (execute-kbd-macro (kbd "k"))
            (vc-ops-tests--wait root))
          (should (string-match-p "Drop worktree .*/a with" (car asked)))
          (should (file-exists-p a))
          ;; Its row gone from the list meanwhile: refused.
          (should (romacs-list-goto (list 'worktree a)))
          (vc-review-work-map-popup)
          (vc-ops-tests--git root "worktree" "remove" "--force" a)
          (vc-review-refresh)
          (let ((deadline (+ (float-time) 20)))
            (while (and vc-review--loading (< (float-time) deadline)) (accept-process-output nil 0.05)))
          (should (string-match-p "no longer listed" (cadr (should-error (execute-kbd-macro (kbd "k")) :type 'user-error))))
          (should (file-exists-p b))
          (execute-kbd-macro (kbd "C-e")))))))

(ert-deftest vc-ops-a-query-meanwhile-leaves-the-operation-s-stopper ()
  (vc-ops-tests--with-repo
    (vc-ops-tests--git root "remote" "add" "slow" "ssh://example.invalid/x.git")
    (let ((hang (expand-file-name "hang" scratch)))
      (write-region "#!/bin/sh\nexec sleep 5\n" nil hang nil 'silent)
      (set-file-modes hang #o755)
      (vc-ops-tests--git root "config" "core.sshCommand" hang))
    (let ((failed nil) (key (vc-ops-repository root)))
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args)
                   (when format (let ((text (apply #'format-message format args)))
                                  (when (string-prefix-p "Not " text) (setq failed text)))))))
        (vc-ops-act root "Fetching" "fetched" 'ops-fetch '("slow") nil t)
        (accept-process-output nil 0.3)
        (let ((stop (gethash key vc-ops--stops)))
          (should stop)
          (cl-letf (((symbol-function 'completing-read) (vc-ops-tests--choose "main")))
            (should (equal (vc-ops-read-branch "Branch: ") "main")))
          (should (eq (gethash key vc-ops--stops) stop)))
        (vc-ops-cancel)
        (vc-ops-tests--wait root))
      (should failed))))

(ert-deftest vc-ops-a-failing-step-ends-the-operation-and-frees-the-repository ()
  (vc-ops-tests--with-repo
    ;; A trunk found missing between steps.
    (should (string-match-p "No branch gone" (vc-ops-tests--do t #'vc-ops-act root "Landing" "landed" 'ops-land
                                                                (list (vc-ops-tests--head root) "gone"))))
    ;; A backend function that signals, and a step's continuation.
    (should (vc-ops-tests--do t #'vc-ops-act root "Doing" "done" 'ops-no-such-function nil))
    (should (string-match-p "Boom" (vc-ops-tests--do t #'vc-ops-run root "Doing" "done"
                                                     (lambda (finish)
                                                       (vc-ops-step finish root 'ops-branches
                                                                    (vc-ops-then finish (lambda (_) (error "Boom"))))))))
    ;; Git's side: what a step's continuation signals in a process's
    ;; sentinel reaches the callback.
    (let ((got nil))
      (vc-git--async root '("rev-parse" "HEAD")
                     (vc-git--ops-then (lambda (error) (setq got error)) (lambda (_out) (error "Inside"))))
      (let ((deadline (+ (float-time) 20)))
        (while (and (not got) (< (float-time) deadline)) (accept-process-output nil 0.05)))
      (should (equal got "Inside")))))

;;;; Popups

(defconst vc-ops-tests--popups
  '(vc-ops-branch-map vc-ops-merge-map vc-ops-rebase-map vc-ops-cherry-pick-map vc-ops-revert-map
    vc-ops-reset-map vc-ops-tag-map vc-ops-stash-map vc-ops-fetch-map vc-ops-pull-map vc-ops-push-map
    vc-review-work-map)
  "Every popup of the operations.")

(defun vc-ops-tests--commands (map)
  "The commands MAP's popup describes: its suffixes."
  (let (commands)
    (map-keymap (lambda (_event binding)
                  (when (and (symbolp binding) (commandp binding)
                             (not (get binding 'keymap-popup-launcher))
                             (not (string-match-p "--toggle-\\|--enter-" (symbol-name binding))))
                    (push binding commands)))
                (symbol-value map))
    commands))

(ert-deftest vc-ops-popups-bind-and-describe-every-command ()
  (dolist (map vc-ops-tests--popups)
    (let ((commands (vc-ops-tests--commands map)))
      (should commands)
      (dolist (command commands)
        (should (where-is-internal command (list (symbol-value map)) t))
        (should (keymap-popup-command-description (symbol-value map) command))))))

(ert-deftest vc-ops-popups-open-from-every-view ()
  (dolist (map (butlast vc-ops-tests--popups))
    (should (where-is-internal (intern (format "%s-popup" map)) (list vc-log-graph-mode-map) t))
    (should (where-is-internal (intern (format "vc-status-mode-map--enter-%s" map)) (list vc-status-mode-map) t))
    (should (where-is-internal (intern (format "vc-ops-dispatch-map--enter-%s" map)) (list vc-ops-dispatch-map) t)))
  (should (where-is-internal #'vc-review-work-map-popup (list vc-review-mode-map) t))
  (should (eq (keymap-lookup vc-prefix-map "o") #'vc-ops-dispatch)))

(provide 'vc-ops-tests)
;;; vc-ops-tests.el ends here
