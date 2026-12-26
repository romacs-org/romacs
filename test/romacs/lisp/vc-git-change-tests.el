;;; vc-git-change-tests.el --- The git backend of change views  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'vc-git)

(defconst vc-git-change-tests--raw-numstat
  (concat
   ":100644 100644 8352675d67aed6625ece79af41c27fdb4ee2e867 1592e5c60f1a460928916dc5681fee1a9bd10868 M\0bin.dat\0"
   ":100644 000000 286c5f5776916d7d7d5849988ca9d83e722cf9c2 0000000000000000000000000000000000000000 D\0gone.txt\0"
   ":100644 120000 c1b0730e0133447badcfd47fd144e254807b06e1 1764325aa997b79e6f74da850facef86261812e1 T\0link\0"
   ":100644 100644 b5660615986901aceae1450e10650892e191f8dc 2019eda923040a79f52fe4bf49e0a106f4f658ae R082\0moved.txt\0renamed.txt\0"
   ":100644 100644 f05367e3b20ebba4db1ac176615bde75d2fc1638 0000000000000000000000000000000000000000 M\0with space.txt\0"
   "-\t-\tbin.dat\0" "0\t1\tgone.txt\0" "1\t1\tlink\0" "1\t0\t\0moved.txt\0renamed.txt\0" "1\t1\twith space.txt\0")
  "`git diff --raw --numstat -z --no-abbrev -M' of a binary edit, a
deletion, a type change, a rename and a path with a space, the last
against the working tree.")

(ert-deftest vc-git-change-records ()
  (let ((records (vc-git--change-records vc-git-change-tests--raw-numstat)))
    (should (equal (mapcar (lambda (r) (plist-get r :file)) records)
                   '("bin.dat" "gone.txt" "link" "renamed.txt" "with space.txt")))
    (should (equal (mapcar (lambda (r) (plist-get r :status)) records)
                   '(modified deleted typechange renamed modified)))
    (let ((bin (nth 0 records)) (gone (nth 1 records)) (moved (nth 3 records)) (space (nth 4 records)))
      (should (plist-get bin :binary))
      (should (equal (list (plist-get gone :added) (plist-get gone :deleted)) '(0 1)))
      (should-not (plist-get gone :new-oid))
      (should (equal (plist-get moved :old) "moved.txt"))
      (should (equal (list (plist-get moved :added) (plist-get moved :deleted)) '(1 0)))
      (should (equal (plist-get moved :new-oid) "2019eda923040a79f52fe4bf49e0a106f4f658ae"))
      (should-not (plist-get space :new-oid)))))

(ert-deftest vc-git-change-untracked ()
  (should (equal (vc-git--change-untracked "a b.txt\0dir/c\0")
                 '((:file "a b.txt" :status untracked :added nil :deleted nil :binary nil)
                   (:file "dir/c" :status untracked :added nil :deleted nil :binary nil)))))

(ert-deftest vc-git-change-args ()
  (should (equal (vc-git--change-args "A" "B") '("A" "B")))
  (should (equal (vc-git--change-args "HEAD" :worktree) '("HEAD")))
  (should (equal (vc-git--change-args "HEAD" :index) '("--cached" "HEAD")))
  (should (equal (vc-git--change-args :index :worktree) nil))
  (should (equal (vc-git--change-args nil "B") (list vc-git--empty-tree "B")))
  (should (equal (vc-git--change-args :worktree "HEAD") '("-R" "--src-prefix=b/" "--dst-prefix=a/" "HEAD")))
  (should (equal (vc-git--change-args :index "HEAD") '("-R" "--src-prefix=b/" "--dst-prefix=a/" "--cached" "HEAD"))))

(defconst vc-git-change-tests--patches
  "diff --git a/bin.dat b/bin.dat
index 8352675..1592e5c 100644
Binary files a/bin.dat and b/bin.dat differ
diff --git a/gone.txt b/gone.txt
deleted file mode 100644
index 286c5f5..0000000
--- a/gone.txt
+++ /dev/null
@@ -1 +0,0 @@
-gone
diff --git a/link b/link
deleted file mode 100644
index c1b0730..0000000
--- a/link
+++ /dev/null
@@ -1 +0,0 @@
-x
\\ No newline at end of file
diff --git a/link b/link
new file mode 120000
index 0000000..1764325
--- /dev/null
+++ b/link
@@ -0,0 +1 @@
+keep.txt
\\ No newline at end of file
diff --git a/moved.txt b/renamed.txt
similarity index 82%
rename from moved.txt
rename to renamed.txt
index b566061..2019eda 100644
--- a/moved.txt
+++ b/renamed.txt
@@ -4,3 +4,4 @@ three
 four
+seven
diff --git a/with space.txt b/with space.txt
index f05367e..ae138b0 100644
--- a/with space.txt\t
+++ b/with space.txt\t
@@ -1 +1 @@
-sp
+sp2
diff --git \"a/tab\\there\" \"b/tab\\there\"
old mode 100644
new mode 100755
"
  "`git diff' of the files above, and a mode change of a quoted path.")

(ert-deftest vc-git-change-patch-spans ()
  (with-temp-buffer
    (insert vc-git-change-tests--patches)
    (let ((spans (vc-git--patch-spans)))
      (should (equal (mapcar #'car spans)
                     '("bin.dat" "gone.txt" "link" "renamed.txt" "with space.txt" "tab\there")))
      ;; A type change's two patches are the file's one span.
      (let ((link (cdr (assoc "link" spans))))
        (should (string-match-p "deleted file mode" (buffer-substring (car link) (cdr link))))
        (should (string-match-p "^\\+keep.txt" (buffer-substring (car link) (cdr link)))))
      (should (= (cddr (car (last spans))) (point-max))))))

(ert-deftest vc-git-change-binary-patch-header ()
  "A binary patch has no hunk: its header ends before the contents, its span after."
  (with-temp-buffer
    (let ((header "diff --git a/b.bin b/b.bin\nindex 1111111..2222222 100644\n"))
      (insert header "GIT binary patch\nliteral 3\nKcmZQzWMT#Y01f~L\n\nliteral 0\nHcmV?d00001\n\n")
      (should (equal (vc-git--patch-header (point-min) (point-max)) header))
      (should (equal (vc-git--patch-spans) `(("b.bin" ,(point-min) . ,(point-max))))))))

(ert-deftest vc-git-change-reads-a-quoted-name ()
  (should (equal (vc-git--patch-file "diff --git \"a/x\\r\\\"\\\\n\\001\" \"b/x\\r\\\"\\\\n\\001\"\nold mode 100644\n")
                 "x\r\"\\n\1")))

(ert-deftest vc-git-change-only-its-own-patch ()
  (let ((out (generate-new-buffer " *patch*")) got)
    (unwind-protect
        (progn
          (with-current-buffer out (insert vc-git-change-tests--patches))
          (funcall (vc-git--change-only "keep.txt" (lambda (b e) (setq got (list (and b (with-current-buffer b (buffer-string))) e))))
                   out nil)
          (should-not (car got))
          (should (string-match-p "not in this change" (cadr got)))
          (with-current-buffer out (widen))
          (funcall (vc-git--change-only "gone.txt" (lambda (b e) (setq got (list (and b (with-current-buffer b (buffer-string))) e))))
                   out nil)
          (should (string-prefix-p "diff --git a/gone.txt" (car got)))
          (should-not (string-match-p "link" (car got))))
      (kill-buffer out))))

;;;; Against a repository

(defmacro vc-git-change-tests--with-repo (&rest body)
  "BODY with `root', a fresh repository, and git configured only there."
  (declare (indent 0))
  `(let* ((scratch (make-temp-file "vc-change-" t))
          (root (file-name-as-directory (expand-file-name "repo" scratch)))
          (process-environment
           (append (list (concat "HOME=" scratch)
                         (concat "GIT_CONFIG_GLOBAL=" (expand-file-name "gitconfig" scratch))
                         "GIT_CONFIG_NOSYSTEM=1")
                   process-environment)))
     (unwind-protect
         (progn
           (make-directory root)
           (vc-git-change-tests--git root "init" "-q")
           (vc-git-change-tests--git root "config" "user.name" "t")
           (vc-git-change-tests--git root "config" "user.email" "t@t")
           (vc-git-change-tests--git root "config" "commit.gpgsign" "false")
           ,@body)
       (delete-directory scratch t))))

(defun vc-git-change-tests--git (root &rest args)
  "Run git ARGS in ROOT and return its output."
  (with-temp-buffer
    (let ((default-directory root))
      (should (zerop (apply #'call-process "git" nil t nil args)))
      (buffer-string))))

(defun vc-git-change-tests--write (root file text)
  "Write TEXT to FILE in ROOT."
  (write-region text nil (expand-file-name file root) nil 'silent))

(defun vc-git-change-tests--await (start)
  "Call START with a callback, wait for it, and return the values it got."
  (let ((got :none) (deadline (+ (float-time) 20)))
    (funcall start (lambda (&rest values) (setq got values)))
    (while (and (eq got :none) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (should-not (eq got :none))
    got))

(ert-deftest vc-git-change-files-and-patches ()
  (vc-git-change-tests--with-repo
    (vc-git-change-tests--write root "a.txt" "one\n")
    (vc-git-change-tests--git root "add" "a.txt")
    (vc-git-change-tests--git root "commit" "-q" "-m" "one")
    (vc-git-change-tests--write root "a.txt" "one\ntwo\n")
    (vc-git-change-tests--write root "new.txt" "fresh\n")
    (pcase-let ((`(,files ,error) (vc-git-change-tests--await
                                   (lambda (k) (vc-git-change-files root "HEAD" :worktree k)))))
      (should-not error)
      (should (equal (mapcar (lambda (f) (list (plist-get f :file) (plist-get f :status) (plist-get f :added)))
                             files)
                     '(("a.txt" modified 1) ("new.txt" untracked nil))))
      (let ((patch nil))
        (vc-git-change-tests--await
         (lambda (k) (vc-git-change-patch root "HEAD" :worktree (cadr files)
                                          (lambda (out error) (setq patch (and out (with-current-buffer out (buffer-string))))
                                            (funcall k error)))))
        (should (string-match-p "^\\+fresh$" patch))))
    ;; From the files back to a revision, git's -R names them no other way.
    (pcase-let ((`((,patch . ,files) ,error)
                 (vc-git-change-tests--await
                  (lambda (k) (vc-git-change-patches
                               root :worktree "HEAD"
                               (lambda (out spans error)
                                 (funcall k (cons (with-current-buffer out (buffer-string)) (mapcar #'car spans)) error)))))))
      (should-not error)
      (should (equal files '("a.txt")))
      (should (string-match-p "^\\+\\+\\+ b/a.txt\n.*\n one\n-two$" patch)))
    (pcase-let ((`(,ids ,error) (vc-git-change-tests--await
                                 (lambda (k) (vc-git-change-parent root "HEAD" k)))))
      (should-not error)
      (should (= (length (car ids)) 40))
      (should-not (cadr ids))
      (pcase-let ((`(,base ,error) (vc-git-change-tests--await
                                    (lambda (k) (vc-git-change-merge-base root "HEAD" "HEAD" k)))))
        (should-not error)
        (should (equal base (car ids))))
      (vc-git-change-tests--git root "tag" "v1")
      (pcase-let ((`(,names ,error) (vc-git-change-tests--await
                                     (lambda (k) (vc-git-change-revisions root k)))))
        (should-not error)
        (should (equal (car names) "HEAD"))
        (should (member "v1" names))))))

(ert-deftest vc-git-change-counts-beside-a-name-that-begins-with-a-tab ()
  (vc-git-change-tests--with-repo
    (let ((files '("\tb" "c" "d" "e")))
      (dolist (file files) (vc-git-change-tests--write root file ""))
      (vc-git-change-tests--git root "add" ".")
      (vc-git-change-tests--git root "commit" "-q" "-m" "one")
      (seq-do-indexed (lambda (file i) (vc-git-change-tests--write root file (make-string (1+ i) ?\n))) files)
      (pcase-let ((`(,changed ,error) (vc-git-change-tests--await
                                       (lambda (k) (vc-git-change-files root "HEAD" :worktree k)))))
        (should-not error)
        (should (equal (mapcar (lambda (f) (cons (plist-get f :file) (plist-get f :added))) changed)
                       '(("\tb" . 1) ("c" . 2) ("d" . 3) ("e" . 4))))))))

;;;; Running git

(ert-deftest vc-git-commands-use-the-file-s-repository-whatever-is-inherited ()
  "An index a git hook left in the environment is not the file's; the
scratch one a command makes for itself is, and the file's stays whole."
  (vc-git-change-tests--with-repo
    (dolist (file '("a.txt" "b.txt")) (vc-git-change-tests--write root file "one\n"))
    (vc-git-change-tests--git root "add" ".")
    (vc-git-change-tests--git root "commit" "-q" "-m" "first")
    (let ((default-directory root))
      (let ((process-environment (append (list (concat "GIT_INDEX_FILE=" scratch "/none"))
                                         process-environment)))
        (should (eq (vc-git-state (expand-file-name "a.txt" root)) 'up-to-date)))
      (dolist (file '("a.txt" "b.txt")) (vc-git-change-tests--write root file "two\n"))
      (vc-git-change-tests--git root "add" ".")
      (let ((process-environment (cons (concat "GIT_INDEX_FILE=" scratch "/none") process-environment)))
        (vc-git--stash-staged-changes '("a.txt")))
      (should (equal (vc-git-change-tests--git root "diff" "--cached" "--name-only") "b.txt\n"))
      (should (equal (vc-git-change-tests--git root "stash" "show" "--name-only") "a.txt\n")))))

(ert-deftest vc-git-runs-in-its-root-whatever-repository-is-inherited ()
  "A Romacs a git hook started has the hook's repository in its environment."
  (vc-git-change-tests--with-repo
    (vc-git-change-tests--write root "a.txt" "one\n")
    (vc-git-change-tests--git root "add" "a.txt")
    (vc-git-change-tests--git root "commit" "-q" "-m" "first")
    (let* ((other (file-name-as-directory (expand-file-name "other" scratch)))
           (own (expand-file-name "own-index" scratch)))
      (make-directory other)
      (vc-git-change-tests--git other "init" "-q")
      (let ((process-environment (append (list (concat "GIT_DIR=" other ".git")
                                               (concat "GIT_COMMON_DIR=" other ".git")
                                               (concat "GIT_WORK_TREE=" other)
                                               (concat "GIT_INDEX_FILE=" other "index")
                                               (concat "GIT_OBJECT_DIRECTORY=" other ".git/objects"))
                                         process-environment)))
        (cl-flet ((run (runner &rest args)
                    (vc-git-change-tests--await
                     (lambda (callback) (apply runner root (car args) callback (cdr args))))))
          (should (equal (vc-git-change-tests--await
                          (lambda (callback)
                            (vc-git--async root '("ls-files") (vc-git--change-output callback #'string-trim))))
                         '("a.txt" nil)))
          (should (equal (run #'vc-git--ops-run '("branch" "made")) '(nil)))
          (should (equal (run #'vc-git--review-run '("branch" "--format=%(refname:short)" "--list" "made"))
                         '("made\n" nil)))
          ;; What the caller itself names stays in force.
          (should (equal (run #'vc-git--ops-run '("read-tree" "HEAD") (list (concat "GIT_INDEX_FILE=" own))) '(nil)))
          (should (file-exists-p own))))
      (should (equal (vc-git-change-tests--git other "for-each-ref") "")))))

;; Several gits, one after another, are one call with one stopper.

(ert-deftest vc-git-steps-stop-the-step-under-way ()
  (let ((stopped nil) (began nil) (failed nil) (next nil))
    (cl-flet* ((step (name &optional answer)
                 (push name began)
                 (if answer (funcall answer) nil)
                 (lambda () (push name stopped)))
               (chain ()
                 (setq stopped nil began nil failed nil next nil)
                 (vc-git--steps (lambda (error) (setq failed error))
                                (lambda (run)
                                  (setq next (lambda () (funcall run #'step 'last)))
                                  ;; The second answers before its start returns.
                                  (funcall run #'step 'one
                                           (lambda () (funcall run #'step 'two (lambda () (funcall run #'step 'three)))))))))
      (let ((stop (chain)))
        (funcall stop)
        ;; Stopped again, it stops nothing more.
        (funcall stop))
      (should (equal (reverse began) '(one two three)))
      (should (equal stopped '(three)))
      ;; Stopped as a step has ended, before its answer is read: no other starts.
      (funcall next)
      (should (equal (car began) 'three))
      (should failed)
      ;; Stopped while a step starts: that step is stopped once it has.
      (let* ((stop nil) (start nil))
        (setq stopped nil
              stop (vc-git--steps #'ignore (lambda (run) (setq start (lambda () (funcall run #'step 'late (lambda () (funcall stop))))))))
        (funcall start)
        (should (equal stopped '(late)))))))

(ert-deftest vc-git-that-cannot-start-leaves-no-buffer ()
  (let ((vc-git-program "/nonexistent/git") (before (buffer-list)))
    (dolist (runner '(vc-git--async vc-git--ops-run vc-git--review-run))
      (should-error (funcall runner temporary-file-directory '("status") #'ignore))
      (should-not (seq-difference (buffer-list) before)))))

(defun vc-git-change-tests--among-quitting (function)
  "Call FUNCTION while other processes have ended unheard, whose sentinels quit.
Return how many of them ran."
  (let* ((quits 0)
         (others (mapcar (lambda (name)
                           (make-pipe-process :name name :buffer (generate-new-buffer name) :noquery t
                                              :sentinel (lambda (&rest _) (cl-incf quits) (signal 'quit nil))))
                         '(" *other 1*" " *other 2*" " *other 3*")))
         (buffers (mapcar #'process-buffer others)))
    (dolist (other others)
      (romacs--proc-set other 'status '(exit 0))
      (romacs--proc-tick other))
    (unwind-protect (condition-case nil (funcall function) ((error quit) nil))
      (dolist (other others) (set-process-sentinel other #'ignore))
      (mapc #'delete-process others)
      (mapc #'kill-buffer buffers))
    quits))

(ert-deftest vc-git-whose-output-was-killed-answers-with-an-error ()
  "It ended well, but its buffer went before that was heard, as when a
session's buffers are all killed."
  (let* ((answer nil)
         (process (vc-git--async-process temporary-file-directory '("version")
                                         (lambda (out error) (setq answer (list out error))))))
    (call-process "sleep" nil nil nil "0.3")
    (kill-buffer (process-buffer process))
    (with-timeout (10) (while (null answer) (accept-process-output nil 0.05)))
    (should-not (car answer))
    (should (stringp (cadr answer)))))

(ert-deftest vc-git-change-other-gits-quitting-lose-no-answer ()
  "The end of one git runs the sentinels of others that ended meanwhile."
  (let* ((out (generate-new-buffer " *out*")) (err (generate-new-buffer " *err*"))
         (pipe (make-pipe-process :name "err" :buffer err :noquery t :sentinel #'ignore))
         (process (make-process :name "one" :buffer out :stderr pipe :command '("true") :noquery t :sentinel #'ignore))
         (heard 0))
    (while (process-live-p process) (accept-process-output process 0.05 nil t))
    (should (> (vc-git-change-tests--among-quitting
                (lambda () (vc-git--async-done process out err (lambda (&rest _) (cl-incf heard)) nil pipe)))
               1))
    (should (= heard 1))
    (should-not (memq pipe (process-list)))
    (should-not (seq-filter #'buffer-live-p (list out err)))))

(ert-deftest vc-git-change-other-gits-quitting-leave-nothing-of-one-that-cannot-start ()
  (let ((vc-git-program "/nonexistent/git") (before (buffer-list)))
    (should (> (vc-git-change-tests--among-quitting
                (lambda () (vc-git--async temporary-file-directory '("status") #'ignore)))
               0))
    (should-not (seq-difference (buffer-list) before))
    (should-not (seq-find (lambda (p) (string-prefix-p "vc-git-change" (process-name p))) (process-list)))))

(provide 'vc-git-change-tests)
;;; vc-git-change-tests.el ends here
