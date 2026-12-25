;;; vc-region-history-tests.el --- Romacs region and function history  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'vc-git)
(require 'vc-region-history)
(require 'vc-blame)

;;;; Pure line-offset adjustment

(ert-deftest vc-region-history-adjusts-empty-diff ()
  (should (equal (vc-git--adjust-line-range "" 5 10) '(5 . 10)))
  (should (equal (vc-git--adjust-line-range nil 1 1) '(1 . 1))))

(ert-deftest vc-region-history-adjusts-insertions-and-deletions ()
  ;; 2 lines inserted at top of file: working lines 5..8 -> HEAD lines 3..6.
  (should (equal (vc-git--adjust-line-range "@@ -0,0 +1,2 @@\n+a\n+b\n" 5 8) '(3 . 6)))
  ;; Single line deleted at line 5 (git omits `,1'): working line 5 -> HEAD line 6.
  (should (equal (vc-git--adjust-line-range "@@ -5 +4,0 @@\n-old\n" 5 7) '(6 . 8)))
  ;; Working line 4 is before the deletion -> stays 4.
  (should (equal (vc-git--adjust-line-range "@@ -5 +4,0 @@\n-old\n" 2 4) '(2 . 4))))

(ert-deftest vc-region-history-adjusts-multi-hunk-span-accurately ()
  ;; Hunk 1 inserts 2 lines after HEAD line 2 (working lines 3..4).
  ;; Hunk 2 inserts 5 lines after HEAD line 7 (working lines 10..14).
  ;; Selection 5..15 spans Hunk 2: working line 5 = HEAD line 3, working line 15 = HEAD line 8.
  (let ((diff (concat "@@ -2,0 +3,2 @@\n+x\n+y\n"
                      "@@ -7,0 +10,5 @@\n+a\n+b\n+c\n+d\n+e\n")))
    (should (equal (vc-git--adjust-line-range diff 5 15) '(3 . 8)))))

;;;; Pure streaming parser and matcher

(ert-deftest vc-region-history-splits-stream-across-chunks ()
  (let* ((sep vc-git--history-record-sep)
         (rec1 (concat "id1\0id1\0p0\0\0Ann\0ann@x\0" "1000\0first\0body1\0\ndiff --git a/f.el b/f.el\n+++ b/f.el\n@@ -1 +1 @@\n-a\n+b\n"))
         (rec2 (concat "id2\0id2\0\0\0Bob\0bob@x\0" "900\0init\0\0\ndiff --git a/f.el b/f.el\n+++ b/f.el\n@@ -0,0 +1 @@\n+a\n"))
         (stream (concat sep rec1 "\n" sep rec2))
         (cut (/ (length stream) 2)))
    (pcase-let* ((`(,done1 . ,rest1) (vc-git--history-split-stream (substring stream 0 cut)))
                 (`(,done2 . ,rest2) (vc-git--history-split-stream (concat rest1 (substring stream cut)))))
      (should (equal (+ (length done1) (length done2)) 1))
      (let* ((first-rec (car (append done1 done2)))
             (parsed (vc-git--history-parse-record first-rec "fallback.el")))
        (should (equal (plist-get parsed :id) "id1"))
        (should (equal (plist-get parsed :file) "f.el"))
        (should (equal (plist-get parsed :added) 1))
        (should (equal (plist-get parsed :deleted) 1)))
      (should (string-prefix-p sep rest2))
      (let ((parsed2 (vc-git--history-parse-record (substring rest2 (length sep)) "fallback.el")))
        (should (equal (plist-get parsed2 :id) "id2"))
        (should (equal (plist-get parsed2 :added) 1))
        (should (equal (plist-get parsed2 :deleted) 0))))))

(ert-deftest vc-region-history-matches-filter ()
  (let ((commit (list :short "abc1234" :author "Thanos" :subject "Fix room join"
                      :body "Reported-by: debacle" :diff "+  (join-room)")))
    (should (vc-region-history-matches-p commit nil))
    (should (vc-region-history-matches-p commit "debacle"))
    (should (vc-region-history-matches-p commit "join-room"))
    (should-not (vc-region-history-matches-p commit "unrelated"))))

;;;; Real git integration

(defmacro vc-region-history-tests--with-repo (&rest body)
  "Run BODY with `root' bound to a temporary git repository."
  (declare (indent 0))
  `(let* ((root (file-name-as-directory (make-temp-file "vc-rhist-test-" t)))
          (home (file-name-as-directory (make-temp-file "vc-rhist-home-" t)))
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

(defun vc-region-history-tests--commit (root file content message)
  "Write CONTENT to FILE in ROOT, commit with MESSAGE, return hash."
  (let ((default-directory root))
    (with-temp-file (expand-file-name file root) (insert content))
    (call-process "git" nil nil nil "add" "--" file)
    (call-process "git" nil nil nil "commit" "-q" "-m" message)
    (string-trim (with-output-to-string
                   (call-process "git" nil standard-output nil "rev-parse" "HEAD")))))

(defun vc-region-history-tests--settle (buffer)
  "Wait for region history BUFFER to finish streaming."
  (let ((deadline (+ (float-time) 15)))
    (with-current-buffer buffer
      (while (and (not vc-region-history--done) (< (float-time) deadline))
        (accept-process-output nil 0.02))
      (should vc-region-history--done))))

(ert-deftest vc-region-history-streams-folds-filters-and-opens-commits ()
  (vc-region-history-tests--with-repo
    (let* ((c1 (vc-region-history-tests--commit
                root "sample.el"
                "(defun greet (name)\n  (format \"hi %s\" name))\n\n(defun other () 1)\n"
                "add greet"))
           (c2 (vc-region-history-tests--commit
                root "sample.el"
                "(defun greet (name)\n  (format \"hello %s\" name))\n\n(defun other () 1)\n"
                "polish greet\n\nUse full greeting.\n\nReported-by: debacle"))
           (_c3 (vc-region-history-tests--commit
                 root "sample.el"
                 "(defun greet (name)\n  (format \"hello %s\" name))\n\n(defun other () 2)\n"
                 "change other only")))
      (let ((buf (save-window-excursion
                   (vc-region-history-show root 'Git "sample.el" '(:lines 1 . 2)))))
        (unwind-protect
            (progn
              (vc-region-history-tests--settle buf)
              (with-current-buffer buf
                (should (derived-mode-p 'vc-region-history-mode))
                (should-not vc-region-history--error)
                (should (= (length (romacs-sections-roots)) 2))
                (should (string-search "polish greet" (buffer-string)))
                (should (string-search "Reported-by:" (buffer-string)))
                (should (string-search "debacle" (buffer-string)))
                (should (string-search "add greet" (buffer-string)))
                (should-not (string-search "change other only" (buffer-string)))
                ;; Filtering narrows to matching commit.
                (vc-region-history-filter "debacle")
                (should (= (length (romacs-sections-roots)) 1))
                (should (string-search "polish greet" (buffer-string)))
                (should-not (string-search "add greet" (buffer-string)))
                ;; Empty filter restores all commits.
                (vc-region-history-filter "")
                (should (= (length (romacs-sections-roots)) 2))
                ;; Copy id and open full commit in `vc-change-show'.
                (goto-char (romacs-section-start (car (romacs-sections-roots))))
                (vc-region-history-copy-id)
                (should (equal (current-kill 0) c2))
                (let ((opened nil))
                  (cl-letf (((symbol-function 'vc-change-show)
                             (lambda (r b tgt &optional _title) (setq opened (list r b tgt)))))
                    (vc-region-history-show-commit))
                  (should (equal opened (list root c1 c2))))))
          (kill-buffer buf))))))

(ert-deftest vc-region-history-handles-local-edits-above-selection ()
  (vc-region-history-tests--with-repo
    (vc-region-history-tests--commit root "notes.txt" "line1\nline2\ntarget-v1\nline4\n" "init notes")
    (vc-region-history-tests--commit root "notes.txt" "line1\nline2\ntarget-v2\nline4\n" "update target")
    ;; Add 3 uncommitted lines above target-v2 so it moves from line 3 to line 6.
    (with-temp-file (expand-file-name "notes.txt" root)
      (insert "new1\nnew2\nnew3\nline1\nline2\ntarget-v2\nline4\n"))
    (let ((buf (save-window-excursion
                 (vc-region-history-show root 'Git "notes.txt" '(:lines 6 . 6)))))
      (unwind-protect
          (progn
            (vc-region-history-tests--settle buf)
            (with-current-buffer buf
              (should-not vc-region-history--error)
              (should (string-search "update target" (buffer-string)))
              (should (string-search "init notes" (buffer-string)))))
        (kill-buffer buf)))))

(ert-deftest vc-region-history-reads-each-commit-once-as-it-comes ()
  "A filter is matched against the commit that came, not all before it."
  (let ((matched 0) (came nil) (ended nil) (matches (symbol-function 'vc-region-history-matches-p)))
    (cl-letf (((symbol-function 'vc-git-region-history-stream)
               (lambda (_root _file _spec on-commit on-end) (setq came on-commit ended on-end) nil))
              ((symbol-function 'vc-region-history-matches-p)
               (lambda (&rest args) (cl-incf matched) (apply matches args))))
      (let ((view (save-window-excursion (vc-region-history-show temporary-file-directory 'Git "f.el" '(:lines 1 . 1)))))
        (unwind-protect
            (with-current-buffer view
              (vc-region-history-filter "even")
              (dotimes (i 200)
                (funcall came (list :id (format "%040d" i) :short (format "%07d" i) :subject (if (cl-evenp i) "even" "odd"))))
              (funcall ended nil)
              (should (= matched 200))
              (should (string-match-p "^100 of 200 commits$" (buffer-string)))
              ;; Laid out again whole: the same counts.
              (vc-region-history-filter "")
              (should (string-match-p "^200 commits$" (buffer-string)))
              (should (= (length (romacs-sections-roots)) 200)))
          (kill-buffer view))))))

(ert-deftest vc-region-history-visits-the-file-at-a-commit ()
  "Whatever its name, and leaving a blame of that same revision alone."
  (vc-region-history-tests--with-repo
    ;; Git ends the first name at a tab and quotes the second.
    (dolist (file '("Zettel γάμμα.txt" "a \"b\" γ.txt"))
      (let ((old (vc-region-history-tests--commit root file "one\n" "one"))
            (view nil) (blame nil) (shown nil) (again nil))
        (vc-region-history-tests--commit root file "two\n" "two")
        (save-window-excursion
          (unwind-protect
              (cl-flet ((await (done)
                          (let ((deadline (+ (float-time) 15)))
                            (while (and (not (funcall done)) (< (float-time) deadline)) (accept-process-output nil 0.02))
                            (should (funcall done)))))
                (vc-blame-revision root old file)
                (await (lambda () (setq blame (car (match-buffers '(lambda (b _) (buffer-local-value 'vc-blame-mode b)))))))
                (setq view (vc-region-history-show root 'Git file '(:lines 1 . 1)))
                (vc-region-history-tests--settle view)
                (with-current-buffer view
                  (should (equal (mapcar (lambda (s) (plist-get (romacs-section-data s) :file)) (romacs-sections-roots))
                                 (list file file)))
                  (goto-char (point-max))
                  (re-search-backward "^\\+one$")
                  (vc-region-history-visit)
                  (await (lambda () (not (eq (window-buffer) view)))))
                (setq shown (window-buffer))
                (should-not (eq shown blame))
                (should (equal (with-current-buffer shown (buffer-string)) "one\n"))
                (should (buffer-local-value 'vc-blame-mode blame))
                ;; Edited since, it is left alone.
                (with-current-buffer shown (let ((inhibit-read-only t)) (erase-buffer) (insert "mine")))
                (set-window-buffer nil view)
                (with-current-buffer view (vc-region-history-visit))
                (await (lambda () (not (eq (window-buffer) view))))
                (setq again (window-buffer))
                (should (equal (with-current-buffer again (buffer-string)) "one\n"))
                (should (equal (with-current-buffer shown (buffer-string)) "mine")))
            (dolist (buffer (list view blame again)) (when (buffer-live-p buffer) (kill-buffer buffer)))
            (when (buffer-live-p shown)
              (with-current-buffer shown (set-buffer-modified-p nil))
              (kill-buffer shown))))))))

(ert-deftest vc-region-history-tracks-function-history ()
  (vc-region-history-tests--with-repo
    (vc-region-history-tests--commit
     root "lib.c"
     "int alpha(void) {\n    return 1;\n}\n\nint beta(void) {\n    return 10;\n}\n"
     "add alpha and beta")
    (vc-region-history-tests--commit
     root "lib.c"
     "int alpha(void) {\n    return 2;\n}\n\nint beta(void) {\n    return 10;\n}\n"
     "bump alpha")
    (vc-region-history-tests--commit
     root "lib.c"
     "int alpha(void) {\n    return 2;\n}\n\nint beta(void) {\n    return 20;\n}\n"
     "bump beta")
    (let ((buf (save-window-excursion
                 (vc-region-history-show root 'Git "lib.c" '(:function "alpha")))))
      (unwind-protect
          (progn
            (vc-region-history-tests--settle buf)
            (with-current-buffer buf
              (should-not vc-region-history--error)
              (should (string-search "fn alpha" (buffer-string)))
              (should (string-search "bump alpha" (buffer-string)))
              (should-not (string-search "bump beta" (buffer-string)))))
        (kill-buffer buf)))))

(ert-deftest vc-region-history-view-falls-back-when-unsupported ()
  (let ((called nil))
    (with-temp-buffer
      (insert "a\nb\n")
      (cl-letf (((symbol-function 'vc-region-history)
                 (lambda (from to) (interactive "r") (setq called (list from to)))))
        (push-mark (point-min) t t)
        (goto-char (point-max))
        (call-interactively #'vc-region-history-view))
      (should called))))

(provide 'vc-region-history-tests)
;;; vc-region-history-tests.el ends here
