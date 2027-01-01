;;; romacs-agent-events-tests.el --- A session's records in SQLite -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-test-socket)
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-events))

(require 'romacs-agent-claude)
(require 'romacs-test-notes)
(require 'romacs-agent-test-stored)

(defun romacs-agent-events-tests--line (seq key value)
  "Record SEQ's line as the supervisor writes it: keys sorted."
  (concat (json-serialize (romacs-mcp--object key value "seq" seq "t" (+ 1794600000.25 seq))) "\n"))

(ert-deftest romacs-agent-events-journal-page-keeps-agy-steers-with-the-open-reply ()
  "A steer needs the start of its reply, even after a superseded response."
  (let* ((dir (make-temp-file "agy-page-" t))
         (journal (expand-file-name "journal.jsonl" dir))
         (session (romacs-agent--make :id "agy-page" :dir dir :harness 'agy :provider "agy"))
         (handle nil))
    (unwind-protect
        (progn
          (with-temp-file journal
            (cl-flet* ((rpc-id (n) (format "session/prompt:%d" n))
                       (line (n key &rest fields)
                         (insert (romacs-agent-events-tests--line n key (apply #'romacs-mcp--object fields))))
                       (prompt (n text)
                         (let ((block (romacs-mcp--object "type" "text" "text" text)))
                           (line n "in" "id" (rpc-id n) "method" "session/prompt" "romacsRequest" n
                                 "params" (romacs-mcp--object "prompt" (vector block)))))
                       (answer (n id stop)
                         (line n "out" "id" (rpc-id id) "result" (romacs-mcp--object "stopReason" stop)))
                       (chunk (n text)
                         (let* ((block (romacs-mcp--object "type" "text" "text" text))
                                (update (romacs-mcp--object "sessionUpdate" "agent_message_chunk" "content" block)))
                           (line n "out" "method" "session/update" "params" (romacs-mcp--object "update" update)))))
              (prompt 1 "older") (answer 2 1 "cancelled")
              (prompt 3 "first") (chunk 4 "Part 1")
              (prompt 5 "steer A") (answer 6 3 "end_turn")
              (prompt 7 "steer B") (chunk 8 "Part 2") (answer 9 7 "end_turn")))
          (setq handle (romacs--harness-log-open (list journal) 'journal))
          (let* ((page (romacs-agent-events-journal-read-page session handle '(2 524288 4194304)))
                 (records (romacs-agent-events-journal-records (plist-get page :items))))
            (should (equal (mapcar (lambda (r) (gethash "seq" r)) records) '(3 4 5 6 7 8 9)))))
      (when handle (romacs--harness-log-close handle))
      (delete-directory dir t))))

(defun romacs-agent-events-tests--turn (n seq)
  "Turn N's lines from SEQ: its prompt, its answer, its result."
  (concat (romacs-agent-events-tests--line
           seq "in" (romacs-mcp--object "message" (romacs-mcp--object "content" (format "question %d" n) "role" "user")
                                        "romacsRequest" n "type" "user"))
          (romacs-agent-events-tests--line
           (+ seq 1) "out" (romacs-mcp--object
                            "message" (romacs-mcp--object
                                       "content" (vector (romacs-mcp--object "text" (format "answer %d" n) "type" "text"))
                                       "id" (format "m%d" n))
                            "parent_tool_use_id" :null "type" "assistant"))
          (romacs-agent-events-tests--line
           (+ seq 2) "out" (romacs-mcp--object "result" (format "answer %d" n) "type" "result"))))

(defun romacs-agent-events-tests--count (needle text)
  "How many times NEEDLE is in TEXT."
  (let ((n 0) (at 0))
    (while (setq at (string-search needle text at)) (setq n (1+ n) at (1+ at)))
    n))

(defun romacs-agent-events-tests--with-session (turns body)
  "Call BODY with a session whose journal holds a run note and TURNS
turns, and its journal's file; a state root of its own."
  (let* ((root (romacs-test-socket-directory "romacs-events-"))
         (process-environment (append (list (concat "XDG_STATE_HOME=" root "/state")
                                            (concat "XDG_RUNTIME_DIR=" root "/run"))
                                      process-environment))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent--launched (make-hash-table :test #'equal))
         (romacs-agent--held-notes (make-hash-table :test #'equal))
         (id "e7e70000-2222-4333-8444-555566667777")
         (dir (expand-file-name id (romacs-agent--state-root)))
         (journal (expand-file-name "journal.jsonl" dir)))
    (unwind-protect
        (progn
          (make-directory dir t)
          (romacs-agent--write-json (expand-file-name "manifest.json" dir)
                                    (romacs-mcp--object "id" id "harness" "claude" "provider" "claude" "cwd" root
                                                        "title" "events" "titleAuto" :false "argv" []
                                                        "options" (romacs-mcp--object)))
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region (concat (romacs-agent-events-tests--line 1 "note" (romacs-mcp--object "type" "run"))
                                  (mapconcat (lambda (n) (romacs-agent-events-tests--turn n (+ 2 (* 3 (1- n)))))
                                             (number-sequence 1 turns) ""))
                          nil journal nil 'silent))
          (romacs-agent--load dir)
          (funcall body (romacs-agent-get id) journal))
      (when (cdr romacs-agent-store--db) (ignore-errors (sqlite-close (cdr romacs-agent-store--db))))
      (delete-directory root t))))

(defun romacs-agent-events-tests--seqs (session &optional from end)
  "The seqs of SESSION's records, as `romacs-agent--read-journal' reads them."
  (let ((seqs nil))
    (romacs-agent--read-journal session (lambda (record) (push (gethash "seq" record) seqs)) from end)
    (nreverse seqs)))

(defun romacs-agent-events-tests--at (session place)
  "The seq of the record SESSION's records hold at PLACE."
  (car (romacs-agent-events-tests--seqs session place)))

(defun romacs-agent-events-tests--notes-command (session)
  "Capture the notes-only host command for SESSION without spawning it."
  (let (command)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args) (setq command (plist-get args :command)) nil))
              ((symbol-function 'call-process)
               (lambda (program _in _out _display &rest args)
                 (setq command (cons program args)) nil))
              ((symbol-function 'romacs-agent--notes-connect) #'ignore))
      (romacs-agent--launch-notes session))
    command))

(ert-deftest romacs-agent-events-read-as-the-journal-was ()
  ;; Imported by an earlier build: the same records, the same tail,
  ;; notes and places, read from SQLite; a host run for it, a harness's
  ;; or one for notes alone, numbers on past them and writes none there.
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (let ((romacs-agent-store--db nil))
    (romacs-agent-events-tests--with-session
     12
     (lambda (session journal)
       (let* ((seqs (romacs-agent-events-tests--seqs session))
              (tail (romacs-agent--journal-tail session 3))
              (tail-seq (romacs-agent-events-tests--at session (car tail)))
              (after (romacs-agent-events-tests--seqs session (romacs-agent--journal-after session 20)))
              (notes (length (romacs-agent--journal-notes session "run")))
              (recorded (romacs-agent--recorded-p session))
              (last (gethash "seq" (romacs-agent--journal-last session '("romacsRequest") #'romacs-agent--record-request))))
         (should (romacs-agent-test-import session))
         (should (romacs-agent-events-p session))
         (should-not (file-exists-p journal))
         (should (equal (romacs-agent-events-tests--seqs session) seqs))
         (let ((tail2 (romacs-agent--journal-tail session 3)))
           (should (equal (cdr tail2) (cdr tail)))
           (should (equal (romacs-agent-events-tests--at session (car tail2)) tail-seq)))
         (should (equal (romacs-agent-events-tests--seqs session (romacs-agent--journal-after session 20)) after))
         (should-not (romacs-agent--journal-after session 999))
         (should (= (length (romacs-agent--journal-notes session "run")) notes))
         (should (eq (romacs-agent--recorded-p session) recorded))
         ;; Read from their ends as the journal's were.
         (should (= (gethash "seq" (romacs-agent--journal-last session '("romacsRequest") #'romacs-agent--record-request)) last))
         ;; Its hosts number on past them, never given the store.
         (let ((floor (list "--seq-floor" (number-to-string (car (last seqs)))))
               (command (romacs-agent--host-command session '("claude") nil nil)))
           (should (cl-search floor command :test #'equal))
           (should-not (member "--store" command))
           (setq command (romacs-agent-events-tests--notes-command session))
           (should (member "--notes-only" command))
           (should (cl-search floor command :test #'equal))
           (should-not (member "--ring" command)))
         (remhash (romacs-agent-id session) romacs-agent--note-hosts)
         ;; With no supervisor, Romacs's own note goes to its journal, past
         ;; SQLite's records, and is read back after them.
         (romacs-agent--note session (romacs-mcp--object "type" "selection"))
         (should (equal (romacs-agent-events-tests--seqs session) (append seqs (list (1+ (car (last seqs)))))))
         (should (= (length (romacs-agent--journal-notes session "selection")) 1))
         (should (romacs-agent--note-p (romacs-agent--journal-last session '("selection") #'always) "selection"))
         (should (romacs-agent--note-p (car (last (romacs-agent--journal-records session))) "selection")))))))

;; Its journal kept beside its import or gone, an old chat SQLite went on
;; past: a note since, journaled past SQLite's records, hides none of them
;; from its state or its chat.
(ert-deftest romacs-agent-events-a-note-past-an-old-chat-hides-none-of-it ()
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (require 'romacs-agent-log)
  (dolist (kept '(nil t))
    (let ((romacs-agent-store--db nil)
          (romacs-agent-log--chats (make-hash-table :test #'equal)))
      (romacs-agent-events-tests--with-session
       3
       (lambda (session journal)
         (should (romacs-agent-test-import session kept))
         (dolist (line (split-string (concat (romacs-agent-events-tests--turn 4 11) (romacs-agent-events-tests--turn 5 14))
                                     "\n" t))
           (romacs-agent-test-append session (json-parse-string line)))
         (setf (romacs-agent-seq session) 16)
         ;; All its journal holds, if it is kept, SQLite holds: none of it is read.
         (should (equal (romacs-agent-events-seam session) '(17)))
         (let ((kept-bytes (or (file-attribute-size (file-attributes journal)) 0)))
           (romacs-agent--note session (romacs-mcp--object "type" "selection"))
           (should (string-search "\"seq\":17" (with-temp-buffer (insert-file-contents journal) (buffer-string))))
           ;; Read from the note on: the copy kept before it is not read.
           (should (equal (romacs-agent-events-seam session) (cons 17 kept-bytes))))
         (let ((dir (romacs-agent-dir session)) (id (romacs-agent-id session)))
           (clrhash romacs-agent--sessions)
           (romacs-agent--load dir)
           (let* ((loaded (romacs-agent-get id))
                  (chat (romacs-agent-log-show loaded)))
             (unwind-protect
                 (let ((text (with-current-buffer chat
                               (buffer-substring-no-properties (point-min) romacs-agent-log--end))))
                   (should (equal (list kept (romacs-agent-reply loaded)) (list kept "answer 5")))
                   (dolist (n '(1 2 3 4 5))
                     (should (equal (list kept n (romacs-agent-events-tests--count (format "question %d" n) text))
                                    (list kept n 1)))))
               (kill-buffer chat)))))))))

(ert-deftest romacs-agent-events-earlier-draws-each-turn-once ()
  ;; An old chat resumed, its journal kept by its import, paged back with
  ;; Earlier: each prompt once, in order, whether SQLite went on past the
  ;; copy kept (turns 4 and 5) or not.
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (require 'romacs-agent-log)
  (dolist (in-sqlite '(nil (4 5)))
    (let ((romacs-agent-store--db nil)
          (romacs-agent-log--chats (make-hash-table :test #'equal)))
      (romacs-agent-events-tests--with-session
       3
       (lambda (session journal)
         (should (romacs-agent-test-import session t))
         (dolist (n in-sqlite)
           (dolist (line (split-string (romacs-agent-events-tests--turn n (+ 2 (* 3 (1- n)))) "\n" t))
             (romacs-agent-test-append session (json-parse-string line))))
         (dolist (n (number-sequence (if in-sqlite 6 4) 20))
           (write-region (romacs-agent-events-tests--turn n (+ 2 (* 3 (1- n)))) nil journal t 'silent))
         (let ((dir (romacs-agent-dir session)))
           (clrhash romacs-agent--sessions)
           (let ((chat (romacs-agent-log-show (romacs-agent--load dir))))
             (unwind-protect
                 (with-current-buffer chat
                   (let ((pages 0) (prompts nil))
                     (while (and romacs-agent-log--from (< pages 30))
                       (setq pages (1+ pages))
                       (romacs-agent-log-earlier))
                     (goto-char (point-min))
                     (while (re-search-forward "question \\([0-9]+\\)" romacs-agent-log--end t)
                       (push (string-to-number (match-string 1)) prompts))
                     (should (equal (list in-sqlite (nreverse prompts)) (list in-sqlite (number-sequence 1 20))))))
               (kill-buffer chat)))))))))

(ert-deftest romacs-agent-events-turns-count-both-parts ()
  ;; An old chat resumed, loaded from its tail: its turns are SQLite's
  ;; and its journal's past them, a Codex subagent's none of either's.
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (require 'romacs-agent-tools)
  (let ((romacs-agent-store--db nil)
        (ended (lambda (seq id)
                 (romacs-agent-events-tests--line
                  seq "out" (romacs-mcp--object
                             "method" "turn/completed"
                             "params" (romacs-mcp--object "turn" (romacs-mcp--object "id" id "rootTurnId" "t1")))))))
    (romacs-agent-events-tests--with-session
     2
     (lambda (session journal)
       (write-region (concat (funcall ended 8 "t2") (funcall ended 9 "t1")) nil journal t 'silent)
       (should (romacs-agent-test-import session))
       (write-region (concat (romacs-agent-events-tests--turn 4 11) (funcall ended 14 "t3")) nil journal nil 'silent)
       (let ((dir (romacs-agent-dir session)))
         (clrhash romacs-agent--sessions)
         (let ((loaded (romacs-agent--load dir)))
           (puthash loaded 0 romacs-agent--turns-partial)
           (romacs-agent-tools--count-turns (romacs-agent-id loaded))
           (should (= (romacs-agent-turns loaded) 4))))))))

(defun romacs-agent-events-tests--agy (seq &rest events)
  "Journal lines from SEQ.  Positive IDs prompt, negative IDs answer."
  (mapconcat
   (lambda (event)
     (prog1
         (pcase event
           ('exit (romacs-agent-events-tests--line seq "exit" 0))
           ((pred stringp) (romacs-agent-events-tests--line seq "note" (romacs-mcp--object "type" event)))
           (_ (let ((id (format "session/prompt:%d" (abs event))))
                (if (> event 0)
                    (romacs-agent-events-tests--line
                     seq "in" (romacs-mcp--object "id" id "method" "session/prompt" "romacsRequest" event))
                  (romacs-agent-events-tests--line
                   seq "out" (romacs-mcp--object "id" id "result"
                                                 (romacs-mcp--object "stopReason" (if (= event -1) "cancelled" "end_turn"))))))))
       (cl-incf seq)))
   events ""))

(ert-deftest romacs-agent-events-imported-steers-count-only-replies-still-due ()
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (let ((romacs-agent-store--db nil))
    (romacs-agent-events-tests--with-session
     0
     (lambda (session journal)
       (write-region (concat (romacs-agent-events-tests--agy 2 1 2 -1 -2 1 2 -2 -1 1 -1)
                             (romacs-agent-events-tests--agy 12 1 2 "run" -1 1 'exit 2 -1 1 2 "renew" -1)
                             (apply #'romacs-agent-events-tests--agy 24 (number-sequence 1 18))
                             (romacs-agent-events-tests--agy 42 -1 -2 -18))
                     nil journal t 'silent)
       (should (romacs-agent-test-import session))
       (should (equal (mapcar (lambda (end) (romacs-agent-events-turns session end))
                              '(5 6 9 10 12 16 20 24 43 44 nil))
                      '(0 1 2 2 3 4 5 6 7 7 8)))))))

(ert-deftest romacs-agent-events-agy-tool-input-is-not-a-prompt-reply ()
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (let ((romacs-agent-store--db nil))
    (romacs-agent-events-tests--with-session
     0
     (lambda (session journal)
       (let* ((input (romacs-mcp--object "id" "session/prompt:1"))
              (update (romacs-mcp--object "sessionUpdate" "tool_call" "rawInput" input))
              (out (romacs-mcp--object "method" "session/update" "params" (romacs-mcp--object "update" update))))
         (write-region (concat (romacs-agent-events-tests--agy 2 1 2)
                               (romacs-agent-events-tests--line 4 "out" out)
                               (romacs-agent-events-tests--agy 5 -1 -2))
                       nil journal t 'silent))
       (should (romacs-agent-test-import session))
       (should (equal (mapcar (lambda (end) (romacs-agent-events-turns session end)) '(5 6 7))
                      '(0 0 1)))))))

(defun romacs-agent-events-tests--overlap (prefix overlap)
  "Import PREFIX and OVERLAP, then resume with OVERLAP and one new turn.
Return the prefix, combined and journal counts."
  (let ((romacs-agent-store--db nil))
    (romacs-agent-events-tests--with-session
     0
     (lambda (session journal)
       (let* ((start (+ 2 (length prefix)))
              (shared (apply #'romacs-agent-events-tests--agy start overlap))
              (next (+ start (length overlap))))
         (write-region (concat (apply #'romacs-agent-events-tests--agy 2 prefix) shared) nil journal t 'silent)
         (should (romacs-agent-test-import session))
         (write-region (concat shared (romacs-agent-events-tests--agy next 3 -3)) nil journal nil 'silent)
         (clrhash romacs-agent--sessions)
         (let ((loaded (romacs-agent--load (romacs-agent-dir session))))
           (should (equal (romacs-agent-events-seam loaded) (cons start 0)))
           (should (= (romacs-agent-tools--turns-kept loaded (1- start))
                      (romacs-agent-events-turns loaded start)))
           (should (gethash loaded romacs-agent--turns-partial))
           (romacs-agent-tools--count-turns (romacs-agent-id loaded))
           (should-not (gethash loaded romacs-agent--turns-partial))
           (list (romacs-agent-events-turns loaded start) (romacs-agent-turns loaded)
                 (romacs--journal-turn-count journal (1+ next)))))))))

(ert-deftest romacs-agent-events-agy-replacement-before-the-journal ()
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (require 'romacs-agent-tools)
  ;; Prefix alone, combined, journal alone.  The shared answer needs the missing prompt.
  (should (equal (list (romacs-agent-events-tests--overlap '(1 2 -2) '(-1))
                       (romacs-agent-events-tests--overlap '(1 2) '(-1 -2))
                       (romacs-agent-events-tests--overlap '(1) '(2 -2 -1))
                       (romacs-agent-events-tests--overlap '(1) '(-1))
                       (romacs-agent-events-tests--overlap '(1 2) '("run" -1 -2)))
                 '((1 2 2) (0 2 3) (0 2 3) (0 2 2) (0 3 3))))
  ;; When both prompts are retained, the journal already owns the exclusion.
  (pcase-let ((`(,before ,combined ,native) (romacs-agent-events-tests--overlap nil '(1 2 -1 -2))))
    (should (equal (list before combined) (list 0 native)))))

(ert-deftest romacs-agent-events-partial-recount-across-an-agy-steer ()
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (require 'romacs-agent-tools)
  (let ((romacs-agent-store--db nil))
    (romacs-agent-events-tests--with-session
     0
     (lambda (session journal)
       (write-region (romacs-agent-events-tests--agy 2 1 2 -1 -2 3 -3) nil journal t 'silent)
       (should (romacs-agent-test-import session))
       ;; Only the answer to 3 overlaps.  Its prompt stays in SQLite.
       (write-region (romacs-agent-events-tests--agy 7 -3 4 5 -5) nil journal nil 'silent)
       (clrhash romacs-agent--sessions)
       (let ((loaded (romacs-agent--load (romacs-agent-dir session))))
         (should (gethash loaded romacs-agent--turns-partial))
         (romacs-agent-tools--count-turns (romacs-agent-id loaded))
         (should-not (gethash loaded romacs-agent--turns-partial))
         (should (= (romacs-agent-turns loaded) 3)))))))

;; An old chat resumed, its journal begun anew or kept by its import:
;; its last turns and the place after a record are found in its journal
;; past SQLite's, and only before it in SQLite.
(ert-deftest romacs-agent-events-tail-and-after-read-both-parts ()
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (dolist (kept '(nil t))
    (let ((romacs-agent-store--db nil))
      (romacs-agent-events-tests--with-session
       3
       (lambda (session journal)
         (should (romacs-agent-test-import session kept))
         (dolist (n (number-sequence 4 8))
           (write-region (romacs-agent-events-tests--turn n (+ 2 (* 3 (1- n)))) nil journal t 'silent))
         ;; Prompts at seqs 2 5 8 in SQLite, 11 14 17 20 23 past it.
         (should (equal (list kept (romacs-agent--journal-tail session 2)) (list kept '(20 . 2))))
         ;; A journal begun anew is never cut at its first prompt: SQLite's
         ;; last turn is drawn too.  One kept holds what came before it.
         (should (equal (list kept (romacs-agent--journal-tail session 5)) (list kept (if kept '(11 . 5) '(8 . 6)))))
         (should (equal (list kept (romacs-agent--journal-tail session 7)) (list kept '(5 . 7))))
         (should (equal (list kept (romacs-agent--journal-tail session 8)) (list kept '(nil . 8))))
         (should (equal (list kept (romacs-agent-tail-start session 1 1000 17)) (list kept 14)))
         ;; Ended past the seam, wanting turns from before it.
         (should (equal (list kept (romacs-agent--journal-tail session 3 17)) (list kept '(8 . 3))))
         ;; No more records than asked for, the journal's counted too.
         (should (equal (list kept (romacs-agent-tail-start session 7 4)) (list kept 22)))
         (should (equal (list kept (mapcar (lambda (seq) (romacs-agent--journal-after session seq)) '(5 15 25 99)))
                        (list kept '(6 16 26 nil)))))))))

;; An old chat resumed, a turn past its seam longer than a journal's
;; tail is looked for in: its last turns asked for still all come, from
;; its journal and SQLite.
(ert-deftest romacs-agent-events-tail-past-the-scan-budget ()
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (dolist (kept '(nil t))
    (let ((romacs-agent-store--db nil)
          (romacs-agent-journal-tail-bytes 4096))
      (romacs-agent-events-tests--with-session
       3
       (lambda (session journal)
         (should (romacs-agent-test-import session kept))
         ;; Turn 4's prompt at 11, a long record of it at 12, its end at 14.
         (let ((prompt (split-string (romacs-agent-events-tests--turn 4 11) "\n" t))
               (end (split-string (romacs-agent-events-tests--turn 4 12) "\n" t)))
           (write-region (concat (car prompt) "\n"
                                 (romacs-agent-events-tests--line
                                  12 "out" (romacs-mcp--object "type" "system" "text" (make-string 20000 ?x)))
                                 (mapconcat (lambda (line) (concat line "\n")) (cdr end) "")
                                 (romacs-agent-events-tests--turn 5 15))
                         nil journal t 'silent))
         (should (equal (list kept (romacs-agent--journal-tail session 3)) (list kept '(8 . 3))))
         (should (equal (list kept (romacs-agent-tail-start session 3 1000)) (list kept 8))))))))

(ert-deftest romacs-agent-events-past-finds-the-seam-by-halves ()
  ;; A journal's first record from a seq on, and the one before it, found
  ;; by halves: each seq's, lines longer than a read among them, a note's
  ;; seq at its line's start.
  (let ((journal (make-temp-file "romacs-events-past-")) (offsets nil))
    (unwind-protect
        (progn
          (with-temp-file journal
            (dolist (seq '(1 2 3 7 8 9 12))
              (push (cons seq (1- (point))) offsets)
              (insert (if (= seq 8)
                          (romacs-agent-events-tests--line seq "note" (romacs-mcp--object "type" "run"))
                        (concat (json-serialize (romacs-mcp--object "out" (make-string (if (memq seq '(3 9)) 40000 10) ?x)
                                                                    "seq" seq "t" 1.0))
                                "\n")))))
          (dolist (end '(1 2 4 7 8 10 12 13))
            (let ((at (cl-find-if (lambda (cell) (>= (car cell) end)) (reverse offsets)))
                  (before (cl-find-if (lambda (cell) (< (car cell) end)) offsets)))
              (should (equal (list end (romacs-agent-events--past journal end))
                             (list end (cons (cdr at) (car before))))))))
      (delete-file journal))))

(ert-deftest romacs-agent-events-a-store-not-read-is-an-error ()
  ;; Its store there but not readable: an old chat's load and its host's
  ;; numbering say so, never an empty session numbered from 1.
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (let ((romacs-agent-store--db nil) (romacs-agent-store--id-sets nil))
    (romacs-agent-events-tests--with-session
     3
     (lambda (session _journal)
       (should (romacs-agent-test-import session))
       (when (cdr romacs-agent-store--db) (sqlite-close (cdr romacs-agent-store--db)))
       (setq romacs-agent-store--db nil)
       (setq romacs-agent-store--id-sets nil)
       (clrhash romacs-agent--sessions)
       (let ((file (romacs-agent-store--file)))
         (unwind-protect
             (progn
               (set-file-modes file 0)
               (should-error (romacs-agent--load (romacs-agent-dir session)) :type 'romacs-agent-store-unread)
               (should-error (romacs-agent--seq-floor session) :type 'romacs-agent-store-unread))
           (set-file-modes file #o600)))))))

(ert-deftest romacs-agent-events-long-session-loads-from-its-last-prompt ()
  ;; An ended session SQLite holds is read from its last prompt on, not
  ;; from its first record; its turns are counted when asked.
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (let ((romacs-agent-store--db nil))
    (romacs-agent-events-tests--with-session
     200
     (lambda (session _journal)
       (should (romacs-agent-test-import session))
       (let ((dir (romacs-agent-dir session)) (id (romacs-agent-id session)) (read 0))
         (clrhash romacs-agent--sessions)
         (cl-letf* ((record (symbol-function 'romacs-agent--record))
                    ((symbol-function 'romacs-agent--record)
                     (lambda (&rest args) (cl-incf read) (apply record args))))
           (romacs-agent--load dir))
         (let ((loaded (romacs-agent-get id)))
           (should (<= read 3))
           (should (= (romacs-agent-turns loaded) 1))
           (should (equal (romacs-agent-reply loaded) "answer 200"))
           (should (gethash loaded romacs-agent--turns-partial))
           (should (= (romacs-agent-events-turns loaded) 200))))))))

(ert-deftest romacs-agent-events-end-is-when-its-record-says ()
  "A thread loaded with no supervisor, from its journal or SQLite, whole or
from its last prompt on, ended when its last result was written: no earlier
than was noted, and not now where no record says when."
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (pcase-dolist (`(,turns ,import) '((3 nil) (3 t) (200 t)))
    (pcase-dolist (`(,dated ,noted ,ended) '((t :null last) (t 1794700000.0 1794700000.0) (nil :null nil) (nil 5.0 5.0)))
      (let ((romacs-agent-store--db nil))
        (romacs-agent-events-tests--with-session
         turns
         (lambda (session journal)
           (unless dated
             (with-temp-file journal
               (insert-file-contents journal)
               (while (re-search-forward "\"t\":[0-9.]+,\\|,\"t\":[0-9.]+" nil t) (replace-match ""))))
           (when import (should (romacs-agent-test-import session)))
           (romacs-agent--manifest-put session "options" (romacs-mcp--object "parent" "lead") "endedAt" noted)
           (clrhash romacs-agent--sessions)
           (should (equal (list turns import dated (romacs-agent-ended-at (romacs-agent--load (romacs-agent-dir session))))
                          (list turns import dated (if (eq ended 'last) (+ 1794600000.25 1 (* 3 turns)) ended))))))))))

(defun romacs-agent-events-tests--sent-turn (n seq message)
  "Turn N's lines from SEQ, as `romacs-agent-events-tests--turn's, its
prompt MESSAGE (a journal's romacsMessages entry), or none when nil, and
its answer long, so a few turns fill a tail."
  (let ((in (romacs-mcp--object "message" (romacs-mcp--object "content" (format "question %d" n) "role" "user")
                                "romacsRequest" n "type" "user")))
    (when message (puthash "romacsMessages" (vector message) in))
    (concat (romacs-agent-events-tests--line seq "in" in)
            (romacs-agent-events-tests--line (+ seq 1) "out" (romacs-mcp--object "result" (make-string 6000 ?x)
                                                                                 "type" "result")))))

(defun romacs-agent-events-tests--with-tail (body)
  "Call BODY with the id of a session of 60 turns loaded from its tail, the
last one's message `m-sent' its caller's, the caller bound."
  (require 'romacs-agent-tools)
  (let ((romacs-agent-store--db nil)
        (caller "pppppppp-0000-4000-8000-000000000000"))
    (romacs-agent-events-tests--with-session
     0
     (lambda (session journal)
       (dolist (n (number-sequence 1 60))
         (write-region (romacs-agent-events-tests--sent-turn
                        n (+ 2 (* 2 (1- n)))
                        (and (= n 60) (romacs-mcp--object "id" "m-sent" "kind" "message" "inReplyTo" :null
                                                          "from" (romacs-mcp--object "session" caller "name" "lead")
                                                          "text" "question 60" "t" :null)))
                       nil journal t 'silent))
       (let ((dir (romacs-agent-dir session)) (id (romacs-agent-id session)))
         (clrhash romacs-agent--sessions)
         (romacs-agent--load dir)
         (should (gethash (romacs-agent-get id) romacs-agent--turns-partial))
         (should (< (romacs-agent-turns (romacs-agent-get id)) 60))
         (cl-letf (((symbol-function 'romacs-agent-tools--caller) (lambda () caller)))
           (funcall body id)))))))

(defun romacs-agent-events-tests--told (id)
  "What romacs_task_status says of ID's turns and of its messages'."
  (let ((task (romacs-agent-tools--status-of (romacs-mcp--object "taskId" id))))
    (list (gethash "turns" task)
          (mapcar (lambda (row) (list (gethash "messageId" row) (gethash "turn" row))) (gethash "sentMessages" task)))))

(ert-deftest romacs-agent-events-tail-replay-stamps-a-message-s-whole-turn ()
  ;; A long journal loaded from its tail (romacs#408): the message its last
  ;; turn took says that turn's number in full once its turns are counted,
  ;; as `turns' does, not its place in the tail.
  (romacs-agent-events-tests--with-tail
   (lambda (id) (should (equal (romacs-agent-events-tests--told id) '(60 (("m-sent" 60))))))))

(ert-deftest romacs-agent-events-a-lookup-counts-no-turns ()
  (romacs-agent-events-tests--with-tail
   (lambda (id)
     (let ((counts 0))
       (cl-letf (((symbol-function 'romacs--journal-turn-count) (lambda (&rest _) (cl-incf counts) 60)))
         (should (equal (romacs-agent-tools--resolve id) id))
         (should (equal (gethash "taskId" (romacs-agent-tools--ack (romacs-agent-tools--known id))) id)))
       (should (= counts 0))))))

(ert-deftest romacs-agent-events-a-failed-count-is-unknown-and-made-again ()
  (romacs-agent-events-tests--with-tail
   (lambda (id)
     (let ((unknown '(:null (("m-sent" :null)))))
       (cl-letf (((symbol-function 'romacs--journal-turn-count) (lambda (&rest _) (error "Input/output error"))))
         (should (equal (romacs-agent-events-tests--told id) unknown)))
       ;; A turn that cannot wait for it.
       (cl-letf (((symbol-function 'romacs--journal-turn-count) #'ignore))
         (should (equal (romacs-agent-events-tests--told id) unknown)))
       (cl-letf (((symbol-function 'romacs--journal-turn-count) (lambda (&rest _) (signal 'quit nil))))
         (should (eq (condition-case nil (romacs-agent-events-tests--told id) (quit 'quit)) 'quit)))
       (should (equal (romacs-agent-events-tests--told id) '(60 (("m-sent" 60)))))))))

(ert-deftest romacs-agent-events-a-count-adds-what-came-while-it-waited ()
  ;; A turn's end, a host's status with the full count, and another caller's
  ;; whole count, each while the journal is counted.
  (let ((count (symbol-function 'romacs--journal-turn-count)))
    (dolist (case (list (cons (lambda (session) (cl-incf (romacs-agent-turns session))) 61)
                        (cons (lambda (session) (romacs-agent--turns-counted session 60)) 60)
                        (cons (lambda (session) (romacs-agent-tools--count-turns (romacs-agent-id session))) 60)))
      (romacs-agent-events-tests--with-tail
       (lambda (id)
         (let ((meanwhile (car case)))
           (cl-letf (((symbol-function 'romacs--journal-turn-count)
                      (lambda (&rest args)
                        (prog1 (apply count args)
                          (when meanwhile
                            (funcall (prog1 meanwhile (setq meanwhile nil)) (romacs-agent-get id)))))))
             (should (equal (romacs-agent-events-tests--told id) (list (cdr case) '(("m-sent" 60))))))))))))

(ert-deftest romacs-agent-events-a-count-adds-no-turn-folded-later-twice ()
  ;; The host keeps a turn's end before it sends it: in the journal as the
  ;; count begins, it is folded while that waits, or only after it.
  (dolist (when '(during after))
    (romacs-agent-events-tests--with-tail
     (lambda (id)
       (let* ((session (romacs-agent-get id)) (count (symbol-function 'romacs--journal-turn-count))
              (lines (romacs-agent-events-tests--sent-turn 61 122 nil))
              (fold (lambda ()
                      (dolist (line (split-string lines "\n" t))
                        (romacs-agent--record session (romacs-agent--parse-line line))))))
         (should (= (romacs-agent-seq session) 121))
         (write-region lines nil (expand-file-name "journal.jsonl" (romacs-agent-dir session)) t 'silent)
         (cl-letf (((symbol-function 'romacs--journal-turn-count)
                    (lambda (&rest args)
                      (prog1 (apply count args)
                        (when (eq when 'during) (funcall fold))))))
           (should (equal (list when (car (romacs-agent-events-tests--told id)))
                          (list when (if (eq when 'during) 61 60)))))
         ;; Once more too: a record had already ends no turn.
         (dotimes (_ 2) (funcall fold))
         (should (equal (list when (car (romacs-agent-events-tests--told id))) (list when 61))))))))

(ert-deftest romacs-agent-events-a-tail-with-no-record-counts-the-whole-journal ()
  ;; Its host killed in a long last record: the tail read holds none, so the
  ;; session has folded nothing.  All its turns are told, and once only
  ;; however it is attached then: replayed from its start, from a cold
  ;; summary, or read on from its journal's end; or while it is counted.
  (require 'romacs-agent-tools)
  (dolist (how '(replay cold on during))
    (let ((romacs-agent-store--db nil) (count (symbol-function 'romacs--journal-turn-count)))
      (romacs-agent-events-tests--with-session
       0
       (lambda (session journal)
         (dolist (n (number-sequence 1 60))
           (write-region (romacs-agent-events-tests--sent-turn n (* 2 n) nil) nil journal t 'silent))
         (write-region (concat "{\"out\":{\"text\":\"" (make-string (* 5 1024 1024) ?x)) nil journal t 'silent)
         (let* ((dir (romacs-agent-dir session)) (id (romacs-agent-id session))
                (told (lambda () (car (romacs-agent-events-tests--told id))))
                (fold (lambda (text)
                        (dolist (line (split-string text "\n" t))
                          (romacs-agent--record (romacs-agent-get id) (romacs-agent--parse-line line)))))
                (all (lambda () (funcall fold (mapconcat (lambda (n) (romacs-agent-events-tests--sent-turn n (* 2 n) nil))
                                                         (number-sequence 1 60) "")))))
           (clrhash romacs-agent--sessions)
           (setq session (romacs-agent--load dir))
           (should (= (romacs-agent-seq session) 0))
           (cl-letf (((symbol-function 'romacs-agent-tools--caller) #'ignore))
             (if (eq how 'during)
                 (cl-letf (((symbol-function 'romacs--journal-turn-count)
                            (lambda (&rest args) (prog1 (apply count args) (funcall all)))))
                   (should (eq (funcall told) :null)))
               (should (equal (list how (funcall told)) (list how 60))))
             (pcase how
               ('replay (should (= (romacs-agent--attach-from session) 1))
                        (funcall all))
               ('cold (romacs-agent--write-json (expand-file-name "host.json" dir) (romacs-mcp--object "coldAttach" t))
                      (should (= (romacs-agent--attach-from session) 0))
                      (funcall fold (romacs-agent-events-tests--sent-turn 60 120 nil))
                      (romacs-agent--apply-status session (romacs-mcp--object "seq" 121 "turns" 60 "state" "idle")))
               ('on (let ((next (romacs-agent-events-tests--sent-turn 61 122 nil)))
                      (write-region (concat "\n" next) nil journal t 'silent)
                      (romacs-agent--received session (list (list :id "m-late")))
                      (funcall fold next))))
             (should (equal (list how (funcall told)) (list how (if (eq how 'on) 61 60))))
             ;; Its turn is the one it was given to, not moved twice.
             (when (eq how 'on)
               (should (= (plist-get (romacs-agent-received-message session "m-late") :turn) 61))))))))))

(ert-deftest romacs-agent-events-pager-reads-one-snapshot ()
  ;; A pager reads its pages from one snapshot: a record added meanwhile
  ;; is not read.
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (let ((romacs-agent-store--db nil)
        (romacs-agent-events--page 4))
    (romacs-agent-events-tests--with-session
     5
     (lambda (session _journal)
       (romacs-agent-test-import session)
       (let ((pager (romacs-agent-events-pager session)) (seqs nil) (at 0))
         (while at
           (pcase (funcall (car pager) at)
             (`(,lines . ,next)
              (when (eql at 0)
                (romacs-agent-test-append session (romacs-mcp--object "seq" 999 "t" 1.0 "note" (romacs-mcp--object "type" "late"))))
              (setq seqs (append seqs (mapcar (lambda (line) (gethash "seq" (json-parse-string line))) lines))
                    at next))
             (_ (setq at nil))))
         (funcall (cdr pager))
         (should seqs)
         (should-not (memq 999 seqs))
         (should (memq 999 (romacs-agent-events-tests--seqs session))))))))

(ert-deftest romacs-agent-events-replay-a-page-of-seqs-at-a-time ()
  ;; A whole replay from SQLite (a renewal's worker's) reads a page of seqs
  ;; at a time, each a short read, and gives what its journal gave.
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (let ((romacs-agent-store--db nil))
    (romacs-agent-events-tests--with-session
     5
     (lambda (session _journal)
       (let ((from-journal (romacs-agent-events session)) (reads 0))
         (romacs-agent-test-import session)
         (should (romacs-agent-events-p session))
         (cl-letf* ((romacs-agent--events-page 3)
                    (read (symbol-function 'romacs-agent-events-read))
                    ((symbol-function 'romacs-agent-events-read) (lambda (&rest args) (cl-incf reads) (apply read args))))
           (should (equal (romacs-agent-events session) from-journal)))
         (should (> reads 1)))))))

(ert-deftest romacs-agent-events-two-records-of-one-seq-are-kept ()
  ;; A journal holding two records of one seq (a note written beside its
  ;; supervisor's record): both imported, read in their order, a page's
  ;; end never between them.
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (let ((romacs-agent-store--db nil)
        (romacs-agent-events--page 2))
    (romacs-agent-events-tests--with-session
     1
     (lambda (session journal)
       (write-region (romacs-agent-events-tests--line 4 "note" (romacs-mcp--object "type" "selection")) nil journal t 'silent)
       (write-region (romacs-agent-events-tests--line 4 "note" (romacs-mcp--object "type" "beside")) nil journal t 'silent)
       (should (romacs-agent-test-import session))
       (should (equal (romacs-agent-events-tests--seqs session) '(1 2 3 4 4 4)))
       (let ((pager (romacs-agent-events-pager session)) (seen nil) (at 0))
         (while at
           (pcase (funcall (car pager) at)
             (`(,lines . ,next) (setq seen (append seen lines) at next))
             (_ (setq at nil))))
         (funcall (cdr pager))
         (should (= (length seen) 6)))))))

(ert-deftest romacs-agent-events-replay-starts-before-the-first-historical-prompt ()
  (romacs-agent-events-tests--with-session
   0
   (lambda (session journal)
     (setf (romacs-agent-input-seq session) 30
           (romacs-agent-done-seq session) 20
           (romacs-agent-completed-seq session) 20)
     (let ((prompts (cl-loop for text in '("/compact" "continue") for seq from 2
                             collect (romacs-agent-events-tests--line
                                      seq "in" (romacs-mcp--object "type" "user" "romacsRequest" seq "message"
                                                                   (romacs-mcp--object "role" "user" "content" text))))))
       (write-region (string-join prompts "") nil journal t 'silent)
       (should (equal (cl-loop for event in (romacs-agent-events session)
                               when (eq (plist-get event :type) 'input)
                               collect (plist-get event :steer))
                      '(nil t)))
       (let ((copy (romacs-agent-replay-copy session 0))
             (romacs-agent-event-functions nil))
         (dolist (line prompts)
           (romacs-agent-replay-record copy (json-parse-string line)))
         (should (plist-get (romacs-agent-driver-state copy) :compact-turn))))
     (should (= (romacs-agent-input-seq session) 30)))))

(ert-deftest romacs-agent-events-a-replayed-limit-does-not-read-current-account-room ()
  (let* ((session (romacs-agent--make :id "c" :provider "claude" :harness 'claude))
         (copy (romacs-agent-replay-copy session 0))
         (seen nil)
         (romacs-agent-event-functions (list (lambda (_ event) (push event seen)))))
    (cl-letf (((symbol-function 'romacs-agent-room-of)
               (lambda (&rest _) (ert-fail "A replay read the current account"))))
      (romacs-agent--raise copy '(:type done :seq 1 :error t :limit t)))
    (should (equal (plist-get (car seen) :type) 'done))
    (should (= (romacs-agent-done-seq copy) 1))))

(ert-deftest romacs-agent-journal-notes-reads-the-notes-of-a-type ()
  "Only a note of the type is one, wherever its journal says the same, its
text as it was written; END and FROM are bytes."
  (let* ((dir (make-temp-file "romacs-notes-" t)) (coding-system-for-write 'utf-8-unix)
         (session (romacs-agent--make :id "n" :harness 'agy :dir dir))
         (cwd (lambda (seq path) (format "{\"seq\":%d,\"note\":{\"type\":\"cwd\",\"cwd\":\"%s\"}}\n" seq path)))
         (first (funcall cwd 1 "/tmp/α β"))
         (rest (concat "{\"seq\":2,\"out\":{\"type\":\"cwd\",\"text\":\"é\"}}\n"
                       "{\"seq\":3,\"note\":{\"TYPE\":\"cwd\",\"type\":\"run\"}}\n"
                       "{\"seq\":4,\"note\":{\"type\":\"cwd\"\n"))
         (last (funcall cwd 5 "/tmp/γ"))
         (read (lambda (&rest bounds)
                 (mapcar (lambda (note) (gethash "cwd" note))
                         (apply #'romacs-agent--journal-file-notes session "cwd" bounds)))))
    (unwind-protect
        (progn
          (write-region (concat first rest last) nil (expand-file-name "journal.jsonl" dir) nil 'silent)
          (should (equal (funcall read) '("/tmp/α β" "/tmp/γ")))
          (should (equal (funcall read (string-bytes first)) '("/tmp/α β")))
          (should (equal (funcall read nil (string-bytes first)) '("/tmp/γ"))))
      (delete-directory dir t))))

(ert-deftest romacs-agent-events-codex-success-is-not-a-failed-start ()
  (require 'romacs-agent-tools)
  (let ((romacs-agent-store--db nil))
    (romacs-agent-events-tests--with-session
     0
     (lambda (session journal)
       (write-region
        (concat "{\"out\":{\"id\":\"turn/start:1\",\"result\":{\"turn\":{\"error\":null}}},\"seq\":2,\"t\":2}\n"
                "{\"out\":{\"method\":\"turn/completed\",\"params\":{}},\"seq\":3,\"t\":3}\n"
                "{\"out\":{\"id\":\"turn/start:2\",\"error\":{\"message\":\"refused\"}},\"seq\":4,\"t\":4}\n")
        nil journal t 'silent)
       (let ((native (romacs-agent-tools--turns-kept session 4)))
         (should (romacs-agent-test-import session))
         (should (equal (list native (romacs-agent-events-turns session)) '(2 2))))))))

(defun romacs-agent-events-tests--cold-codex-reply (switched)
  "Load a long journal whose last page closes a turn without its reply."
  (require 'romacs-agent-codex)
  (romacs-agent-events-tests--with-session
   0
   (lambda (session journal)
     (let* ((dir (romacs-agent-dir session))
            (seq (if switched 3 1))
            (turn (romacs-mcp--object "id" "main" "status" "completed")))
       (romacs-agent--manifest-put session "harness" "codex" "provider" "codex")
       (when switched
         (romacs-agent--manifest-put session "startHarness" "claude")
         (write-region
          (concat (romacs-agent-events-tests--line 2 "note" (romacs-mcp--object "type" "renew" "harness" "codex"))
                  (romacs-agent-events-tests--line 3 "note" (romacs-mcp--object "type" "run" "harness" "codex")))
          nil journal t 'silent))
       (cl-flet ((line (method params)
                   (romacs-agent-events-tests--line (cl-incf seq) "out" (romacs-mcp--object "method" method "params" params))))
         (write-region
          (concat (line "turn/started" (romacs-mcp--object "turn" turn))
                  (line "item/commandExecution/outputDelta" (romacs-mcp--object "delta" (make-string 270000 ?x)))
                  (line "item/completed" (romacs-mcp--object "turnId" "main" "item"
                                                            (romacs-mcp--object "id" "a" "type" "agentMessage" "text" "done")))
                  (line "account/rateLimits/updated" (romacs-mcp--object))
                  (line "turn/completed" (romacs-mcp--object "threadId" "worker" "turn"
                                                            (romacs-mcp--object "id" "sub" "rootTurnId" "main"
                                                                                "status" "completed")))
                  (line "thread/status/changed" (romacs-mcp--object))
                  (line "turn/completed" (romacs-mcp--object "turn" turn)))
          nil journal t 'silent))
       (clrhash romacs-agent--sessions)
       (romacs-agent-reply (romacs-agent--load dir))))))

(ert-deftest romacs-agent-events-cold-codex-task-retains-last-answer ()
  (should (equal (romacs-agent-events-tests--cold-codex-reply nil) "done")))

(ert-deftest romacs-agent-events-cold-switch-recovers-answer-before-tail ()
  (should (equal (romacs-agent-events-tests--cold-codex-reply t) "done")))

;;; romacs-agent-events-tests.el ends here
