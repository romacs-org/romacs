;;; romacs-mcp-dev-tests.el --- romacs_dev_check runs a tree's own check  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The tool against a tree whose tools/dev-check is a script that says how
;; it was called: the arguments reach it, and its exit is the verdict.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'romacs-mcp-dev)
(require 'romacs-agent-budget)

(require 'romacs-mcp-lint)

(defun romacs-mcp-dev-tests--lint-request (&rest fields)
  "Call romacs_lint through MCP with argument FIELDS."
  (romacs-mcp--request
   "tools/call" (romacs-mcp--object "name" "romacs_lint"
                                   "arguments" (apply #'romacs-mcp--object fields)) t))

(defun romacs-mcp-dev-tests--lint (&rest fields)
  "Drive lint with FIELDS or finish an already admitted :pending request.
Use a prepared worker like a session.  The suite owns the cold boot
timeout.  Check that scheduled Lisp runs during a pending request."
  (let ((reply (if (eq (car fields) :pending) (cadr fields)
                 (apply #'romacs-mcp-dev-tests--lint-request fields)))
        (isolate-zygotes t) result tick timer)
    (if (not (eq (car-safe reply) 'romacs-mcp--deferred)) reply
      (unwind-protect
          (progn
            (while (not (setq result (funcall (nth 1 reply))))
              (unless timer (setq timer (run-at-time 0 nil (lambda () (setq tick t)))))
              (accept-process-output nil 0.01))
            (when timer (should tick))
            (should result)
            (romacs-mcp--result (car result) nil t))
        (when timer (cancel-timer timer))
        (funcall (nth 4 reply))))))

(ert-deftest romacs-mcp-dev-tests-lint-contract ()
  (let ((romacs-mcp-tools nil))
    (romacs-mcp-enable-dev-tools)
    (let* ((tool (seq-find (lambda (item) (equal (gethash "name" item) "romacs_lint"))
                           (romacs-mcp--tool-list)))
           (schema (gethash "inputSchema" tool)))
      (should (eq t (gethash "readOnlyHint" (gethash "annotations" tool))))
      (should (equal [] (gethash "required" schema)))
      (dolist (field '("files" "context" "image"))
        (let ((property (gethash field (gethash "properties" schema))))
          (should (equal "string" (gethash "type" (gethash "items" property)))))))
    (should-error (romacs-mcp-dev-tests--lint "code" 1) :type 'romacs-mcp-protocol-error)
    (dolist (case (list (list "exactly one")
                        (list "exactly one" "file" "a" "code" "")
                        (list "nonempty" "files" [])
                        (list "context" "file" "a.el" "context" [])
                        (list "context" "code" "" "context" ["a.el"])
                        (list "context" "cursor" "bad" "context" ["a.el"])
                        (list "nonempty" "image" [])
                        (list "exactly one" "image" ["car"] "cursor" "bad")
                        (list "Invalid" "cursor" "bad")
                        (list "instance mismatch" "instance" "stale" "code" "(car)")))
      (let ((reply (apply #'romacs-mcp-dev-tests--lint (cdr case))))
        (should (eq t (gethash "isError" reply)))
        (should (string-match-p (car case) (gethash "text" (aref (gethash "content" reply) 0))))))))

(ert-deftest romacs-mcp-dev-tests-lint-findings ()
  (let ((romacs-mcp-tools nil))
    (romacs-mcp-enable-dev-tools)
    (let* ((code "(car)\n(sleep-for 1)")
           (reply (romacs-mcp-dev-tests--lint
                   "code" (concat code (make-string 8192 ?\s)))))
      (should (eq :false (gethash "isError" reply)))
      (let* ((text (gethash "text" (aref (gethash "content" reply) 0)))
             (report (json-parse-string text :false-object :false))
             (findings (gethash "findings" report)))
        (should (eq :false (gethash "truncated" report)))
        (dolist (expected '(("arity" 1 "car") ("owner-hint" 2 "sleep-for")))
          (should (seq-some
                   (lambda (item)
                     (and (stringp (gethash "level" item))
                          (stringp (gethash "message" item))
                          (equal expected (list (gethash "rule" item) (gethash "line" item)
                                                (gethash "symbol" item)))))
                   findings)))))))

(ert-deftest romacs-mcp-dev-tests-lint-shared-cancellation ()
  (let* ((romacs-mcp-tools nil)
         (isolate-zygotes t)
         (romacs-mcp-lint--jobs (make-hash-table :test #'equal)))
    (romacs-mcp-enable-dev-tools)
    (let* ((first (romacs-mcp-dev-tests--lint-request "code" "(car)"))
           (second (romacs-mcp-dev-tests--lint-request "code" "(car)"))
           (job (gethash "(car)" romacs-mcp-lint--jobs)))
      (should (= 2 (romacs-mcp-lint--job-users job)))
      (funcall (nth 1 first))
      (let ((cancel (symbol-function 'isolate-future-cancel))
            (future (romacs-mcp-lint--job-future job)) cancelled)
        (cl-letf (((symbol-function 'isolate-future-cancel)
                   (lambda (item) (push item cancelled) (funcall cancel item))))
          (funcall (nth 4 first))
          (should-not cancelled)
          (should (eq job (gethash "(car)" romacs-mcp-lint--jobs)))
          (should (= 1 (romacs-mcp-lint--job-users job)))
          (let ((pending (not (isolate-future-done-p future))))
            (funcall (nth 4 second))
            (should (equal cancelled (and pending (list future))))))
        (should (zerop (hash-table-count romacs-mcp-lint--jobs)))
        (while (not (isolate-future-done-p future))
          (isolate-poll)
          (accept-process-output nil 0.01))
        (should (isolate-future-done-p future))))))

(ert-deftest romacs-mcp-dev-tests-lint-revoked ()
  (let ((romacs-mcp-lint--reports (make-hash-table :test #'equal))
        (romacs-mcp-full-access nil))
    (dolist (pages '(["first"] ["first" "second"]))
      (let ((job (make-romacs-mcp-lint--job :future 'ready)))
        (cl-letf (((symbol-function 'isolate-future-done-p) (lambda (_) t))
                  ((symbol-function 'isolate-await) (lambda (_) pages)))
          (should-error (romacs-mcp-lint--poll job '("private.el")) :type 'user-error)
          (should-not (romacs-mcp-lint--job-pages job))
          (should (zerop (hash-table-count romacs-mcp-lint--reports))))))))

(defun romacs-mcp-dev-tests--report-text (&rest fields)
  "Return the encoded lint page for FIELDS."
  (let ((reply (apply #'romacs-mcp-dev-tests--lint fields)))
    (should (eq :false (gethash "isError" reply)))
    (gethash "text" (aref (gethash "content" reply) 0))))

(defun romacs-mcp-dev-tests--report (&rest fields)
  "Return the parsed lint report for FIELDS."
  (json-parse-string (apply #'romacs-mcp-dev-tests--report-text fields)))

(ert-deftest romacs-mcp-dev-tests-lint-image-keeps-checks ()
  (let ((romacs-mcp-tools nil) (romacs-mcp-full-access t))
    (romacs-mcp-enable-dev-tools)
    (let ((items (gethash "findings"
                          (romacs-mcp-dev-tests--report
                           "image" ["isolate-spawn" "when" "kill-buffer"]
                           "code" "(when t (kill-buffer (process-buffer p)) (isolate-spawn (lambda () 1)))"))))
      (dolist (rule '("process-buffer" "worker-closure"))
        (should (seq-some (lambda (item) (equal (gethash "rule" item) rule)) items))))))

(ert-deftest romacs-mcp-dev-tests-lint-image-autoload ()
  (let ((romacs-mcp-tools nil) (romacs-mcp-full-access t)
        (file (make-temp-file "trial-lazy-" nil ".el" "(defun trial-lazy () t)")))
    (romacs-mcp-enable-dev-tools)
    (unwind-protect
        (cl-letf (((symbol-function 'trial-lazy) (list 'autoload file nil nil nil)))
          (let ((items (gethash "findings" (romacs-mcp-dev-tests--report "image" ["trial-lazy"]))))
            (should (equal "autoload" (gethash "live" (aref items 0))))
            (should (autoloadp (symbol-function 'trial-lazy)))))
      (delete-file file))))

(ert-deftest romacs-mcp-dev-tests-lint-image-subscribers ()
  "Share the worker, recheck each first delivery and keep served pages frozen."
  (let ((romacs-mcp-tools nil) (romacs-mcp-full-access t)
        (romacs-mcp-lint--jobs (make-hash-table :test #'equal))
        (romacs-mcp--output-limit 2048)
        (names ["car" "trial-score" "trial-later" "cdr" "cons" "list"]))
    (romacs-mcp-enable-dev-tools)
    (cl-letf (((symbol-function 'trial-score) (lambda (x) x))
              ((symbol-function 'trial-later) (lambda () nil)))
      (let* ((first (romacs-mcp-dev-tests--lint-request "image" names))
             (second (romacs-mcp-dev-tests--lint-request "image" names)))
        (should (eq (car first) 'romacs-mcp--deferred))
        (should (eq (car second) 'romacs-mcp--deferred))
        (should (= 1 (hash-table-count romacs-mcp-lint--jobs)))
        (fset 'trial-score (lambda (_x) (error "Never run")))
        (let* ((cursor (gethash "nextCursor" (romacs-mcp-dev-tests--report :pending first)))
               (page (romacs-mcp-dev-tests--report-text "cursor" (should cursor))))
          (fset 'trial-score (lambda (_x _y) nil))
          (fset 'trial-later (lambda (_x) nil))
          (let ((err (should-error (romacs-mcp-dev-tests--lint :pending second)
                                   :type 'user-error)))
            (should (string-match-p "trial-score.*from 1 to 2.*retry" (cadr err))))
          (let ((romacs-mcp-full-access nil))
            (should (eq t (gethash "isError" (romacs-mcp-dev-tests--lint "cursor" cursor)))))
          (should (equal page (romacs-mcp-dev-tests--report-text "cursor" cursor))))))))

(ert-deftest romacs-mcp-dev-tests-lint-image-new-definition ()
  (let ((romacs-mcp-tools nil) (romacs-mcp-full-access t))
    (romacs-mcp-enable-dev-tools)
    (should-not (fboundp 'trial-new))
    (let ((pending (romacs-mcp-dev-tests--lint-request "image" ["trial-new"])))
      (should (eq (car pending) 'romacs-mcp--deferred))
      (cl-letf (((symbol-function 'trial-new) (lambda () nil)))
        (let ((err (should-error (romacs-mcp-dev-tests--lint :pending pending)
                                 :type 'user-error)))
          (should (string-match-p "trial-new.*from missing to 0.*retry" (cadr err))))))))

(ert-deftest romacs-mcp-dev-tests-lint-image ()
  (let ((romacs-mcp-tools nil) (romacs-mcp-full-access t))
    (romacs-mcp-enable-dev-tools)
    (cl-labels ((probe (code)
                  (gethash "findings" (romacs-mcp-dev-tests--report
                                       "code" code "image" ["trial-live-score"])))
                (rules (items) (mapcar (lambda (item) (gethash "rule" item)) items)))
      (let ((code "(trial-live-score 1)"))
        (cl-letf (((symbol-function 'trial-live-score) (lambda (_x) (error "Never run"))))
          (let ((items (probe code)))
            (should (equal (rules items) '("image-drift")))
            (should (equal (gethash "live" (aref items 0)) "1"))
            (should (equal (gethash "worker" (aref items 0)) "missing"))))
        (cl-letf (((symbol-function 'trial-live-score) (lambda (_x _y) nil)))
          (should (member "arity" (rules (probe code))))
          (let ((items (probe (concat "(defun trial-live-score (x) x) " code))))
            (should (equal (rules items) '("image-drift")))
            (should (equal (gethash "source" (aref items 0)) "1"))))
        (should (member "undefined" (rules (probe code))))))))

(ert-deftest romacs-mcp-dev-tests-lint-image-contract ()
  (let ((romacs-mcp-tools nil) (romacs-mcp-full-access t))
    (romacs-mcp-enable-dev-tools)
    (let ((items (gethash "findings" (romacs-mcp-dev-tests--report "image" ["car" "car"]))))
      (should (= 1 (length items)))
      (should (equal "image" (gethash "rule" (aref items 0)))))
    (let ((romacs-mcp-full-access nil))
      (should (eq t (gethash "isError" (romacs-mcp-dev-tests--lint "image" ["car"])))))))

(ert-deftest romacs-mcp-dev-tests-lint-style ()
  (let ((romacs-mcp-tools nil)
        (romacs-mcp-full-access t)
        (file (make-temp-file "lint-style-" nil ".el"))
        (code (concat ";; λ\n(defun draft-long ()\n"
                      (apply #'concat (make-list 39 "  (ignore)\n")) "  nil)")))
    (romacs-mcp-enable-dev-tools)
    (unwind-protect
        (progn
          (with-temp-file file (insert code (make-string 800 ?\n)))
          (dolist (args (list (list "code" code) (list "file" file)))
            (let* ((report (apply #'romacs-mcp-dev-tests--report args))
                   (items (gethash "findings" report))
                   (find (lambda (rule)
                           (seq-find (lambda (f) (equal (gethash "rule" f) rule)) items)))
                   (fn (funcall find "long-function")))
              (should fn)
              (should (= 2 (gethash "line" fn)))
              (should (equal "draft-long" (gethash "symbol" fn)))
              (should (string-match-p "41 code lines" (gethash "message" fn)))
              (when (equal (car args) "file")
                (should (equal file (gethash "file" (funcall find "long-file"))))))))
      (delete-file file))))

(ert-deftest romacs-mcp-dev-tests-lint-context ()
  (let* ((romacs-mcp-tools nil)
         (romacs-mcp-full-access t)
         (dir (make-temp-file "lint-" t))
         (target (expand-file-name "caller.el" dir))
         (sentinel (expand-file-name "ran" dir)))
    (romacs-mcp-enable-dev-tools)
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "dep.el" dir)
            (insert (format "(with-temp-file %S (insert \"ran\"))\n" sentinel)
                    "(defun draft-dependency (x) x)\n(car)" (make-string 801 ?\n)))
          (with-temp-file target (insert "(draft-dependency)"))
          (let ((romacs-mcp-full-access nil))
            (should (eq t (gethash "isError" (romacs-mcp-dev-tests--lint
                                              "file" target "context" ["dep.el"]
                                              "worktree" dir)))))
          (dolist (fields '(("file" "caller.el") ("files" ["caller.el"])))
            (let* ((report (apply #'romacs-mcp-dev-tests--report
                                  "worktree" dir "context" ["dep.el"] fields))
                   (items (gethash "findings" report)))
              (should (= 1 (length items)))
              (should (equal "arity" (gethash "rule" (aref items 0))))
              (should (equal target (gethash "file" (aref items 0))))))
          (should-not (file-exists-p sentinel)))
      (delete-directory dir t))))


(ert-deftest romacs-mcp-dev-tests-lint-files ()
  (let* ((romacs-mcp-tools nil)
         (romacs-mcp-full-access t)
         (dir (make-temp-file "lint-" t))
         (a (expand-file-name "a.el" dir))
         (b (expand-file-name "b.el" dir))
         (sentinel (expand-file-name "ran" dir)))
    (romacs-mcp-enable-dev-tools)
    (unwind-protect
        (progn
          (with-temp-file a
            (insert (format "(with-temp-file %S (insert \"bad\"))\n" sentinel)
                    "(defun draft (x) x)\n#1=(cycle . #1#)"))
          (with-temp-file b (dotimes (_ 1600) (insert "(draft)\n")))
          (let* ((page (romacs-mcp-dev-tests--report "files" ["a.el" "b.el"] "worktree" dir))
                 (items (gethash "findings" page))
                 (cursor (gethash "nextCursor" page)))
            (should cursor)
            (should (seq-some (lambda (item) (equal (gethash "rule" item) "read")) items))
            (delete-file b)
            (let ((romacs-mcp-full-access nil))
              (should (eq t (gethash "isError" (romacs-mcp-dev-tests--lint "cursor" cursor))))
              (should (eq t (gethash "isError" (romacs-mcp-dev-tests--lint "file" a)))))
            (while cursor
              (setq page (romacs-mcp-dev-tests--report "cursor" cursor)
                    items (vconcat items (gethash "findings" page))
                    cursor (gethash "nextCursor" page)))
            (should (= 1600 (cl-count-if (lambda (item)
                                           (and (equal (gethash "file" item) b)
                                                (equal (gethash "rule" item) "arity"))) items)))
            (should-not (file-exists-p sentinel))))
      (delete-directory dir t))))

(defun romacs-mcp-dev-tests--tree (status)
  "A new directory whose tools/dev-check prints its call and exits with STATUS."
  (let ((tree (file-name-as-directory (make-temp-file "romacs-mcp-dev-tests-" t))))
    (make-directory (expand-file-name "tools" tree))
    (with-temp-file (expand-file-name "tools/dev-check" tree)
      (insert (format "#!/bin/sh\necho \"args:$*\"\necho \"target:$CARGO_TARGET_DIR\"\necho \"in:$(pwd -P)\"\nexit %d\n" status)))
    (set-file-modes (expand-file-name "tools/dev-check" tree) #o755)
    tree))

(defmacro romacs-mcp-dev-tests--starting (started &rest body)
  "BODY with each unit start's arguments (UNIT REPORT COMMAND DIRECTORY
ENVIRONMENT) put in STARTED instead of run."
  (declare (indent 1))
  `(let ((,started nil))
     (cl-letf (((symbol-function 'romacs-mcp-dev--start) (lambda (&rest args) (setq ,started args))))
       ,@body)))

(ert-deftest romacs-mcp-dev-tests-a-check-is-a-unit-answered-at-once ()
  "The check starts as a unit of its own tree, in the tree, with the trunk,
the target and the tests switch it was given; the answer names the unit
and the report at once."
  (let ((tree (romacs-mcp-dev-tests--tree 1)) (romacs-mcp-dev-watch-function nil))
    (unwind-protect
        (romacs-mcp-dev-tests--starting started
          (let ((answer (romacs-mcp-dev--check (romacs-mcp--object "worktree" tree "trunk" "main" "tests" :false
                                                                  "targetDir" "/somewhere/target"))))
            (pcase-let ((`(,unit ,report ,command ,directory ,environment) started))
              (should (equal unit (romacs-mcp-dev--unit tree)))
              (should (equal (gethash "unit" answer) unit))
              (should (equal (gethash "report" answer) report))
              (should (eq (gethash "watched" answer) :false))
              (should (string-match-p (regexp-quote report) (gethash "next" answer)))
              (should (equal command (list (expand-file-name "tools/dev-check" tree)
                                           "--binary" (expand-file-name invocation-name invocation-directory)
                                           "--trunk" "main" "--no-tests")))
              (should (equal directory tree))
              (should (equal (seq-filter (lambda (e) (string-prefix-p "CARGO_TARGET_DIR=" e)) environment)
                             '("CARGO_TARGET_DIR=/somewhere/target")))
              (should (member (concat "PATH=" (getenv "PATH")) environment)))))
      (delete-directory tree t))))

(ert-deftest romacs-mcp-dev-tests-a-task-calling-is-told-and-given-the-report ()
  "Give the watch callback the launched invocation, including a missing ID."
  (let* ((tree (romacs-mcp-dev-tests--tree 0)) (watched nil)
         (romacs-mcp-dev-watch-function
          (lambda (unit report invocation) (setq watched (list unit report invocation)))))
    (unwind-protect
        (dolist (invocation '("122534cba7c64808aefa06d661fec7c8" nil))
          (cl-letf (((symbol-function 'romacs-mcp-dev--start) (lambda (&rest _) invocation)))
            (let ((answer (romacs-mcp-dev--check (romacs-mcp--object "worktree" tree))))
              (should (eq (gethash "watched" answer) t))
              (should (equal watched (list (gethash "unit" answer) (gethash "report" answer) invocation)))
              (should (string-match-p (regexp-quote (gethash "report" answer)) (gethash "next" answer))))))
      (delete-directory tree t))))

(ert-deftest romacs-mcp-dev-tests-the-environment-systemd-takes ()
  "Each name once, its first value as `getenv' reads it; entries systemd
refuses are left out."
  (should (equal (romacs-mcp-dev--environment
                  '("A=1" "B=2" "A=3" "BASH_FUNC_f%%=() { :; }" "C=x\ny" "UNSET"
                    "XDG_RUNTIME_DIR=/private" "RUNTIME_DIRECTORY=/wrong" "INVOCATION_ID=parent"
                    "SERVICE_RESULT=parent" "EXIT_CODE=parent" "EXIT_STATUS=parent"))
                 '("A=1" "B=2" "XDG_RUNTIME_DIR=/private"))))

(ert-deftest romacs-mcp-dev-tests-the-unit-is-collected-in-the-build-slice ()
  (cl-letf (((symbol-function 'executable-find)
             (lambda (name &optional _remote)
               (should (equal name "mv"))
               "/test tools/mv")))
    (should (equal (romacs-mcp-dev--unit-argv "u" "/r.txt" '("/t/tools/dev-check" "--binary" "/b$x") "/t/" '("A=1"))
                   `("--user" "--collect" "--slice=romacs-build" "--expand-environment=no"
                     "--unit=u" "--working-directory=/t/" "--property=StandardOutput=truncate:/r.txt"
                     "--property=StandardError=inherit"
                     "--property=RuntimeDirectory=unit-exit"
                     "--property=RuntimeDirectoryPreserve=yes"
                     "--property=ExecStopPost=-:/bin/sh -c 'd=\"$RUNTIME_DIRECTORY\"; echo \"$SERVICE_RESULT $EXIT_CODE $EXIT_STATUS $INVOCATION_ID\" > \"$d/.$$.tmp\" && exec \"$1\" -f \"$d/.$$.tmp\" \"$d/u.service\"' sh \"/test tools/mv\""
                     ,(concat "--property=UnsetEnvironment=" (string-join (romacs--launch-markers) " "))
                     "--setenv=A=1" "--" "/t/tools/dev-check" "--binary" "/b$x")))))

(ert-deftest romacs-mcp-dev-tests-launches-without-mv ()
  ;; The exit record is best effort: without mv the unit starts, unrecorded.
  (cl-letf (((symbol-function 'executable-find) (lambda (&rest _) nil)))
    (let ((argv (romacs-mcp-dev--unit-argv "u" "/r.txt" '("/t/tools/dev-check") "/t/" nil)))
      (should (member "--unit=u" argv))
      (should-not (cl-some (lambda (word) (string-match-p "ExecStopPost\\|RuntimeDirectory" word)) argv)))))

(ert-deftest romacs-mcp-dev-tests-refuses-an-unsafe-unit-name ()
  (should-error
   (romacs-mcp-dev--unit-argv "u;echo" "/r.txt" '("/t/tools/dev-check") "/t/" nil)
   :type 'user-error))

(ert-deftest romacs-mcp-dev-tests-launch-captures-invocation-or-reports-refusal ()
  "Capture the launched invocation or report systemd-run's refusal."
  (let* ((bin (make-temp-file "romacs-mcp-dev-tests-bin-" t))
         (calls (expand-file-name "calls" bin))
         (report (expand-file-name "reports/u.txt" bin))
         (exec-path (cons bin exec-path)))
    (unwind-protect
        (cl-flet ((fake (status output)
                    (with-temp-file (expand-file-name "systemd-run" bin)
                      (insert (format "#!/bin/sh\nprintf '%%s\\n' \"$@\" > %s\necho '%s' >&2\nexit %d\n"
                                      calls output status)))
                    (set-file-modes (expand-file-name "systemd-run" bin) #o755)))
          (let ((id "122534cba7c64808aefa06d661fec7c8"))
            (fake 0 (concat "Running as unit: u.service; invocation ID: " id))
            (should (equal (romacs-mcp-dev--start "u" report '("/t/tools/dev-check") "/t/" '("A=1"))
                           id)))
          (should (file-directory-p (file-name-directory report)))
          (should (equal (with-temp-buffer (insert-file-contents calls) (split-string (buffer-string) "\n" t))
                         (romacs-mcp-dev--unit-argv "u" report '("/t/tools/dev-check") "/t/" '("A=1"))))
          (fake 0 "Running as unit: u.service")
          (should-not (romacs-mcp-dev--start "u" report '("/t/tools/dev-check") "/t/" nil))
          (fake 1 "Unit u.service was already loaded")
          (let ((said (cadr (should-error (romacs-mcp-dev--start "u" report '("/t/tools/dev-check") "/t/" nil)
                                          :type 'user-error))))
            (should (string-match-p (regexp-quote report) said))
            (should (string-match-p "already loaded" said))))
      (delete-directory bin t))))

(ert-deftest romacs-mcp-dev-tests-guide-at-once ()
  "A function by name, and no query, are answered at once."
  (should (string-prefix-p "car (list): primitive" (romacs-mcp-dev--guide (romacs-mcp--object "query" "car"))))
  (should (string-prefix-p "What callers of a function are told" (romacs-mcp-dev--guide (romacs-mcp--object)))))

(defun romacs-mcp-dev-tests--defined-since-boot (thing)
  "Return THING, for an aardwolf: no world was built with this function."
  thing)

(ert-deftest romacs-mcp-dev-tests-guide-search-in-steps ()
  "A search of docstrings is answered over polls of the request, each a
short step, and sees a function defined since this Romacs started."
  (let* ((deferred (romacs-mcp-dev--guide (romacs-mcp--object "query" "aardwolf world" "limit" 3)))
         (polls 0) (result nil))
    (should (eq (car deferred) 'romacs-mcp--deferred))
    (while (not (setq result (funcall (cadr deferred)))) (setq polls (1+ polls)))
    (should (> polls 1))
    (should (string-prefix-p "romacs-mcp-dev-tests--defined-since-boot (function): Return THING, for an aardwolf: no world was built with this function.\n"
                             (car result)))))

(ert-deftest romacs-mcp-dev-tests-guide-module-notes ()
  "Given a worktree, the guide answers with what the tree's own
tools/lib/agents_md.py prints for the branch's paths."
  (let ((tree (romacs-mcp-dev-tests--tree 0)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "tools/lib" tree))
          (with-temp-file (expand-file-name "tools/lib/agents_md.py" tree)
            (insert "import sys\nprint('== notes for', ' '.join(sys.argv[1:]))\n"))
          (let* ((deferred (romacs-mcp-dev--guide (romacs-mcp--object "worktree" tree "trunk" "main")))
                 (end (+ (float-time) 30)) (result nil))
            (while (and (not (setq result (funcall (cadr deferred)))) (< (float-time) end))
              (accept-process-output nil 0.05))
            (should (equal (car result) (format "== notes for notes --root %s --trunk main" tree))))
          (delete-file (expand-file-name "tools/lib/agents_md.py" tree))
          (should-error (romacs-mcp-dev--guide (romacs-mcp--object "worktree" tree)) :type 'user-error))
      (delete-directory tree t))))

(ert-deftest romacs-mcp-dev-tests-no-tool ()
  "A tree without the check is refused, with what to do."
  (let ((tree (file-name-as-directory (make-temp-file "romacs-mcp-dev-tests-" t))))
    (unwind-protect
        (should (string-match-p "merge the trunk into the branch"
                                (cadr (should-error (romacs-mcp-dev--check (romacs-mcp--object "worktree" tree))
                                                    :type 'user-error))))
      (delete-directory tree t))))

(ert-deftest romacs-mcp-dev-tests-lint-wakes-off-the-clock ()
  "In a session a pending check is on no clock: its end wakes each request
sharing it, also one resolved as its worker is asked for or while a poll
runs, and a wake gone amiss is made good at the next look."
  (dolist (case '(wake at-once amid lost))
    (ert-info ((format "%s" case))
      (let ((noninteractive nil) (romacs-mcp-lint--jobs (make-hash-table :test #'equal))
            (romacs-mcp--generation 7) (romacs-mcp--deferred nil) (romacs-mcp--deferred-timer nil)
            (romacs-mcp--deferred-alarm nil) (romacs-mcp--deferred-woken nil)
            (romacs-mcp--deferred-index (make-hash-table :test #'equal))
            (future (vector 'isolate-future nil 0 'pending nil nil nil nil)) (sent 0))
        (cl-letf* ((resolve (lambda ()
                              (aset future 3 'done)
                              (unless (eq case 'lost) (mapc (lambda (f) (funcall f future)) (aref future 5)))))
                   (done-p (symbol-function 'isolate-future-done-p))
                   ((symbol-function 'isolate-spawn)
                    (lambda (&rest _) (when (eq case 'at-once) (funcall resolve)) future))
                   ((symbol-function 'isolate-future-done-p)
                    ;; Resolved just after a poll looked.
                    (lambda (f) (prog1 (funcall done-p f)
                                  (when (and (eq case 'amid) romacs-mcp--polling (aref future 5)
                                             (eq (aref future 3) 'pending))
                                    (funcall resolve)))))
                   ((symbol-function 'isolate-await) (lambda (_) ["page"]))
                   ((symbol-function 'romacs-mcp--live-p) (lambda (&rest _) t))
                   ((symbol-function 'float-time) (lambda (&rest _) 100.0))
                   ((symbol-function 'run-at-time) (lambda (time repeat &rest _) (list 'timer time repeat)))
                   ((symbol-function 'cancel-timer) #'ignore)
                   ((symbol-function 'romacs-mcp--send) (lambda (&rest _) (cl-incf sent))))
          (dotimes (id 2)
            (pcase-let ((`(,_ ,poll ,deadline ,cleanup) (romacs-mcp-lint--subscribe "(car)")))
              (romacs-mcp--defer-request (list :peer 'a :generation 7 :message (romacs-mcp--object)) id
                                         poll nil deadline cleanup)))
          (should romacs-mcp--deferred-timer)
          (romacs-mcp--poll-clocked)
          (should-not romacs-mcp--deferred-timer)
          (pcase case
            ('wake (should-not romacs-mcp--deferred-woken)
                   (should (< 0 (cadr romacs-mcp--deferred-alarm) 5))
                   (funcall resolve))
            ('lost (funcall resolve)
                   (should-not romacs-mcp--deferred-woken)
                   (should (< 0 (cadr romacs-mcp--deferred-alarm) 5))))
          (when (or romacs-mcp--deferred-woken (eq case 'lost)) (romacs-mcp--poll-woken))
          (should (= sent 2))
          (should-not romacs-mcp--deferred))))))

(provide 'romacs-mcp-dev-tests)
;;; romacs-mcp-dev-tests.el ends here
