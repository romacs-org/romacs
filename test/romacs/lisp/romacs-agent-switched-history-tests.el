;;; romacs-agent-switched-history-tests.el --- The history of a session that switched harness -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'romacs-agent)
(require 'romacs-agent-claude)
(require 'romacs-agent-codex)
(require 'romacs-agent-task-read)
(require 'romacs-agent-agy)
(require 'romacs-agent-log)
(require 'romacs-agent-service)
(require 'romacs-agent-test-ring)
(require 'romacs-agent-test-state)
(require 'romacs-agent-test-stored)

(defun romacs-agent-switched-tests--agy-turn (seq n)
  "An agy turn N's journal lines from SEQ on: its prompt, reply and end."
  (cl-flet ((line (seq key &rest fields)
              (concat (json-serialize (romacs-mcp--object key (apply #'romacs-mcp--object fields) "seq" seq "t" 1.0)) "\n"))
            (text (words) (romacs-mcp--object "type" "text" "text" words)))
    (let ((id (format "session/prompt:%d" n)))
      (concat
       (line seq "in" "id" id "method" "session/prompt"
             "params" (romacs-mcp--object "prompt" (vector (text (format "agy prompt %d" n)))) "romacsRequest" n)
       (line (1+ seq) "out" "method" "session/update"
             "params" (romacs-mcp--object "update" (romacs-mcp--object "sessionUpdate" "agent_message_chunk"
                                                                       "content" (text (format "agy reply %d" n)))))
       (line (+ seq 2) "out" "id" id "result" (romacs-mcp--object "stopReason" "end_turn"))))))

(ert-deftest romacs-agent-switched-to-agy-reads-its-journal-after-the-logs ()
  "A session switched from Claude to agy ends with agy's turns, which only
its journal holds, though that begins past record 1; Claude's come before."
  (let* ((root (make-temp-file "romacs-switched-" t))
         (dir (expand-file-name "s" root))
         (log (expand-file-name "claude.jsonl" root))
         (journal (expand-file-name "journal.jsonl" dir))
         (romacs-agent-log--chats (make-hash-table :test #'equal))
         (session (romacs-agent--make :id "switched" :harness 'agy :provider "agy" :dir dir :cwd root
                                      :harness-session "a"
                                      :imported (list :path log :harness 'claude)
                                      :state 'ended :seq 512))
         (ops (list :unit-budget 1000000 :live-peer-p #'always :epoch (lambda (_) 1) :adapter #'symbol-name
                    :bounded (lambda (events _) (romacs-agent-service--bounded events)) :token #'ignore))
         (chat nil))
    (make-directory dir t)
    (romacs-agent--write-json (expand-file-name "manifest.json" dir)
                              (romacs-mcp--object "id" "switched" "harness" "agy" "startHarness" "claude"))
    (with-temp-file log
      (insert "{\"type\":\"user\",\"uuid\":\"u1\",\"message\":{\"role\":\"user\",\"content\":\"claude prompt\"}}\n"))
    (with-temp-file journal
      (insert (json-serialize (romacs-mcp--object
                               "note" (romacs-mcp--object "type" "run" "harness" "agy" "provider" "agy") "seq" 500 "t" 1.0))
              "\n")
      (dotimes (i 4) (insert (romacs-agent-switched-tests--agy-turn (+ 501 (* 3 i)) (1+ i)))))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent-history-segment-plan)
                   (lambda (&rest _) (list (list :kind 'paged :harness 'claude :paths (list log))
                                           (list :kind 'missing :harness 'agy :id "a")))))
          (cl-flet ((history (upto after turns)
                      (let ((reply (romacs-agent-test-history-read nil ops session upto after turns 20000)))
                        (list (json-serialize (gethash "units" reply)) (gethash "from" reply) (gethash "reset" reply)))))
            ;; Its last turn, then all before it, then the logs alone.
            (pcase-let ((`(,units ,from ,_) (history 512 nil 1)))
              (should (string-search "agy reply 4" units))
              (should-not (string-search "agy reply 3" units))
              (should (= from 510))
              (let ((units (car (history (1- from) nil 9))))
                (should (< (string-search "claude prompt" units) (string-search "agy reply 1" units)
                           (string-search "agy reply 3" units)))
                (should-not (string-search "agy reply 4" units))))
            (let ((units (car (history -1 nil 3))))
              (should (string-search "claude prompt" units))
              (should-not (string-search "agy reply" units)))
            ;; What came after a record: of the journal, else read anew.
            (let ((news (history 512 509 nil)))
              (should (string-search "agy reply 4" (car news)))
              (should-not (string-search "agy reply 3" (car news))))
            (should (eq (nth 2 (history 512 400 nil)) t))
            ;; Before any turn of agy's, the logs are all there is.
            (let ((records (with-temp-buffer (insert-file-contents journal) (buffer-string))))
              (dolist (start (list "" (substring records 0 (1+ (string-search "\n" records)))))
                (write-region start nil journal nil 'silent)
                (should (string-search "claude prompt" (car (history 512 nil 3))))
                (setq chat (romacs-agent-log-show session))
                (should (string-search "claude prompt" (with-current-buffer chat (buffer-string))))
                (kill-buffer chat))
              (write-region records nil journal nil 'silent)))
          (setq chat (romacs-agent-log-show session))
          (should (string-search "agy reply 4"
                                 (with-current-buffer chat (buffer-string))))
          (with-current-buffer chat
            (while romacs-agent-log--from (romacs-agent-log-earlier))
            (should (= (how-many "claude prompt" (point-min) (point-max)) 1))
            (should (string-match-p "claude prompt\\(?:.\\|\n\\)*agy reply 1\\(?:.\\|\n\\)*agy reply 4" (buffer-string)))))
      (when (buffer-live-p chat) (kill-buffer chat))
      (delete-directory root t))))

(defun romacs-agent-switched-tests--remote (session upto)
  "Read all pages of SESSION through UPTO on one connection."
  (let ((ops (list :index (list nil) :unit-budget 1000000 :live-peer-p #'always
                   :epoch (lambda (_) 1) :adapter #'symbol-name :bounded (lambda (evs _) (romacs-agent-service--bounded evs))))
        pages)
    (while upto
      (should (length< pages 5))
      (let* ((reply (romacs-agent-test-history-read nil ops session upto nil 3 100))
             (from (gethash "from" reply)))
        (should (eq (gethash "reset" reply) :false))
        (push (json-serialize (gethash "units" reply)) pages)
        (setq upto (and (integerp from) (1- from)))))
    (apply #'concat pages)))

(defun romacs-agent-switched-tests--rows (text)
  "Read the fixture's prompt and gap rows from TEXT in order."
  (let ((pos 0) rows)
    (while (string-match "Turn [123]\\|log missing\\|Gap in history" text pos)
      (push (match-string 0 text) rows)
      (setq pos (match-end 0)))
    (nreverse rows)))

(defun romacs-agent-switched-tests--read (session reader)
  "What READER shows of SESSION, and how many failures it reports."
  (let* ((romacs-agent--audit-counts (make-hash-table :test #'equal))
         (text
          (pcase reader
            ('task (json-serialize (gethash "items" (romacs-agent-task-read session (romacs-mcp--object)))))
            ('remote (romacs-agent-switched-tests--remote session 0))
            ('chat
             (let ((chat (romacs-agent-log-chat session)))
               (unwind-protect
                   (with-current-buffer chat
                     (cl-loop repeat 5 while romacs-agent-log--from do (romacs-agent-log-earlier))
                     (should-not romacs-agent-log--from)
                     (buffer-substring-no-properties (point-min) (point-max)))
                 (kill-buffer chat)))))))
    (list (romacs-agent-switched-tests--rows text)
          (gethash (list (romacs-agent-harness session) "unreadable") romacs-agent--audit-counts 0))))

(defun romacs-agent-switched-tests--switch (session harness native)
  "Apply the renewal before committing HARNESS and NATIVE, as a host does."
  (let ((target (list :provider (symbol-name harness) :harness harness)))
    (romacs-agent--apply-renewed-event session (list :harness harness :to native))
    (romacs-agent-renew--commit-switch session target native)
    (romacs-agent-renew--switch-to session target)
    (romacs-agent--manifest session nil)))

(defun romacs-agent-switched-tests--refused (dir)
  "Leave the journal of a failed Antigravity sign-in and switch in DIR."
  (let ((records
         (list (list "note" (romacs-mcp--object "type" "run" "harness" "agy"))
               (list "in" (romacs-agent--agy-initialize 1)) (list "written" 2)
               (list "out" (romacs-mcp--object "id" "initialize:1" "result" (romacs-mcp--object "protocolVersion" 1)))
               (list "in" (romacs-agent--agy-request "session/new" 2 (romacs-mcp--object "cwd" dir "mcpServers" [])))
               (list "written" 5)
               (list "out" (romacs-mcp--object "id" "session/new:2" "error" (romacs-mcp--object "code" -32000)))
               (list "exit" 1)
               (list "note" (romacs-mcp--object "type" "renew" "from" "first" "to" :null "harness" "codex")))))
    (with-temp-file (expand-file-name "journal.jsonl" dir)
      (cl-loop for (key value) in records for seq from 1 do
               (insert (json-serialize (romacs-mcp--object key value "seq" seq "t" 1.0)) "\n")))))

(defun romacs-agent-switched-tests--late-note (dir saved)
  "Reopen SAVED after a notes-only host replaced the ring host in DIR."
  (romacs-agent--write-json (expand-file-name "status.json" dir)
                            (romacs-mcp--object "state" "idle" "seq" 40 "doneSeq" 30))
  (romacs-agent--write-json (expand-file-name "host.json" dir) (romacs-mcp--object "notesOnly" t))
  (let ((note (romacs-mcp--object "type" "resume" "state" "cancelled")))
    (write-region (concat (json-serialize (romacs-mcp--object "seq" 41 "t" 2.0 "note" note)) "\n")
                  nil (expand-file-name "journal.jsonl" dir) t 'silent))
  (let ((session (romacs-agent--of-manifest dir saved))
        (romacs-agent-loaded-functions nil))
    (romacs-agent--load-rest session saved)
    (should-not (romacs-agent-renewing session))
    (should (eq (romacs-agent-harness session) 'codex))
    (should (equal (romacs-agent-harness-session session) "thread"))
    (should (equal (romacs-agent-switched-tests--rows (romacs-agent-switched-tests--remote session 41))
                   '("Turn 1")))))

(ert-deftest romacs-agent-switched-before-first-id ()
  "The first Codex conversation survives an earlier harness failing to start."
  (dolist (start '(claude agy))
    (let* ((dir (make-temp-file "ring-first-id" t))
           (file (expand-file-name "manifest.json" dir))
           (log (expand-file-name "sessions/2027/01/01/rollout-test-thread.jsonl" dir))
           (romacs-agent-providers (list (cons "codex" dir)))
           (session (romacs-agent--make :id "first" :dir dir :cwd dir :harness start
                                        :provider (symbol-name start) :state 'ended))
           (romacs-agent-log--chats (make-hash-table :test #'equal)))
      (unwind-protect
          (progn
            (make-directory (file-name-directory log) t)
            (with-temp-file log
              (insert "{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"Turn 1\"}}\n"))
            (romacs-agent--manifest session nil)
            (when (eq start 'agy) (romacs-agent-switched-tests--refused dir))
            (romacs-agent-switched-tests--switch session 'codex nil)
            (romacs-agent--write-json (expand-file-name "host.json" dir) (romacs-mcp--object "ring" t))
            (romacs-agent--apply-session-event session '(:harness-session "thread"))
            (let ((saved (romacs-agent--read-json file)))
              (should (equal (gethash "harnessSession" saved) "thread"))
              (should (equal (gethash "id" (aref (gethash "segments" saved) 0)) "thread"))
              (dolist (reader '(chat task remote))
                (let ((restored (romacs-agent--of-manifest dir saved)))
                  (should (equal (if (eq reader 'remote)
                                     (romacs-agent-switched-tests--rows (romacs-agent-switched-tests--remote restored 40))
                                   (car (romacs-agent-switched-tests--read restored reader)))
                                 '("Turn 1")))))
              (when (eq start 'agy) (romacs-agent-switched-tests--late-note dir saved))
              ;; Older writers kept only the id. Never displace an ambiguous journal.
              (remhash "segments" saved)
              (romacs-agent--write-json file saved)
              (let ((restored (romacs-agent--of-manifest dir saved)))
                (if (eq start 'agy)
                    (should-not (romacs-agent--derive-legacy-segments restored))
                  (should (equal (car (romacs-agent-switched-tests--read restored 'chat)) '("Turn 1")))))))
        (delete-directory dir t)))))

(ert-deftest romacs-agent-switched-twice-before-first-id ()
  "The preallocated Claude id must never be assigned to Codex."
  (dolist (start '(codex claude))
    (let* ((dir (make-temp-file "switch-twice" t))
           (romacs-agent-providers (list (cons "codex" dir) (cons "claude" dir)))
           (session (romacs-agent--make :id "first" :dir dir :cwd dir :harness start
                                        :provider (symbol-name start) :state 'ended)))
      (unwind-protect
          (progn
            (romacs-agent--manifest session nil)
            (romacs-agent--write-json (expand-file-name "host.json" dir) (romacs-mcp--object "ring" t))
            (when (eq start 'claude) (romacs-agent-switched-tests--switch session 'codex nil))
            (romacs-agent-switched-tests--switch session 'claude "new-id")
            (let ((segments (gethash "segments" (romacs-agent--manifest-of session))))
              (should (= (length segments) 1))
              (should (equal (gethash "harness" (aref segments 0)) "claude"))
              (should (equal (gethash "id" (aref segments 0)) "new-id"))))
        (delete-directory dir t)))))

(defun romacs-agent-switched-tests--runs (root harness bad state)
  "Write three HARNESS logs under ROOT with BAD in STATE, returning their session."
  (let ((session (romacs-agent--make :id "neighbours" :harness harness :config-dir root
                                     :harness-session "3" :cwd root :state 'ended))
        segments)
    (dolist (id '("1" "2" "3"))
      (push (list :id id :harness harness :config-dir root) segments)
      (let ((path (expand-file-name id root)))
        (when (file-exists-p path) (delete-file path))
        (unless (and (equal id bad) (eq state 'gone))
          (with-temp-file path
            (unless (and (equal id bad) (eq state 'empty))
              (insert (format (if (eq harness 'claude)
                                  "{\"type\":\"user\",\"message\":{\"content\":\"Turn %s\"}}\n"
                                "{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"Turn %s\"}}\n")
                              id)))))))
    (romacs-agent--set-segments session (nreverse segments))
    session))

(ert-deftest romacs-agent-switched-each-log-stands-alone ()
  "A named log can disappear after lookup. Its neighbours still page in order."
  (let ((root (make-temp-file "neighbours" t))
        (readable (symbol-function 'file-readable-p))
        (romacs-agent-log--chats (make-hash-table :test #'equal))
        mismatches)
    (unwind-protect
        (dolist (harness '(codex claude))
          (dolist (bad '("3" "2" "1"))
            (dolist (state '(gone empty failed))
              (let ((session (romacs-agent-switched-tests--runs root harness bad state))
                    (denied (and (eq state 'failed) (expand-file-name bad root))))
                (cl-letf (((symbol-function 'romacs-agent-history--find-from)
                           (lambda (_h _dir id _cwd) (expand-file-name id root)))
                          ((symbol-function 'file-readable-p)
                           (lambda (file) (and (not (equal denied file)) (funcall readable file)))))
                  (dolist (reader '(chat task remote))
                    ;; A task read covers only the current conversation.
                    (let* ((ids (if (eq reader 'task) '("3") '("1" "2" "3")))
                           (rows (cl-loop for id in ids
                                          for row = (if (equal id bad)
                                                        (pcase state ('gone "log missing") ('failed "Gap in history"))
                                                      (concat "Turn " id))
                                          when row collect row))
                           (actual (romacs-agent-switched-tests--read session reader)))
                      (unless (equal actual (list rows (if (member "Gap in history" rows) 1 0)))
                        (push (list harness bad state reader actual) mismatches)))))))))
      (delete-directory root t))
    (should-not mismatches)))

(ert-deftest romacs-agent-switched-remote-overlap ()
  "A late journal can start inside a readable older log."
  (let ((root (make-temp-file "overlap" t))
        (file-name-handler-alist nil) ; Write the broken archive literally.
        (romacs-agent--audit-counts (make-hash-table :test #'equal)))
    (unwind-protect
        (let ((session (romacs-agent-switched-tests--runs root 'codex "3" 'gone)))
          (setf (romacs-agent-dir session) root (romacs-agent-seq session) 2)
          (with-temp-file (expand-file-name "3.zst" root) (insert "corrupt"))
          (with-temp-file (expand-file-name "journal.jsonl" root)
            (insert "{\"seq\":2,\"in\":{\"method\":\"turn/start\",\"romacsRequest\":2,"
                    "\"params\":{\"input\":[{\"type\":\"text\",\"text\":\"Turn 2\"}]}}}\n"))
          (cl-letf (((symbol-function 'romacs-agent-history--find-from)
                     (lambda (_h _dir id _cwd) (expand-file-name id root))))
            (should (equal (romacs-agent-switched-tests--rows (romacs-agent-switched-tests--remote session 2))
                           '("Turn 1" "Turn 2" "Gap in history")))))
      (delete-directory root t))))

(ert-deftest romacs-agent-switched-import-before-first-turn ()
  "Until a new log has turns, the imported conversation is still visible."
  (let ((root (make-temp-file "import" t))
        (romacs-agent-log--chats (make-hash-table :test #'equal))
        mismatches)
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent-history--find-from)
                   (lambda (_h _dir id _cwd) (expand-file-name id root))))
          (dolist (harness '(claude codex))
            (dolist (state '(empty header gone))
              (let* ((session (romacs-agent-switched-tests--runs root harness "3" state))
                     (expected (if (eq state 'gone) '("Turn 1" "log missing") '("Turn 1"))))
                (setf (romacs-agent-imported session) (list :harness harness :path (expand-file-name "1" root)))
                (romacs-agent--set-segments session (last (romacs-agent-segments session)))
                (when (eq state 'header)
                  (with-temp-file (expand-file-name "3" root)
                    (insert (if (eq harness 'claude)
                                "{\"type\":\"file-history-snapshot\",\"snapshot\":{}}\n"
                              "{\"type\":\"session_meta\",\"payload\":{\"id\":\"3\"}}\n"))))
                (let ((actual (romacs-agent-switched-tests--read session 'chat)))
                  (unless (equal actual (list expected 0))
                    (push (list harness state actual) mismatches)))))))
      (delete-directory root t))
    (should-not mismatches)))

(ert-deftest romacs-agent-switched-empty-log-keeps-late-journal ()
  (let* ((root (make-temp-file "late-journal" t))
         (log (expand-file-name "empty" root))
         (session (romacs-agent--make :id "late" :harness 'claude :cwd root :dir root :state 'ended :seq 2)))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent-history-segment-plan)
                   (lambda (_) (list (list :kind 'paged :harness 'claude :paths (list log))))))
          (with-temp-file log)
          (with-temp-file (expand-file-name "journal.jsonl" root)
            (insert "{\"seq\":2,\"in\":{\"type\":\"user\",\"romacsRequest\":1,\"message\":{\"role\":\"user\",\"content\":\"Turn 1\"}}}\n"))
          (should (string-search "Turn 1" (romacs-agent-switched-tests--remote session 2)))
          (romacs-agent-test-with-store
            (romacs-agent-test-import session)
            (should (equal (romacs-agent-switched-tests--read session 'chat) '(("Turn 1") 0)))))
      (delete-directory root t))))

(provide 'romacs-agent-switched-history-tests)
;;; romacs-agent-switched-history-tests.el ends here
