;;; vc-status-tests.el --- Status buffers  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'romacs-mode-menu)
(require 'vc-status)
(require 'vc-git)
(require 'vc-blame)

(defmacro vc-status-tests--with-repo (&rest body)
  "BODY with `root', a repository of one commit (a.txt of ten lines,
b.txt), git configured only there; buffers made are killed after."
  (declare (indent 0))
  `(let* ((scratch (make-temp-file "vc-status-" t))
          (root (file-name-as-directory (expand-file-name "repo" scratch)))
          (process-environment
           (append (list (concat "HOME=" scratch)
                         (concat "GIT_CONFIG_GLOBAL=" (expand-file-name "gitconfig" scratch))
                         "GIT_CONFIG_NOSYSTEM=1")
                   process-environment))
          (delete-by-moving-to-trash nil)
          (transient-mark-mode t)
          (before (buffer-list)))
     (unwind-protect
         (save-window-excursion
           (make-directory root)
           (vc-status-tests--git root "init" "-q" "-b" "main")
           (vc-status-tests--git root "config" "user.name" "t")
           (vc-status-tests--git root "config" "user.email" "t@t")
           (vc-status-tests--git root "config" "commit.gpgsign" "false")
           (vc-status-tests--write root "a.txt" "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n")
           (vc-status-tests--write root "b.txt" "bee\n")
           (vc-status-tests--git root "add" "a.txt" "b.txt")
           (vc-status-tests--git root "commit" "-q" "-m" "one")
           ,@body)
       (dolist (buffer (buffer-list))
         (unless (or (memq buffer before) (not (buffer-live-p buffer)))
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer)))
       (delete-directory scratch t))))

(defun vc-status-tests--git (root &rest args)
  "Run git ARGS in ROOT and return its output."
  (with-temp-buffer
    (let ((default-directory root))
      (should (zerop (apply #'call-process "git" nil t nil args)))
      (buffer-string))))

(defun vc-status-tests--write (root file text)
  "Write TEXT to FILE in ROOT."
  (write-region text nil (expand-file-name file root) nil 'silent))

(defun vc-status-tests--read (root file)
  "FILE's text in ROOT."
  (with-temp-buffer (insert-file-contents (expand-file-name file root)) (buffer-string)))

(defun vc-status-tests--settle (&optional buffer)
  "Wait until the status BUFFER (default this one) has its answers."
  (let ((buffer (or buffer (current-buffer))) (deadline (+ (float-time) 20)))
    (while (and (or (vc-change-busy-p buffer)
                    (vc-status-worktrees-busy-p buffer)
                    (buffer-local-value 'vc-status-worktrees--timer buffer))
                (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (should-not (vc-status-worktrees-busy-p buffer))
    (should-not (buffer-local-value 'vc-status-worktrees--timer buffer))
    (should-not (vc-change-busy-p buffer))))

(defun vc-status-tests--open (root)
  "ROOT's status buffer, its status read."
  (let ((buffer (vc-status root)))
    (vc-status-tests--settle buffer)
    (set-buffer buffer)
    buffer))

(defun vc-status-tests--do (command &optional meanwhile)
  "Run COMMAND here, saying yes, and wait for its refresh; return the
refusal's text, or nil.  MEANWHILE runs before the answer."
  (let ((generation vc-change--generation) (buffer (current-buffer)) (refused nil))
    (cl-letf (((symbol-function 'y-or-n-p)
               (lambda (&rest _)
                 (when meanwhile (funcall meanwhile) (setq generation vc-change--generation))
                 t))
              ((symbol-function 'message)
               (lambda (format &rest args)
                 (let ((text (apply #'format-message format args)))
                   (when (string-prefix-p "Not " text) (setq refused text))))))
      (call-interactively command)
      (let ((deadline (+ (float-time) 20)))
        (while (and (= generation (buffer-local-value 'vc-change--generation buffer)) (not refused)
                    (< (float-time) deadline))
          (accept-process-output nil 0.05))))
    (vc-status-tests--settle buffer)
    refused))

(defun vc-status-tests--section (kind)
  "The top section KIND, or nil."
  (vc-status--find kind))

(defun vc-status-tests--file (kind name)
  "The file NAME's section under section KIND."
  (seq-find (lambda (s) (equal (plist-get (romacs-section-data s) :file) name))
            (romacs-section-children (or (vc-status-tests--section kind) (error "No section %s" kind)))))

(defun vc-status-tests--expand (kind name)
  "Unfold file NAME of section KIND, wait for its patch, and return it."
  (let ((file (vc-status-tests--file kind name)))
    (romacs-sections-expand file)
    (vc-status-tests--settle)
    file))

(defun vc-status-tests--goto-line (file text)
  "Put point on the line TEXT of FILE's patch."
  (goto-char (romacs-section-start file))
  (re-search-forward (concat "^" (regexp-quote text) "$") (romacs-section-end file))
  (forward-line 0))

(defun vc-status-tests--staged (root)
  "The staged diff of ROOT, without its header lines."
  (string-join (seq-filter (lambda (l) (string-match-p "\\`[-+ ]" l))
                           (seq-remove (lambda (l) (string-match-p "\\`\\(---\\|\\+\\+\\+\\) " l))
                                       (split-string (vc-status-tests--git root "diff" "--cached") "\n" t)))
               "\n"))

(ert-deftest vc-status-shows-the-sections ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "a.txt" "1\n2\nthree\n4\n5\n6\n7\n8\n9\n10\n")
    (vc-status-tests--git root "add" "a.txt")
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--write root "c.txt" "sea\n")
    (vc-status-tests--open root)
    (should (derived-mode-p 'vc-status-mode))
    (should (equal (mapcar (lambda (s) (plist-get (romacs-section-data s) :kind)) (romacs-sections-roots))
                   '(untracked unstaged staged recent)))
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p "Head.*main.*[[:xdigit:]]\\{7\\}.*one" text))
      ;; Each heading: an open chevron, the title, its count in a pill, a rule.
      (should (string-match-p "^▾ .*Untracked  1 +$" text))
      (should (string-match-p "^▾ .*Unstaged  1   .*\\+1" text))
      (should (string-match-p "^▾ .*Staged  1   .*\\+1" text))
      (should (string-match-p "^▾ .*Recent commits  1 +$" text))
      (should (string-match-p "c\\.txt" text)))
    (should (equal (plist-get (romacs-section-data (vc-status-tests--file 'staged "a.txt")) :status) 'modified))
    (should (equal (plist-get (romacs-section-data (vc-status-tests--file 'staged "a.txt")) :added) 1))
    ;; A staged file's patch is HEAD's to the index's.
    (vc-status-tests--expand 'staged "a.txt")
    (should (string-match-p "^\\+three$" (buffer-substring-no-properties (point-min) (point-max))))))

(ert-deftest vc-status-stages-and-unstages-files ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--write root "c.txt" "sea\n")
    (vc-status-tests--open root)
    (goto-char (romacs-section-start (vc-status-tests--file 'unstaged "b.txt")))
    (should-not (vc-status-tests--do #'vc-status-stage))
    (should (equal (vc-status-tests--git root "diff" "--cached" "--name-only") "b.txt\n"))
    (should (vc-status-tests--file 'staged "b.txt"))
    (should-not (vc-status-tests--section 'unstaged))
    ;; Untracked: staged as a new file.
    (goto-char (romacs-section-start (vc-status-tests--file 'untracked "c.txt")))
    (should-not (vc-status-tests--do #'vc-status-stage))
    (should (equal (vc-status-tests--git root "diff" "--cached" "--name-only") "b.txt\nc.txt\n"))
    (goto-char (romacs-section-start (vc-status-tests--file 'staged "c.txt")))
    (should-not (vc-status-tests--do #'vc-status-unstage))
    (should (vc-status-tests--file 'untracked "c.txt"))
    (should-not (vc-status-tests--do #'vc-status-unstage-all))
    (should (equal (vc-status-tests--git root "diff" "--cached" "--name-only") ""))
    (should-not (vc-status-tests--do #'vc-status-stage-all))
    (should (equal (vc-status-tests--git root "diff" "--cached" "--name-only") "b.txt\n"))
    ;; With the prefix argument, the untracked files too.
    (let ((current-prefix-arg '(4)))
      (should-not (vc-status-tests--do #'vc-status-stage-all)))
    (should (equal (vc-status-tests--git root "diff" "--cached" "--name-only") "b.txt\nc.txt\n"))))

(ert-deftest vc-status-stages-hunks-and-lines ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "a.txt" "ONE\n2\n3\n4\n5\n6\n7\n8\n9\nTEN\nELEVEN\n")
    (vc-status-tests--open root)
    (let ((file (vc-status-tests--expand 'unstaged "a.txt")))
      (should (= (length (romacs-section-children file))  2))
      ;; The second hunk alone.
      (vc-status-tests--goto-line file "+TEN")
      (should-not (vc-status-tests--do #'vc-status-stage)))
    (should (equal (vc-status-tests--staged root) " 7\n 8\n 9\n-10\n+TEN\n+ELEVEN"))
    ;; Unstage only the line ELEVEN of it, by the region.
    (let ((file (vc-status-tests--expand 'staged "a.txt")))
      (vc-status-tests--goto-line file "+ELEVEN")
      (set-mark (point))
      (forward-line 1)
      (activate-mark)
      (should-not (vc-status-tests--do #'vc-status-unstage)))
    (should (equal (vc-status-tests--staged root) " 7\n 8\n 9\n-10\n+TEN"))
    ;; Stage the region's line of the first hunk: its removed line only.
    (let ((file (vc-status-tests--expand 'unstaged "a.txt")))
      (vc-status-tests--goto-line file "-1")
      (set-mark (point))
      (end-of-line)
      (activate-mark)
      (should-not (vc-status-tests--do #'vc-status-stage)))
    (should (string-prefix-p "-1\n 2\n" (vc-status-tests--staged root)))
    (should (equal (vc-status-tests--read root "a.txt") "ONE\n2\n3\n4\n5\n6\n7\n8\n9\nTEN\nELEVEN\n"))))

;; The change view's polish reaches status through the shared renderer,
;; and staging takes the patch text, never its prefixes or colors.
(ert-deftest vc-status-hunks-colored-and-staged-exactly ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "x.el" "(setq a 1)\n")
    (vc-status-tests--git root "add" "x.el")
    (vc-status-tests--git root "commit" "-q" "-m" "el")
    (vc-status-tests--write root "x.el" "(setq a 1)\n(defun f1 ())\n(defun f2 ())\n")
    (vc-status-tests--open root)
    (let* ((file (vc-status-tests--expand 'unstaged "x.el"))
           (hunk (car (romacs-section-children file)))
           (vc-change-refine nil)
           (job (vc-change--refine-hunk hunk)))
      (while job (setq job (save-excursion (vc-change--syntax-step job))))
      (vc-status-tests--goto-line file "+(defun f1 ())")
      (should (equal (get-text-property (point) 'line-prefix) "    "))
      (should (memq 'font-lock-keyword-face (ensure-list (get-text-property (+ (point) 2) 'face))))
      (set-mark (point))
      (forward-line 1)
      (activate-mark)
      (should-not (vc-status-tests--do #'vc-status-stage)))
    (should (equal (vc-status-tests--staged root) " (setq a 1)\n+(defun f1 ())"))))

;; A git held by a hook (here core.fsmonitor, until released) makes the
;; read slow: the buffer says what it waits on, keeps the last status,
;; and stops on request.
(ert-deftest vc-status-says-when-git-is-slow ()
  (vc-status-tests--with-repo
    (let* ((release (expand-file-name "release" scratch))
           (hook (expand-file-name "fsmonitor-hook" scratch))
           (vc-status-slow-after 0.2))
      (unwind-protect
          (progn
            (write-region (format "#!/bin/sh\nn=0\nwhile [ ! -e '%s' ] && [ $n -lt 400 ]; do sleep 0.05; n=$((n+1)); done\nexit 1\n"
                                  release)
                          nil hook nil 'silent)
            (set-file-modes hook #o755)
            (vc-status-tests--write root "a.txt" "ONE\n2\n3\n4\n5\n6\n7\n8\n9\n10\n")
            (vc-status-tests--open root)
            (should (vc-status-tests--file 'unstaged "a.txt"))
            (vc-status-tests--git root "config" "core.fsmonitor" hook)
            (vc-status-refresh)
            (let ((deadline (+ (float-time) 10)))
              (while (and (not vc-status--slow) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should (vc-change-busy-p))
            (should vc-status--slow)
            (should (equal vc-status--waiting '("git status")))
            (should (string-match-p "Slow: still waiting on git status" (buffer-string)))
            ;; The last status stays shown, and the read stops on request.
            (should (vc-status-tests--file 'unstaged "a.txt"))
            (call-interactively #'vc-status-stop)
            (should-not (vc-change-busy-p))
            (should-not (string-match-p "Slow:" (buffer-string)))
            (should (vc-status-tests--file 'unstaged "a.txt"))
            ;; Released, a read comes as before.
            (write-region "" nil release nil 'silent)
            (vc-status-tests--git root "config" "--unset" "core.fsmonitor")
            (vc-status-refresh)
            (vc-status-tests--settle)
            (should-not vc-status--slow)
            (should (vc-status-tests--file 'unstaged "a.txt")))
        (write-region "" nil release nil 'silent)))))

(ert-deftest vc-status-stopped-before-the-first-read ()
  (vc-status-tests--with-repo
    (let* ((release (expand-file-name "release" scratch))
           (hook (expand-file-name "fsmonitor-hook" scratch)))
      (unwind-protect
          (progn
            (write-region (format "#!/bin/sh\nn=0\nwhile [ ! -e '%s' ] && [ $n -lt 400 ]; do sleep 0.05; n=$((n+1)); done\nexit 1\n"
                                  release)
                          nil hook nil 'silent)
            (set-file-modes hook #o755)
            (vc-status-tests--git root "config" "core.fsmonitor" hook)
            (set-buffer (vc-status root))
            (should (vc-change-busy-p))
            (call-interactively #'vc-status-stop)
            (should-not (vc-change-busy-p))
            (should (string-match-p "Stopped reading the status" (buffer-string)))
            (should-error (call-interactively #'vc-status-stop) :type 'user-error))
        (write-region "" nil release nil 'silent)))))

;; Stopping never kills a write, and stopping the read after one ends
;; the write: the next stage is not refused as busy.
;; A core.fsmonitor hook holding the git whose command line has a word:
;; how a test makes git slow, as a real hook can.
(defmacro vc-status-tests--with-holding-hook (&rest body)
  "BODY in `vc-status-tests--with-repo''s ROOT, its git calling a hook
that holds the git whose command line has the word `hold' names, until
`release' is called; with `held', the word the hook holds now, and
`wait', a function waiting for a predicate to hold, and failing if not."
  (declare (indent 0))
  `(let* ((release-file (expand-file-name "release" scratch))
          (hold-file (expand-file-name "hold" scratch))
          (held-file (expand-file-name "held" scratch))
          (hook (expand-file-name "fsmonitor-hook" scratch)))
     (cl-flet ((hold (word) (write-region word nil hold-file nil 'silent))
               (held () (ignore-errors (string-trim (vc-status-tests--read scratch "held"))))
               (release () (write-region "" nil release-file nil 'silent))
               (wait (pred)
                 (let ((deadline (+ (float-time) 10)))
                   (while (and (not (funcall pred)) (< (float-time) deadline))
                     (accept-process-output nil 0.05)))
                 (should (funcall pred))))
       (unwind-protect
           (progn
             (write-region (format "#!/bin/sh\nword=$(cat '%s' 2>/dev/null)\n[ -n \"$word\" ] && tr '\\0' ' ' < /proc/$PPID/cmdline | grep -qw \"$word\" || exit 1\necho \"$word\" > '%s'\nn=0\nwhile [ ! -e '%s' ] && [ $n -lt 400 ]; do sleep 0.05; n=$((n+1)); done\nexit 1\n"
                                   hold-file held-file release-file)
                           nil hook nil 'silent)
             (set-file-modes hook #o755)
             (vc-status-tests--git root "config" "core.fsmonitor" hook)
             ,@body)
         (release)))))

(ert-deftest vc-status-refresh-that-cannot-start-reads-nothing ()
  "With a read under way: that one is stopped, and the header says so."
  (vc-status-tests--with-repo
    (vc-status-tests--open root)
    (vc-status-tests--with-holding-hook
      (let ((moved (concat (directory-file-name root) "-moved")) (vc-status-slow-after 0.1))
        (hold "status")
        (vc-status-refresh)
        (wait (lambda () (and vc-status--slow (equal (held) "status") (not (vc-status-worktrees-busy-p)))))
        (should (string-suffix-p "...  RET visit · ? keys" header-line-format))
        (rename-file (directory-file-name root) moved)
        (unwind-protect (should-error (vc-status-refresh))
          (rename-file moved (directory-file-name root)))
        (should-not (vc-change-busy-p))
        (should-not (string-search "..." header-line-format))
        (should-not (string-search "Slow:" (buffer-string)))))))

(ert-deftest vc-status-stop-and-the-write-lock ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "a.txt" "ONE\n2\n3\n4\n5\n6\n7\n8\n9\n10\n")
    (vc-status-tests--write root "b.txt" "BEE\n")
    (vc-status-tests--open root)
    (vc-status-tests--with-holding-hook
      (let ((vc-status-slow-after 0.2))
        ;; The read after a stage held: stopping it ends the write.
        (hold "status")
        (goto-char (romacs-section-start (vc-status-tests--file 'unstaged "a.txt")))
        (call-interactively #'vc-status-stage)
        (wait (lambda () (and (eq vc-change--writing 'done) vc-status--slow)))
        (call-interactively #'vc-status-stop)
        (should-not vc-change--writing)
        ;; The read stopped answers from inside its stopper: dropped, no error shown.
        (should-not vc-status--error)
        (should-not (vc-change-busy-p))
        (should (equal (vc-status-tests--git root "diff" "--cached" "--name-only") "a.txt\n"))
        ;; The write itself held: stopping refuses, the write goes on.
        (hold "add")
        (goto-char (romacs-section-start (vc-status-tests--file 'unstaged "b.txt")))
        (call-interactively #'vc-status-stage)
        (wait (lambda () (equal (held) "add")))
        (should (eq vc-change--writing t))
        (should-error (call-interactively #'vc-status-stop) :type 'user-error)
        (should (eq vc-change--writing t))
        (release)
        (wait (lambda () (not (or vc-change--writing (vc-change-busy-p)))))
        (should (equal (vc-status-tests--git root "diff" "--cached" "--name-only") "a.txt\nb.txt\n"))))))

;; A refresh by hand ends a write only once nothing of it runs: with the
;; write's git held, the buffer stays held and a second write is refused.
(ert-deftest vc-status-refresh-keeps-a-running-write ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "a.txt" "ONE\n2\n3\n4\n5\n6\n7\n8\n9\n10\n")
    (vc-status-tests--write root "b.txt" "BEE\n")
    (vc-status-tests--open root)
    (vc-status-tests--with-holding-hook
      (hold "add")
      (goto-char (romacs-section-start (vc-status-tests--file 'unstaged "a.txt")))
      (call-interactively #'vc-status-stage)
      (wait (lambda () (equal (held) "add")))
      (call-interactively #'vc-status-refresh)
      (wait (lambda () (not (vc-change-busy-p))))
      (should (eq vc-change--writing t))
      (goto-char (romacs-section-start (vc-status-tests--file 'unstaged "b.txt")))
      (should-error (call-interactively #'vc-status-stage) :type 'user-error)
      (release)
      (wait (lambda () (not (or vc-change--writing (vc-change-busy-p)))))
      (should (equal (vc-status-tests--git root "diff" "--cached" "--name-only") "a.txt\n"))
      (should-not (vc-status-tests--do #'vc-status-stage))
      (should (equal (vc-status-tests--git root "diff" "--cached" "--name-only") "a.txt\nb.txt\n")))))

;; The slow notice and a stop change the header text only: the sections,
;; an unfolded patch too, stay, and no patch is read again.
(ert-deftest vc-status-slow-notice-in-place ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "a.txt" "ONE\n2\n3\n4\n5\n6\n7\n8\n9\n10\n")
    (vc-status-tests--open root)
    (let* ((file (vc-status-tests--expand 'unstaged "a.txt"))
           (hunk (car (romacs-section-children file)))
           (reads 0)
           (patch (symbol-function 'vc-git-change-patch))
           (patches (symbol-function 'vc-git-change-patches)))
      (should hunk)
      (vc-status-tests--with-holding-hook
        (cl-letf (((symbol-function 'vc-git-change-patch)
                   (lambda (root base target entry callback &optional full)
                     (cl-incf reads) (funcall patch root base target entry callback full)))
                  ((symbol-function 'vc-git-change-patches)
                   (lambda (root base target callback)
                     (cl-incf reads) (funcall patches root base target callback))))
          (let ((vc-status-slow-after 0.2))
            (hold "status")
            (vc-status-refresh)
            (wait (lambda () (and vc-status--slow (equal (held) "status"))))
            (should (string-match-p "\\`.*Slow: still waiting on git status" (buffer-string)))
            (should (eq (vc-status-tests--file 'unstaged "a.txt") file))
            (should (romacs-sections-live-p hunk))
            (call-interactively #'vc-status-stop)
            (should-not (string-match-p "Slow:" (buffer-string)))
            (should (eq (vc-status-tests--file 'unstaged "a.txt") file))
            (should (romacs-sections-live-p hunk))
            (vc-status-tests--goto-line file "+ONE")
            (should (= reads 0))))))))

(ert-deftest vc-status-read-that-cannot-start ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "a.txt" "ONE\n")
    (vc-status-tests--open root)
    (let ((vc-status-slow-after 0.1)
          (before (seq-filter #'process-live-p (process-list)))
          (start (symbol-function 'vc-git--status-part)))
      (cl-letf (((symbol-function 'vc-git--status-part)
                 (lambda (root args &rest rest)
                   (if (member "stash" args) (signal 'file-missing '("Searching for program" "No such file" "git"))
                     (apply start root args rest)))))
        (should-error (vc-status-refresh) :type 'file-missing))
      (should-not (vc-change-busy-p))
      (should-not vc-status--slow-timer)
      (should (equal (seq-filter #'process-live-p (process-list)) before))
      (accept-process-output nil 0.3)
      (should-not vc-status--slow)
      (should-not vc-status--error)
      (vc-status-refresh)
      (vc-status-tests--settle)
      (should (vc-status-tests--section 'unstaged)))))

(ert-deftest vc-status-discards ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "a.txt" "ONE\n2\n3\n4\n5\n6\n7\n8\n9\nTEN\n")
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--write root "c.txt" "sea\n")
    (vc-status-tests--open root)
    ;; A hunk.
    (let ((file (vc-status-tests--expand 'unstaged "a.txt")))
      (vc-status-tests--goto-line file "+TEN")
      (should-not (vc-status-tests--do #'vc-status-discard)))
    (should (equal (vc-status-tests--read root "a.txt") "ONE\n2\n3\n4\n5\n6\n7\n8\n9\n10\n"))
    ;; A file.
    (goto-char (romacs-section-start (vc-status-tests--file 'unstaged "b.txt")))
    (should-not (vc-status-tests--do #'vc-status-discard))
    (should (equal (vc-status-tests--read root "b.txt") "bee\n"))
    ;; An untracked file is deleted.
    (goto-char (romacs-section-start (vc-status-tests--file 'untracked "c.txt")))
    (should-not (vc-status-tests--do #'vc-status-discard))
    (should-not (file-exists-p (expand-file-name "c.txt" root)))
    ;; A staged hunk leaves the index and the file both.
    (vc-status-tests--git root "add" "a.txt")
    (vc-status-tests--do #'vc-status-refresh)
    (let ((file (vc-status-tests--expand 'staged "a.txt")))
      (vc-status-tests--goto-line file "+ONE")
      (should-not (vc-status-tests--do #'vc-status-discard)))
    (should (equal (vc-status-tests--read root "a.txt") "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n"))
    (should (equal (vc-status-tests--git root "status" "--porcelain") ""))))

;; The view shows a file's text as a hunk, and its mode only on its row.
(ert-deftest vc-status-a-whole-files-hunk-goes-with-its-mode ()
  (vc-status-tests--with-repo
    (let ((script (expand-file-name "run.sh" root)) (link (expand-file-name "link" root)))
      (vc-status-tests--write root "run.sh" "#!/bin/sh\n")
      (set-file-modes script #o755)
      (make-symbolic-link "a.txt" link)
      (vc-status-tests--git root "add" "-A")
      (vc-status-tests--git root "commit" "-q" "-m" "two")
      (delete-file script)
      (delete-file link)
      (vc-status-tests--open root)
      (dolist (name '("run.sh" "link"))
        (vc-status-tests--expand 'unstaged name)
        (goto-char (romacs-section-start (car (romacs-section-children (vc-status-tests--file 'unstaged name)))))
        (should-not (vc-status-tests--do #'vc-status-discard)))
      (should (equal (vc-status-tests--git root "status" "--porcelain") ""))
      (should (equal (file-symlink-p link) "a.txt"))
      (should (= (file-modes script) #o755)))))

;; Its text is where it points, not the text of the file there.
(ert-deftest vc-status-discards-the-hunk-of-a-new-link ()
  (vc-status-tests--with-repo
    (make-symbolic-link "a.txt" (expand-file-name "link" root))
    (vc-status-tests--git root "add" "link")
    (vc-status-tests--open root)
    (vc-status-tests--expand 'staged "link")
    (goto-char (romacs-section-start (car (romacs-section-children (vc-status-tests--file 'staged "link")))))
    (should-not (vc-status-tests--do #'vc-status-discard))
    (should (equal (vc-status-tests--git root "status" "--porcelain") ""))
    (should-not (file-symlink-p (expand-file-name "link" root)))))

;; A path names the directory now in its place too, and all that is in it.
(ert-deftest vc-status-discards-no-file-below-the-one-asked-about ()
  (vc-status-tests--with-repo
    (vc-status-tests--git root "rm" "-q" "b.txt")
    (make-directory (expand-file-name "b.txt" root))
    (vc-status-tests--write root "b.txt/new.txt" "work\n")
    (vc-status-tests--git root "add" "-A")
    (vc-status-tests--open root)
    (goto-char (romacs-section-start (vc-status-tests--file 'staged "b.txt")))
    (should (vc-status-tests--do #'vc-status-discard))
    (should (equal (vc-status-tests--read root "b.txt/new.txt") "work\n"))
    (should (equal (vc-status-tests--git root "status" "--porcelain") "D  b.txt\nA  b.txt/new.txt\n"))))

(ert-deftest vc-status-discard-refused-when-the-file-moved-on ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--open root)
    (vc-status-tests--write root "b.txt" "something else entirely\n")
    (goto-char (romacs-section-start (vc-status-tests--file 'unstaged "b.txt")))
    (should-error (vc-status-tests--do #'vc-status-discard) :type 'user-error)
    (should (equal (vc-status-tests--read root "b.txt") "something else entirely\n"))))

(ert-deftest vc-status-shows-conflicts ()
  (vc-status-tests--with-repo
    (vc-status-tests--git root "checkout" "-q" "-b" "other")
    (vc-status-tests--write root "b.txt" "other\n")
    (vc-status-tests--git root "commit" "-q" "-am" "other")
    (vc-status-tests--git root "checkout" "-q" "main")
    (vc-status-tests--write root "b.txt" "main\n")
    (vc-status-tests--git root "commit" "-q" "-am" "main")
    (with-temp-buffer (let ((default-directory root)) (call-process "git" nil t nil "merge" "-q" "other")))
    (vc-status-tests--open root)
    (should (vc-status-tests--file 'conflict "b.txt"))
    (should (string-match-p "Merge in progress" (buffer-substring-no-properties (point-min) (point-max))))
    ;; Its patch shows the markers, against HEAD.
    (vc-status-tests--expand 'conflict "b.txt")
    (should (string-match-p "^\\+<<<<<<< " (buffer-substring-no-properties (point-min) (point-max))))
    ;; Staging it marks it resolved.
    (goto-char (romacs-section-start (vc-status-tests--file 'conflict "b.txt")))
    (should-not (vc-status-tests--do #'vc-status-stage))
    (should-not (vc-status-tests--section 'conflict))))

(defun vc-status-tests--commit-done (status)
  "Wait for the commit STATUS started, ended by its refresh."
  (with-current-buffer status
    (let ((generation vc-change--generation) (deadline (+ (float-time) 20)))
      (while (and (= generation vc-change--generation) (< (float-time) deadline))
        (accept-process-output nil 0.05))
      (vc-status-tests--settle))))

(ert-deftest vc-status-commit-gives-back-the-window-layout ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--git root "add" "b.txt")
    (let ((status (vc-status-tests--open root)))
      (delete-other-windows)
      (switch-to-buffer status)
      (vc-status-commit)
      (let ((message-buffer (current-buffer)))
        (should (cdr (window-list)))
        (insert "two")
        (log-edit-done)
        (vc-status-tests--commit-done status)
        (should-not (buffer-live-p message-buffer)))
      ;; One window, the status buffer, as the commit started from.
      (should (equal (mapcar #'window-buffer (window-list)) (list status))))))

(ert-deftest vc-status-commits-and-amends ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--git root "add" "b.txt")
    (let ((status (vc-status-tests--open root)))
      (vc-status-commit)
      (let ((message-buffer (current-buffer)))
        (should (derived-mode-p 'log-edit-mode))
        ;; The message and the staged change both show.
        (should (get-buffer-window message-buffer))
        (should (get-buffer-window vc-status--commit-view))
        ;; Few staged files: the change beside the message shows them unfolded.
        (vc-status-tests--settle vc-status--commit-view)
        (with-current-buffer vc-status--commit-view
          (should-not (romacs-section-hidden (car (romacs-sections-roots))))
          (should (string-match-p "^\\+hive$" (buffer-substring-no-properties (point-min) (point-max)))))
        (should (string-match-p "C-c C-c commit" (substring-no-properties (vc-status--message-hints))))
        (should (get-buffer (format "*change: staged %s*" (abbreviate-file-name (directory-file-name root)))))
        (insert "two\n\nThe body.")
        (log-edit-done)
        (vc-status-tests--commit-done status)
        (should-not (buffer-live-p message-buffer)))
      (set-buffer status)
      (should (equal (vc-status-tests--git root "log" "-1" "--format=%B") "two\n\nThe body.\n\n"))
      (should-not (vc-status-tests--section 'staged))
      (should (string-match-p "two" (buffer-substring-no-properties (point-min) (point-max))))
      ;; Amend: the message comes prefilled.
      (vc-status-amend)
      (set-buffer (window-buffer (selected-window)))
      (should (derived-mode-p 'log-edit-mode))
      (let ((deadline (+ (float-time) 20)))
        (while (and (= (buffer-size) 0) (< (float-time) deadline)) (accept-process-output nil 0.05)))
      (should (equal (buffer-string) "two\n\nThe body."))
      (goto-char (point-min))
      (insert "Two, amended")
      (delete-region (point) (line-end-position))
      (log-edit-done)
      (vc-status-tests--commit-done status)
      (set-buffer status)
      (should (equal (vc-status-tests--git root "log" "--format=%s") "Two, amended\none\n"))
      ;; Nothing staged: no commit.
      (should-error (vc-status-commit) :type 'user-error))))

(defun vc-status-tests--resized ()
  "Say that the selected window's size changed, as redisplay does."
  (run-hook-with-args 'window-size-change-functions (selected-window)))

(defun vc-status-tests--place (position)
  "What a command run at POSITION acts on, and the column there."
  (let ((section (romacs-sections-at position)))
    (list section (or (null section) (romacs-sections-heading-p section position))
          (save-excursion (goto-char position) (- position (pos-bol))))))

(defmacro vc-status-tests--with-wide-status (&rest body)
  "Run BODY in the only window, showing the status of ROOT: a.txt changed
and LONG, a file of a long name, staged."
  (declare (indent 0))
  `(vc-status-tests--with-repo
     (let ((long (concat (make-string 60 ?d) ".txt")))
       (vc-status-tests--write root "a.txt" "changed\n")
       (vc-status-tests--write root long "new\n")
       (vc-status-tests--git root "add" long)
       (vc-status-tests--git root "commit" "--allow-empty" "-qm" (concat "Subject " (make-string 90 ?s)))
       (vc-status-tests--write root long "newer\n")
       (vc-status-tests--git root "add" long)
       (save-window-excursion
         (vc-status-tests--open root)
         (delete-other-windows)
         ,@body))))

(defun vc-status-tests--widest ()
  "The columns of the widest commit row."
  (apply #'max (mapcar (lambda (row)
                         (save-excursion (goto-char (romacs-section-start row))
                                         (string-width (buffer-substring (point) (pos-eol)))))
                       (romacs-section-children (vc-status-tests--section 'recent)))))

(defun vc-status-tests--check-folded ()
  "Check that the recent commits are folded, each row's every character unseen."
  (let ((recent (vc-status-tests--section 'recent)))
    (should (romacs-section-hidden recent))
    (should-not (text-property-any (romacs-section-body recent) (romacs-section-end recent)
                                   'invisible nil))))

(ert-deftest vc-status-fits-its-windows-in-place ()
  "Split and whole again: its rows fit the narrower window, and folds, an
unfolded patch and the sections stay, nothing read, nothing to undo."
  (vc-status-tests--with-wide-status
    (let* ((patch (vc-status-tests--expand 'unstaged "a.txt"))
           (wide (buffer-substring-no-properties (point-min) (point-max))) (sections (romacs-sections-roots)))
      (romacs-sections-collapse (vc-status-tests--section 'recent))
      (vc-status-tests--goto-line patch "+changed")
      (set-window-point nil (point))
      (cl-letf (((symbol-function 'vc-git-status) (lambda (&rest _) (ert-fail "Read again"))))
        (let ((other (split-window-right)) (undo buffer-undo-list))
          (vc-status-tests--resized)
          (should (<= (vc-status-tests--widest) (window-body-width)))
          (should (looking-at-p "\\+changed$"))
          (should (eq (vc-status-tests--file 'unstaged "a.txt") patch))
          (should (cl-every #'eq (romacs-sections-roots) sections))
          (vc-status-tests--check-folded)
          (let ((tick (buffer-chars-modified-tick)))
            (vc-status-tests--resized)
            (should (= (buffer-chars-modified-tick) tick)))
          (delete-window other)
          (vc-status-tests--resized)
          (vc-status-tests--check-folded)
          (romacs-sections-expand (vc-status-tests--section 'recent))
          (should-not (invisible-p (romacs-section-body (vc-status-tests--section 'recent))))
          (should (equal wide (buffer-substring-no-properties (point-min) (point-max))))
          (should (eq buffer-undo-list undo)))))))

(defun vc-status-tests--counts-columns (&rest files)
  "Where the counts of each of FILES, (KIND NAME), are drawn."
  (jit-lock-fontify-now)
  (mapcar (lambda (file)
            (let ((start (romacs-section-start (apply #'vc-status-tests--file file))))
              (get-text-property (text-property-any start (point-max) 'vc-file-part 'pad) 'display)))
          files))

(ert-deftest vc-status-counts-stand-in-one-column-over-its-sections ()
  "Whatever the window's width, and whatever is folded."
  (vc-status-tests--with-wide-status
    (let ((columns (lambda () (vc-status-tests--counts-columns '(unstaged "a.txt") (list 'staged long)))) shown)
      (dolist (change (list #'ignore #'split-window-right #'split-window-right #'delete-other-windows))
        (funcall change)
        (vc-status-tests--resized)
        (pcase-let ((`(,unstaged ,staged) (funcall columns)))
          (should (eq (car-safe unstaged) 'space))
          (should (equal unstaged staged))
          (push unstaged shown)))
      (should (= (length (delete-dups (copy-sequence shown))) 3))
      (romacs-sections-collapse (vc-status-tests--section 'staged))
      (vc-status-tests--resized)
      (should (equal (car (funcall columns)) (car shown))))))

(ert-deftest vc-status-refreshed-while-hidden-fits-the-window-it-left ()
  "Nothing fits it again when it is shown at the same width: every part of a
draw takes the width that the draw began with."
  (vc-status-tests--with-wide-status
    (with-selected-window (split-window-right) (switch-to-buffer "*scratch*"))
    (vc-status-tests--resized)
    (let* ((view (current-buffer)) (text (buffer-substring-no-properties (point-min) (point-max)))
           (columns (lambda () (vc-status-tests--counts-columns '(unstaged "a.txt") (list 'staged long))))
           (shown (funcall columns)))
      (switch-to-buffer "*scratch*")
      (with-current-buffer view
        (vc-status-refresh)
        (vc-status-tests--settle))
      (switch-to-buffer view)
      (vc-status-tests--resized)
      (should (equal (funcall columns) shown))
      (should (equal (buffer-substring-no-properties (point-min) (point-max)) text)))))

(ert-deftest vc-status-narrowed-fits-all-its-rows ()
  "Those outside the narrowing too, whatever it is to, and it stays."
  (vc-status-tests--with-wide-status
    (let ((columns (lambda () (vc-status-tests--counts-columns '(unstaged "a.txt") (list 'staged long)))) narrow)
      (split-window-right)
      (vc-status-tests--resized)
      (setq narrow (list (funcall columns) (vc-status-tests--widest)))
      (dolist (kind '(staged recent))
        (delete-other-windows)
        (vc-status-tests--resized)
        (should-not (equal (funcall columns) (car narrow)))
        (let ((section (vc-status-tests--section kind)))
          (narrow-to-region (romacs-section-start section) (romacs-section-end section))
          (split-window-right)
          (vc-status-tests--resized)
          (should (= (point-min) (romacs-section-start section)))
          (should (= (point-max) (romacs-section-end section))))
        (widen)
        (should (equal (list (funcall columns) (vc-status-tests--widest)) narrow))))))

(ert-deftest vc-status-fits-its-window-after-a-blame-it-refused ()
  "Blame has nothing of its own to undo there, asked for or turned off."
  (vc-status-tests--with-wide-status
    (should-error (vc-blame-mode 1) :type 'user-error)
    (should-not vc-blame-mode)
    (split-window-right)
    (vc-status-tests--resized)
    (should (<= (vc-status-tests--widest) (window-body-width)))
    (vc-blame-mode -1)
    (delete-other-windows)
    (vc-status-tests--resized)
    (should (> (vc-status-tests--widest) (/ (window-body-width) 2)))))

(ert-deftest vc-status-resized-keeps-what-a-command-acts-on ()
  "Point, the mark and another window's point, in the header or in a row, are
on the same thing and column after a resize: `s' stages what is there."
  (vc-status-tests--with-wide-status
    (let ((other (split-window-right)) (head (+ (point-min) 15))
          (row (+ 12 (romacs-section-start (vc-status-tests--file 'staged long))))
          (commit (+ 9 (romacs-section-start (car (romacs-section-children (vc-status-tests--section 'recent)))))))
      (dolist (places (list (list head row commit) (list row commit head) (list commit head row)))
        (romacs-fit--again)
        (let ((before (mapcar #'vc-status-tests--place places)))
          (pcase-let ((`(,point ,mark ,elsewhere) (mapcar #'copy-marker places)))
            (goto-char point)
            (set-window-point nil point)
            (set-mark (marker-position mark))
            (set-window-point other elsewhere))
          (cl-letf (((symbol-function 'romacs-fit-columns) (lambda () 50))) (romacs-fit--again))
          (should (equal (mapcar #'vc-status-tests--place (list (point) (mark t) (window-point other))) before))
          (should (= (window-point) (point))))))))

(ert-deftest vc-status-fits-again-what-was-not-finished ()
  "A quit midway, or a header drawn between the split and its hook, leaves
rows of the old width: the next resize fits them."
  (vc-status-tests--with-wide-status
    (let ((other (split-window-right)) (render (symbol-function 'vc-status-render-entry)))
      (cl-letf (((symbol-function 'vc-status-render-entry) (lambda (&rest _) (signal 'quit nil))))
        (condition-case nil (vc-status-tests--resized) (quit nil)))
      (should (eq (symbol-function 'vc-status-render-entry) render))
      (vc-status-tests--resized)
      (should (<= (vc-status-tests--widest) (window-body-width)))
      (delete-window other)
      (vc-status-tests--resized)
      (split-window-right)
      (vc-status--show-header)
      (vc-status-tests--resized)
      (should (<= (vc-status-tests--widest) (window-body-width))))))

(ert-deftest vc-status-shows-its-row-at-point-once-drawn-again ()
  "No command follows a refresh, which draws every row anew."
  (vc-status-tests--with-repo
    (vc-status-tests--write root "a.txt" "changed\n")
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--open root)
    (cl-flet ((shown () (and romacs-list--selection-ov (overlay-start romacs-list--selection-ov))))
      (goto-char (romacs-section-start (vc-status-tests--file 'unstaged "b.txt")))
      (vc-status-tests--write root "a.txt" "changed\nmore\n")
      (vc-status-refresh)
      (vc-status-tests--settle)
      (should (eql (shown) (marker-position (romacs-section-start (vc-status-tests--file 'unstaged "b.txt")))))
      ;; A hunk's lines have their own colours.
      (vc-status-tests--goto-line (vc-status-tests--expand 'unstaged "b.txt") "+hive")
      (romacs-list-highlight)
      (should-not (shown)))))

(ert-deftest vc-status-refresh-keeps-folds-and-point ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "a.txt" "ONE\n2\n3\n4\n5\n6\n7\n8\n9\n10\n")
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--write root "c.txt" "sea\n")
    (vc-status-tests--open root)
    (vc-status-tests--expand 'unstaged "b.txt")
    (romacs-sections-collapse (vc-status-tests--section 'untracked))
    (goto-char (romacs-section-start (vc-status-tests--file 'unstaged "a.txt")))
    ;; Staged away, point goes to the file now in its place, still unfolded.
    (should-not (vc-status-tests--do #'vc-status-stage))
    (should (equal (plist-get (romacs-section-data (vc-change-file-section)) :file) "b.txt"))
    (should-not (romacs-section-hidden (vc-status-tests--file 'unstaged "b.txt")))
    (should (string-match-p "^\\+hive$" (buffer-substring-no-properties (point-min) (point-max))))
    (should (romacs-section-hidden (vc-status-tests--section 'untracked)))))

(ert-deftest vc-status-refreshes-when-shown-after-a-save ()
  (vc-status-tests--with-repo
    (let ((status (vc-status-tests--open root))
          (file (find-file-noselect (expand-file-name "b.txt" root))))
      (switch-to-buffer file)
      (should-not (get-buffer-window status))
      (with-current-buffer file (goto-char (point-max)) (insert "hive\n") (save-buffer))
      (should (buffer-local-value 'vc-ops-stale status))
      (should-not (vc-change-busy-p status))
      (switch-to-buffer status)
      ;; What redisplay runs as the buffer shows, from wherever it is.
      (with-current-buffer file
        (with-current-buffer status
          (let ((hook (buffer-local-value 'window-buffer-change-functions status)))
            (with-current-buffer file (mapc (lambda (f) (when (functionp f) (funcall f (get-buffer-window status)))) hook)))))
      (vc-status-tests--settle status)
      (should-not (buffer-local-value 'vc-ops-stale status))
      (with-current-buffer status (should (vc-status-tests--file 'unstaged "b.txt"))))))

(ert-deftest vc-status-or-dir-picks-status ()
  (vc-status-tests--with-repo
    (let ((default-directory root))
      (call-interactively #'vc-status-or-dir))
    (let ((buffer (get-buffer (format "*status: %s*" (abbreviate-file-name (directory-file-name root))))))
      (should (eq (window-buffer (selected-window)) buffer))
      (vc-status-tests--settle buffer))))

(ert-deftest vc-status-stages-hunk-after-hunk ()
  (vc-status-tests--with-repo
    (let ((lines (mapcar #'number-to-string (number-sequence 1 30))))
      (vc-status-tests--write root "a.txt" (mapconcat (lambda (l) (concat l "\n")) lines ""))
      (vc-status-tests--git root "commit" "-q" "-am" "thirty")
      (vc-status-tests--write root "a.txt"
                              (mapconcat (lambda (l) (concat (if (member l '("1" "15" "30")) (concat "X" l) l) "\n"))
                                         lines "")))
    (vc-status-tests--open root)
    (let ((file (vc-status-tests--expand 'unstaged "a.txt")))
      (should (= (length (romacs-section-children file)) 3))
      (goto-char (romacs-section-start (car (romacs-section-children file)))))
    ;; Point lands on the hunk now in the staged one's place: the next.
    (should-not (vc-status-tests--do #'vc-status-stage))
    (should (vc-change-hunk-p (romacs-sections-at)))
    (should-not (vc-status-tests--do #'vc-status-stage))
    (should (equal (vc-status-tests--git root "diff" "--cached" "--numstat") "2\t2\ta.txt\n"))
    (should (equal (vc-status-tests--git root "diff" "--numstat") "1\t1\ta.txt\n"))))

(ert-deftest vc-status-discards-the-region-lines ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "b.txt" "bee\nhive\nhoney\n")
    (vc-status-tests--open root)
    (let ((file (vc-status-tests--expand 'unstaged "b.txt")))
      (vc-status-tests--goto-line file "+honey")
      (set-mark (point))
      (end-of-line)
      (activate-mark)
      (should-not (vc-status-tests--do #'vc-status-discard)))
    (should (equal (vc-status-tests--read root "b.txt") "bee\nhive\n"))))

;; The status is read again while the question waits: what it was asked about
;; is discarded, not what stands in its place.
(ert-deftest vc-status-discards-what-was-asked-about ()
  (vc-status-tests--with-repo
    (cl-flet ((reread () (vc-status-refresh) (vc-status-tests--settle)))
      (vc-status-tests--write root "a.txt" "ONE\n2\n3\n4\n5\n6\n7\n8\n9\nTEN\n")
      (vc-status-tests--write root "b.txt" "bee\nhive\nhoney\n")
      (vc-status-tests--open root)
      (vc-status-tests--goto-line (vc-status-tests--expand 'unstaged "a.txt") "+TEN")
      (should-not (vc-status-tests--do #'vc-status-discard #'reread))
      (should (equal (vc-status-tests--read root "a.txt") "ONE\n2\n3\n4\n5\n6\n7\n8\n9\n10\n"))
      ;; The region's lines alone, though the region is gone.
      (vc-status-tests--goto-line (vc-status-tests--expand 'unstaged "b.txt") "+honey")
      (set-mark (point))
      (end-of-line)
      (activate-mark)
      (should-not (vc-status-tests--do #'vc-status-discard (lambda () (reread) (deactivate-mark))))
      (should (equal (vc-status-tests--read root "b.txt") "bee\nhive\n"))
      ;; Saved again meanwhile: refused, and nothing touched.
      (vc-status-tests--goto-line (vc-status-tests--expand 'unstaged "b.txt") "+hive")
      (should-error (vc-status-tests--do #'vc-status-discard
                                         (lambda () (vc-status-tests--write root "b.txt" "wasp\nhive\n") (reread)))
                    :type 'user-error)
      (should (equal (vc-status-tests--read root "b.txt") "wasp\nhive\n")))))

(defun vc-status-tests--visit-change ()
  "Visit the current row and wait for its change view to finish loading."
  (vc-status-visit)
  (let ((deadline (+ (float-time) 20)))
    (while (and (not (derived-mode-p 'vc-change-mode)) (< (float-time) deadline))
      (accept-process-output nil 0.05)
      (set-buffer (window-buffer (selected-window)))))
  (should (derived-mode-p 'vc-change-mode))
  (vc-status-tests--settle))

(ert-deftest vc-status-commits-rows-open-their-change ()
  (vc-status-tests--with-repo
    ;; A hexadecimal directory name can look like a revision in the status buffer name.
    (let ((clone (expand-file-name "clone-deadbeef" scratch)))
      (vc-status-tests--git scratch "clone" "-q" root clone)
      (setq root (file-name-as-directory clone))
      (vc-status-tests--git root "config" "user.name" "t")
      (vc-status-tests--git root "config" "user.email" "t@t")
      (vc-status-tests--git root "config" "commit.gpgsign" "false")
      (vc-status-tests--write root "b.txt" "local\n")
      (vc-status-tests--git root "commit" "-q" "-am" "local work")
      (vc-status-tests--write root "a.txt" "stashed\n")
      (vc-status-tests--git root "stash" "-q"))
    (vc-status-tests--open root)
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p "Head.*main" text))
      (should (string-match-p "Upstream.*origin/main.*↑1" text))
      (should (string-match-p "stash@{0}" text)))
    (goto-char (romacs-section-start (car (romacs-section-children (vc-status-tests--section 'unpushed)))))
    (vc-status-tests--visit-change)
    (should (equal (mapcar (lambda (s) (plist-get (romacs-section-data s) :file)) (romacs-sections-roots)) '("b.txt")))
    (set-buffer (vc-status root))
    (vc-status-tests--settle)
    (goto-char (romacs-section-start (car (romacs-section-children (vc-status-tests--section 'stashes)))))
    (vc-status-tests--visit-change)
    (should (equal (mapcar (lambda (s) (plist-get (romacs-section-data s) :file)) (romacs-sections-roots)) '("a.txt")))))

;; What a review before a commit goes by.
(ert-deftest vc-status-diffs-show-the-change-as-it-is ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (let* ((status (vc-status-tests--open root))
           (files (lambda (command)
                    (set-buffer status)
                    (funcall command)
                    (set-buffer (window-buffer (selected-window)))
                    (vc-status-tests--settle)
                    (mapcar (lambda (s) (plist-get (romacs-section-data s) :file)) (romacs-sections-roots)))))
      (should (equal (funcall files #'vc-status-diff-unstaged) '("b.txt")))
      (vc-status-tests--write root "a.txt" "1\n")
      (should (equal (funcall files #'vc-status-diff-unstaged) '("a.txt" "b.txt"))))))

(ert-deftest vc-status-stage-takes-no-whole-file-for-a-region ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "new.txt" "1\n2\n3\n")
    (vc-status-tests--open root)
    (vc-status-tests--expand 'untracked "new.txt")
    (goto-char (romacs-section-body (car (romacs-section-children (vc-status-tests--file 'untracked "new.txt")))))
    (push-mark (line-beginning-position 2) t t)
    (should-error (call-interactively #'vc-status-stage) :type 'user-error)
    (should (equal (vc-status-tests--git root "status" "--porcelain") "?? new.txt\n"))))

;; One buffer has every message: what an amend left there is not the next's.
(ert-deftest vc-status-commit-takes-no-message-left-by-an-amend ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--git root "add" "b.txt")
    (let* ((status (vc-status-tests--open root))
           (compose (lambda (command)
                      (set-buffer status)
                      (funcall command)
                      (set-buffer (window-buffer (selected-window)))
                      (let ((deadline (+ (float-time) 1)))
                        (while (and (= (buffer-size) 0) (< (float-time) deadline)) (accept-process-output nil 0.05)))
                      (buffer-string))))
      (should (equal (string-trim (funcall compose #'vc-status-amend)) "one"))
      (should (equal (funcall compose #'vc-status-commit) ""))
      ;; The amend's answer comes once the buffer is the commit's.
      (set-buffer status)
      (vc-status-amend)
      (should (equal (funcall compose #'vc-status-commit) ""))
      (insert "draft")
      (should (equal (funcall compose #'vc-status-amend) "draft")))))

(ert-deftest vc-status-extends-rewords-and-fixes-up ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--git root "add" "b.txt")
    (let ((status (vc-status-tests--open root)))
      (vc-status-extend)
      (vc-status-tests--commit-done status)
      (should (equal (vc-status-tests--git root "log" "--format=%s" "--name-only")
                     "one\n\na.txt\nb.txt\n"))
      (set-buffer status)
      (vc-status-reword)
      (set-buffer (window-buffer (selected-window)))
      (let ((deadline (+ (float-time) 20)))
        (while (and (= (buffer-size) 0) (< (float-time) deadline)) (accept-process-output nil 0.05)))
      (erase-buffer)
      (insert "one, reworded")
      (log-edit-done)
      (vc-status-tests--commit-done status)
      (should (equal (vc-status-tests--git root "log" "--format=%s") "one, reworded\n"))
      (vc-status-tests--write root "b.txt" "bee\n")
      (vc-status-tests--git root "add" "b.txt")
      (set-buffer status)
      (vc-status-tests--do #'vc-status-refresh)
      (vc-status-fixup "HEAD")
      (vc-status-tests--commit-done status)
      (should (equal (vc-status-tests--git root "log" "--format=%s") "fixup! one, reworded\none, reworded\n")))))

;;;; Data safety (review of the first cut)

(ert-deftest vc-status-discard-directory-keeps-ignored-files ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root ".gitignore" "*.env\n")
    (vc-status-tests--git root "add" ".gitignore")
    (vc-status-tests--git root "commit" "-q" "-m" "ignore")
    (make-directory (expand-file-name "scratch/sub" root) t)
    (vc-status-tests--write root "scratch/note.txt" "n\n")
    (vc-status-tests--write root "scratch/sub/x.txt" "x\n")
    (vc-status-tests--write root "scratch/local.env" "SECRET=1\n")
    (vc-status-tests--open root)
    (goto-char (romacs-section-start (vc-status-tests--file 'untracked "scratch/")))
    (let ((asked nil) (generation vc-change--generation))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (setq asked prompt) t)))
        (call-interactively #'vc-status-discard)
        (let ((deadline (+ (float-time) 20)))
          (while (and (= generation vc-change--generation) (< (float-time) deadline))
            (accept-process-output nil 0.05))))
      (vc-status-tests--settle)
      (should (string-match-p "2 untracked files in scratch/" asked)))
    (should (file-exists-p (expand-file-name "scratch/local.env" root)))
    (should-not (file-exists-p (expand-file-name "scratch/note.txt" root)))
    (should-not (file-exists-p (expand-file-name "scratch/sub" root)))))

;; What the user agreed to delete is what was there when asked.

(ert-deftest vc-status-discard-keeps-an-untracked-file-saved-meanwhile ()
  (vc-status-tests--with-repo
    (make-directory (expand-file-name "d" root))
    (dolist (file '("c.txt" "d/a" "d/b")) (vc-status-tests--write root file "old\n"))
    (vc-status-tests--open root)
    (pcase-dolist (`(,row . ,file) '(("c.txt" . "c.txt") ("d/" . "d/b")))
      (goto-char (romacs-section-start (vc-status-tests--file 'untracked row)))
      (should (string-search (concat file " changed")
                             (or (vc-status-tests--do #'vc-status-discard
                                                      (lambda () (vc-status-tests--write root file "newer work\n")))
                                 "deleted")))
      (should (equal (vc-status-tests--read root file) "newer work\n")))
    ;; All of the directory, or none of it.
    (should (file-exists-p (expand-file-name "d/a" root)))))

;; Another file of the same size and time is another file still.

(ert-deftest vc-status-discard-keeps-a-file-put-in-place-meanwhile ()
  (vc-status-tests--with-repo
    (let ((path (expand-file-name "c.txt" root)) (other (expand-file-name "other" scratch)))
      (vc-status-tests--write root "c.txt" "old\n")
      (vc-status-tests--write scratch "other" "new\n")
      (set-file-times other (file-attribute-modification-time (file-attributes path)))
      (vc-status-tests--open root)
      (goto-char (romacs-section-start (vc-status-tests--file 'untracked "c.txt")))
      (should (string-search "c.txt changed"
                             (or (vc-status-tests--do #'vc-status-discard (lambda () (copy-file other path t t)))
                                 "deleted")))
      (should (equal (vc-status-tests--read root "c.txt") "new\n")))))

;; Other names of one file go with it; what is saved meanwhile stops the rest.

(ert-deftest vc-status-discard-stops-at-a-file-saved-while-it-deletes ()
  (vc-status-tests--with-repo
    (make-directory (expand-file-name "d" root))
    (vc-status-tests--write root "d/a" "old\n")
    (add-name-to-file (expand-file-name "d/a" root) (expand-file-name "d/b" root))
    (dolist (file '("d/c" "d/e")) (vc-status-tests--write root file "old\n"))
    (vc-status-tests--open root)
    (goto-char (romacs-section-start (vc-status-tests--file 'untracked "d/")))
    ;; New content under the old size and time, in a file of two names.
    (let* ((path (expand-file-name "d/a" root)) (time (file-attribute-modification-time (file-attributes path))))
      (should (string-search "d/a changed"
                             (or (vc-status-tests--do #'vc-status-discard
                                                      (lambda ()
                                                        (vc-status-tests--write root "d/a" "new\n")
                                                        (set-file-times path time)))
                                 "deleted")))
      (should (equal (vc-status-tests--read root "d/b") "new\n")))
    (goto-char (romacs-section-start (vc-status-tests--file 'untracked "d/")))
    (let ((delete (symbol-function 'delete-file)))
      (cl-letf (((symbol-function 'delete-file)
                 (lambda (&rest args)
                   (apply delete args)
                   (when (string-suffix-p "/d/b" (car args)) (vc-status-tests--write root "d/c" "newer work\n")))))
        (should (string-match-p "d/c changed.*deleted 2 of 4" (or (vc-status-tests--do #'vc-status-discard) "deleted")))))
    (should (equal (directory-files (expand-file-name "d" root) nil "\\`[^.]") '("c" "e")))
    (should (equal (vc-status-tests--read root "d/c") "newer work\n"))))

(ert-deftest vc-status-discard-deletes-nothing-once-a-link-is-in-the-way ()
  (vc-status-tests--with-repo
    (let ((sub (expand-file-name "d/sub" root)) (moved (expand-file-name "moved" scratch)))
      (make-directory sub t)
      (dolist (file '("d/a" "d/sub/b")) (vc-status-tests--write root file "note\n"))
      (vc-status-tests--open root)
      (goto-char (romacs-section-start (vc-status-tests--file 'untracked "d/")))
      (should (string-search "behind a link"
                             (or (vc-status-tests--do #'vc-status-discard
                                                      (lambda () (rename-file sub moved) (make-symbolic-link moved sub)))
                                 "deleted")))
      (dolist (file '("d/a" "d/sub/b")) (should (file-exists-p (expand-file-name file root)))))))

(ert-deftest vc-status-discard-of-a-directory-named-tilde-spares-home ()
  (vc-status-tests--with-repo
    (let* ((home (file-name-as-directory (expand-file-name "home" scratch)))
           (process-environment (cons (concat "HOME=" home) process-environment)))
      (make-directory (concat home "empty") t)
      (make-directory (concat root "~"))
      (dolist (directory (list home (concat root "~/")))
        (write-region "note\n" nil (concat directory "note") nil 'silent))
      ;; Nothing below may reach a real home directory.
      (should (equal (expand-file-name "~/") home))
      (vc-status-tests--open root)
      (goto-char (romacs-section-start (vc-status-tests--file 'untracked "~/")))
      (should-not (vc-status-tests--do #'vc-status-discard))
      (should-not (file-exists-p (concat root "~")))
      (should (file-exists-p (concat home "note")))
      (should (file-directory-p (concat home "empty"))))))

(ert-deftest vc-status-discard-never-follows-a-link-put-in-the-way ()
  (vc-status-tests--with-repo
    (let ((aside (expand-file-name "aside" scratch)))
      (dolist (directory (list aside (expand-file-name "d" root)))
        (make-directory (expand-file-name "empty" directory) t)
        (vc-status-tests--write directory "note" "note\n"))
      (vc-status-tests--open root)
      (goto-char (romacs-section-start (vc-status-tests--file 'untracked "d/")))
      (let ((generation vc-change--generation) (deadline (+ (float-time) 5)))
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (_)
                     (delete-directory (expand-file-name "d" root) t)
                     (make-symbolic-link aside (expand-file-name "d" root))
                     t)))
          (call-interactively #'vc-status-discard)
          (while (and (= generation vc-change--generation) (< (float-time) deadline)) (accept-process-output nil 0.05))))
      (vc-status-tests--settle)
      (should-not vc-change--writing)
      (should (file-exists-p (expand-file-name "note" aside)))
      (should (file-directory-p (expand-file-name "empty" aside))))))

(ert-deftest vc-status-discard-never-follows-a-link-put-for-the-root ()
  (vc-status-tests--with-repo
    (let* ((top (directory-file-name root)) (moved (concat top "-moved")) (aside (expand-file-name "aside" scratch)))
      (make-directory (expand-file-name "d" root))
      (make-directory (expand-file-name "d" aside) t)
      (dolist (file '("note" "d/note"))
        (vc-status-tests--write root file "note\n")
        (vc-status-tests--write aside file "note\n"))
      (vc-status-tests--open root)
      (dolist (row '("note" "d/"))
        (goto-char (romacs-section-start (vc-status-tests--file 'untracked row)))
        (let ((asked nil) (deadline (+ (float-time) 5)))
          (cl-letf (((symbol-function 'y-or-n-p)
                     (lambda (_) (rename-file top moved) (make-symbolic-link aside top) (setq asked t)))
                    ((symbol-function 'vc-change-read-changed) #'ignore))
            (call-interactively #'vc-status-discard)
            (while (and (not asked) (< (float-time) deadline)) (accept-process-output nil 0.05)))
          (should asked))
        (setq vc-change--writing nil)
        (delete-file top)
        (rename-file moved top))
      (dolist (file '("note" "d/note")) (should (file-exists-p (expand-file-name file aside)))))))

(ert-deftest vc-status-discard-sweeps-no-directories-behind-a-link ()
  (vc-status-tests--with-repo
    (let ((aside (expand-file-name "aside" scratch)) (d (expand-file-name "d" root))
          (delete (symbol-function 'delete-file)) (deadline (+ (float-time) 5)))
      (make-directory (expand-file-name "empty" aside) t)
      (make-directory d)
      (vc-status-tests--write d "note" "note\n")
      (vc-status-tests--open root)
      (goto-char (romacs-section-start (vc-status-tests--file 'untracked "d/")))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t))
                ((symbol-function 'delete-file)
                 (lambda (&rest args)
                   (apply delete args)
                   (when (string-suffix-p "/d/note" (car args)) (delete-directory d) (make-symbolic-link aside d))))
                ((symbol-function 'vc-change-read-changed) #'ignore))
        (call-interactively #'vc-status-discard)
        (while (and (not (file-symlink-p d)) (< (float-time) deadline)) (accept-process-output nil 0.05)))
      (should (file-symlink-p d))
      (should (file-directory-p (expand-file-name "empty" aside))))))

(ert-deftest vc-change-path-is-inside-the-repository ()
  (dolist (file '("a.txt" "~" "~/note" "~root/note" "d/~/x"))
    (should (equal (vc-change-path file "/r/") (concat "/r/" file)))))

(ert-deftest vc-status-discard-refused-when-the-index-moved-on ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--open root)
    ;; Another process stages other content; the file on disk is untouched.
    (vc-status-tests--write scratch "other" "staged elsewhere\n")
    (vc-status-tests--git root "update-index" "--cacheinfo"
                          (format "100644,%s,b.txt"
                                  (string-trim (vc-status-tests--git root "hash-object" "-w" (expand-file-name "other" scratch)))))
    (goto-char (romacs-section-start (vc-status-tests--file 'unstaged "b.txt")))
    (should (string-match-p "changed since" (vc-status-tests--do #'vc-status-discard)))
    (should (equal (vc-status-tests--git root "show" ":b.txt") "staged elsewhere\n"))
    (should (equal (vc-status-tests--read root "b.txt") "bee\nhive\n"))))

(ert-deftest vc-status-discard-refused-when-a-deleted-file-was-staged-again ()
  (vc-status-tests--with-repo
    (vc-status-tests--git root "rm" "-q" "b.txt")
    (vc-status-tests--open root)
    (vc-status-tests--write root "b.txt" "precious\n")
    (vc-status-tests--git root "add" "b.txt")
    (goto-char (romacs-section-start (vc-status-tests--file 'staged "b.txt")))
    (should (string-match-p "changed since" (vc-status-tests--do #'vc-status-discard)))
    (should (equal (vc-status-tests--git root "show" ":b.txt") "precious\n"))
    (should (equal (vc-status-tests--read root "b.txt") "precious\n"))
    ;; Deleted as listed: brought back.
    (vc-status-tests--git root "rm" "-qf" "b.txt")
    (vc-status-refresh)
    (vc-status-tests--settle)
    (goto-char (romacs-section-start (vc-status-tests--file 'staged "b.txt")))
    (should-not (vc-status-tests--do #'vc-status-discard))
    (should (equal (vc-status-tests--read root "b.txt") "bee\n"))))

(ert-deftest vc-status-partial-staging-keeps-the-last-newline ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "e.txt" "old")
    (vc-status-tests--git root "add" "e.txt")
    (vc-status-tests--git root "commit" "-q" "-m" "eof")
    (vc-status-tests--write root "e.txt" "old\nnew\n")
    (vc-status-tests--open root)
    (let ((file (vc-status-tests--expand 'unstaged "e.txt")))
      (vc-status-tests--goto-line file "+new")
      (set-mark (point))
      (end-of-line)
      (activate-mark)
      (should-error (call-interactively #'vc-status-stage) :type 'user-error))
    (should (equal (vc-status-tests--git root "diff" "--cached") ""))))

(ert-deftest vc-status-one-write-at-a-time ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "a.txt" "ONE\n2\n3\n4\n5\n6\n7\n8\n9\nTEN\n")
    (vc-status-tests--git root "add" "a.txt")
    (vc-status-tests--open root)
    (let ((file (vc-status-tests--expand 'staged "a.txt")))
      (goto-char (romacs-section-start (car (romacs-section-children file)))))
    (call-interactively #'vc-status-unstage)
    ;; Pressed again before the refresh: refused, never another hunk.
    (should-error (call-interactively #'vc-status-unstage) :type 'user-error)
    (let ((deadline (+ (float-time) 20)))
      (while (and vc-change--writing (< (float-time) deadline)) (accept-process-output nil 0.05)))
    (vc-status-tests--settle)
    (should (string-match-p "TEN" (vc-status-tests--git root "diff" "--cached")))
    (should-not (string-match-p "ONE" (vc-status-tests--git root "diff" "--cached")))))

(ert-deftest vc-status-section-actions-leave-conflicts-alone ()
  (vc-status-tests--with-repo
    (vc-status-tests--git root "checkout" "-q" "-b" "other")
    (vc-status-tests--write root "b.txt" "other\n")
    (vc-status-tests--git root "commit" "-q" "-am" "other")
    (vc-status-tests--git root "checkout" "-q" "main")
    (vc-status-tests--write root "b.txt" "main\n")
    (vc-status-tests--git root "commit" "-q" "-am" "main")
    (with-temp-buffer (let ((default-directory root)) (call-process "git" nil t nil "merge" "-q" "other")))
    (vc-status-tests--write root "a.txt" "changed\n")
    (vc-status-tests--open root)
    (goto-char (romacs-section-start (vc-status-tests--section 'unstaged)))
    (should-not (vc-status-tests--do #'vc-status-stage))
    (should (vc-status-tests--file 'conflict "b.txt"))
    (goto-char (romacs-section-start (vc-status-tests--section 'staged)))
    (should-not (vc-status-tests--do #'vc-status-unstage))
    (should (vc-status-tests--file 'conflict "b.txt"))
    (should (string-match-p "^UU b.txt" (vc-status-tests--git root "status" "--porcelain")))))

(ert-deftest vc-status-reword-refused-when-head-moved ()
  (vc-status-tests--with-repo
    (let ((status (vc-status-tests--open root)))
      (vc-status-reword)
      (set-buffer (window-buffer (selected-window)))
      (let ((deadline (+ (float-time) 20)))
        (while (and (= (buffer-size) 0) (< (float-time) deadline)) (accept-process-output nil 0.05)))
      (vc-status-tests--git root "commit" "-q" "--allow-empty" "-m" "elsewhere")
      (erase-buffer)
      (insert "reworded")
      (cl-letf (((symbol-function 'vc-ops-show-output) (lambda (_root _doing _text))))
        (log-edit-done)
        (vc-status-tests--commit-done status))
      (should (equal (vc-status-tests--git root "log" "--format=%s") "elsewhere\none\n")))))

(ert-deftest vc-status-commit-keeps-a-newer-draft ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--git root "add" "b.txt")
    (let ((status (vc-status-tests--open root)))
      (vc-status-commit)
      (let ((message-buffer (current-buffer)))
        (insert "two")
        (log-edit-done)
        ;; A new draft is written before the commit ends.
        (with-current-buffer message-buffer (erase-buffer) (insert "three, drafting"))
        (vc-status-tests--commit-done status)
        (should (buffer-live-p message-buffer))
        (should (equal (with-current-buffer message-buffer (buffer-string)) "three, drafting"))))))

(ert-deftest vc-status-region-without-changes-refused ()
  (vc-status-tests--with-repo
    (vc-status-tests--write root "b.txt" "bee\nhive\n")
    (vc-status-tests--open root)
    (let* ((file (vc-status-tests--expand 'unstaged "b.txt"))
           (hunk (car (romacs-section-children file))))
      (goto-char (romacs-section-start hunk))
      (set-mark (point))
      (end-of-line)
      (activate-mark)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (should-error (call-interactively #'vc-status-discard) :type 'user-error)))
    (should (equal (vc-status-tests--read root "b.txt") "bee\nhive\n"))))

(ert-deftest vc-status-failed-write-never-stays-busy ()
  (vc-status-tests--with-repo
    (make-directory (expand-file-name "ro" root))
    (vc-status-tests--write root "ro/f.txt" "f\n")
    (vc-status-tests--write root "c.txt" "sea\n")
    (set-file-modes (expand-file-name "ro" root) #o555)
    (unwind-protect
        (progn
          (vc-status-tests--open root)
          (goto-char (romacs-section-start (vc-status-tests--file 'untracked "ro/")))
          (let ((generation vc-change--generation))
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
              (call-interactively #'vc-status-discard)
              (let ((deadline (+ (float-time) 20)))
                (while (and (= generation vc-change--generation) (< (float-time) deadline))
                  (accept-process-output nil 0.05)))))
          (vc-status-tests--settle)
          (should (file-exists-p (expand-file-name "ro/f.txt" root)))
          (should-not vc-change--writing)
          ;; Writable again.
          (goto-char (romacs-section-start (vc-status-tests--file 'untracked "c.txt")))
          (should-not (vc-status-tests--do #'vc-status-stage))
          (should (equal (vc-status-tests--git root "diff" "--cached" "--name-only") "c.txt\n"))
          ;; A write held by hand ends with a refresh asked for by hand.
          (setq vc-change--writing t)
          (call-interactively #'vc-status-refresh)
          (vc-status-tests--settle)
          (should-not vc-change--writing))
      (set-file-modes (expand-file-name "ro" root) #o755))))

(ert-deftest vc-status-commit-that-cannot-start-never-stays-busy ()
  "HEAD was checked by then: the commit starts from that check's sentinel."
  (pcase-dolist (`(,signal . ,said) '(((error "Too many open files") . "Too many open files") ((quit) . "Quit")))
    (vc-status-tests--with-repo
      (vc-status-tests--write root "a.txt" "z\n")
      (vc-status-tests--git root "add" "a.txt")
      (let* ((view (vc-status-tests--open root)) (change vc-change--change) (errors nil)
             (head (string-trim (vc-status-tests--git root "rev-parse" "HEAD")))
             (deadline (+ (float-time) 5)) (make (symbol-function 'make-process)))
        (cl-letf (((symbol-function 'make-process)
                   (lambda (&rest args)
                     (if (member "commit" (plist-get args :command)) (signal (car signal) (cdr signal)) (apply make args)))))
          (vc-change-write "committed"
                           (lambda ()
                             (vc-git-commit root "m"
                                            (vc-change-write-callback
                                             view (lambda (error) (push error errors) (vc-change-applied view change "committed" error)))
                                            :head head :branch "main")))
          (while (and (not errors) (< (float-time) deadline))
            (condition-case nil (accept-process-output nil 0.05) ((error quit) nil))))
        (should (equal errors (list said)))
        (vc-status-tests--settle)
        (should-not vc-change--writing)))))

(ert-deftest vc-status-marks-recompute-only-their-repository ()
  (vc-status-tests--with-repo
    (let* ((here root) (linked (file-name-as-directory (expand-file-name "linked" scratch))) (seen nil)
           (recompute (symbol-function 'vc-status-worktrees--recompute)))
      (vc-status-tests--git root "worktree" "add" "-q" "-b" "linked" linked)
      (vc-status-tests--open here)
      (vc-status-tests--open linked)
      (vc-status-tests--with-repo
        (vc-status-tests--open root)
        (should (vc-status-worktrees-summary))
        (cl-letf (((symbol-function 'vc-status-worktrees--recompute)
                   (lambda () (push default-directory seen) (funcall recompute))))
          (run-hook-with-args 'vc-change-marks-changed-functions (vc-change-marks-file 'Git here))))
      (should (equal (sort seen #'string<) (sort (list here linked) #'string<))))))

(ert-deftest vc-status-reword-beside-a-tag-of-the-branch-name ()
  (vc-status-tests--with-repo
    (vc-status-tests--git root "tag" "main")
    (let ((status (vc-status-tests--open root)))
      (vc-status-reword)
      (set-buffer (window-buffer (selected-window)))
      (let ((deadline (+ (float-time) 20)))
        (while (and (= (buffer-size) 0) (< (float-time) deadline)) (accept-process-output nil 0.05)))
      (erase-buffer)
      (insert "one, reworded")
      (log-edit-done)
      (vc-status-tests--commit-done status)
      (should (equal (vc-status-tests--git root "log" "--format=%s" "refs/heads/main") "one, reworded\n")))))

;;;; The header's refs

(ert-deftest vc-status-a-tag-named-like-the-branch-still-shows ()
  (vc-status-tests--with-repo
    (vc-status-tests--git root "branch" "elsewhere")
    (vc-status-tests--git root "tag" "main")
    (vc-status-tests--open root)
    (goto-char (point-min))
    (let ((head (and (re-search-forward "^Head.*" nil t) (match-string-no-properties 0))))
      ;; The branch is not repeated, the tag is not taken for it.
      (should (= (seq-count (lambda (word) (equal word "main")) (split-string head)) 2))
      (should (string-search "elsewhere" head)))))

(ert-deftest vc-status-header-line-names-its-repository-in-any-window ()
  "A narrower one has the folder's name, which outlives every count and the branch."
  (cl-letf (((symbol-function 'vc-icon) #'ignore) ((symbol-function 'vc-icon-space) (lambda (&rest _) "")))
    (let ((line (vc-status-render-header-line
                 "/srv/harbor/" '(:branch "main" :files ((:file "a" :section conflict :added 6 :deleted 19)))
                 '(:total 1) t)))
      (should (equal (cl-loop while line collect (string-trim (substring-no-properties line))
                              do (setq line (get-text-property 0 'romacs-header-narrower line)))
                     '("* main  +6 −19  1 file  1 conflict  1 worktree  /srv/harbor  ..."
                       "* main  +6 −19  1 conflict  1 worktree  /srv/harbor  ..."
                       "* main  +6 −19  1 conflict  1 worktree  harbor  ..."
                       "* main  +6 −19  1 conflict  harbor  ..."
                       "* main  1 conflict  harbor  ..."
                       "1 conflict  harbor  ..."))))))

(ert-deftest vc-status-header-line-keeps-the-look-of-a-percent-sign ()
  (let* ((line (vc-status-render-header-line "/tmp/a%b/" '(:branch "c%d") nil nil))
         (path (string-search "a%%b" line)) (branch (string-search "c%%d" line)))
    (dolist (at (list path branch))
      (should at)
      (should (get-text-property at 'face line))
      (should (equal (get-text-property at 'face line) (get-text-property (1+ at) 'face line))))))

;;;; Header actions, diffstat, tag, worktrees and project-vc-dir

(ert-deftest vc-status-keeps-actions-in-the-header ()
  (vc-status-tests--with-repo
    (vc-status-tests--git root "tag" "v0.1.0")
    (vc-status-tests--write root "b.txt" "bee\ntwo\n")
    (vc-status-tests--git root "commit" "-q" "-am" "second")
    (vc-status-tests--open root)
    (let ((text (buffer-substring-no-properties (point-min) (point-max)))
          (hl (substring-no-properties header-line-format)))
      ;; What stands there is what is so now: nothing is being read.
      (should (equal header-line-format (vc-status--header-line)))
      (should-not (string-search "..." hl))
      (should (string-match-p "Working tree clean" text))
      (should (string-match-p "Tag.*v0\\.1\\.0  \\+1$" text))
      (should (string-match-p "main.*clean" hl))
      (should-not (string-match-p "c commit\\|s stage\\|toggle hints" text)))))

(ert-deftest vc-status-worktrees-select-prioritizes-agents-and-caps ()
  (let* ((vc-review-owner-functions (list (lambda (path) (and (equal path "/wt/wt-agent") "Agent Alpha"))))
         (worktrees (list '(:path "/repo" :main t :branch "beta" :head "111" :ahead 0 :time 100)
                          '(:path "/wt/wt-old" :branch "old" :head "222" :ahead 0 :time 50)
                          '(:path "/wt/wt-here" :branch "here" :head "777" :ahead 5 :time 300)
                          '(:path "/wt/wt-pruned" :branch "gone" :head "333" :ahead 2 :time 200 :prunable t)
                          '(:path "/wt/wt-feat1" :branch "feat/1" :head "444" :ahead 3 :time 150)
                          '(:path "/wt/wt-feat2" :branch "feat/2" :head "555" :ahead 1 :time 180)
                          '(:path "/wt/wt-agent" :branch "agent/1" :head "666" :ahead 1 :time 120)))
         (summary (vc-status-worktrees-select (vc-status-worktrees--candidates worktrees "/wt/wt-here")
                                              "beta" nil nil 2)))
    (should (= (plist-get summary :agents) 1))
    (should (= (plist-get summary :total) 4))
    (should (= (plist-get summary :more) 2))
    (should (equal (mapcar (lambda (r) (plist-get r :branch)) (plist-get summary :shown))
                   '("agent/1" "feat/2")))
    (should (equal (plist-get (car (plist-get summary :shown)) :owner) "Agent Alpha"))))

(ert-deftest vc-status-shows-and-reviews-agent-worktrees ()
  (vc-status-tests--with-repo
    (let* ((wt-agent (expand-file-name "wt-agent" scratch))
           (wt-dirty (expand-file-name "wt-dirty" scratch))
           (vc-review-owner-functions
            (list (lambda (p)
                    (when (string-prefix-p (file-name-as-directory wt-agent)
                                           (file-name-as-directory p))
                      "Agent Coder")))))
      (vc-status-tests--git root "worktree" "add" "-q" "-b" "agent/1" wt-agent)
      (vc-status-tests--write wt-agent "a.txt" "agent edit\n")
      (vc-status-tests--git wt-agent "commit" "-q" "-am" "agent commit")
      (vc-status-tests--git root "worktree" "add" "-q" "-b" "feat/dirty" wt-dirty)
      (vc-status-tests--write wt-dirty "b.txt" "dirty change\n")
      (let ((status (vc-status-tests--open root)))
        (let* ((section (vc-status-tests--section 'worktrees))
               (rows (and section (romacs-section-children section)))
               (text (buffer-substring-no-properties (point-min) (point-max))))
          (should section)
          (should (>= (length rows) 1))
          (should (string-match-p "Worktrees.*agent" text))
          (should (string-match-p "Agent Coder" text))
          (should (string-match-p "agent/1" text))
          ;; Agent worktree is first; RET opens its review change view.
          (goto-char (romacs-section-start (car rows)))
          (should (equal (plist-get (vc-status-worktrees-at-point) :branch) "agent/1"))
          (vc-status-copy)
          (should (equal (current-kill 0 t) "agent/1"))
          (vc-status-tests--visit-change)
          (should (equal (mapcar (lambda (s) (plist-get (romacs-section-data s) :file)) (romacs-sections-roots))
                         '("a.txt")))
          ;; Opening the linked worktree's status shows its Worktree linked header row.
          (set-buffer status)
          (goto-char (romacs-section-start (car (romacs-section-children (vc-status-tests--section 'worktrees)))))
          (vc-status-open-other)
          (let ((wt-buf (window-buffer (selected-window))))
            (vc-status-tests--settle wt-buf)
            (with-current-buffer wt-buf
              (should (derived-mode-p 'vc-status-mode))
              (should (string-match-p "Worktree.*linked.*Agent Coder"
                                      (buffer-substring-no-properties (point-min) (point-max)))))))))))

;; A review asked for opens when git answers, whatever refreshes meanwhile.

(ert-deftest vc-status-refresh-keeps-the-review-asked-for ()
  (vc-status-tests--with-repo
    (let ((tree (expand-file-name "wt" scratch)) (vc-review-owner-functions nil)
          (answer nil) (stopped 0) (opened nil))
      (vc-status-tests--git root "worktree" "add" "-q" "-b" "work" tree)
      (vc-status-tests--write tree "a.txt" "edit\n")
      (vc-status-tests--git tree "commit" "-q" "-am" "work")
      (cl-letf (((symbol-function 'vc-git-change-merge-base)
                 (lambda (_root _a _b callback)
                   (setq answer callback)
                   ;; As git does, killed: the answer comes from its stopper.
                   (lambda () (cl-incf stopped) (funcall callback nil "git ended: signal 9"))))
                ((symbol-function 'vc-change-show)
                 (lambda (path base target &optional _title)
                   (push (list path base target) opened)
                   (get-buffer-create " *vc-status-tests review*"))))
        (cl-flet ((ask ()
                    (goto-char (romacs-section-start (car (romacs-section-children (vc-status-tests--section 'worktrees)))))
                    (vc-status-visit)))
          (with-current-buffer (vc-status-tests--open root)
            (ask)
            (vc-status-refresh)
            (vc-status-tests--settle)
            (should (= stopped 0))
            (funcall answer "base" nil)
            (should (equal opened (list (list tree "base" (string-trim (vc-status-tests--git tree "rev-parse" "HEAD"))))))
            ;; Another review asked for, then the buffer killed: neither opens the first.
            (ask)
            (ask)
            (should (= stopped 1))
            (kill-buffer)
            (should (= stopped 2)))
          (should (= (length opened) 1)))))))

;; A refresh asks each worktree for its state again; the last answer shows
;; until the new one comes, and no longer.

(defmacro vc-status-tests--with-worktrees (&rest body)
  "BODY in the settled status buffer of `root', beside the clean worktree
`clean' and the worktree `dirty', which has only an uncommitted change."
  (declare (indent 0) (debug t))
  `(vc-status-tests--with-repo
     (let ((clean (expand-file-name "wt-clean" scratch))
           (dirty (expand-file-name "wt-dirty" scratch))
           (vc-review-owner-functions nil))
       (vc-status-tests--git root "worktree" "add" "-q" "-b" "clean" clean)
       (vc-status-tests--git root "worktree" "add" "-q" "-b" "dirty" dirty)
       (vc-status-tests--write dirty "b.txt" "changed\n")
       (vc-status-tests--open root)
       ,@body)))

(defun vc-status-tests--worktree-rows ()
  "The worktree rows this status shows: (BRANCH DIRTY AHEAD BEHIND) each."
  (mapcar (lambda (section)
            (let ((row (plist-get (romacs-section-data section) :worktree)))
              (mapcar (lambda (key) (plist-get row key)) '(:branch :dirty :ahead :behind))))
          (seq-filter (lambda (section) (plist-get (romacs-section-data section) :worktree))
                      (when-let* ((top (vc-status-tests--section 'worktrees))) (romacs-section-children top)))))

(defun vc-status-tests--count (function thunk)
  "How often FUNCTION is called while THUNK runs."
  (let* ((calls 0) (counter (lambda (&rest _) (cl-incf calls))))
    (advice-add function :before counter)
    (unwind-protect (funcall thunk) (advice-remove function counter))
    calls))

(ert-deftest vc-status-refresh-keeps-worktrees-until-asked-again ()
  "With no worktree changed, a refresh draws once and fetches an open patch once."
  (vc-status-tests--with-worktrees
    (vc-status-tests--write root "a.txt" "ONE\n2\n3\n4\n5\n6\n7\n8\n9\n10\n")
    (vc-status-refresh)
    (vc-status-tests--settle)
    (vc-status-tests--expand 'unstaged "a.txt")
    (should (equal (vc-status-tests--worktree-rows) '(("dirty" modified 0 0))))
    (let ((patches 0) (probes 0) (renders 0))
      (setq renders
            (vc-status-tests--count
             'vc-status--render
             (lambda ()
               (setq patches
                     (vc-status-tests--count
                      'vc-git-change-patches
                      (lambda ()
                        (setq probes
                              (vc-status-tests--count
                               'vc-git-review-dirty
                               (lambda () (vc-status-refresh) (vc-status-tests--settle))))))))))
      (should (= probes 2))
      (should (equal (list renders patches) '(1 1))))
    (should (equal (vc-status-tests--worktree-rows) '(("dirty" modified 0 0))))))

(ert-deftest vc-status-refresh-replaces-worktree-answers ()
  "What a worktree said last goes once it answers, fails to, or is gone."
  (vc-status-tests--with-worktrees
    (cl-flet ((refreshed () (vc-status-refresh) (vc-status-tests--settle) (vc-status-tests--worktree-rows)))
      (vc-status-tests--write clean "c.txt" "new\n")
      (vc-status-tests--write dirty "b.txt" "bee\n")
      (should (equal (refreshed) '(("clean" untracked 0 0))))
      (vc-status-tests--git clean "add" "c.txt")
      ;; Git cannot tell, then cannot start: neither leaves the last answer.
      (dolist (fails (list (lambda (_root _worktree callback) (funcall callback 'unknown) nil)
                           (lambda (_root _worktree _callback) (error "No process"))))
        (should (equal (refreshed) '(("clean" modified 0 0))))
        (cl-letf (((symbol-function 'vc-git-review-dirty) fails))
          (should (equal (sort (mapcar #'cadr (refreshed)) #'string<) '(unknown unknown)))))
      (should (equal (refreshed) '(("clean" modified 0 0))))
      (vc-status-tests--git root "worktree" "remove" "--force" clean)
      (should (equal (refreshed) '(("dirty" clean 0 0))))
      (should (equal (hash-table-keys vc-status-worktrees--probes) (list dirty))))))

(ert-deftest vc-status-kept-answers-hide-no-changed-worktree ()
  "Worktrees known to be changed take no other's turn to be asked."
  (vc-status-tests--with-repo
    (let ((vc-status-worktree-limit 3) (vc-review-owner-functions nil) (status nil))
      (cl-flet ((add (name time)
                  (let ((process-environment (cons (format "GIT_COMMITTER_DATE=%d +0000" time) process-environment)))
                    (vc-status-tests--git root "commit" "-q" "--allow-empty" "-m" name))
                  (vc-status-tests--git root "worktree" "add" "-q" "-b" name (expand-file-name name scratch)))
                (change (name) (vc-status-tests--write (expand-file-name name scratch) "b.txt" "changed\n"))
                (shown ()
                  (with-current-buffer status
                    (vc-status-refresh)
                    (vc-status-tests--settle)
                    (mapcar #'car (vc-status-tests--worktree-rows)))))
        (add "w1" 1700000001) (add "w2" 1700000002)
        (change "w1") (change "w2")
        (setq status (vc-status-tests--open root))
        (should (equal (shown) '("w2" "w1")))
        ;; Newer ones come, not the newest of them changed.
        (add "w3" 1700000003) (add "w4" 1700000004)
        (should (equal (shown) '("w2" "w1")))
        (change "w3")
        (should (equal (shown) '("w3" "w2" "w1")))
        ;; As many changed as fit: a newer one still gets in.
        (change "w4")
        (should (equal (shown) '("w4" "w3" "w2")))))))

(ert-deftest vc-status-refresh-replaces-detached-counts ()
  "A detached worktree's counts go once git cannot count, or it has a branch."
  (vc-status-tests--with-worktrees
    (vc-status-tests--git clean "checkout" "-q" "--detach")
    (vc-status-tests--git clean "commit" "-q" "--allow-empty" "-m" "detached")
    (cl-flet ((row () (vc-status-refresh) (vc-status-tests--settle)
                (seq-find (lambda (row) (member (car row) '(nil "back"))) (vc-status-tests--worktree-rows))))
      (should (equal (row) '(nil clean 1 0)))
      (vc-status-tests--write clean "c.txt" "new\n")
      (cl-letf (((symbol-function 'vc-git-review-counts)
                 (lambda (_root _trunk _rev callback) (funcall callback nil) nil)))
        (should (equal (row) '(nil untracked nil nil))))
      (should (equal (row) '(nil untracked 1 0)))
      (vc-status-tests--git clean "checkout" "-q" "-b" "back" "main")
      (should (equal (row) '("back" untracked 0 0))))))

(ert-deftest vc-status-asks-worktrees-a-few-at-once ()
  "However many agents' worktrees there are, `vc-review-probe-limit' are asked at once."
  (vc-status-tests--with-repo
    (let* ((vc-review-probe-limit 4) (asked nil) (owners 0)
           (vc-review-owner-functions (list (lambda (path) (when (string-prefix-p "/w/" path) (cl-incf owners) "Agent"))))
           (work (list :worktrees (cl-loop for i below 30
                                           collect (list :path (format "/w/%02d" i) :branch (format "b%02d" i)
                                                         :head "abc" :ahead 1 :behind 0 :time i)))))
      (cl-letf (((symbol-function 'vc-git-review-work) (lambda (_root _trunk callback) (funcall callback work) nil))
                ((symbol-function 'vc-git-review-dirty)
                 (lambda (_root path callback) (push (cons path callback) asked) nil)))
        (let ((vc-review-trunk "main"))
          (set-buffer (vc-status root))
          (should (= (length asked) 4))
          (funcall (cdr (car asked)) nil)
          (should (= (length asked) 5))
          ;; A refresh starts over; what it left running makes no room.
          (let ((late (cdr (car asked))))
            (setq asked nil)
            (vc-status-refresh)
            (should (= (length asked) 4))
            (funcall late nil)
            (should (= (length asked) 4)))
          (should (vc-status-worktrees-busy-p))
          ;; Each is asked once, one more as one answers.
          (cl-loop for answered from 1 to 30
                   do (funcall (cdr (nth (- (length asked) answered) asked)) 'modified)
                   do (should (= (length asked) (min 30 (+ 4 answered)))))
          (should (= (length (delete-dups (mapcar #'car asked))) 30))
          (vc-status-tests--settle)
          (should (equal (delete-dups (mapcar #'cadr (vc-status-tests--worktree-rows))) '(modified)))
          ;; Whose each is, only a listing asks: two here, however many answers.
          (should (= owners 60)))))))

(ert-deftest vc-status-says-why-listing-worktrees-failed ()
  "A failed listing says why above the last good rows, until one succeeds."
  (vc-status-tests--with-worktrees
    (cl-flet ((refreshed () (vc-status-refresh) (vc-status-tests--settle) (buffer-string)))
      (dolist (fails (list (lambda (_root _trunk callback) (funcall callback '(:error "fatal: no\nluck")) nil)
                           (lambda (&rest _) (error "fatal: no luck"))))
        (cl-letf (((symbol-function 'vc-git-review-work) fails))
          (should (string-search "Listing failed: fatal: no luck" (refreshed)))
          (should (equal (vc-status-tests--worktree-rows) '(("dirty" modified 0 0))))
          ;; Nothing was ever listed: the section still says so.
          (setq vc-status-worktrees--rows nil)
          (should (string-search "Listing failed: fatal: no luck" (refreshed)))
          (should-not (vc-status-tests--worktree-rows))
          ;; Cut in a narrow window, whole again in a wide one.
          (dolist (narrow '(t nil))
            (cl-letf (((symbol-function 'romacs-fit-columns) (lambda () (if narrow 29 100))))
              (romacs-fit--again)
              (should (eq narrow (not (string-search "Listing failed: fatal: no luck" (buffer-string))))))))
        (should-not (string-search "Listing failed" (refreshed)))
        (should (equal (vc-status-tests--worktree-rows) '(("dirty" modified 0 0))))))))

;; Looking up whose each worktree is runs others' Lisp, once git answered.

(ert-deftest vc-status-owner-lookup-that-ends-early-ends-the-listing ()
  (vc-status-tests--with-worktrees
    (let ((rows (vc-status-tests--worktree-rows)) (call (symbol-function 'vc-git-review-work)))
      (should rows)
      (cl-flet ((refresh (look)
                  "Refresh with LOOK for the first owner lookup, git's answer awaited."
                  (let ((ended nil) (deadline (+ (float-time) 20)))
                    (setq-local vc-review-owner-functions
                                (list (lambda (path)
                                        ;; The header asks whose this one is.
                                        (when (string-search "/wt-" path)
                                          (setq vc-review-owner-functions nil)
                                          (funcall look)))))
                    (cl-letf (((symbol-function 'vc-git-review-work)
                               (lambda (root trunk callback)
                                 (funcall call root trunk
                                          (lambda (work)
                                            (condition-case nil (funcall callback work) (quit nil))
                                            (setq ended t))))))
                      (vc-status-refresh)
                      (while (and (not ended) (< (float-time) deadline)) (accept-process-output nil 0.02))
                      (should ended)))))
        (refresh (lambda () (signal 'quit nil)))
        (should-not (vc-status-worktrees-busy-p))
        (should (equal (vc-status-tests--worktree-rows) rows))
        ;; A newer refresh goes on.
        (refresh (lambda () (vc-status-refresh) (signal 'quit nil)))
        (should (vc-status-worktrees-busy-p))
        (vc-status-tests--settle)
        (should (equal (vc-status-tests--worktree-rows) rows))
        (refresh (lambda () (error "No owners")))
        (vc-status-tests--settle)
        (should (string-search "Listing failed: No owners" (buffer-string)))
        (should (equal (vc-status-tests--worktree-rows) rows))))))

(ert-deftest vc-status-says-why-looking-for-the-trunk-failed ()
  (vc-status-tests--with-worktrees
    (cl-letf (((symbol-function 'vc-git-review-trunk)
               (lambda (_root callback) (funcall callback '(:error "fatal: no luck")) nil)))
      (vc-status-refresh)
      (vc-status-tests--settle)
      (should (string-search "Listing failed: fatal: no luck" (buffer-string)))
      (should (equal (vc-status-tests--worktree-rows) '(("dirty" modified 0 0)))))))

(ert-deftest vc-status-quit-listing-worktrees-is-a-quit ()
  "A quit as the listing starts goes on, and leaves nothing waited for."
  (vc-status-tests--with-worktrees
    (cl-letf (((symbol-function 'vc-git-review-trunk) (lambda (&rest _) (signal 'quit nil))))
      (should (eq (condition-case nil (vc-status-worktrees-refresh #'ignore) (quit 'quit)) 'quit)))
    (should-not (vc-status-worktrees-busy-p))
    (should-not (plist-get (vc-status-worktrees-summary) :error))))

(ert-deftest vc-status-refresh-from-a-worktree-change-replaces-it ()
  "When showing a listing refreshes, only the newer listing's rows are asked."
  (vc-status-tests--with-worktrees
    (cl-flet ((work (path) (list :worktrees (list (list :path path :branch "b" :head "abc" :ahead 1 :behind 0)))))
      (dolist (first (list (lambda (callback) (funcall callback (work "/w/old")) nil)
                           (lambda (_callback) (error "No process"))
                           (lambda (callback) (funcall callback (work "/w/old")) (error "No process"))))
        (let ((vc-review-trunk "main") (listings 0) (asked nil) (nested nil))
          (cl-letf (((symbol-function 'vc-git-review-work)
                     (lambda (_root _trunk callback)
                       (if (= (cl-incf listings) 1) (funcall first callback)
                         (funcall callback (work "/w/new")) nil)))
                    ((symbol-function 'vc-git-review-dirty)
                     (lambda (_root path callback) (push (cons path callback) asked) nil)))
            (vc-status-worktrees-refresh
             (lambda () (unless nested (setq nested t) (vc-status-worktrees-refresh #'ignore))))
            (should (= listings 2))
            (should (equal (mapcar #'car asked) '("/w/new")))
            (should-not (plist-get (vc-status-worktrees-summary) :error))
            (funcall (cdar asked) 'modified)
            (vc-status-tests--settle)
            (should (equal (hash-table-keys vc-status-worktrees--probes) '("/w/new")))))))))

(ert-deftest vc-status-refresh-during-the-trunk-lookup-replaces-it ()
  "When looking the trunk up refreshes, only the newer refresh lists and asks."
  (vc-status-tests--with-worktrees
    (let* ((vc-review-trunk "main") (status (current-buffer)) (listings 0) (asked nil) (nested nil)
           (hack-local-variables-hook
            (list (lambda ()
                    (unless nested
                      (setq nested t)
                      (with-current-buffer status (vc-status-worktrees-refresh #'ignore)))))))
      (cl-letf (((symbol-function 'vc-git-review-work)
                 (lambda (_root _trunk callback)
                   (cl-incf listings)
                   (funcall callback '(:worktrees ((:path "/w/new" :branch "b" :head "abc" :ahead 1 :behind 0))))
                   nil))
                ((symbol-function 'vc-git-review-dirty)
                 (lambda (_root path callback) (push (cons path callback) asked) nil)))
        (vc-status-worktrees-refresh #'ignore)
        (should nested)
        (should (= listings 1))
        (should (equal (mapcar #'car asked) '("/w/new")))
        (funcall (cdar asked) 'modified)
        (vc-status-tests--settle)))))

(ert-deftest vc-status-trunk-set-in-the-buffer-wins ()
  "A trunk local to the status buffer wins over a directory's and the option."
  (vc-status-tests--with-repo
    (let ((vc-review-trunk "option"))
      (dolist (branch '("dev" "dir" "option")) (vc-status-tests--git root "branch" branch))
      ;; Its mode's directory-local variables.
      (vc-status-tests--write root ".dir-locals.el" "((vc-status-mode . ((vc-review-trunk . \"dev\"))))\n")
      (vc-status-tests--open root)
      (should (equal vc-status-worktrees--trunk "dev"))
      (vc-status-tests--write root ".dir-locals.el" "((nil . ((vc-review-trunk . \"dir\"))))\n")
      (cl-flet ((trunk () (vc-status-refresh) (vc-status-tests--settle) vc-status-worktrees--trunk))
        (setq-local vc-review-trunk "main")
        (should (equal (trunk) "main"))
        (kill-local-variable 'vc-review-trunk)
        (should (equal (trunk) "dir"))
        (delete-file (expand-file-name ".dir-locals.el" root))
        (should (equal (trunk) "option"))))))

(ert-deftest vc-status-failed-listing-keeps-the-trunk-of-its-rows ()
  "The rows a failed listing leaves still go with the trunk they were counted against."
  (vc-status-tests--with-worktrees
    (should (equal vc-status-worktrees--trunk "main"))
    (setq-local vc-review-trunk "missing")
    (vc-status-refresh)
    (vc-status-tests--settle)
    (should (plist-get (vc-status-worktrees-summary) :error))
    (should (equal (vc-status-tests--worktree-rows) '(("dirty" modified 0 0))))
    (should (equal vc-status-worktrees--trunk "main"))
    (vc-status-tests--git root "branch" "missing")
    (vc-status-refresh)
    (vc-status-tests--settle)
    (should (equal vc-status-worktrees--trunk "missing"))))

(ert-deftest vc-status-commit-refreshes-worktrees ()
  "A commit on the trunk moves the worktrees' behind counts."
  (vc-status-tests--with-worktrees
    (vc-status-tests--write root "a.txt" "ONE\n")
    (vc-status-tests--git root "add" "a.txt")
    (vc-status-refresh)
    (vc-status-tests--settle)
    (let ((status (current-buffer)))
      (vc-status-commit)
      (goto-char (point-min))
      (insert "Two")
      (log-edit-done)
      (vc-status-tests--commit-done status)
      (set-buffer status)
      (should (equal (vc-status-tests--worktree-rows) '(("dirty" modified 0 1)))))))

(ert-deftest vc-status-project-vc-dir-opens-status ()
  (require 'project)
  (vc-status-tests--with-repo
    (let ((default-directory root)
          (project-list-file (expand-file-name "projects.eld" scratch)))
      (project-vc-dir)
      (let ((buf (window-buffer (selected-window))))
        (vc-status-tests--settle buf)
        (should (eq (buffer-local-value 'major-mode buf) 'vc-status-mode))))))

(ert-deftest vc-status-header-line-caches-tree-summary-and-keeps-live-state ()
  (with-temp-buffer
    (vc-status-mode)
    (setq vc-change--change (vc-change--make :root "/tmp/vc-status-cache/" :backend-name 'Git))
    (setq vc-status--reading t)
    (should (string-search "..." (vc-status--header-line)))
    (let* ((orig (symbol-function 'vc-status-render-tree-summary-data))
           (calls 0)
           (data (list :branch "main" :oid "abc1234"
                       :files (list (list :section 'staged :file "a.el" :added 3 :deleted 1)
                                    (list :section 'unstaged :file "a.el" :added 2 :deleted 0)
                                    (list :section 'conflict :file "b.el" :added 0 :deleted 4))))
           (expected (vc-status-render-header-line (vc-status--root) data nil nil nil (vc-status--hint-forms t))))
      (cl-letf (((symbol-function 'vc-change-fingerprint) (lambda (entry _root) entry))
                ((symbol-function 'vc-status-render-tree-summary-data)
                 (lambda (d) (setq calls (1+ calls)) (funcall orig d))))
        (vc-status--arrived (list nil nil nil nil nil) data nil)
        (let ((first (vc-status--header-line)))
          (should (equal-including-properties first expected))
          (setq vc-status--reading t vc-status-worktrees--loading t)
          (should (equal-including-properties first (vc-status--header-line)))
          (should (= calls 1))
          (should (string-match-p "\\+5 −5  2 files  1 conflict" (substring-no-properties first))))
        (setq vc-status--reading nil vc-status-worktrees--summary (list :total 3 :agents 1))
        (let ((live (substring-no-properties (vc-status--header-line))))
          (should (= calls 1))
          (should (string-match-p "1 agent  3 worktrees" live))
          (should (string-suffix-p "vc-status-cache  RET visit · s stage · ? keys" live)))))))

(ert-deftest vc-status-every-view-shows-icons-as-the-options-say ()
  "A glyph, else the role's symbol or ASCII character; nothing with them off."
  (require 'vc-review)
  (require 'vc-log-graph)
  (require 'vc-region-history)
  (let* ((row '(:kind worktree :path "/w/new" :branch "b" :ahead 1 :behind 0 :time 0 :now 7200 :subject "s" :dirty modified))
         (views
          (list (cons 'worktree (lambda () (vc-status-render-worktree row 7200 100)))
                (cons 'worktree (lambda () (vc-review--head row 'worktree)))
                (cons 'worktree (lambda () (vc-review--header)))
                (cons 'commit (lambda () (vc-commit--header-line)))
                (cons 'commit (lambda () (vc-log-graph--header)))
                (cons 'commit (lambda () (vc-region-history--header "f" '(:function "g") 1 1 t nil nil)))
                (cons 'branch (lambda () (vc-change--header)))
                (cons 'check (lambda () (vc-change--file-heading (list :file "f" :status 'modified :added 1 :deleted 0 :rows (vc-file-rows nil))))))))
    (cl-letf (((symbol-function 'romacs-icons-font-p) (lambda () t))
              ((symbol-function 'vc-change--reviewed-p) (lambda (_) t)))
      (pcase-dolist (`(,mode ,surfaces ,source ,ascii ,shown)
                     '((t (vc) romacs nil 1) (t (vc) text nil 2) (t (vc) romacs t 3)
                       (nil (vc) romacs nil nil) (t (dired) romacs nil nil)))
        (let ((romacs-icons-mode mode) (romacs-icons-surfaces surfaces)
              (romacs-icons-source source) (romacs-icons-ascii ascii))
          (cl-loop for (role . draw) in views for n from 0
                   do (with-temp-buffer
                        (setq vc-change--change (vc-change--make :root "/w" :backend-name 'Git :base "HEAD" :target :worktree))
                        (let* ((entry (assq role romacs-icons-alist)) (text (funcall draw))
                               (signs (mapcar (lambda (sign) (if (characterp sign) (string sign) sign)) (cdr entry)))
                               (sign (and shown (nth (1- shown) signs))))
                          (if shown (should (string-search sign text))
                            (should (equal (list n (cl-some (lambda (sign) (string-search sign text)) (seq-take signs 2)))
                                           (list n nil))))))))))))

(ert-deftest vc-status-header-line-tracks-snapshot-icons-and-mutations ()
  (with-temp-buffer
    (vc-status-mode)
    (setq vc-change--change (vc-change--make :root "/tmp/vc-status-cache/" :backend-name 'Git))
    (let* ((orig (symbol-function 'vc-status-render-tree-summary-data))
           (calls 0)
           (dirty (list :branch "main" :oid "abc1234"
                        :files (list (list :section 'unstaged :file "a.el" :added 1 :deleted 2)))))
      (cl-letf (((symbol-function 'vc-change-fingerprint) (lambda (entry _root) entry))
                ((symbol-function 'vc-status-render-tree-summary-data)
                 (lambda (d) (setq calls (1+ calls)) (funcall orig d))))
        (vc-status--arrived (list nil nil nil nil nil) dirty nil)
        (vc-status--arrived (list nil nil nil nil nil) nil "temporary failure")
        (should (= calls 1))
        (should (string-match-p "1 file" (substring-no-properties (vc-status--header-line))))
        (vc-status--arrived (list nil nil nil nil nil) (list :branch "main" :oid "abc1234" :files nil) nil)
        (should (= calls 2))
        (cl-letf (((symbol-function 'vc-icon-space)
                   (lambda (role face) (if (eq role 'check) (propertize "I " 'face face) ""))))
          (let ((with-icon (vc-status--header-line)))
            (should (= calls 2))
            (should (string-match-p "I clean" (substring-no-properties with-icon)))
            (should (eq (get-text-property (string-match "I clean" with-icon) 'face with-icon)
                        'vc-status-clean))))
        (cl-letf (((symbol-function 'vc-icon-space) (lambda (_role _face) "")))
          (let ((no-icon (vc-status--header-line)))
            (should (= calls 2))
            (should-not (string-match-p "I clean" (substring-no-properties no-icon)))
            (should (string-match-p "clean" (substring-no-properties no-icon)))))
        (plist-put vc-status--data :files (list (list :section 'unstaged :file "c.el" :added 1 :deleted 0)))
        (let ((mutated (substring-no-properties (vc-status--header-line))))
          (should (= calls 3))
          (should (string-match-p "\\+1 −0  1 file" mutated)))))))

;;;; What a commit's hooks run with

(ert-deftest vc-status-a-commit-s-hook-may-use-pathspec-patterns ()
  "A query's git takes paths literally; a hook that inherited it would refuse."
  (vc-status-tests--with-repo
    (let ((hook (expand-file-name ".git/hooks/pre-commit" root)) (done nil) (deadline (+ (float-time) 20)))
      (make-directory (file-name-directory hook) t)
      (write-region "#!/bin/sh\ntest -n \"$(git diff --cached --name-only -- '*.txt')\" || { echo none matched >&2; exit 1; }\n"
                    nil hook nil 'silent)
      (set-file-modes hook #o755)
      (vc-status-tests--write root "b.txt" "wasp\n")
      (vc-status-tests--git root "add" "b.txt")
      (vc-git-commit root "two" (lambda (error) (setq done (list error))))
      (while (and (not done) (< (float-time) deadline)) (accept-process-output nil 0.05))
      (should (equal done '(nil))))))

(provide 'vc-status-tests)
;;; vc-status-tests.el ends here
