;;; romacs-agent-log-steps-tests.el --- A turn's step list in a chat -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state))

(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-log)

(require 'romacs-agent-log-test-page)
  (require 'romacs-agent-wire))

(defvar romacs-agent-log-steps-tests--remote nil
  "Non-nil to draw events as a client of the agent service reads them.")

(defun romacs-agent-log-steps-tests--read (events)
  "EVENTS as the chat gets them, over the wire when it is a remote one."
  (if romacs-agent-log-steps-tests--remote
      (romacs-agent-wire-decode-unit
       (json-parse-string (json-serialize (romacs-agent-wire-unit events)) :null-object :null :false-object :false))
    events))

(defmacro romacs-agent-log-steps-tests--with (harness &rest body)
  "BODY in a chat of a running HARNESS session, a draft typed in it.
`out' takes a line of the harness, its JSON; `text' is the transcript."
  (declare (indent 1))
  `(with-temp-buffer
     (romacs-agent-log-mode)
     (buffer-enable-undo)
     (let* ((session (romacs-agent--make :id "S" :harness ,harness :harness-session "s" :state 'running :title "t"
                                         :tools (make-hash-table :test #'equal)
                                         :streamed (make-hash-table :test #'equal)))
            (chat (current-buffer)) (raised nil) (seq 0)
            (romacs-agent-event-functions (list (lambda (_ event) (push event raised)))))
       (setq romacs-agent-log--session session
             romacs-agent-log--end (point-min-marker) romacs-agent-log--input (point-min-marker))
       (set-marker-insertion-type romacs-agent-log--end t)
       (romacs-agent-log--separator t)
       (goto-char (point-max))
       (insert "my draft")
       (cl-flet* ((draw (event) (romacs-agent-log-draw session event))
                  (out (json)
                    (setq raised nil)
                    (romacs-agent--record session (romacs-mcp--object "seq" (cl-incf seq) "out" (json-parse-string json :null-object :null :false-object :false)))
                    (with-current-buffer chat
                      (mapc #'draw (romacs-agent-log-steps-tests--read (reverse raised)))))
                  (text () (save-restriction (widen) (romacs-agent-log-test-page))))
         (ignore #'draw #'out #'text)
         ,@body))))

(defun romacs-agent-log-steps-tests--agy (kind &rest rest)
  "An `agy acp' line updating its session by KIND, REST its other fields as JSON."
  (format "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s\",\"update\":{\"sessionUpdate\":%S,%s}}}"
          kind (string-join rest ",")))

(defun romacs-agent-log-steps-tests--call (id status &optional steps output)
  "Agy's lines for update_steps call ID ending as STATUS, giving STEPS.
STEPS are (TITLE . STATUS).  OUTPUT is what the call answered."
  (let ((fields (format "\"toolCallId\":%S,\"title\":\"Run update_steps\",\"name\":\"update_steps\",\"kind\":\"other\",\"rawInput\":{\"steps\":[%s]}"
                        id (mapconcat (lambda (s) (json-serialize `(:title ,(car s) :status ,(cdr s)))) steps ","))))
    (list (romacs-agent-log-steps-tests--agy "tool_call" fields "\"status\":\"in_progress\"")
          (romacs-agent-log-steps-tests--agy "tool_call_update" fields (format "\"status\":%S,\"rawOutput\":%S" status (or output ""))))))

(defun romacs-agent-log-steps-tests--codex (note &rest steps)
  "Codex's line for a plan of STEPS, each (STEP . STATUS), saying NOTE."
  (format "{\"method\":\"turn/plan/updated\",\"params\":{\"threadId\":\"s\",\"turnId\":\"t1\",\"explanation\":%s,\"plan\":[%s]}}"
          (if note (format "%S" note) "null")
          (mapconcat (lambda (s) (format "{\"step\":%S,\"status\":%S}" (car s) (cdr s))) steps ",")))

(defconst romacs-agent-log-steps-tests--codex-end
  "{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"s\",\"turn\":{\"id\":\"t1\",\"status\":\"completed\",\"durationMs\":1500}}}")

(defun romacs-agent-log-steps-tests--count (regexp text)
  "How many times REGEXP matches in TEXT."
  (cl-loop with at = 0 while (string-match regexp text at) count t do (setq at (match-end 0))))

(ert-deftest romacs-agent-log-steps-agy-updates-one-block ()
  (dolist (romacs-agent-log-steps-tests--remote '(nil t))
    (romacs-agent-log-steps-tests--with 'agy
      (out (romacs-agent-log-steps-tests--agy "agent_message_chunk" "\"content\":{\"type\":\"text\",\"text\":\"Before.\"}"))
      ;; Both of its sources, the call's and the plan's, are one list.
      (mapc #'out (romacs-agent-log-steps-tests--call "c1" "completed" '(("Look" . "in_progress") ("Patch" . "pending"))))
      (should (string-match-p "Before\\.\n\n. Plan · 0/2 ▾\n  . Look\n  . Patch\n\n\\'" (text)))
      (out (romacs-agent-log-steps-tests--agy "agent_message_chunk" "\"content\":{\"type\":\"text\",\"text\":\"Between.\"}"))
      (goto-char (- (point-max) 3))
      (let ((undo buffer-undo-list))
        (mapc #'out (romacs-agent-log-steps-tests--call "c2" "completed" '(("Look" . "done") ("Patch\nall of it" . "in_progress"))))
        (should (equal (buffer-substring-no-properties (point) (point-max)) "aft"))
        (should (string-suffix-p "my draft" (buffer-string)))
        ;; The steps are none of what undo takes back.
        (should (equal (remq nil undo) (remq nil buffer-undo-list))))
      (let ((tick (buffer-modified-tick)))
        (out (romacs-agent-log-steps-tests--agy
              "plan" "\"entries\":[{\"content\":\"Look\",\"status\":\"completed\"},{\"content\":\"Patch\\nall of it\",\"status\":\"in_progress\"}]"))
        (should (= tick (buffer-modified-tick))))
      (out (romacs-agent-log-steps-tests--agy "agent_message_chunk" "\"content\":{\"type\":\"text\",\"text\":\"After.\"}"))
      (should (string-match-p "\n. Plan · 1/2 ▾\n  . Look\n  . Patch all of it\n\nBetween\\.\n\nAfter\\." (text)))
      (should-not (string-match-p "update_steps\\|Plan: " (text)))
      (should (= 1 (romacs-agent-log-steps-tests--count "Plan" (text)))))))

(ert-deftest romacs-agent-log-steps-leaves-the-draft-its-undo ()
  "A list that grew, then folded as its turn ended, moves what undo takes back."
  (romacs-agent-log-steps-tests--with 'codex
    (out (romacs-agent-log-steps-tests--codex nil '("one" . "inProgress")))
    (undo-boundary)
    (insert " tail")
    (undo-boundary)
    (out (romacs-agent-log-steps-tests--codex nil '("one" . "completed") '("two" . "inProgress")))
    (out romacs-agent-log-steps-tests--codex-end)
    (let ((above (text)) (last-command nil) (this-command 'undo) (pending-undo-list nil))
      (call-interactively #'undo)
      (should (string-suffix-p "my draft" (buffer-string)))
      (should (equal above (text))))))

(ert-deftest romacs-agent-log-steps-takes-a-new-mark-whole ()
  "A plan mark changed mid-turn replaces the old one, its first character too."
  (romacs-agent-log-steps-tests--with 'codex
    (draw '(:type input :text "Go"))
    (let ((romacs-agent-glyph-alist (copy-alist romacs-agent-glyph-alist)))
      (setf (alist-get 'plan romacs-agent-glyph-alist) "P")
      (out (romacs-agent-log-steps-tests--codex nil '("one" . "inProgress")))
      (setf (alist-get 'plan romacs-agent-glyph-alist) "[Q]")
      (out (romacs-agent-log-steps-tests--codex nil '("one" . "inProgress") '("two" . "pending")))
      (out (romacs-agent-log-steps-tests--codex nil '("one" . "completed") '("two" . "inProgress")))
      (should (string-match-p "^\\[Q\\] Plan · 1/2 ▾\n" (text)))
      (should (= 1 (romacs-agent-log-steps-tests--count "Plan" (text)))))))

(ert-deftest romacs-agent-log-steps-keeps-point-and-window ()
  ;; A reader on a step, the block at the window's top, stays there.
  (romacs-agent-log-steps-tests--with 'codex
    (out (romacs-agent-log-steps-tests--codex nil '("one" . "inProgress") '("two" . "pending") '("three" . "pending")))
    (save-window-excursion
      (set-window-buffer (selected-window) chat)
      (goto-char (point-min))
      (search-forward "tw")
      (set-window-point (selected-window) (point))
      (set-window-start (selected-window) (line-beginning-position) t)
      (out (romacs-agent-log-steps-tests--codex "Reordered" '("one" . "completed") '("two" . "inProgress") '("three" . "pending")))
      (should (looking-back "tw" (line-beginning-position)))
      (should (= (window-start) (line-beginning-position))))))

(ert-deftest romacs-agent-log-steps-a-cut-plan-dims-with-its-mark ()
  "A plan folded with steps left has its mark in its heading's face, open too."
  (romacs-agent-log-steps-tests--with 'codex
    (draw '(:type input :text "Go"))
    (out (romacs-agent-log-steps-tests--codex nil '("one" . "completed") '("two" . "inProgress")))
    (cl-flet ((faces () (save-excursion
                          (goto-char (point-min))
                          (search-forward "Plan")
                          (list (get-text-property (line-beginning-position) 'face) (get-text-property (1- (point)) 'face)))))
      (should (equal (faces) '(romacs-agent-log-other romacs-agent-log-other)))
      (out romacs-agent-log-steps-tests--codex-end)
      (should (equal (faces) '(romacs-agent-log-note romacs-agent-log-note))))))

(ert-deftest romacs-agent-log-steps-folds-once-its-turn-ends ()
  (romacs-agent-log-steps-tests--with 'codex
    (let ((long (concat "write " (make-string 300 ?w))))
      (out (romacs-agent-log-steps-tests--codex "Tests first" '("read" . "completed") (cons long "inProgress")))
      (should (string-match-p "Plan · 1/2 ▾\n  Tests first\n  . read\n  . write w+…\n\n\\'" (text)))
      ;; Done, it is ticked, open while the turn goes on: what is under it is read.
      (out (romacs-agent-log-steps-tests--codex nil '("read" . "completed") (cons long "completed")))
      (should (string-match-p "✓ Plan · 2/2 ▾\n  . read\n  . write" (text)))
      (out (romacs-agent-log-steps-tests--codex nil '("read" . "completed") (cons long "inProgress")))
      (should (string-match-p "☐ Plan · 1/2 ▾\n  . read\n  . write" (text)))
      (out romacs-agent-log-steps-tests--codex-end)
      (should (string-match-p "Plan · 1/2 ▸\n\n.* 2s" (text)))
      (should-not (string-match-p "read" (text)))
      ;; RET, from the start of its line, shows every step whole.
      (goto-char (point-min))
      (search-forward "Plan")
      (beginning-of-line)
      (save-window-excursion
        (romacs-agent-log-open)
        (with-current-buffer "*agent output*"
          (should (string-search long (buffer-string)))
          ;; As they are now, not as first drawn.
          (should-not (string-search "Tests first" (buffer-string)))))
      ;; The next turn's is its own.
      (draw '(:type input :text "go on"))
      (out (romacs-agent-log-steps-tests--codex nil '("ship" . "inProgress")))
      (should (string-match-p "Plan · 1/2 ▸\n\n\\(?:.*\n\\)*Plan · 0/1 ▾\n  . ship\n\n\\'"
                              (replace-regexp-in-string "^. Plan" "Plan" (text)))))))

(ert-deftest romacs-agent-log-steps-the-divider-says-the-step ()
  ;; The list scrolls away in a long turn: the divider says where it is.
  (romacs-agent-log-steps-tests--with 'codex
    (cl-flet ((doing () (romacs-agent-log--separator)
                (buffer-substring-no-properties romacs-agent-log--end (point-max))))
      (should-not (string-search "·" (doing)))
      (out (romacs-agent-log-steps-tests--codex nil '("one" . "completed") '("two" . "inProgress") '("three" . "pending")))
      (should (string-search " Working · two " (doing)))
      (setf (plist-get (romacs-agent-driver-state session) :thinking) t)
      (should (string-search " Thinking · two " (doing)))
      (setf (plist-get (romacs-agent-driver-state session) :thinking) nil)
      (out (romacs-agent-log-steps-tests--codex nil '("one" . "completed") '("two" . "completed") '("three" . "completed")))
      (should-not (string-search "3" (doing)))
      (should (string-suffix-p "my draft" (buffer-string))))))

(ert-deftest romacs-agent-log-steps-not-in-the-chat-are-drawn-anew ()
  (romacs-agent-log-steps-tests--with 'codex
    (out (romacs-agent-log-steps-tests--codex nil '("one" . "inProgress")))
    ;; Its text gone, however it went.
    (romacs-agent-log--writing (delete-region (point-min) romacs-agent-log--end))
    (out (romacs-agent-log-steps-tests--codex nil '("one" . "completed") '("two" . "inProgress")))
    (should (string-match-p "\\`\n?. Plan · 1/2 ▾\n  . one\n  . two\n\n\\'" (text)))
    ;; The chat drawn afresh from midway in the turn.
    (romacs-agent-log--clear)
    (out (romacs-agent-log-steps-tests--codex nil '("one" . "completed") '("three" . "inProgress")))
    (should (string-match-p "\\`\n?. Plan · 1/2 ▾\n  . one\n  . three\n\n\\'" (text)))
    ;; Earlier turns above end theirs, the live one goes on.
    (romacs-agent-log--draw-above session nil
                                  (lambda () (draw '(:type steps :steps ((:text "old" :status "doing"))))))
    (out (romacs-agent-log-steps-tests--codex nil '("one" . "completed") '("four" . "inProgress")))
    (should (string-match-p "\\`\n?. Plan · 0/1 ▸\n\n\n?. Plan · 1/2 ▾\n  . one\n  . four\n\n\\'" (text)))
    (should (string-suffix-p "my draft" (buffer-string)))))

(ert-deftest romacs-agent-log-steps-a-failed-call-shows ()
  (romacs-agent-log-steps-tests--with 'agy
    (mapc #'out (romacs-agent-log-steps-tests--call "c1" "failed" '(("Look" . "in_progress")) "bad steps"))
    (should (string-match-p "update_steps" (text)))
    (should (string-match-p "bad steps" (text)))
    (should-not (string-match-p "Plan" (text)))
    (should (equal (mapcar (lambda (e) (plist-get e :state)) (seq-filter (lambda (e) (eq (plist-get e :type) 'tool)) raised))
                   '(failed started)))
    ;; Nor is one that gave no steps hidden.
    (mapc #'out (romacs-agent-log-steps-tests--call "c2" "completed" nil "nothing given"))
    (should (= 2 (romacs-agent-log-steps-tests--count "update_steps" (text))))
    (should-not (plist-get (romacs-agent-driver-state session) :open-tools))))

(ert-deftest romacs-agent-log-steps-a-subagent-s-are-its-own ()
  (romacs-agent-log-steps-tests--with 'claude
    (draw '(:type steps :steps ((:text "mine" :status "doing"))))
    (draw (list :type 'tool :state 'started :id "a" :name "Agent" :input (romacs-mcp--object "description" "dig")))
    (draw '(:type steps :parent "a" :steps ((:text "its" :status "doing"))))
    (draw '(:type steps :parent "a" :steps ((:text "its" :status "doing") (:text "more" :status "todo"))))
    (draw '(:type steps :steps ((:text "mine" :status "doing") (:text "next" :status "todo"))))
    (should (string-match-p "\\`\n?. Plan · 0/2 ▾\n  . mine\n  . next\n\n.*dig.*\n│ . Plan · 0/2 ▾\n│   . its\n│   . more\n\\'" (text)))
    ;; What an older service or journal said of a plan stays a note.
    (draw '(:type status :text "Plan: ✓ a  → b"))
    (should (string-match-p "^· Plan: ✓ a  → b$" (text)))
    ;; Claude Code's list is a call's row.
    (draw (list :type 'tool :state 'started :id "t" :name "TodoWrite"
                :input (romacs-mcp--object "todos" (vector (romacs-mcp--object "content" "x" "status" "pending")))))
    (should (string-match-p "0/1\\|1 todo" (text)))))

;;; romacs-agent-log-steps-tests.el ends here
