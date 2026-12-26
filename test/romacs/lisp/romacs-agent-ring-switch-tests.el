;;; romacs-agent-ring-switch-tests.el --- A chat that switched to a ring's harness  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-agent-test-state)

;; Loading romacs-agent installs romacs-agent-tools: the endpoint's
;; registrations are left as they were.
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-agy)
  (require 'romacs-agent-claude)
  (require 'romacs-agent-codex)
  (require 'romacs-agent-ui))
(require 'romacs-agent-task-read)

(defun romacs-agent-ring-switch-tests--record (seq key value)
  "The record SEQ holding VALUE under KEY."
  (romacs-mcp--object "seq" seq "t" (+ 1794600000.5 seq) key value))

(defun romacs-agent-ring-switch-tests--agy (seq text)
  "Agy's record SEQ of a message saying TEXT."
  (romacs-agent-ring-switch-tests--record
   seq "out"
   (romacs-mcp--object
    "jsonrpc" "2.0" "method" "session/update"
    "params" (romacs-mcp--object
              "sessionId" "a1"
              "update" (romacs-mcp--object "sessionUpdate" "agent_message_chunk" "messageId" "step-1"
                                           "content" (romacs-mcp--object "type" "text" "text" text))))))

(defun romacs-agent-ring-switch-tests--codex (seq text)
  "Codex's records from SEQ of an item saying TEXT."
  (let ((o #'romacs-mcp--object))
    (cl-flet ((item (seq method)
                (romacs-agent-ring-switch-tests--record
                 seq "out" (funcall o "method" method
                                    "params" (funcall o "item" (funcall o "type" "agentMessage" "id" "i1" "text" text))))))
      (list (item seq "item/started") (item (1+ seq) "item/completed")))))

(defmacro romacs-agent-ring-switch-tests--with (harness &rest body)
  "BODY with `session', begun under agy and switched to HARNESS, whose ring
host keeps its run's note in memory: `journal' has agy's run alone.  It
is as a restart restores it, under the harness its records began in."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "romacs-ring-switch-" t))
          (coding-system-for-write 'utf-8-unix)
          (journal (list (romacs-agent-ring-switch-tests--record
                          1 "note" (romacs-mcp--object "type" "run" "harness" "agy"))
                         (romacs-agent-ring-switch-tests--agy 2 "Said by agy")))
          (session (romacs-agent--make :id "ring-switch" :dir dir :harness 'agy :provider (symbol-name ,harness)
                                       :cwd dir :state 'running :seq 23256
                                       :tools (make-hash-table :test #'equal) :streamed (make-hash-table :test #'equal))))
     (unwind-protect
         (progn
           (romacs-agent--write-json (expand-file-name "manifest.json" dir)
                                     (romacs-mcp--object "id" "ring-switch" "harness" (symbol-name ,harness)
                                                         "startHarness" "agy"))
           (romacs-agent--write-json (expand-file-name "host.json" dir) (romacs-mcp--object "ring" t))
           (write-region (mapconcat (lambda (record) (concat (romacs-agent--json record) "\n")) journal "")
                         nil (expand-file-name "journal.jsonl" dir) nil 'silent)
           ,@body)
       (delete-directory dir t))))

(defun romacs-agent-ring-switch-tests--drawn (session records)
  "The text a chat of SESSION draws of RECORDS."
  (with-temp-buffer
    (romacs-agent-log-mode)
    (setq romacs-agent-log--session session
          romacs-agent-log--end (point-min-marker)
          romacs-agent-log--input (point-min-marker))
    (set-marker-insertion-type romacs-agent-log--end t)
    (romacs-agent-log--separator t)
    (romacs-agent-log--replay-ring session records)
    (buffer-substring-no-properties (point-min) (point-max))))

(ert-deftest romacs-agent-ring-switch-chat-reads-each-record-by-its-harness ()
  ;; The ring no longer holds its run's note: past the journal, its
  ;; records are still its host's harness's, and the journal's agy's.
  (romacs-agent-ring-switch-tests--with 'codex
    (let ((text (romacs-agent-ring-switch-tests--drawn session (romacs-agent-ring-switch-tests--codex 23000 "Said by codex"))))
      (should (string-search "Said by codex" text))
      (should-not (string-search "item/" text)))
    (should (string-search "Said by agy" (romacs-agent-ring-switch-tests--drawn session (cdr journal))))))

(ert-deftest romacs-agent-ring-switch-places-the-end-of-the-journal ()
  (dolist (harness '(codex claude))
    (romacs-agent-ring-switch-tests--with harness
      (should (equal (mapcar (lambda (seq) (romacs-agent--harness-at session seq)) '(1 2 3))
                     (list 'agy 'agy harness)))
      ;; An agy host keeps a journal: its last run note says, as before.
      (romacs-agent--write-json (expand-file-name "host.json" dir) (romacs-mcp--object "ring" :false))
      (should (eq (romacs-agent--harness-at session 3) 'agy)))))

(ert-deftest romacs-agent-ring-switch-task-read-of-a-cut-ring ()
  (romacs-agent-ring-switch-tests--with 'codex
    (cl-letf (((symbol-function 'romacs-agent--fetch-ring)
               (lambda (_) (list :records (romacs-agent-ring-switch-tests--codex 23000 "Said by codex")))))
      (should (member "Said by codex\n" (mapcar (lambda (event) (plist-get event :text))
                                                (car (romacs-agent-task-read--ring-events session))))))))

;;; romacs-agent-ring-switch-tests.el ends here
