;;; vc-commit-tests.el --- Commit messages, trailers, inspector and change header  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'vc-git)
(require 'vc-commit)
(require 'vc-change)

;;;; Pure parsing and formatting

(ert-deftest vc-commit-keeps-commands-tables-and-short-lines ()
  ;; Forgejo 5940dc17fd and f796548225, Emacs f63bcf2dfeb and 0f715f9c154.
  (let ((long (make-string 64 ?a)))
    (dolist (text (list "Title\n=====" "---\n*Sponsored by Kithara Software GmbH*"
                        "1 class Foo\n2 {\n3     /**" ";; Local Variables:\n;; End:"
                        "perl -p -i -e 's#gt-gap-y-0#tw-gap-y-0#g'   web_src/js/**/* templates/**/*\nperl -p -i -e 's#gt-gap-y-1#tw-gap-y-0.5#g' web_src/js/**/* templates/**/*"))
      (should (equal (vc-commit-unfill text) text)))
    (dolist (prefix '("a) " "• " "$ " ";; " "1 " "https://" "name | " "name  " "---"))
      (let ((text (concat prefix long "\nnext")))
        (should (equal (vc-commit-unfill text) text))))))

(defun vc-commit-tests--parse (raw)
  "Read RAW as Git's process buffer."
  (with-temp-buffer (insert raw) (vc-git--commit-info-parse)))

(defun vc-commit-tests--view (parents records &optional width)
  "Render a commit with PARENTS and raw diff RECORDS at WIDTH."
  (let ((raw (concat "abcdefg\0abcdefg\0" parents "\0\0Tess\0t@example.com\0" "100\0Tess\0" "100\0"
                     "Subject\0A long explanation.\0\n\n" records)))
    (vc-commit-format-view (vc-commit-tests--parse raw) 200 nil width)))

(ert-deftest vc-commit-summary-precedes-the-body-and-includes-files-beyond-the-preview ()
  (let* ((records (concat (mapconcat (lambda (n) (format ":100644 100644 aaa bbb M\ta%d\n" n))
                                  (number-sequence 1 32) "")
                          ":100644 100644 aaa bbb R080\told\tnew\n"
                          (mapconcat (lambda (n) (format "1\t0\ta%d\n" n)) (number-sequence 1 32) "")
                          "1\t12\told => new\n 33 files changed, 33 insertions(+), 12 deletions(-)\n"))
         (text (vc-commit-tests--view "p1 p2" records))
         (summary (nth 2 (split-string text "\n"))))
    (should (string-prefix-p "33 files  +33 −12 ■■■■■" summary))
    (should (string-search "first parent" summary))
    (should (eq (get-text-property (string-search "■" summary) 'face summary) 'vc-change-added))
    (should (eq (get-text-property (1- (string-search "  vs first parent" summary)) 'face summary) 'vc-change-removed))
    (should (< (string-search summary text) (string-search "A long explanation." text)
               (string-search "1 more file" text)))
    (should-not (string-search "33 files" text (string-search "A long explanation." text)))
    (should (equal (nth 2 (split-string (vc-commit-tests--view "p1 p2" records 18) "\n"))
                   "33 files  +33 −12"))))

(ert-deftest vc-commit-summary-distinguishes-empty-binary-and-renamed-files ()
  (pcase-dolist (`(,records ,want)
                 '(("" "0 files")
                   (":100644 100644 aaa bbb M\ta\n-\t-\ta\n 1 file changed, 0 insertions(+), 0 deletions(-)\n"
                    "1 file  binary")
                   (":100644 100644 aaa aaa R100\ta\tb\n0\t0\ta => b\n 1 file changed, 0 insertions(+), 0 deletions(-)\n"
                    "1 file  +0 −0")))
    (should (equal (nth 2 (split-string (vc-commit-tests--view "" records) "\n")) want))))

(ert-deftest vc-commit-large-change-has-a-bounded-preview ()
  (let* ((names (number-sequence 0 999))
         (raw (mapconcat (lambda (n) (format ":100644 100644 aaa bbb M\tfile-%d\n" n)) names ""))
         (stats (mapconcat (lambda (n) (format "-\t-\tfile-%d\n" n)) names ""))
         (total " 1000 files changed, 0 insertions(+), 0 deletions(-)\n")
         (text (vc-commit-tests--view "" (concat raw stats total) 60)))
    (should (string-search "file-0" text))
    (should-not (string-search "file-999" text))
    (should (string-search "968 more files" text))
    (should (string-search "1000 files  binary" text))
    ;; A mode-only change after the preview has the same shortstat.
    (let ((mixed (string-replace "-\t-\tfile-999" "0\t0\tfile-999" stats)))
      (should (string-search "1000 files  +0 −0" (vc-commit-tests--view "" (concat raw mixed total) 60))))))

;; The change view draws a file's icon as its row shows, the inspector at once:
;; once `vc-file-row' left it out for the first, the second had none.
(ert-deftest vc-commit-files-show-their-icons ()
  (cl-letf (((symbol-function 'romacs-icons-p) (lambda (&optional _surface) t)))
    (let* ((file '(:file "src/main.rs" :status modified :added 1 :deleted 2))
           (row (vc-commit--files (list file) 60))
           (drawn (get-text-property 0 'display row)))
      (should (string-prefix-p "M src/main.rs" row))
      (should (equal (substring-no-properties drawn)
                     (concat (substring-no-properties (romacs-icons-for-file "src/main.rs")) " M"))))))

(ert-deftest vc-commit-type-follows-real-parents-and-explicit-prefixes ()
  (should (eq (vc-commit-type "Fix the build" '("a" "b")) 'commit-merge))
  (should (eq (vc-commit-type "fix(log)!: Keep the subject aligned") 'commit-fix))
  (should (eq (vc-commit-type "Revert the last change") 'commit-revert))
  (should-not (vc-commit-type "Merge two lists" '("a")))
  (should-not (vc-commit-type "fixtures: Create a test repository")))

(ert-deftest vc-commit-parses-body-and-trailers ()
  (let* ((body (concat "First paragraph with a Note: inline colon.\n\n"
                       "Second paragraph explaining the fix.\n\n"
                       "Reported-by: Martin <debacle@debian.org>\n"
                       "Signed-off-by: Thanos Apollo <public@thanosapollo.org>\n\n"
                       "Closes emacs-jabber#81\n"
                       "Closes emacs-jabber#82\n"))
         (parsed (vc-commit-parse-body body)))
    (should (equal (plist-get parsed :prose)
                   "First paragraph with a Note: inline colon.\n\nSecond paragraph explaining the fix."))
    (should (equal (plist-get parsed :trailers)
                   '(("Reported-by" . "Martin <debacle@debian.org>")
                     ("Signed-off-by" . "Thanos Apollo <public@thanosapollo.org>")
                     ("Closes" . "emacs-jabber#81")
                     ("Closes" . "emacs-jabber#82"))))))

(ert-deftest vc-commit-parses-body-without-trailers ()
  (let ((parsed (vc-commit-parse-body "Only prose here.\n\nNo trailers at the end.")))
    (should (equal (plist-get parsed :prose) "Only prose here.\n\nNo trailers at the end."))
    (should-not (plist-get parsed :trailers))))

(ert-deftest vc-commit-parses-trailers-only-body ()
  (let ((parsed (vc-commit-parse-body "Reported-by: wgreenhouse\n")))
    (should (equal (plist-get parsed :prose) ""))
    (should (equal (plist-get parsed :trailers) '(("Reported-by" . "wgreenhouse"))))))

(ert-deftest vc-commit-formats-view-and-highlights-matches ()
  (let* ((info (list :id "a24c3c85b284081b788d0bb84e8154645f55d2fb"
                     :short "a24c3c85b"
                     :parents '("8935c4b85c10134a755d05e9634b3258deeb154d")
                     :author "Thanos Apollo"
                     :email "public@thanosapollo.org"
                     :time 1791983674
                     :subject "db: Repair archive action identity"
                     :body "Explain the fix.\n\nReported-by: debacle\nCloses emacs-jabber#81"
                     :files '((:file "jabber-db.el" :status modified :added 6 :deleted 4))))
         (text (vc-commit-format-view info (+ 1791983674 3600) "Reported-by:.*debacle"))
         (at (string-search "Reported-by:" text)))
    (should at)
    (should (string-search "Thanos Apollo" text))
    (should (string-search "<public@thanosapollo.org>" text))
    (should (string-search "Explain the fix." text))
    (should (string-search "Closes:" text))
    (should (string-search "jabber-db.el" text))
    (should (memq 'vc-commit-match (ensure-list (get-text-property at 'face text))))))

(ert-deftest vc-commit-change-header-collapses-body ()
  (let* ((info (list :author "Ann" :email "ann@example.com" :time 1000
                     :body "Detailed explanation.\n\nReported-by: bob"))
         (full (vc-commit-format-change-header info 2000))
         (collapsed (vc-commit-format-change-header info 2000 nil t)))
    (should (string-search "Detailed explanation." full))
    (should (string-search "Reported-by:" full))
    (should (string-search "Ann" collapsed))
    (should-not (string-search "Detailed explanation." collapsed))))

(ert-deftest vc-commit-git-parses-commit-info ()
  (let* ((raw (concat "a24c3c85b284081b788d0bb84e8154645f55d2fb\0a24c3c85b\0"
                      "8935c4b85c10134a755d05e9634b3258deeb154d\0HEAD -> refs/heads/main\0"
                      "Tess Tester\0tess@example.com\0" "1796492849\0Tess Tester\0" "1796492849\0"
                      "Subject line\0Body line.\n\nReported-by: debacle\0\n\n"
                      ":100644 100644 a123456 b123456 M\ta.txt\n" "2\t0\ta.txt\n 1 file changed, 2 insertions(+)\n"))
         (info (vc-commit-tests--parse raw)))
    (should (equal (plist-get info :id) "a24c3c85b284081b788d0bb84e8154645f55d2fb"))
    (should (equal (plist-get info :author) "Tess Tester"))
    (should (equal (plist-get info :email) "tess@example.com"))
    (should (equal (plist-get info :subject) "Subject line"))
    (should (equal (plist-get info :body) "Body line.\n\nReported-by: debacle"))
    (let ((file (car (plist-get info :files))))
      (should (equal (plist-get file :file) "a.txt"))
      (should (equal (plist-get file :added) 2))
      (should (equal (plist-get file :deleted) 0)))))

(ert-deftest vc-commit-unfills-prose-and-keeps-structured-lines ()
  ;; fce1deff73, then the list and metadata of 4d2cc8d540.
  (let ((prose "The live launch test ran a tight loop at the launches' sample period. On a\nhost with a lowered sample rate the kernel throttled it, and the harness")
        (structured "Campaign: less-lisp batch 4\nIntegrated workstreams: 1\n\n- Walking the call stack skips native accounting between Lisp frames that\n  have none: 8.5% less work in the backtrace-debug-flags probe at its larger"))
    (should (equal (vc-commit-unfill prose) (string-replace "\n" " " prose)))
    (dolist (text (list structured "> a\n> b" "    (foo)\n    (bar)" "```rust\nlet a = 1;\nreturn a;\n```"
                        "Signed-off-by: A\nCloses #42"))
      (should (equal (vc-commit-unfill text) text)))))

(ert-deftest vc-commit-unfills-sentences-with-two-spaces ()
  (let ((prefix "The sides are compared by all their room again")
        (suffix " the room over the\npane's header counts in whole rows."))
    (dolist (break '(".  Only" "!  Μόνο" "?  Только" ":  (only)" ".  `only'"))
      (let ((text (concat prefix break suffix)))
        (should (equal (vc-commit-unfill text) (string-replace "\n" " " text)))))
    (dolist (break '("  Only" ".  only" ".   Only" ".  Only  aligned"))
      (let ((text (concat prefix break suffix)))
        (should (equal (vc-commit-unfill text) text))))))

(defun vc-commit-tests--retry-after-motion (pane answer first)
  "Move off FIRST before its ANSWER arrives, then retry from PANE."
  (let ((text (with-current-buffer pane
                (should (string-search "aaaaaaa" (vc-commit--header-line)))
                (should-error (vc-commit-copy-id) :type 'user-error)
                (buffer-string))))
    (forward-line 1)
    (funcall answer first nil)
    (with-selected-window (get-buffer-window pane)
      (should (equal text (buffer-string)))
      (should (string-search "aaaaaaa" (vc-commit--header-line)))
      (should-error (vc-commit-copy-id) :type 'user-error)
      (vc-commit-refresh)
      (should vc-commit--reading))))

(ert-deftest vc-commit-keys-follow-the-displayed-commit-during-a-read ()
  (let* ((a (make-string 40 ?a)) (b (make-string 40 ?b)) (root temporary-file-directory)
         (first (list :id a :subject "First" :parents '("base") :files '((:file "one" :status added))))
         (second (list :id b :subject "Second")) pane requested answer opened)
    (cl-letf (((symbol-function 'vc-call-backend)
               (lambda (_backend _op _root id callback) (setq requested id answer callback) #'ignore))
              ((symbol-function 'vc-change-show-file)
               (lambda (_root base target file _title) (setq opened (list base target file)))))
      (with-temp-buffer
        (unwind-protect
            (save-window-excursion
              (switch-to-buffer (current-buffer))
              (insert (propertize "First\n" 'romacs-list-id a) (propertize "Second\n" 'romacs-list-id b))
              (goto-char (point-min))
              (setq pane (vc-commit-show root 'Git a nil nil (current-buffer)))
              (vc-commit-tests--retry-after-motion pane answer first)
              (should (equal requested a))
              (with-selected-window (get-buffer-window pane) (funcall answer first nil))
              (vc-commit-show root 'Git b)
              (with-current-buffer pane
                (vc-commit-copy-id)
                (should (equal (current-kill 0) a))
                (should (string-search "aaaaaaa" (vc-commit--header-line)))
                (goto-char (point-min))
                (search-forward "one")
                (vc-commit-open-change)
                (should (equal opened (list "base" a "one")))
                (let ((late answer))
                  (vc-commit-refresh)
                  (should (equal requested a))
                  (funcall late second nil)
                  (should (string-search "First" (buffer-string))))
                (funcall answer first nil)
                (vc-commit-show root 'Git b)
                (funcall answer second nil)
                (should (string-search "Second" (buffer-string)))
                (should (string-search "bbbbbbb" (vc-commit--header-line)))
                (vc-commit-copy-id)
                (should (equal (current-kill 0) b))))
          (when pane (kill-buffer pane)))))))

(ert-deftest vc-commit-failure-and-quit-cannot-retarget-visible-text ()
  (let ((root temporary-file-directory) (reads 0) answer)
    (cl-letf (((symbol-function 'vc-call-backend)
               (lambda (_backend _op _root _id callback) (cl-incf reads) (setq answer callback) #'ignore)))
      (save-window-excursion
        (let ((pane (vc-commit-show root 'Git "abc1234")))
          (unwind-protect
              (progn
                (select-window (get-buffer-window pane))
                (romacs--run-window-change-functions)
                (let ((late answer))
                  (quit-window)
                  (romacs--run-window-change-functions)
                  (switch-to-buffer pane)
                  (should-not vc-commit--reading)
                  (should-not (string-search "Reading commit" (buffer-string)))
                  (should (string-search "abc1234" (vc-commit--header-line)))
                  (romacs--run-window-change-functions)
                  (should (and vc-commit--reading (= reads 2)))
                  (funcall late '(:id "abc1234" :subject "Late") nil)
                  (should-not vc-commit--info))
                (run-hooks 'quit-window-hook)
                (vc-commit-refresh)
                (should vc-commit--reading)
                (funcall answer '(:id "abc1234" :subject "First") nil)
                (vc-commit-show root 'Git "b")
                (funcall answer nil "Missing object")
                (should (string-search "Missing object" (buffer-string)))
                (should-error (vc-commit-copy-id) :type 'user-error)
                (should-error (vc-commit-open-change) :type 'user-error)
                (vc-commit-refresh)
                (funcall answer '(:id "b" :subject "Second") nil)
                (vc-commit-show root 'Git "c")
                (run-hooks 'quit-window-hook)
                (funcall answer '(:id "c" :subject "Late") nil)
                (should (string-search "Second" (buffer-string)))
                (vc-commit-show root 'Git "d"))
            (kill-buffer pane))
          (funcall answer '(:id "d" :subject "Gone") nil)
          (should-not (buffer-live-p pane)))))))

;;;; Real git integration

(defmacro vc-commit-tests--with-repo (&rest body)
  "Run BODY with `root' bound to a temporary git repository."
  (declare (indent 0))
  `(let* ((root (file-name-as-directory (make-temp-file "vc-commit-test-" t)))
          (home (file-name-as-directory (make-temp-file "vc-commit-home-" t)))
          (process-environment
           (append (list (concat "HOME=" home)
                         (concat "GIT_CONFIG_GLOBAL=" (expand-file-name "gitconfig" home))
                         "GIT_CONFIG_NOSYSTEM=1"
                         "GIT_AUTHOR_NAME=Tess Tester"
                         "GIT_AUTHOR_EMAIL=tess@example.com"
                         "GIT_COMMITTER_NAME=Tess Tester"
                         "GIT_COMMITTER_EMAIL=tess@example.com")
                   process-environment)))
     (unwind-protect
         (progn
           (let ((default-directory root))
             (call-process "git" nil nil nil "init" "-q" "-b" "main")
             (call-process "git" nil nil nil "config" "commit.gpgsign" "false"))
           ,@body)
       (delete-directory root t)
       (delete-directory home t))))

(defun vc-commit-tests--commit (root file content message)
  "Write CONTENT to FILE in ROOT, commit with MESSAGE, return full hash."
  (let ((default-directory root))
    (with-temp-file (expand-file-name file root) (insert content))
    (call-process "git" nil nil nil "add" "--" file)
    (call-process "git" nil nil nil "commit" "-q" "-m" message)
    (string-trim (with-output-to-string
                   (call-process "git" nil standard-output nil "rev-parse" "HEAD")))))

(defun vc-commit-tests--wait (pred &optional timeout)
  "Wait until PRED returns non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) (or timeout 10))))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (should (funcall pred))))

(ert-deftest vc-commit-git-counts-the-whole-change-but-only-returns-the-preview ()
  (vc-commit-tests--with-repo
    (let ((default-directory root) preview full)
      (dotimes (i 34)
        (with-temp-file (format "%02d" i) (insert (if (= i 33) "last\nline\n" "line\n"))))
      (should (zerop (call-process "git" nil nil nil "add" ".")))
      (should (zerop (call-process "git" nil nil nil "commit" "-qm" "Many paths")))
      (should (zerop (call-process "git" nil nil nil "config" "log.showRoot" "false")))
      (vc-git-commit-info root "HEAD" (lambda (info err) (should-not err) (setq preview info)))
      (vc-commit-tests--wait (lambda () preview))
      (should (= (plist-get preview :file-count) 34))
      (should (= (plist-get preview :added) 35))
      (should (= (length (plist-get preview :files)) 32))
      (vc-git-change-files root nil "HEAD" (lambda (files err) (should-not err) (setq full files)))
      (vc-commit-tests--wait (lambda () full))
      (should (= (length full) 34))
      (cl-mapc (lambda (a b)
                 (dolist (field '(:file :old :status :added :deleted :binary))
                   (should (equal (plist-get a field) (plist-get b field)))))
               (plist-get preview :files) full))))

(ert-deftest vc-commit-git-peels-annotated-tags-and-ignores-blob-contents ()
  (vc-commit-tests--with-repo
    (let* ((default-directory root)
           (id (vc-commit-tests--commit root "file" (make-string 11 0) "Subject")))
      (should (zerop (call-process "git" nil nil nil "tag" "-a" "release" "-m" "Tag text")))
      (dolist (revision '("release" "HEAD:file"))
        (let (answer)
          (vc-git-commit-info root revision (lambda (info err) (setq answer (cons info err))))
          (vc-commit-tests--wait (lambda () answer))
          (should-not (cdr answer))
          (if (equal revision "release")
              (should (equal id (plist-get (car answer) :id)))
            (should-not (car answer))))))))

(ert-deftest vc-commit-start-failure-replaces-the-previous-commit ()
  (vc-commit-tests--with-repo
    (let* ((id (vc-commit-tests--commit root "file" "one" "First subject"))
           (pane (save-window-excursion (vc-commit-show root 'Git id))))
      (unwind-protect
          (with-current-buffer pane
            (vc-commit-tests--wait (lambda () vc-commit--info))
            (let ((vc-git-program (expand-file-name "missing-git" root)))
              (save-window-excursion (vc-commit-show root 'Git "bbbbbbbbbb")))
            (should (string-search "failed" (vc-commit--header-line)))
            (should (string-search "bbbbbbb" (vc-commit--header-line)))
            (should-not (string-search "First subject" (buffer-string)))
            (should-not vc-commit--pending)
            (should-error (vc-commit-copy-id) :type 'user-error))
        (kill-buffer pane)))))

;; A log shows the commit at point again after each command.
(ert-deftest vc-commit-shown-again-stays-where-it-was-scrolled ()
  (vc-commit-tests--with-repo
    (let* ((id (vc-commit-tests--commit root "a.txt" "one\n"
                                        (concat "long\n\n" (mapconcat #'number-to-string (number-sequence 1 60) "\n"))))
           (buf (vc-commit-show root 'Git id)))
      (unwind-protect
          (let ((window (get-buffer-window buf)) (start nil))
            (vc-commit-tests--wait (lambda () (buffer-local-value 'vc-commit--info buf)))
            (setq start (with-current-buffer buf (goto-char (point-min)) (line-beginning-position 30)))
            (set-window-start window start)
            (vc-commit-show root 'Git id)
            (should (= (window-start window) start))
            ;; A search marks its matches in it.
            (vc-commit-show root 'Git id "^long")
            (with-current-buffer buf
              (should (text-property-search-forward 'face 'vc-commit-match (lambda (v f) (memq v (ensure-list f)))))))
        (kill-buffer buf)))))

(ert-deftest vc-commit-inspector-shows-real-commit-and-opens-change ()
  (vc-commit-tests--with-repo
    (let* ((first (vc-commit-tests--commit root "a.txt" "one\n" "initial"))
           (second (vc-commit-tests--commit root "tab\tb.txt" "two\n"
                                            "fix bug\n\nDetailed reason.\n\nReported-by: debacle\nCloses #42"))
           (buf (save-window-excursion (vc-commit-show root 'Git second "debacle"))))
      (unwind-protect
          (with-current-buffer buf
            (vc-commit-tests--wait (lambda () (and vc-commit--info (null vc-commit--reading))))
            (should (derived-mode-p 'vc-commit-mode))
            (cl-flet ((layout ()
                        (let* ((header (vc-commit--header-line))
                               (id (string-search (vc-change-short second) header)))
                          (list (string-width (substring header 0 id)) (string-width header)))))
              (vc-commit-refresh)
              (let ((reading (layout)))
                (vc-commit-tests--wait (lambda () (not vc-commit--reading)))
                (should (equal reading (layout)))))
            (cl-letf (((symbol-function 'window-width) (lambda () 200)))
              (should (string-search "RET change" (vc-commit--header-line))))
            (should (string-search "fix bug" (buffer-string)))
            (should (string-search "1 file  +1 −0 ■■■■■

Detailed reason." (buffer-string)))
            (should (string-search "Reported-by:" (buffer-string)))
            (should (string-search "debacle" (buffer-string)))
            (should (string-search "b.txt" (buffer-string)))
            (vc-commit-copy-id)
            (should (equal (current-kill 0) second))
            (let ((opened nil))
              (cl-letf (((symbol-function 'vc-change-show)
                         (lambda (r b tgt &optional _title) (setq opened (list r b tgt)))))
                (vc-commit-open-change))
              (should (equal opened (list root first second))))
            (goto-char (point-min))
            (search-forward "b.txt")
            (should (search-forward "+1 −0" (pos-eol) t))
            (let (opened)
              (cl-letf (((symbol-function 'vc-change-show-file)
                         (lambda (r b tgt file &optional _title) (setq opened (list r b tgt file)))))
                (vc-commit-open-change))
              (should (equal opened (list root first second "tab\tb.txt")))))
        (kill-buffer buf)))))

(ert-deftest vc-change-shows-commit-message-for-single-commit-only ()
  (vc-commit-tests--with-repo
    (let* ((first (vc-commit-tests--commit root "a.txt" "one\n" "initial\n\nRoot body.\n\nReported-by: alice"))
           (second (vc-commit-tests--commit root "b.txt" "two\n" "second\n\nSecond body.\n\nReported-by: debacle"))
           (third (vc-commit-tests--commit root "c.txt" "three\n" "third\n\nThird body.")))
      ;; Single commit shows its message and toggles body with `vc-change-toggle-message'.
      (let ((view (save-window-excursion (vc-change-show root first second))))
        (unwind-protect
            (with-current-buffer view
              (vc-commit-tests--wait (lambda () (not (vc-change-busy-p))))
              (should vc-change--commit)
              (should (string-search "Second body." (buffer-string)))
              (should (string-search "Reported-by:" (buffer-string)))
              (vc-change-toggle-message)
              (should-not (string-search "Second body." (buffer-string)))
              (vc-change-toggle-message)
              (should (string-search "Second body." (buffer-string))))
          (kill-buffer view)))
      ;; Root commit (base nil) also shows its message.
      (let ((view (save-window-excursion (vc-change-show root nil first))))
        (unwind-protect
            (with-current-buffer view
              (vc-commit-tests--wait (lambda () (not (vc-change-busy-p))))
              (should (string-search "Root body." (buffer-string)))
              (should (string-search "alice" (buffer-string))))
          (kill-buffer view)))
      ;; Multi-commit range does NOT show a single commit message.
      (let ((view (save-window-excursion (vc-change-show root first third))))
        (unwind-protect
            (with-current-buffer view
              (vc-commit-tests--wait (lambda () (not (vc-change-busy-p))))
              (should-not vc-change--commit)
              (should-not (string-search "Third body." (buffer-string))))
          (kill-buffer view))))))

(provide 'vc-commit-tests)
;;; vc-commit-tests.el ends here
