;;; vc-desktop-tests.el --- Status, change and log views across a restart  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-desktop-view)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'vc-status-tests)
  (require 'vc-log-graph-tests))

(defmacro vc-desktop-tests--with-repo (&rest body)
  "BODY with `root', the repository of `vc-status-tests--with-repo', and
a session with nothing to activate."
  (declare (indent 0) (debug t))
  `(let ((warm-restart-activate-functions nil))
     (vc-status-tests--with-repo
       (delete-other-windows)
       ,@body)))

(defun vc-desktop-tests--record (buffer)
  "BUFFER's session record."
  (let ((entry (seq-find (lambda (item) (eq buffer (plist-get item :buffer)))
                         (plist-get (warm-restart-plan) :buffers))))
    (should (eq (plist-get entry :strategy) 'handler))
    (warm-restart--record entry (list 0))))

(defmacro vc-desktop-tests--starting (count &rest body)
  "BODY, which starts COUNT processes, or some when COUNT is t."
  (declare (indent 1) (debug t))
  `(let* ((started 0)
          (count-one (lambda (&rest _) (cl-incf started))))
     (dolist (fn '(make-process call-process process-file start-process)) (advice-add fn :before count-one))
     (unwind-protect (progn ,@body)
       (dolist (fn '(make-process call-process process-file start-process)) (advice-remove fn count-one)))
     (if (eq ,count t) (should (> started 0)) (should (= started ,count)))))

(defun vc-desktop-tests--restart (buffer)
  "Save BUFFER, kill it, and return it restored and unseen, no process run
for it by what happens in its repository."
  (let ((record (vc-desktop-tests--record buffer)) (buffers (make-hash-table :test #'equal)) (restored nil)
        (root (buffer-local-value 'default-directory buffer)))
    (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
    (kill-buffer buffer)
    (vc-desktop-tests--starting 0
      (should-not (warm-restart--restore-one record nil buffers))
      (should-not (warm-restart--activate))
      (setq restored (gethash (plist-get record :id) buffers))
      (vc-desktop-tests--events root)
      (accept-process-output nil 0.02))
    ;; Nor is it read twice when shown: it has nothing that could be stale.
    (should-not (buffer-local-value 'vc-ops-stale restored))
    (should (eq (buffer-local-value 'major-mode restored) (plist-get record :mode)))
    (should (equal (buffer-local-value 'default-directory restored) root))
    (should (equal (plist-get (vc-desktop-tests--record restored) :misc) (plist-get record :misc)))
    restored))

(defun vc-desktop-tests--events (root)
  "What views of ROOT's repository hear: an operation ended, reviewed marks
changed, a file was saved, the mode lines are drawn."
  (run-hook-with-args 'vc-ops-changed-functions root)
  (run-hook-with-args 'vc-change-marks-changed-functions "marks")
  (with-temp-buffer
    (setq buffer-file-name (expand-file-name "a.txt" root))
    (run-hooks 'after-save-hook)
    (set-buffer-modified-p nil)
    (setq buffer-file-name nil))
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer (format-mode-line header-line-format))))

(defun vc-desktop-tests--show (buffer)
  "Show BUFFER in the selected window, as redisplay notices it."
  (set-window-buffer (selected-window) buffer)
  (set-buffer buffer)
  (romacs--run-window-change-functions))

(defun vc-desktop-tests--line ()
  "The line the selected window's point is on, which is the buffer's."
  (should (= (point) (window-point)))
  (buffer-substring-no-properties (pos-bol) (pos-eol)))

(defun vc-desktop-tests--explained (buffer text)
  "Check BUFFER explains TEXT, names the key that tries again, and still
has what it was restored from."
  (with-current-buffer buffer
    (should (string-search text (buffer-string)))
    (should (string-match "^\\(.\\) tries again\\." (buffer-string)))
    (should (eq (key-binding (match-string-no-properties 1 (buffer-string))) (key-binding "g")))
    (should (romacs-desktop-view-save nil))
    (should (stringp (format-mode-line header-line-format)))))

(defun vc-desktop-tests--goto (text)
  "Move to the line of TEXT, in the window too."
  (goto-char (point-min))
  (should (search-forward text nil t))
  (romacs-desktop-view-goto (pos-bol)))

;;;; Status

(defun vc-desktop-tests--status (root)
  "ROOT's status, shown, with edits in a.txt and b.txt and c.txt untracked."
  (vc-status-tests--write root "a.txt" "1\n2\nthree\n4\n5\n6\n7\n8\n9\nten\n")
  (vc-status-tests--write root "b.txt" "bees\n")
  (vc-status-tests--write root "c.txt" "sea\n")
  (vc-status-tests--open root))

(ert-deftest vc-desktop-status-keeps-its-folds-and-file ()
  (vc-desktop-tests--with-repo
    (vc-desktop-tests--status root)
    (romacs-sections-collapse (vc-status--find 'untracked))
    (vc-desktop-tests--goto "b.txt")
    (let* ((line (vc-desktop-tests--line))
           (buffer (vc-desktop-tests--restart (current-buffer))))
      (vc-desktop-tests--starting t (vc-desktop-tests--show buffer))
      (vc-status-tests--settle buffer)
      (should (equal (vc-desktop-tests--line) line))
      (should (romacs-section-hidden (vc-status--find 'untracked)))
      (should-not (romacs-section-hidden (vc-status--find 'unstaged)))
      (should-not (romacs-desktop-view-recipe))
      (should (equal (vc-status--root) root))
      ;; Read: it follows its repository again.
      (vc-status-tests--write root "d.txt" "dee\n")
      (run-hook-with-args 'vc-ops-changed-functions (vc-ops-repository root))
      (vc-status-tests--settle buffer)
      (should (string-search "Untracked" (buffer-string)))
      (should (equal (vc-desktop-tests--line) line)))))

(ert-deftest vc-desktop-status-returns-to-a-worktree ()
  (vc-desktop-tests--with-repo
    (let ((other (expand-file-name "other" scratch)))
      (vc-status-tests--git root "worktree" "add" "-q" "-b" "side" other)
      (vc-desktop-tests--status root)
      (romacs-sections-expand-all (list (vc-status--find 'worktrees)))
      (let ((row (seq-find (lambda (s) (string-prefix-p other (or (plist-get (plist-get (romacs-section-data s) :worktree) :path) "")))
                           (romacs-section-children (vc-status--find 'worktrees)))))
        (should row)
        (romacs-desktop-view-goto (romacs-section-start row)))
      (let ((buffer (vc-desktop-tests--restart (current-buffer))))
        (vc-desktop-tests--show buffer)
        (vc-status-tests--settle buffer)
        (should (string-prefix-p other (plist-get (vc-status-worktrees-at-point) :path)))
        (should-not (romacs-desktop-view-recipe))))))

(ert-deftest vc-desktop-opening-an-unseen-status-reads-it-once ()
  (vc-desktop-tests--with-repo
    (let ((buffer (vc-desktop-tests--restart (vc-desktop-tests--status root))) (reads 0))
      (cl-letf* ((call (symbol-function 'vc-change-call))
                 ((symbol-function 'vc-change-call)
                  (lambda (change fn &rest args) (when (eq fn 'status) (cl-incf reads)) (apply call change fn args))))
        (should (eq (vc-status root) buffer))
        (romacs--run-window-change-functions)
        (vc-status-tests--settle buffer))
      (should (= reads 1))
      (should (string-search "b.txt" (with-current-buffer buffer (buffer-string)))))))

(ert-deftest vc-desktop-commands-open-unseen-views ()
  (vc-desktop-tests--with-repo
    (vc-status-tests--write root "b.txt" "bees\n")
    (let ((change (vc-change-show root "HEAD" :worktree)) (log nil))
      (vc-status-tests--settle change)
      (setq change (vc-desktop-tests--restart change) log (vc-log-graph-show root nil))
      (vc-log-graph-tests--settle log)
      (setq log (vc-desktop-tests--restart log))
      (should (eq (vc-change-show root "HEAD" :worktree) change))
      (vc-status-tests--settle change)
      (should (eq (vc-log-graph-show root nil) log))
      (vc-log-graph-tests--settle log)
      (dolist (view (list change log))
        (vc-desktop-tests--starting 0 (vc-desktop-tests--show view))
        (should (string-search (if (eq view log) "one" "b.txt") (buffer-string)))
        (should-not (or (romacs-desktop-view-recipe) (romacs-desktop-view-unseen-p)))))))

(ert-deftest vc-desktop-views-of-a-deleted-repository-say-so ()
  (vc-desktop-tests--with-repo
    (let ((status (vc-desktop-tests--restart (vc-desktop-tests--status root)))
          (change (vc-change-show root "HEAD" :worktree)) (log nil)
          (moved (expand-file-name "moved" scratch)))
      (vc-status-tests--settle change)
      (setq change (vc-desktop-tests--restart change) log (vc-log-graph-show root nil))
      (vc-log-graph-tests--settle log)
      (let ((views (list status change (vc-desktop-tests--restart log))))
        (rename-file (directory-file-name root) moved)
        (dolist (view views)
          (vc-desktop-tests--starting 0 (vc-desktop-tests--show view))
          (vc-desktop-tests--explained view "no longer exists"))
        ;; There, but no repository.
        (make-directory root)
        (cl-letf (((symbol-function 'vc-responsible-backend) (lambda (&rest _) nil)))
          (dolist (view views)
            (with-current-buffer view (call-interactively (key-binding "g")))
            (vc-desktop-tests--explained view "no longer under version control")))
        (delete-directory root)
        (rename-file moved (directory-file-name root))
        (dolist (view views)
          (vc-desktop-tests--show view)
          (call-interactively (key-binding "g"))
          (if (derived-mode-p 'vc-log-graph-mode) (vc-log-graph-tests--settle view) (vc-status-tests--settle view))
          (should (string-search (if (derived-mode-p 'vc-log-graph-mode) "one" "b.txt") (buffer-string)))
          (should-not (romacs-desktop-view-recipe)))))))

(defconst vc-desktop-tests--reads '(status change-resolve log-graph)
  "The backend's functions a status, a change and a log are read by.")

(defun vc-desktop-tests--restored (root read &optional place)
  "ROOT's view read by READ, opened, saved after PLACE ran in it, and
restored, unseen."
  (let ((view (pcase read
                ('status (vc-desktop-tests--status root))
                ('change-resolve (vc-change-show root "HEAD" :worktree))
                ('log-graph (vc-log-graph-show root nil)))))
    (vc-desktop-tests--settle view)
    (when place (with-current-buffer view (funcall place)))
    (vc-desktop-tests--restart view)))

(defun vc-desktop-tests--settle (view)
  "Wait until VIEW, restored and shown, has been read."
  (if (eq (buffer-local-value 'major-mode view) 'vc-log-graph-mode)
      (vc-log-graph-tests--settle view)
    (vc-status-tests--settle view)))

(defmacro vc-desktop-tests--reading (count fn &rest body)
  "BODY, which calls the backend's FN COUNT times."
  (declare (indent 2) (debug t))
  `(let* ((calls 0) (count-one (lambda (_backend called &rest _) (when (eq called ,fn) (cl-incf calls)))))
     (advice-add 'vc-call-backend :before count-one)
     (unwind-protect (progn ,@body) (advice-remove 'vc-call-backend count-one))
     (should (= calls ,count))))

(ert-deftest vc-desktop-refreshing-while-it-is-read-reads-anew-and-keeps-its-place ()
  (vc-desktop-tests--with-repo
    (dolist (fn vc-desktop-tests--reads)
      (let ((view (vc-desktop-tests--restored root fn (lambda () (vc-desktop-tests--goto (if (eq fn 'log-graph) "one" "b.txt"))))))
        (vc-desktop-tests--starting 0 (with-current-buffer view (revert-buffer nil t)))
        (vc-desktop-tests--reading 3 fn
          (vc-desktop-tests--show view)
          (revert-buffer nil t)
          (call-interactively (key-binding "g"))
          (vc-desktop-tests--settle view))
        (should-not (romacs-desktop-view-recipe))
        (should (string-search (if (eq fn 'log-graph) "one" "b.txt") (vc-desktop-tests--line)))
        (vc-desktop-tests--reading 1 fn
          (revert-buffer nil t)
          (vc-desktop-tests--settle view))
        (kill-buffer view)))))

(ert-deftest vc-desktop-an-answer-that-cannot-be-shown-is-read-by-the-key ()
  "However taking the answer ends, the view keeps its recipe and its key."
  (vc-desktop-tests--with-repo
    (dolist (condition '(error quit))
      (pcase-dolist (`(,fn . ,step) '((status . vc-status--fingerprint) (change-resolve . vc-change--read-marks)
                                      (log-graph . vc-log-graph--feed-land)))
        (let ((view (vc-desktop-tests--restored root fn)) (ended nil))
          (cl-letf* ((call (symbol-function 'vc-call-backend))
                     ((symbol-function step) (lambda (&rest _) (signal condition '("Broken"))))
                     ;; A callback's exit would end the batch from a sentinel.
                     ((symbol-function 'vc-call-backend)
                      (lambda (backend called &rest args)
                        (apply call backend called
                               (mapcar (lambda (arg)
                                         (if (not (functionp arg)) arg
                                           (lambda (&rest result)
                                             (condition-case err (apply arg result)
                                               ((error quit) (setq ended (car err)))))))
                                       args)))))
            (vc-desktop-tests--show view)
            (while (not ended) (accept-process-output nil 0.02)))
          (should (eq ended condition))
          (should (romacs-desktop-view-recipe))
          (vc-desktop-tests--reading 1 fn
            (call-interactively (key-binding "g"))
            (vc-desktop-tests--settle view))
          (should-not (romacs-desktop-view-recipe))
          (should (string-search (if (eq fn 'log-graph) "one" "b.txt") (buffer-string)))
          (kill-buffer view))))))

(ert-deftest vc-desktop-a-repository-changed-under-the-read-is-read-again ()
  (vc-desktop-tests--with-repo
    (dolist (fn '(status log-graph))
      (let ((view (vc-desktop-tests--restored root fn)))
        (vc-desktop-tests--reading 2 fn
          (vc-desktop-tests--show view)
          (run-hook-with-args 'vc-ops-changed-functions (vc-ops-repository root))
          (vc-desktop-tests--settle view))
        (should-not (romacs-desktop-view-recipe))
        (kill-buffer view)))))

(ert-deftest vc-desktop-status-stopped-is-read-by-its-key ()
  (vc-desktop-tests--with-repo
    (let ((view (vc-desktop-tests--restart (vc-desktop-tests--status root))))
      (vc-desktop-tests--show view)
      (vc-status-stop)
      (should (romacs-desktop-view-recipe))
      (vc-desktop-tests--reading 1 'status
        (call-interactively (key-binding "g"))
        (vc-status-tests--settle view))
      (should (string-search "b.txt" (buffer-string)))
      (should-not (romacs-desktop-view-recipe)))))

(ert-deftest vc-desktop-views-never-turn-to-the-repository-around ()
  "A nested repository that is gone is not the one it was in."
  (vc-desktop-tests--with-repo
    (let* ((nested (file-name-as-directory (expand-file-name "nested" root))) (git (expand-file-name ".git" nested)))
      (make-directory nested)
      (vc-status-tests--git nested "init" "-q" "-b" "main")
      (dolist (option '(("user.name" "t") ("user.email" "t@t") ("commit.gpgsign" "false")))
        (apply #'vc-status-tests--git nested "config" option))
      (dolist (file '("a.txt" "b.txt")) (vc-status-tests--write nested file "own\n"))
      (vc-status-tests--git nested "add" ".")
      (vc-status-tests--git nested "commit" "-q" "-m" "own commit")
      (let ((views (mapcar (lambda (read) (vc-desktop-tests--restored nested read)) vc-desktop-tests--reads)))
        (rename-file git (concat git ".away"))
        (dolist (view views)
          (vc-desktop-tests--starting 0 (vc-desktop-tests--show view))
          (vc-desktop-tests--explained view "no longer")
          (should (equal (caar (romacs-desktop-view-save nil)) nested)))
        (rename-file (concat git ".away") git)
        (dolist (view views)
          (with-current-buffer view (call-interactively (key-binding "g")))
          (vc-desktop-tests--settle view)
          (with-current-buffer view (should-not (romacs-desktop-view-recipe))))))))

(defmacro vc-desktop-tests--after-status (fn &rest body)
  "BODY, calls of FN made in it kept until `(release)'."
  (declare (indent 1) (debug t))
  `(let ((held nil) (call (symbol-function ,fn)))
     (cl-letf (((symbol-function ,fn)
                (lambda (&rest args) (let ((view (current-buffer))) (push (lambda () (with-current-buffer view (apply call args))) held)))))
       (cl-flet ((release () (mapc #'funcall (nreverse held)) (setq held nil)))
         ,@body))))

(defun vc-desktop-tests--on-worktree (root &rest others)
  "ROOT's status with point on the worktree \"other\", one of it and OTHERS."
  (dolist (name (cons "other" others))
    (vc-status-tests--git root "worktree" "add" "-q" "-b" name (expand-file-name (concat "../" name) root)))
  (vc-desktop-tests--status root)
  (romacs-sections-expand-all (list (vc-status--find 'worktrees)))
  (vc-desktop-tests--goto-other)
  (current-buffer))

(defun vc-desktop-tests--goto-other ()
  "Move to the row of the worktree \"other\", in the window too."
  (romacs-desktop-view-goto
   (romacs-section-start
    (seq-find (lambda (s) (string-suffix-p "/other" (directory-file-name (or (plist-get (plist-get (romacs-section-data s) :worktree) :path) ""))))
              (romacs-section-children (vc-status--find 'worktrees))))))

(defun vc-desktop-tests--moves-to (text)
  "Check the shown view is settled: moving to TEXT is what it saves."
  (should-not (romacs-desktop-view-recipe))
  (vc-desktop-tests--goto text)
  (should (equal (nth 2 (plist-get (cdr (romacs-desktop-view-save nil)) :state)) (cons 'unstaged text))))

(ert-deftest vc-desktop-status-lets-go-of-a-removed-worktree ()
  (dolist (others '(nil ("side")))
    (vc-desktop-tests--with-repo
      (let ((view (vc-desktop-tests--restart (apply #'vc-desktop-tests--on-worktree root others))))
        (vc-status-tests--git root "worktree" "remove" (expand-file-name "../other" root))
        (vc-desktop-tests--after-status 'vc-status-worktrees--list
          (vc-desktop-tests--show view)
          (while (vc-change-busy-p) (accept-process-output nil 0.02))
          (should held)
          ;; Its rows are to come: nothing is given up yet.
          (should (romacs-desktop-view-recipe))
          (release))
        (vc-status-tests--settle view)
        (vc-desktop-tests--moves-to "b.txt")))))

(ert-deftest vc-desktop-status-returns-to-a-worktree-only-its-probe-shows ()
  "One with uncommitted changes alone shows once asked, after one ahead."
  (vc-desktop-tests--with-repo
    (let ((view (vc-desktop-tests--on-worktree root "ahead")))
      ;; Its commit is the older: the other's row comes above it.
      (let ((process-environment (cons "GIT_COMMITTER_DATE=1700000001 +0000" process-environment)))
        (vc-status-tests--git (expand-file-name "../ahead/" root) "commit" "-q" "--allow-empty" "-m" "work"))
      (vc-status-tests--write (expand-file-name "../other/" root) "new.txt" "new\n")
      (vc-status-refresh)
      (vc-status-tests--settle view)
      (vc-desktop-tests--goto-other)
      (setq view (vc-desktop-tests--restart view))
      (vc-desktop-tests--after-status 'vc-status-worktrees--list
        (vc-desktop-tests--show view)
        (while (or (vc-change-busy-p) (null held)) (accept-process-output nil 0.02))
        (release))
      (vc-status-tests--settle view)
      (should (string-suffix-p "/other" (plist-get (vc-status-worktrees-at-point) :path)))
      (vc-desktop-tests--moves-to "b.txt"))))

(ert-deftest vc-desktop-status-is-read-again-after-a-write-before-its-worktrees-came ()
  (vc-desktop-tests--with-repo
    (let ((view (vc-desktop-tests--restart (vc-desktop-tests--on-worktree root))))
      (vc-desktop-tests--after-status 'vc-status-worktrees--list
        (vc-desktop-tests--show view)
        (while (vc-change-busy-p) (accept-process-output nil 0.02))
        (should-not (vc-status--files 'staged))
        (vc-status-stage-all)
        (while (or vc-change--writing (vc-change-busy-p)) (accept-process-output nil 0.02))
        (should (vc-status--files 'staged))
        (release))
      (vc-status-tests--settle view)
      (should (vc-status-worktrees-at-point))
      (should-not (romacs-desktop-view-recipe)))))

(ert-deftest vc-desktop-status-held-by-a-dead-write-is-read-by-its-key ()
  "The worktrees came while a write ran that nothing is heard of again."
  (vc-desktop-tests--with-repo
    (let ((view (vc-desktop-tests--restart (vc-desktop-tests--on-worktree root))))
      (vc-desktop-tests--after-status 'vc-status-worktrees--list
        (vc-desktop-tests--show view)
        (while (or (vc-change-busy-p) (null held)) (accept-process-output nil 0.02))
        (setq vc-change--writing t)
        (release))
      (while (vc-status-worktrees-busy-p) (accept-process-output nil 0.02))
      (should (romacs-desktop-view-recipe))
      (vc-desktop-tests--reading 1 'status
        (call-interactively (key-binding "g"))
        (vc-status-tests--settle view))
      (should-not vc-change--writing)
      (should (vc-status-worktrees-at-point))
      (should-not (romacs-desktop-view-recipe)))))

(ert-deftest vc-desktop-status-lets-go-when-its-worktrees-cannot-be-read ()
  (vc-desktop-tests--with-repo
    (let ((view (vc-desktop-tests--restart (vc-desktop-tests--on-worktree root))))
      (vc-desktop-tests--after-status 'vc-status-worktrees--list
        (vc-desktop-tests--show view)
        (while (or (vc-change-busy-p) (null held)) (accept-process-output nil 0.02))
        (cl-letf (((symbol-function 'vc-git-review-work) (lambda (&rest _) (error "No git"))))
          (release)))
      (should-not (vc-status-worktrees-busy-p))
      (vc-desktop-tests--moves-to "b.txt"))))

(ert-deftest vc-desktop-status-lets-go-after-its-last-probe ()
  "The worktrees come before the status, and their probes after it."
  (vc-desktop-tests--with-repo
    (let ((view (vc-desktop-tests--restart (vc-desktop-tests--on-worktree root)))
          (probes nil) (start (symbol-function 'vc-review-probe--start))
          (call (symbol-function 'vc-call-backend)))
      ;; Each probe counts as started, its question held.
      (cl-letf (((symbol-function 'vc-review-probe--start)
                 (lambda (&rest probe)
                   (cl-letf (((symbol-function 'vc-call-backend)
                              (lambda (&rest question) (push (lambda () (apply call question)) probes) nil)))
                     (apply start probe)))))
        (vc-desktop-tests--after-status 'vc-status--arrived
          (vc-desktop-tests--show view)
          (while (or (null held) (null probes)) (accept-process-output nil 0.02))
          (release)))
      (should (vc-status-worktrees-busy-p))
      (mapc #'funcall probes)
      (vc-status-tests--settle view)
      (vc-desktop-tests--moves-to "b.txt"))))

;;;; Changes

(ert-deftest vc-desktop-change-keeps-its-open-files-and-point ()
  (vc-desktop-tests--with-repo
    (kill-buffer (vc-desktop-tests--status root))
    (vc-change-show root "HEAD" :worktree "My work")
    (set-buffer (window-buffer))
    (vc-status-tests--settle)
    (setq vc-change-progress-name "side")
    (romacs-sections-expand-all (list (car (romacs-sections-roots))))
    (vc-desktop-tests--goto "b.txt")
    (let* ((line (vc-desktop-tests--line)) (open (vc-change--open-files))
           (buffer (vc-desktop-tests--restart (current-buffer))))
      (should (equal open '("a.txt")))
      (vc-desktop-tests--starting t (vc-desktop-tests--show buffer))
      (vc-status-tests--settle buffer)
      (should (equal (vc-desktop-tests--line) line))
      (should (equal (vc-change--open-files) open))
      (should (equal (vc-change-title vc-change--change) "My work"))
      (should (equal vc-change-progress-name "side"))
      (should-not (romacs-desktop-view-recipe)))))

;;;; Logs

(ert-deftest vc-desktop-log-keeps-its-scope-and-commit ()
  (vc-desktop-tests--with-repo
    (dotimes (i 6)
      (vc-status-tests--write root "a.txt" (format "%d\n" i))
      (vc-status-tests--git root "commit" "-q" "-am" (format "change %d" i)))
    (let ((log (vc-log-graph-show root '(:file "a.txt") "a.txt")))
      (set-buffer log)
      (vc-log-graph-tests--settle log)
      (vc-desktop-tests--goto "change 2")
      (let ((id (vc-log-graph--commit-at-point)) (buffer (vc-desktop-tests--restart log)))
        ;; Commits made since stand before it.
        (vc-status-tests--write root "a.txt" "more\n")
        (vc-status-tests--git root "commit" "-q" "-am" "change 6")
        (vc-desktop-tests--starting t (vc-desktop-tests--show buffer))
        (vc-log-graph-tests--settle buffer)
        (should (equal (vc-log-graph--commit-at-point) id))
        (should (string-search "change 2" (vc-desktop-tests--line)))
        (should (equal (list vc-log-graph--scope vc-log-graph--base-scope vc-log-graph--title vc-log-graph--root)
                       (list '(:file "a.txt") '(:file "a.txt") "a.txt" root)))
        (should (string-search "change 6" (buffer-string)))
        (should-not (romacs-desktop-view-recipe))))))

(ert-deftest vc-desktop-log-without-its-commit-lands-near ()
  (vc-desktop-tests--with-repo
    (dotimes (i 3) (vc-status-tests--git root "commit" "-q" "--allow-empty" "-m" (format "change %d" i)))
    (let ((log (vc-log-graph-show root nil)))
      (set-buffer log)
      (vc-log-graph-tests--settle log)
      (vc-desktop-tests--goto "change 1")
      (let ((buffer (vc-desktop-tests--restart log)))
        (vc-status-tests--git root "reset" "-q" "--hard" "HEAD~2")
        (vc-desktop-tests--show buffer)
        (vc-log-graph-tests--settle buffer)
        (should (vc-log-graph--commit-at-point))
        (should (= (point) (window-point)))))))

(ert-deftest vc-desktop-log-that-lists-nothing-is-read ()
  (vc-desktop-tests--with-repo
    (let ((log (vc-log-graph-show root nil)))
      (set-buffer log)
      (vc-log-graph-tests--settle log)
      (vc-log-filter-grep "no such message")
      (vc-log-graph-tests--settle log)
      (let ((view (vc-desktop-tests--restart log)))
        (vc-desktop-tests--show view)
        (vc-log-graph-tests--settle view)
        (should-not (string-search "one" (buffer-string)))
        (should-not (romacs-desktop-view-recipe))
        (vc-log-filter-clear)
        (vc-log-graph-tests--settle view)
        (should (string-search "one" (buffer-string)))
        (should-not vc-log-graph--scope)))))

(ert-deftest vc-desktop-log-filter-chosen-since-replaces-the-saved-one ()
  (vc-desktop-tests--with-repo
    (let ((log (vc-log-graph-show root nil)) (moved (expand-file-name "moved" scratch)))
      (set-buffer log)
      (vc-log-graph-tests--settle log)
      (vc-log-filter-grep "no such message")
      (vc-log-graph-tests--settle log)
      ;; While the restored log is still being read.
      (let ((view (vc-desktop-tests--restart log)))
        (vc-desktop-tests--show view)
        (vc-log-filter-clear)
        (vc-log-graph-tests--settle view)
        (should (string-search "one" (buffer-string)))
        (should-not (or vc-log-graph--scope (romacs-desktop-view-recipe)))
        (vc-log-filter-grep "one")
        (vc-log-graph-tests--settle view)
        ;; And while it could not be.
        (setq view (vc-desktop-tests--restart view))
        (rename-file (directory-file-name root) moved)
        (vc-desktop-tests--show view)
        (vc-log-filter-author "nobody")
        (vc-desktop-tests--explained view "no longer exists")
        (should (equal (nth 2 (car (romacs-desktop-view-save nil))) '(:grep "one" :author "nobody")))
        (rename-file moved (directory-file-name root))
        (call-interactively (key-binding "g"))
        (vc-log-graph-tests--settle view)
        (should-not (string-search "one" (buffer-string)))
        (should-not (romacs-desktop-view-recipe))
        (vc-log-filter-clear)
        (vc-log-graph-tests--settle view)
        (should (string-search "one" (buffer-string)))))))

(ert-deftest vc-desktop-log-that-fails-says-so-and-is-read-by-its-key ()
  (vc-desktop-tests--with-repo
    (let ((log (vc-log-graph-show root nil)))
      (vc-log-graph-tests--settle log)
      (let ((view (vc-desktop-tests--restart log)))
        (cl-letf (((symbol-function 'vc-git-log-graph)
                   (lambda (_root _scope _lines done) (funcall done "git died") #'ignore)))
          (vc-desktop-tests--show view))
        (should (romacs-desktop-view-recipe))
        (call-interactively (key-binding "g"))
        (vc-log-graph-tests--settle view)
        (should (string-search "one" (buffer-string)))
        (should-not (romacs-desktop-view-recipe))))))

(provide 'vc-desktop-tests)
;;; vc-desktop-tests.el ends here
