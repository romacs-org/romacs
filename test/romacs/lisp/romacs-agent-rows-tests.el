;;; romacs-agent-rows-tests.el --- How a chat draws Romacs's own tools -*- lexical-binding: t; -*-
(require 'ert)
(require 'romacs-agent-rows)
(require 'romacs-agent-incoming)
(require 'romacs-agent-watch)
(require 'warm-restart-launch)

(defun romacs-agent-rows-tests--table (&rest pairs)
  (let ((table (make-hash-table :test #'equal)))
    (while pairs (puthash (pop pairs) (pop pairs) table))
    table))

(defun romacs-agent-rows-tests--draw (name key &rest args)
  "What tool NAME's renderer's KEY function draws for ARGS, as plain text."
  (let ((value (apply (plist-get (romacs-agent-rows-get name) key) args)))
    (and value (substring-no-properties value))))

(defmacro romacs-agent-rows-tests--plain (&rest body)
  "BODY with no icon font: rows read as their words."
  `(let ((romacs-icons-source (quote text))) ,@body))

(ert-deftest romacs-agent-rows-draw-loaded-tasks-without-starting-chat ()
  (let ((romacs-agent--sessions (make-hash-table :test #'equal))
        (input (romacs-agent-rows-tests--table "taskId" "s" "message" "ping")))
    (puthash "s" (romacs-agent--make :id "s" :title "Review") romacs-agent--sessions)
    (let ((row (plist-get (romacs-agent-rows-texts "romacs_task_send" input nil) :row))
          (body (romacs-agent-rows-details "romacs_task_send" input "{}")))
      (should (string-suffix-p "Review" row))
      (should (eq (get-text-property (string-search "Review" row) 'face row) 'romacs-agent-message))
      (should (get-text-property 0 'romacs-block body))
      (should (eq (get-text-property (string-search "ping" body) 'face body) 'romacs-agent-ui-sent)))
    (dolist (face '(romacs-agent-delegate romacs-agent-message romacs-agent-ui-sent))
      (should (facep face)))
    (should-not (featurep 'romacs-agent))
    (should-not (featurep 'romacs-agent-ui))))

(ert-deftest romacs-agent-rows-romacs-tools-never-show-json ()
  (romacs-agent-rows-tests--plain
   ;; A Romacs tool with no renderer of its own: its name as words and
   ;; what it was given, no braces.
   (let ((row (romacs-agent-rows-tests--draw
               "romacs_buffer_read" :row (romacs-agent-rows-tests--table "instance" "i:1" "name" "notes" "start" 1))))
     (should (equal row "◈ · buffer read  notes · 1")))
   ;; A harness's tool with no renderer keeps the chat's generic row.
   (should-not (romacs-agent-rows-get "NotebookRead"))))

(ert-deftest romacs-agent-rows-shell-script-titles ()
  (cl-flet ((draw (command)
              (romacs-agent-rows-tests--draw "Bash" :row (romacs-agent-rows-tests--table "command" command))))
    (let ((setup "unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE; set -eo pipefail; "))
      (should (equal (draw (concat "/usr/bin/bash -lc '" setup "git status'")) "$ git status"))
      (should (equal (draw (vector "bash" "-c" (concat setup "\nmake quick\nmake check"))) "$ make quick"))
      (should (equal (draw (concat setup "\ngit diff")) "$ git diff")))
    (should (equal (draw "/bin/sh -c 'set -euo pipefail\nrg '\\''some text'\\'' lisp'") "$ rg 'some text' lisp"))
    (should (equal (draw "/bin/bash -lc 'rg '\"'\"'foo'\"'\"' src'") "$ rg 'foo' src"))
    (should (equal (draw "bash -lc \"make check\"") "$ make check"))
    (should (equal (draw "/usr/bin/bash -lc pwd") "$ pwd"))
    (should (equal (draw "env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git status") "$ git status"))
    (should (equal (draw (concat "bash -lc 'set -eo pipefail; env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git status\n"
                                 (make-string 5000 ?x) "'")) "$ git status"))
    (should (equal (draw ["/usr/bin/python" "-c" "print(1)"]) "$ /usr/bin/python -c print(1)"))
    (dolist (script '("bash -lc 'echo foo' && echo 'bar'" "bash -lc 'ls' arg" "bash -lc 'unfinished" "bash -lc \"echo $HOME\""
                      "set -eo pipefail" "unset HOME; make check" "echo 'set -eo pipefail; echo yes'"))
      (should (equal (draw script) (concat "$ " script))))))

(ert-deftest romacs-agent-rows-shell-outcomes-still-match-raw-command ()
  (let ((romacs-agent-rows-command-outcomes '(("\\`/usr/bin/bash" "ok" "matched"))))
    (should (equal (romacs-agent-rows-tests--draw "Bash" :ended
                                                  (romacs-agent-rows-tests--table "command" "/usr/bin/bash -lc 'make check'")
                                                  "ok")
                   "$ make check · matched"))))

(ert-deftest romacs-agent-rows-harness-tools-are-one-line ()
  (let ((T #'romacs-agent-rows-tests--table) (draw #'romacs-agent-rows-tests--draw))
    ;; A file named without its directory.
    (should (equal (funcall draw "Read" :row (funcall T "file_path" "x.el")) "◧ x.el"))
    (should (equal (funcall draw "Bash" :row (funcall T "command" "make check\nmore" "description" "x"))
                   "$ make check"))
    ;; Codex's argument lists: a shell's script alone.
    (should (equal (funcall draw "Bash" :row (funcall T "command" ["bash" "-lc" "make check"])) "$ make check"))
    (should (equal (funcall draw "Bash" :row (funcall T "command" ["git" "status"])) "$ git status"))
    ;; Edits counted one by one: two deletions add nothing.
    (should (equal (funcall draw "MultiEdit" :row
                            (funcall T "file_path" "/w/a.el"
                                     "edits" (vector (funcall T "old_string" "a" "new_string" "")
                                                     (funcall T "old_string" "b" "new_string" ""))))
                   "✎ a.el  /w  +0 −2"))
    (should (equal (funcall draw "Grep" :ended (funcall T "pattern" "name") "app.ini:3:name=romacs\n")
                   "⌕ name · name=romacs"))
    (should (equal (funcall draw "Grep" :ended (funcall T "pattern" "x") (concat "a:" (make-string 80 ?x)))
                   "⌕ x · 1 line"))
    ;; Nothing found is none.
    (should (equal (funcall draw "Grep" :ended (funcall T "pattern" "x") "No matches found") "⌕ x · 0 lines"))
    (should (equal (funcall draw "Glob" :ended (funcall T "pattern" "x") "No files found") "⌕ x · 0 files"))
    ;; A question's end with no questions given keeps its row.
    (should (equal (funcall draw "AskUserQuestion" :ended (funcall T) "\"Q\"=\"A\"") "? a question  → A"))
    (should (equal (funcall draw "Read" :row (funcall T "file_path" "/w/r/lisp/a.el" "offset" 10 "limit" 5))
                   "◧ a.el:10-14  /w/r/lisp"))
    (should (equal (funcall draw "Edit" :row (funcall T "file_path" "/w/a.el" "old_string" "x" "new_string" "y\nz"))
                   "✎ a.el  /w  +2 −1"))
    (should (equal (funcall draw "MultiEdit" :row
                            (funcall T "file_path" "/w/a.el"
                                     "edits" (vector (funcall T "old_string" "a" "new_string" "b")
                                                     (funcall T "old_string" "c" "new_string" "d"))))
                   "✎ a.el  /w  +2 −2"))
    ;; Codex's file changes: the first file and how many more.
    (should (equal (funcall draw "Edit" :row
                            (funcall T "changes" (vector (funcall T "path" "/w/a.el") (funcall T "path" "/w/b.el"))))
                   "✎ a.el  /w  +1 more"))
    (should (equal (funcall draw "Write" :row (funcall T "file_path" "/w/n.el" "content" "1\n2\n3\n"))
                   "✎ n.el  /w · written, 3 lines"))
    (should (equal (funcall draw "Grep" :row (funcall T "pattern" "defun x" "path" "/w/lisp"))
                   "⌕ defun x in /w/lisp"))
    (should (equal (funcall draw "Grep" :ended (funcall T "pattern" "defun x") "a.el:1\nb.el:2\n")
                   "⌕ defun x · 2 lines"))
    (should (equal (funcall draw "Glob" :ended (funcall T "pattern" "**/*.el") "a.el\n")
                   "⌕ **/*.el · 1 file"))
    (should (equal (funcall draw "WebFetch" :row (funcall T "url" "https://www.gnu.org/s/emacs"))
                   "↗ gnu.org/s/emacs"))
    (should (equal (funcall draw "WebSearch" :row (funcall T "query" "wgpu blur")) "◍ wgpu blur"))
    (should (equal (funcall draw "TodoWrite" :row
                            (funcall T "todos" (vector (funcall T "content" "a" "status" "completed")
                                                       (funcall T "content" "b" "activeForm" "Doing b" "status" "in_progress")
                                                       (funcall T "content" "c" "status" "pending"))))
                   "☐ 1/3 done  Doing b"))
    (let ((asked (funcall T "questions" (vector (funcall T "question" "Which one?")))))
      (should (equal (funcall draw "AskUserQuestion" :row asked) "? Which one?"))
      (should (equal (funcall draw "AskUserQuestion" :ended asked
                              "User has answered your questions: \"Which one?\"=\"Tail\". You can now continue.")
                     "? Which one?  → Tail")))))

(ert-deftest romacs-agent-rows-messages-and-delegations ()
  (romacs-agent-rows-tests--plain
   (should (equal (romacs-agent-rows-tests--draw "romacs_task_send" :row (romacs-agent-rows-tests--table "taskId" "gone"))
                  "◈ ✉\uFE0E a task"))
   ;; Ended: to whom, and how that task is now.
   (should (equal (romacs-agent-rows-tests--draw "romacs_task_send" :ended (romacs-agent-rows-tests--table "taskId" "gone")
                                                 "{\"title\":\"lane x\",\"state\":\"running\",\"result\":\"long\"}")
                  "◈ ✉\uFE0E lane x · sent"))
   (should (equal (romacs-agent-rows-tests--draw "romacs_task_send" :body
                                                 (romacs-agent-rows-tests--table "message" "one\ntwo") "{}")
                  "one\ntwo"))
   (should (equal (romacs-agent-rows-tests--draw "romacs_task_reply" :ended (romacs-agent-rows-tests--table)
                                                 "{\"title\":\"lane x\"}")
                  "◈ ✉\uFE0E lane x · sent"))
   (let ((input (romacs-agent-rows-tests--table
                 "title" "lane x" "target" (romacs-agent-rows-tests--table "provider" "claude3"))))
     (should (equal (romacs-agent-rows-tests--draw "romacs_delegate_task" :row input) "◈ ⑂ lane x · claude3"))
     ;; The record says what it runs on, the model without its harness's name.
     (should (equal (romacs-agent-rows-tests--draw
                     "romacs_delegate_task" :ended input
                     "{\"title\":\"lane x\",\"model\":\"claude-opus-5-5\",\"harness\":\"claude\",\"provider\":\"claude3\",\"state\":\"running\"}")
                    "◈ ⑂ lane x · opus-5-5@claude3 · started")))))

(ert-deftest romacs-agent-rows-tasks-are-one-line ()
  (romacs-agent-rows-tests--plain
   (let ((tasks "{\"tasks\":[{\"title\":\"a\",\"status\":\"running\"},{\"title\":\"b\",\"status\":\"failed\"},{\"title\":\"c\",\"status\":\"completed\"}]}"))
     (should (equal (romacs-agent-rows-tests--draw "romacs_task_list" :ended (romacs-agent-rows-tests--table) tasks)
                    "◈ ◷ 3 tasks · 1 running · 1 failed"))
     (should (equal (romacs-agent-rows-tests--draw "romacs_task_list" :body (romacs-agent-rows-tests--table) tasks)
                    "● a\n! b\n✓ c")))
   (should (equal (romacs-agent-rows-tests--draw "romacs_task_status" :ended (romacs-agent-rows-tests--table "taskId" "t")
                                                 "{\"title\":\"lane x\",\"status\":\"waiting\"}")
                  "◈ ◷ lane x · waiting"))
   (let ((input (romacs-agent-rows-tests--table "unit" "check-1")))
     (should (equal (romacs-agent-rows-tests--draw "romacs_task_watch" :row input) "◈ ⊙ watch check-1"))
     (should (equal (romacs-agent-rows-tests--draw "romacs_task_watch" :ended input "{\"watching\":[\"check-1\",\"q.md\",\"x\"]}")
                    "◈ ⊙ watching check-1 · 3 watches"))
     (should (equal (romacs-agent-rows-tests--draw "romacs_task_watch" :row (romacs-agent-rows-tests--table "interval" "o"))
                    "◈ ⊙ watch interval:o")))))

(ert-deftest romacs-agent-rows-task-list-obeys-the-output-bound ()
  (romacs-agent-rows-tests--plain
   (let* ((tool "romacs_task_list")
          (output "{\"tasks\":[null,{\"taskId\":\"x\",\"status\":\"running\",\"waitingOn\":{\"user\":\"approve\"}},1]}")
          (romacs-agent-rows-read-limit (length output)))
     (should (equal (romacs-agent-rows-ended tool nil "tasks" output) "◈ ◷ 1 task · 1 running"))
     (should (equal (romacs-agent-rows-details tool nil output) "◆ x"))
     (let ((romacs-agent-rows-read-limit (1- (length output))))
       (should-not (plist-get (romacs-agent-rows-texts tool nil output) :ended))
       (should (equal (romacs-agent-rows-ended tool nil "tasks" output)
                      (format "tasks · %d characters" (length output))))))))

(ert-deftest romacs-agent-rows-eval-shows-its-form-coloured ()
  (romacs-agent-rows-tests--plain
   (let* ((input (romacs-agent-rows-tests--table "code" "(defun f ()\n  \"doc\")"))
          (row (funcall (plist-get (romacs-agent-rows-get "romacs_eval") :row) input)))
     ;; One line, in Lisp's colours.
     (should (equal (substring-no-properties row) "◈ λ (defun f () \"doc\")"))
     (should (memq 'font-lock-keyword-face (ensure-list (get-text-property (string-search "defun" row) 'face row))))
     ;; Ended: the form and what it gave, one line; RET, the form whole.
     (should (equal (substring-no-properties (romacs-agent-rows-tests--draw "romacs_eval" :ended input "f"))
                    "◈ λ (defun f () \"doc\") ⇒ f"))
     (should (equal (romacs-agent-rows-tests--draw "romacs_eval" :body input "f")
                    "(defun f ()\n  \"doc\")")))))

(ert-deftest romacs-agent-rows-eval-says-what-it-is-for ()
  (romacs-agent-rows-tests--plain
   (let ((input (romacs-agent-rows-tests--table "code" "(let ((a 1)) a)" "description" "Measure the page")))
     (should (equal (romacs-agent-rows-tests--draw "romacs_eval" :ended input "1") "◈ λ Measure the page"))
     (should (equal (romacs-agent-rows-tests--draw "romacs_eval" :body input "1") "(let ((a 1)) a)"))
     (puthash "description" " " input)
     (should (equal (romacs-agent-rows-tests--draw "romacs_eval" :ended input "1") "◈ λ (let ((a 1)) a) ⇒ 1")))))

(ert-deftest romacs-agent-rows-notices-are-never-the-users-words ()
  "Written by what writes them: a wording changed there fails here."
  (cl-flet ((read (text) (let ((notice (car (romacs-agent-incoming-of text))))
                           (list (plist-get notice :from) (plist-get notice :state) (plist-get notice :text)))))
    (should (equal (read (romacs-agent-watch--message '(:unit "build.service" :output "/tmp/log") "exit 0" "a\nb"))
                   '("build" "ended" "exit 0\na\nb")))
    (should (equal (read (romacs-agent-watch--message '(:unit "build.service") "exit 1")) '("build" "ended" "exit 1")))
    (cl-flet ((verdict (&rest record)
                (concat (romacs-restart--summary
                         (json-parse-string (json-serialize (append record '(:plan (:id "20261226T140228370075-1500561"
                                                                             :target (:exe "/new") :old (:exe "/old"))
                                                                             :phases [(:at 9.5)])))))
                        "\nRecord: /r.json")))
      (should (equal (read (verdict :verdict "verified")) '("Romacs" "restarted" "The new build is running, up in 9.5 s.")))
      (should (equal (seq-take (read (verdict :verdict "rolled-back" :failed "no frame")) 2) '("Romacs" "failed"))))
    (should (equal (read "Romacs restarted into 4a2d2e20 (/opt/r)") '("Romacs" "restarted" "Running 4a2d2e20.")))
    (should (equal (read "Romacs restarted into the build at /opt/r") '("Romacs" "restarted" "Running /opt/r.")))
    (should (equal (read "Romacs restart did not start, this session goes on: no room")
                   '("Romacs" "failed" "It did not restart: no room")))
    (should-not (romacs-agent-incoming-of "Romacs restarted into the old build, why?"))
    (should-not (romacs-agent-incoming-of "Unit tests ended: badly"))
    (should-not (romacs-agent-incoming-of "Romacs restart 2026-04: can we check why it was slow?"))
    (should-not (romacs-agent-incoming-of "Romacs restarted into beta (/opt/a) instead of my branch (/opt/b)"))
    ;; The watched file's name may hold the words around it; RET still has it all.
    (let ((text "New under \"To decide\" in /n/tasks in queue.md (romacs_task_watch):\n- A1"))
      (should (equal (read text) '("tasks in queue.md" "changed" "- A1")))
      (should (equal (plist-get (car (romacs-agent-incoming-of text)) :full) text)))))

(ert-deftest romacs-agent-rows-tables-line-up ()
  (romacs-agent-rows-tests--plain
   (let ((providers "{\"providers\":[{\"providerInstanceId\":\"claude\",\"harness\":\"claude\",\"enabled\":true,\"models\":[1,2]},{\"providerInstanceId\":\"codex-second\",\"harness\":\"codex\",\"enabled\":false,\"models\":[]}]}"))
     (should (equal (romacs-agent-rows-tests--draw "romacs_orchestrator_capabilities" :ended (romacs-agent-rows-tests--table) providers)
                    "◈ ▤ 2 instances · 2 models · 1 enabled"))
     (should (equal (romacs-agent-rows-tests--draw "romacs_orchestrator_capabilities" :body (romacs-agent-rows-tests--table) providers)
                    "✓  claude        claude  2 models\n·  codex-second  codex   0 models")))
   (let ((limits "{\"harnesses\":[{\"harness\":\"claude\",\"suggestion\":\"New work goes to claude2.\",\"accounts\":[{\"account\":\"claude2\",\"pick\":true,\"sessions\":3,\"windows\":[{\"window\":\"5h\",\"used\":58},{\"window\":\"week\",\"used\":27}]}]}]}"))
     (should (equal (romacs-agent-rows-tests--draw "romacs_limits" :ended (romacs-agent-rows-tests--table) limits)
                    "◈ ◔ limits · New work goes to claude2."))
     (should (equal (romacs-agent-rows-tests--draw "romacs_limits" :body (romacs-agent-rows-tests--table) limits)
                    "●  claude2  5h 58%  week 27%  3 sessions")))
   ;; No account: no table, and no error.
   (should (equal (romacs-agent-rows-tests--draw "romacs_limits" :body (romacs-agent-rows-tests--table)
                                                 "{\"harnesses\":[{\"harness\":\"claude\",\"accounts\":[]}]}")
                  ""))))

(ert-deftest romacs-agent-rows-restart-and-dev-check ()
  (romacs-agent-rows-tests--plain
   (should (equal (romacs-agent-rows-tests--draw "romacs_restart_request" :row (romacs-agent-rows-tests--table))
                  "◈ ↻ restart after this turn"))
   (let ((input (romacs-agent-rows-tests--table "worktree" "/w/agent-chat-ui/")))
     (should (equal (romacs-agent-rows-tests--draw "romacs_dev_check" :row input) "◈ ⚑ dev-check · agent-chat-ui"))
     ;; The check is started, its end told the task or left in its report.
     (should (equal (romacs-agent-rows-tests--draw
                     "romacs_dev_check" :ended input
                     (json-serialize (romacs-agent-rows-tests--table
                                      "unit" "romacs-dev-check-x" "report" "/r/x.txt" "watched" t)))
                    "◈ ⚑ dev-check started · told at its end"))
     (should (equal (romacs-agent-rows-tests--draw
                     "romacs_dev_check" :ended input
                     (json-serialize (romacs-agent-rows-tests--table
                                      "unit" "romacs-dev-check-x" "report" "/r/x.txt" "watched" :false)))
                    "◈ ⚑ dev-check started · report /r/x.txt")))))

(ert-deftest romacs-agent-rows-a-new-tool-adds-a-renderer ()
  (unwind-protect
      (progn
        (romacs-agent-rows-define "romacs_test_tool" :row (lambda (_input) "drawn"))
        (should (equal (romacs-agent-rows-tests--draw "romacs_test_tool" :row (romacs-agent-rows-tests--table)) "drawn")))
    (remhash "romacs_test_tool" romacs-agent-rows)))

(ert-deftest romacs-agent-rows-say-what-a-call-came-to ()
  ;; A form and its value on its row.
  (should (equal (substring-no-properties
                  (romacs-agent-rows-tests--draw "romacs_eval" :ended (romacs-agent-rows-tests--table "code" "(buffer-size)") "42"))
                 "◈ λ (buffer-size) ⇒ 42"))
  ;; Any other answer, generically: an error, else a status and what it
  ;; names, a list's length, a line, or how many lines; never the payload.
  (should (equal (substring-no-properties (romacs-agent-rows-outcome "{\"status\":\"queued\",\"title\":\"x\",\"log\":\"…\"}"))
                 " · queued · x"))
  (let ((said (romacs-agent-rows-outcome "{\"error\":\"no such task\",\"status\":\"x\"}")))
    (should (equal (substring-no-properties said) " · no such task"))
    ;; The error in its face, not dimmed.
    (should (eq (get-text-property (string-search "no" said) 'face said) 'romacs-agent-error)))
  ;; An object naming nothing: how many fields.
  (should (equal (substring-no-properties (romacs-agent-rows-outcome "{\"a\":1,\"b\":2}")) " · 2 fields"))
  (should (equal (substring-no-properties (romacs-agent-rows-outcome "[1,2,3]")) " · 3 items"))
  (should (equal (substring-no-properties (romacs-agent-rows-outcome "ok")) " · ok"))
  (should (equal (substring-no-properties (romacs-agent-rows-outcome "a\nb\nc")) " · 3 lines"))
  (should (equal (romacs-agent-rows-outcome "") ""))
  (should (equal (substring-no-properties (romacs-agent-rows-ended "some_tool" nil "● some_tool" "{\"state\":\"done\"}"))
                 "● some_tool · done"))
  ;; A command's: a commit.
  (should (equal (substring-no-properties
                  (romacs-agent-rows-tests--draw "Bash" :ended (romacs-agent-rows-tests--table "command" "git commit -S -m x")
                                                 "[fix/a 8d19aa448] agents: Do it\n 2 files changed"))
                 "$ git commit -S -m x · ✓ committed 8d19aa448 agents: Do it"))
  ;; Its words, a green string or not, have one colour: green is what it came to.
  (let ((row (funcall (plist-get (romacs-agent-rows-get "Bash") :row)
                      (romacs-agent-rows-tests--table "command" "git commit -am 'Split 2'"))))
    (should-not (text-property-not-all 2 (length row) 'face nil row)))
  ;; A command longer than a row holds says its description; RET, itself.
  (should (equal (romacs-agent-rows-tests--draw "Bash" :row (romacs-agent-rows-tests--table
                                                            "command" (make-string 80 ?x) "description" "List the worktrees"))
                 "$ List the worktrees"))
  ;; Details RET shows: a Romacs tool's answer as words, never JSON.
  (should (equal (romacs-agent-rows-details "romacs_buffer_read" nil
                                            "{\"name\":\"notes\",\"size\":12,\"lines\":[\"a\",\"b\"],\"rows\":[{\"x\":1}]}")
                 "name  notes\nsize  12\nlines  a, b\nrows  1 item"))
  (should-not (romacs-agent-rows-details "Read" nil "text")))

(ert-deftest romacs-agent-rows-subagent-tools ()
  (let ((T #'romacs-agent-rows-tests--table) (draw #'romacs-agent-rows-tests--draw))
    ;; Agent: empty output omits trailing dot; conversationId JSON says started; report shows first line.
    (let ((agent (funcall T "description" "AGY Subagent View Engineer" "subagent_type" "self")))
      (should (equal (funcall draw "Agent" :row agent) "⑂ AGY Subagent View Engineer · self"))
      (should (equal (funcall draw "Agent" :ended agent "") "⑂ AGY Subagent View Engineer · self"))
      (should (equal (funcall draw "Agent" :ended agent "{\"conversationId\":\"abc-123\"}")
                     "⑂ AGY Subagent View Engineer · self · started"))
      (should (equal (funcall draw "Agent" :ended agent "All green\nDetails")
                     "⑂ AGY Subagent View Engineer · self · All green")))
    ;; Message subagent: title or shortened UUID, empty output says sent, body quotes message/prompt.
    (let ((msg (funcall T "recipient" "28d33c1f-8496-4613-b467-b6d4b9c66d8b"
                        "recipient_title" "Log Auditor" "message" "Check logs")))
      (should (equal (funcall draw "Message subagent" :row msg) "✉\uFE0E Log Auditor"))
      (should (equal (funcall draw "Message subagent" :ended msg "") "✉\uFE0E Log Auditor · sent"))
      (should (equal (funcall draw "Message subagent" :body msg "") "Check logs")))
    (should (equal (funcall draw "Message subagent" :row
                            (funcall T "recipient" "28d33c1f-8496-4613-b467-b6d4b9c66d8b"))
                   "✉\uFE0E subagent"))
    (should (equal (funcall draw "Message subagent" :body (funcall T "prompt" "Ping") "") "Ping"))
    ;; Claude Code's own: its receipt is no outcome.
    (let ((msg (funcall T "to" "reviewer" "message" "Look again")))
      (should (equal (funcall draw "SendMessage" :ended msg "{\"success\":true,\"message\":\"Message queued\"}")
                     "✉\uFE0E reviewer · sent"))
      (should (equal (romacs-agent-rows-sent "SendMessage" msg) "Look again")))
    ;; To one it knows by id alone: what it is about, never the id, and once.
    (let ((msg (funcall T "to" "ac6b5784481eed621" "summary" "Carry on" "message" "Your work is untouched")))
      (should (equal (funcall draw "SendMessage" :ended msg "{\"success\":true}") "✉\uFE0E subagent · Carry on · sent"))
      (should-not (romacs-agent-rows-sent "SendMessage" msg)))
    ;; A blank summary says nothing: the words are shown.
    (let ((msg (funcall T "to" "ac6b5784481eed621" "summary" " " "message" "Go on")))
      (should (equal (funcall draw "SendMessage" :ended msg "{\"success\":true}") "✉\uFE0E subagent · sent"))
      (should (equal (romacs-agent-rows-sent "SendMessage" msg) "Go on")))
    ;; Manage subagents: list, kill singular/plural, kill_all.
    (should (equal (funcall draw "Manage subagents" :row (funcall T "action" "list")) "◷ list subagents"))
    (should (equal (funcall draw "Manage subagents" :row (funcall T "action" "kill" "conversation_ids" ["a"]))
                   "◷ stop subagent"))
    (should (equal (funcall draw "Manage subagents" :ended
                            (funcall T "action" "kill" "conversation_ids" ["a" "b"]) "")
                   "◷ stopped 2 subagents"))
    (should (equal (funcall draw "Manage subagents" :ended (funcall T "action" "kill_all") "")
                   "◷ stopped all subagents"))
    ;; Define subagent.
    (let ((def (funcall T "name" "reviewer" "description" "Reviews PRs")))
      (should (equal (funcall draw "Define subagent" :row def) "⑂ define reviewer · Reviews PRs"))
      (should (equal (funcall draw "Define subagent" :ended def "") "⑂ defined reviewer")))))

(ert-deftest romacs-agent-rows-skill-indicator ()
  (let ((T #'romacs-agent-rows-tests--table) (draw #'romacs-agent-rows-tests--draw))
    ;; Claude Skill tool renders with the scroll icon and skill face.
    (let* ((input (funcall T "skill" "sol-loop"))
           (styled (funcall (plist-get (romacs-agent-rows-get "Skill") :row) input)))
      (should (equal (substring-no-properties styled) "§ sol-loop"))
      (should (eq (get-text-property 0 'face styled) 'romacs-agent-glyph-skill))
      (should (equal (get-text-property (string-search "sol-loop" styled) 'face styled) '(bold romacs-agent-glyph-skill)))
      (should (equal (funcall draw "Skill" :ended input "ok") "§ sol-loop · loaded")))
    (should (equal (funcall draw "Skill" :row (funcall T "skill" "omarchy" "args" "theme list"))
                   "§ omarchy  theme list"))
    ;; Reading a SKILL.md file renders as a skill load rather than an ordinary file read.
    (let ((skill-read (funcall T "file_path" "/home/u/.gemini/config/skills/emacs-ui/SKILL.md")))
      (should (equal (funcall draw "Read" :row skill-read) "§ emacs-ui"))
      (should (equal (funcall draw "Read" :ended skill-read "a\nb\nc") "§ emacs-ui · 3 lines")))
    (should (equal (funcall draw "Read" :row (funcall T "file_path" "sol-loop/SKILL.md" "offset" 1 "limit" 50))
                   "§ sol-loop:1-50"))
    ;; Ordinary files and lowercase skill.md still render with the read glyph.
    (should (string-prefix-p "◧ " (funcall draw "Read" :row (funcall T "file_path" "/tmp/notes/skill.md"))))
    (should (string-prefix-p "◧ " (funcall draw "Read" :row (funcall T "file_path" "/SKILL.md"))))))

(ert-deftest romacs-agent-rows-declarative-summary-formatter ()
  "Declarative summary and spec helpers format dimmed details, counts and widths."
  (should (equal (romacs-agent-rows-format-summary "mail status" nil "") "mail status"))
  (let ((row (romacs-agent-rows-format-summary
              "search mail" '("abcdefghijklmnop" . 8) '(:count 1 "thread") nil)))
    (should (equal (substring-no-properties row) "search mail · abcdefg… · 1 thread"))
    (should-not (get-text-property 0 'face row))
    (should (eq (get-text-property (string-search "·" row) 'face row) 'romacs-agent-dim)))
  (let ((in (romacs-agent-rows-tests--table "action" "search" "query" "tag:inbox and subject:very-long-line"))
        (out "{\"contacts\":[{\"a\":1},{\"a\":2}],\"total\":5,\"draft\":\"d1\"}"))
    (should (equal (substring-no-properties
                    (romacs-agent-rows-format-spec
                     '("find" (:in "action") (:in "query" 12) (:out "draft") (:count-out "contacts" "contact"))
                     in out))
                   "find · search · tag:inbox a… · d1 · 2 contacts"))
    (should (equal (substring-no-properties
                    (romacs-agent-rows-format-spec
                     '("search" (:count-out "total" "thread")) in out))
                   "search · 5 threads"))))

;;; romacs-agent-rows-tests.el ends here
