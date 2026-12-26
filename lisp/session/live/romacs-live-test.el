;;; romacs-live-test.el --- Run the suites of live-loaded Lisp  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `romacs-live-test' runs the ERT suites of the Lisp a live update loaded
;; (romacs-live.el's ledger), from the source tree they came from, with the
;; tree's own runner, tools/test-ert: each suite file in a process of its
;; own with a private HOME, files in parallel, from a batch world it
;; prepares once and keeps.  So a suite passes here as it passes the merge
;; queue's Lisp check, which runs the same runner on the same suites
;; (`tools/test-ert --module LIBRARY': a library's NAME-tests.el and
;; NAME-*-tests.el, a package's directory).  Nothing runs in this session:
;; its state, files and agents stay as they are.  The runner's lines fill
;; *romacs-live-tests* as they come, a card for each library, its logs
;; kept beside them.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'warm-restart-paths)
(require 'romacs-desktop-view)
(require 'romacs-ui-card)

(defvar romacs-live-ledger)
(defvar romacs-live-last-source)
(declare-function romacs-mcp-defer "romacs-mcp-peer" (poll &optional deadline cleanup))
(declare-function romacs-mcp-check-instance "romacs-mcp-peer" (arguments))

(defcustom romacs-live-test-jobs 4
  "How many suite files `romacs-live-test' runs at once."
  :type 'natnum :group 'romacs-live)

(defface romacs-live-test-pass '((t :inherit romacs-ui-success))
  "The word that a suite file's tests passed.")
(defface romacs-live-test-fail '((t :inherit (bold romacs-ui-error)))
  "The word that a suite file or a test failed.")
(defface romacs-live-test-dim '((t :inherit romacs-ui-card-note))
  "How long a suite file or a test took, and the runner's other lines.")

(defvar romacs-live-test--run nil
  "The run in progress, a plist, or nil.")

(defvar romacs-live-test-last nil
  "The last run's result, a plist: `:tree', `:modules', `:files' (each
\(:file FILE :status pass|fail|incomplete :tests TEXT)), `:failed' (test
names), `:exits' (each module's runner's exit status), `:logs' and
`:seconds'.")

(defun romacs-live-test--tree-p (dir)
  "Whether DIR is a Romacs source tree with its runner."
  (and dir (file-readable-p (expand-file-name "tools/test-ert" dir))))

(defun romacs-live-test-modules ()
  "The libraries the ledger holds live: what their suites test."
  (delete-dups
   (cl-loop for entry in (plist-get (bound-and-true-p romacs-live-ledger) :entries)
            for path = (plist-get entry :path)
            when (string-prefix-p "lisp/" path)
            collect (file-name-base path))))

(defun romacs-live-test--failure (line)
  "The test the runner's LINE says failed, or nil."
  (and (string-match "\\` +FAILED +\\(?:[0-9]+/[0-9]+ +\\)?\\([^ ]+\\)" line) (match-string 1 line)))

(defun romacs-live-test--parse (line result)
  "RESULT, the run's plist, with the runner's LINE taken in."
  (cond ((string-match "\\`\\(PASS\\|FAIL\\|INCOMPLETE\\|TIMEOUT\\) +\\([^ ]+\\) +\\(.*\\)\\'" line)
         (plist-put result :files
                    (append (plist-get result :files)
                            (list (list :file (match-string 2 line) :tests (match-string 3 line)
                                        :status (pcase (match-string 1 line)
                                                  ("PASS" 'pass) ("FAIL" 'fail) (_ 'incomplete)))))))
        ((romacs-live-test--failure line)
         (plist-put result :failed (delete-dups (append (plist-get result :failed) (list (romacs-live-test--failure line))))))
        (t result)))

(defconst romacs-live-test--file-column 11
  "Where the runner's rows name their suite file, after the verdict.")

(defun romacs-live-test--dim (regexp line)
  "Make what REGEXP matches in LINE dim, and return LINE."
  (when (string-match regexp line)
    (put-text-property (match-beginning 0) (match-end 0) 'face 'romacs-live-test-dim line))
  line)

(defun romacs-live-test--styled (line)
  "The runner's LINE as a card shows it.  A suite file's row has its verdict,
the first word, in the verdict's face, and how many tests it skipped, if
any, and its time dim; a test that failed is named under its file, a cross
before it.  Any other line is dim."
  (cond ((string-match "\\` +FAILED +\\(?:[0-9]+/[0-9]+ +\\)?\\(.*\\)" line)
         (concat (make-string romacs-live-test--file-column ?\s)
                 (propertize "✗ " 'face 'romacs-live-test-fail)
                 (romacs-live-test--dim " ([0-9][0-9.]* sec)" (match-string 1 line))))
        ((string-match "\\`\\(?:\\(PASS\\)\\|FAIL\\|INCOMPLETE\\|TIMEOUT\\)\\_>" line)
         (let* ((face (if (match-beginning 1) 'romacs-live-test-pass 'romacs-live-test-fail))
                (word (propertize (match-string 0 line) 'face face))
                (rest (romacs-live-test--dim " [0-9][0-9.]*s\\'" (substring line (match-end 0)))))
           (concat word (replace-regexp-in-string
                         " skipped=[0-9]+\\_>"
                         (lambda (count) (propertize (format "  %s skipped " (substring count 9)) 'face 'romacs-live-test-dim))
                         rest))))
        (t (propertize line 'face 'romacs-live-test-dim))))

(defun romacs-live-test--append (text &optional apart)
  "Put TEXT at the end of *romacs-live-tests*, APART: after a blank line,
which a card's box grows into.  Return the position it starts at, or nil
when the buffer is gone."
  (when-let* ((buffer (get-buffer "*romacs-live-tests*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (save-excursion
          (goto-char (point-max))
          (when apart (insert "\n"))
          (prog1 (point) (insert text)))))))

(defun romacs-live-test--head (module &optional meta verdict)
  "The head of MODULE's card, with META at its right, how much it runs, and
its VERDICT, (STATE TONE), once it has them."
  (romacs-ui-card nil :id (list 'romacs-live-test module)
                  :head (romacs-ui-card-head module :state (car verdict) :state-tone (cadr verdict) :meta meta)))

(defun romacs-live-test--start-card (run module)
  "Start MODULE's card, RUN's next one, whose head alone is written anew."
  (let ((start (romacs-live-test--append (romacs-live-test--head module) 'apart)))
    (setf (plist-get run :meta) nil
          (plist-get run :failed) nil
          (plist-get run :head) (and start (set-marker (make-marker) start (get-buffer "*romacs-live-tests*"))))))

(defun romacs-live-test--show-head (run module &optional verdict)
  "Write the head of MODULE's card, RUN's last one, anew with VERDICT."
  (when-let* ((head (plist-get run :head)) (buffer (marker-buffer head)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (save-excursion
          (goto-char head)
          (delete-region (point) (pos-bol 2))
          (insert (romacs-live-test--head module (plist-get run :meta) verdict)))))))

(defun romacs-live-test--scope (line)
  "What the runner's first LINE says it runs, as \"2 files, 4 jobs\", or nil
for any other line."
  (when (string-match "\\`ERT module=\\S-+ files=\\([0-9]+\\) \\(?:.* \\)?jobs=\\([0-9]+\\)\\_>" line)
    (cl-flet ((count (group noun) (let ((n (match-string group line))) (format "%s %s%s" n noun (if (equal n "1") "" "s")))))
      (concat (count 1 "file") ", " (count 2 "job")))))

(defun romacs-live-test--show (module line)
  "Put the runner's LINE at the foot of MODULE's card, the last one: a
piece of the same card, by its ID, as its lines come one at a time.  A
count of no tests skipped is left out."
  (romacs-live-test--append
   (romacs-ui-card (romacs-live-test--styled (string-replace " skipped=0 " " " line))
                   :id (list 'romacs-live-test module))))

(defun romacs-live-test--repeats-p (run line)
  "Whether LINE is of ERT's closing list of the tests that failed, and RUN's
last card has them: its heading, or a test already named under its file."
  (or (string-match-p "\\`[0-9]+ unexpected results?:\\'" line)
      (and (string-match-p "\\` +FAILED +[^ ]+\\'" line)
           (member (romacs-live-test--failure line) (plist-get run :failed)))))

(defun romacs-live-test--take (run module line)
  "Take the runner's LINE into RUN and show it on MODULE's card, the last
one: in its head what it runs, any other under it, a failure once."
  ;; The runner's words are in capitals; "timeout" is a test's own.
  (let ((case-fold-search nil))
    (setf (plist-get run :result) (romacs-live-test--parse line (plist-get run :result)))
    (if-let* ((scope (romacs-live-test--scope line)))
        (progn (setf (plist-get run :meta) scope)
               (romacs-live-test--show-head run module))
      (unless (romacs-live-test--repeats-p run line)
        (when-let* ((test (romacs-live-test--failure line))) (push test (plist-get run :failed)))
        (romacs-live-test--show module line)))))

(defun romacs-live-test--command (tree module logs)
  "The runner of TREE on MODULE's suites, its logs in LOGS, run by this
session's executable."
  (list "python3" "-B" (expand-file-name "tools/test-ert" tree)
        "--binary" (expand-file-name invocation-name invocation-directory)
        "--module" module "--jobs" (number-to-string romacs-live-test-jobs) "--logs" logs))

(defun romacs-live-test--next (run)
  "Run RUN's next module, or finish RUN when none is left."
  (when-let* ((head (plist-get run :head))) (set-marker head nil)) ; That card is done.
  (let ((module (pop (plist-get run :pending))))
    (if (null module)
        (romacs-live-test--finish run)
      (let* ((tree (plist-get run :tree))
             (logs (expand-file-name module (plist-get run :logs)))
             (default-directory (file-name-as-directory tree))
             ;; The tree's runtime and Lisp with this executable, and no
             ;; selection of the caller's environment (TEST_FILES, SELECTOR
             ;; would override the module's suites).
             (process-environment (append (list (concat "ROMACS_RUNTIME_ROOT=" (directory-file-name tree))
                                                (concat "ROMACS_LISP_DIR=" (expand-file-name "lisp" tree)))
                                          (cl-remove-if (lambda (e) (string-match-p "\\`\\(?:ROMACS_RUNTIME_ROOT\\|ROMACS_LISP_DIR\\|TEST_FILES\\|SELECTOR\\)=" e))
                                                        process-environment))))
        (romacs-live-test--start-card run module)
        (condition-case err
            (romacs-live-test--launch run module tree logs)
          (error (romacs-live-test--show module (format "%s: the runner did not start: %s" module (error-message-string err)))
                 (romacs-live-test--end-module run (list module 'unstarted 0 0 nil))))))))

(defun romacs-live-test--end-module (run exit)
  "Record EXIT, an entry of RUN's `:exits', show how its library did, and go
on to the next one."
  (push exit (plist-get run :exits))
  (romacs-live-test--show-head run (car exit) (romacs-live-test--verdict exit (length (plist-get run :failed))))
  (romacs-live-test--next run))

(defun romacs-live-test--frame (&rest args)
  "`make-process' of ARGS, its output framed in lines."
  (let ((process (apply #'make-process args)))
    (set-process-framing process 'lines)
    process))

(defun romacs-live-test--launch (run module tree logs)
  "Start RUN's runner on MODULE from TREE, its logs in LOGS, its output
framed in lines (`set-process-framing'), each parsed and shown.  Its end
records the exit and how many files it reported, and how many of them
did not pass."
  (let ((seen (length (plist-get (plist-get run :result) :files)))
        (none nil))
    (romacs-live-test--frame
     :name (format "romacs-live-test-%s" module) :noquery t :connection-type 'pipe
     :command (romacs-live-test--command tree module logs)
     :filter (lambda (_process lines)
               (dolist (line lines)
                 ;; The runner's own word that the library has no suites.
                 (when (string-match-p "No suites selected" line) (setq none t))
                 (romacs-live-test--take run module line)))
     :sentinel (lambda (process _event)
                 (unless (process-live-p process)
                   (let ((files (nthcdr seen (plist-get (plist-get run :result) :files))))
                     (romacs-live-test--end-module
                      run
                      (list module (process-exit-status process) (length files)
                            (cl-count-if-not (lambda (f) (eq (plist-get f :status) 'pass)) files)
                            none))))))))

(defun romacs-live-test--finish (run)
  "End RUN: its result, kept and handed to its callback."
  (let ((result (append (list :tree (plist-get run :tree) :modules (plist-get run :modules)
                              :logs (plist-get run :logs) :exits (reverse (plist-get run :exits))
                              :seconds (round (- (float-time) (plist-get run :start))))
                        (plist-get run :result))))
    (setq romacs-live-test--run nil romacs-live-test-last result)
    (romacs-live-test--show-result result)
    (when-let* ((callback (plist-get run :callback))) (funcall callback result))))

(defun romacs-live-test--broken-p (exit)
  "Whether the runner of EXIT, an entry of `:exits', failed, by its exit
and the files it reported: one that did not start, exited 0 or 1 at odds
with its files (1 with none failing: suites all skipped), exited 2 but
for the runner's own word that the library has no suites, or exited
otherwise."
  (pcase-let ((`(,_ ,code ,files ,failing ,none) exit))
    (not (pcase code
           (0 (zerop failing))
           (1 (> failing 0))
           (2 (and none (zerop files)))))))

(defun romacs-live-test--broken (result)
  "The modules whose runner failed in RESULT."
  (mapcar #'car (seq-filter #'romacs-live-test--broken-p (plist-get result :exits))))

(defun romacs-live-test--verdict (exit failed)
  "How the library of EXIT, an entry of `:exits', did with FAILED tests, as
the (STATE TONE) of its card's tag."
  (pcase-let ((`(,_ ,_ ,files ,failing ,_) exit))
    (cond ((romacs-live-test--broken-p exit) '("✗ runner failed" error))
          ((> failed 0) (list (format "✗ %d failed" failed) 'error))
          ((> failing 0) '("✗ failed" error)) ; A suite cut short names no test.
          ((zerop files) '("no suites" muted))
          (t '("✓ passed" success)))))

(defun romacs-live-test-passed-p (result)
  "Whether RESULT's run passed: suite files ran, each passed, and every
module's runner ended well."
  (and (plist-get result :files)
       (cl-every (lambda (f) (eq (plist-get f :status) 'pass)) (plist-get result :files))
       (null (romacs-live-test--broken result))))

(defun romacs-live-test-summary (result)
  "One line saying how RESULT's run went."
  (let* ((files (plist-get result :files))
         (failing (cl-count-if-not (lambda (f) (eq (plist-get f :status) 'pass)) files))
         (broken (romacs-live-test--broken result))
         (time (if (eql (plist-get result :seconds) 0) "<1 s" (format "%s s" (plist-get result :seconds)))))
    (cond (broken (format "The runner failed for %s%s" (string-join broken ", ")
                          (if (plist-get result :failed) (concat "; failed: " (string-join (plist-get result :failed) ", ")) "")))
          ((null files) (format "No suite ran for %s" (string-join (plist-get result :modules) ", ")))
          ((zerop failing) (format "%d suite files passed in %s" (length files) time))
          (t (format "%d of %d suite files failed in %s: %s" failing (length files) time
                     (string-join (plist-get result :failed) ", "))))))

(defun romacs-live-test--show-result (result)
  "Show RESULT on a card of its own under the libraries', plain as they are:
its tag says how the run went."
  (let ((passed (romacs-live-test-passed-p result)))
    (romacs-live-test--append
     (romacs-ui-card (romacs-live-test-summary result)
                     :head (romacs-ui-card-head "Result" :state (if passed "✓ passed" "✗ failed")
                                                :state-tone (if passed 'success 'error)))
     'apart)))

(defun romacs-live-test-start (tree modules callback)
  "Run MODULES' suites from TREE, a Romacs source tree, calling CALLBACK
with the result (`romacs-live-test-last')."
  (warm-restart-locally (romacs-live-test--begin tree modules callback)))

(defun romacs-live-test--begin (tree modules callback)
  "`romacs-live-test-start' with TREE, MODULES, CALLBACK in a local directory."
  (unless (romacs-live-test--tree-p tree)
    (user-error "Not a Romacs source tree with its runner: %s" tree))
  (unless modules (user-error "No library to test: update from a source first, or name one"))
  (unless (cl-every (lambda (m) (and (stringp m) (string-match-p "\\`[[:alnum:]_][[:alnum:]_.+-]*\\'" m))) modules)
    (user-error "Library names are strings like romacs-live: %S" modules))
  (when romacs-live-test--run (user-error "A test run is already going"))
  (with-current-buffer (get-buffer-create "*romacs-live-tests*")
    (romacs-live-test-mode)
    (let ((inhibit-read-only t)) (erase-buffer)))
  (setq romacs-live-test--run
        (list :tree (expand-file-name tree) :modules modules :pending (copy-sequence modules)
              :logs (make-temp-file "romacs-live-tests-" t) :start (float-time) :callback callback
              :result nil :exits nil :head nil :meta nil :failed nil))
  (romacs-live-test--next romacs-live-test--run)
  (romacs-live-test--to-title))

(defun romacs-live-test--to-title ()
  "Put point on the first card's title, in each window that shows it: a
cursor on the blank line above cuts the box's corner.  A run that is over
at once may have had its buffer killed by its callback."
  (when-let* ((buffer (get-buffer "*romacs-live-tests*")))
    (with-current-buffer buffer
      (goto-char (point-min))
      (romacs-desktop-view-goto (pos-bol 2)))))

(defun romacs-live-test--default-tree ()
  "The tree the last update came from, when it was a worktree."
  (let ((source (bound-and-true-p romacs-live-last-source)))
    (and (eq (plist-get source :kind) 'worktree) (plist-get source :directory))))

(define-derived-mode romacs-live-test-mode special-mode "Live tests"
  "The runner's report of a `romacs-live-test' run.")

;;;###autoload
(defun romacs-live-test (tree modules)
  "Run the ERT suites of the libraries the session runs live, from TREE.
TREE is the source tree they came from (the last update's worktree by
default); MODULES the libraries, by default the ledger's.  With a prefix
argument, ask for both.  Each suite file runs in a process of its own
with a private HOME, as the merge queue runs it; nothing runs in this
session.  The lines fill *romacs-live-tests* as they come."
  (interactive
   (let* ((default (romacs-live-test--default-tree))
          (tree (if (or current-prefix-arg (not default))
                    (read-directory-name "Source tree: " default nil t)
                  default))
          (modules (romacs-live-test-modules)))
     (list tree (if (or current-prefix-arg (not modules))
                    (split-string (read-string (format-prompt "Libraries" (string-join modules " "))
                                               nil nil (string-join modules " ")))
                  modules))))
  (romacs-live-test-start tree modules (lambda (result) (message "%s" (romacs-live-test-summary result))))
  (display-buffer "*romacs-live-tests*"))

;;;###autoload
(defun romacs-live-test-mcp (arguments)
  "The `romacs_live_test' tool: ARGUMENTS name the tree and libraries."
  (romacs-mcp-check-instance arguments)
  (let* ((tree (or (gethash "worktree" arguments) (romacs-live-test--default-tree)
                   (user-error "Give worktree: the source tree the suites come from")))
         (modules (or (append (gethash "modules" arguments) nil) (romacs-live-test-modules)))
         (done nil))
    (romacs-live-test-start
     tree modules
     (lambda (result)
       (setq done (list (let ((table (make-hash-table :test #'equal)))
                          (puthash "summary" (romacs-live-test-summary result) table)
                          (puthash "passed" (if (romacs-live-test-passed-p result) t :false) table)
                          (puthash "files" (vconcat (mapcar (lambda (f) (let ((row (make-hash-table :test #'equal)))
                                                                         (puthash "file" (plist-get f :file) row)
                                                                         (puthash "status" (symbol-name (plist-get f :status)) row)
                                                                         (puthash "tests" (plist-get f :tests) row)
                                                                         row))
                                                            (plist-get result :files)))
                                   table)
                          (puthash "failed" (vconcat (plist-get result :failed)) table)
                          (puthash "logs" (plist-get result :logs) table)
                          table)))))
    (romacs-mcp-defer (lambda () done))))

(provide 'romacs-live-test)
;;; romacs-live-test.el ends here
