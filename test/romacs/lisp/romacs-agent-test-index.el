;;; romacs-agent-test-index.el --- Sessions a test writes to disk alone -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; An isolated state root and sessions seeded in it, for the tests of the
;; disk session index.

;;; Code:

(require 'romacs-agent-test-state)
(require 'ert)
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-store)
(require 'romacs-agent-index)
(require 'romacs-agent-summary)
(require 'romacs-agent-board)
(require 'romacs-agent-tools)
(require 'romacs-mcp)
(require 'romacs-test-socket)

(defmacro romacs-agent-test-index-with-no-sqlite (&rest body)
  "Run BODY in an isolated state root where any SQLite call fails the test."
  (declare (indent 0))
  `(let* ((root (file-name-as-directory (make-temp-file "romacs-index-" t)))
          (run (romacs-test-socket-directory "idxns"))
          (romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--children (make-hash-table :test #'equal))
          (romacs-agent--summaries (make-hash-table :test #'equal))
          (romacs-agent--requests (make-hash-table :test #'equal))
          (romacs-agent-ui--unloaded-waiting (make-hash-table :test #'equal))
          (romacs-agent-watch--watches (make-hash-table :test #'equal))
          (romacs-agent-history--listing nil)
          (romacs-agent-board-source romacs-agent-log-local)
          (romacs-agent-board-window-limit 64)
          (romacs-agent-event-functions nil))
     (cl-letf (((symbol-function 'romacs-agent--state-root) (lambda () root))
               ((symbol-function 'romacs-agent--runtime-root) (lambda () run))
               ((symbol-function 'sqlite-open)
                (lambda (&rest _) (ert-fail "Unexpected sqlite-open on disk rows path")))
               ((symbol-function 'sqlite-select)
                (lambda (&rest _) (ert-fail "Unexpected sqlite-select on disk rows path"))))
       (unwind-protect (progn ,@body)
         (delete-directory root t)
         (delete-directory run t)))))

(defun romacs-agent-test-index-id (n)
  "Deterministic UUID for fixture index N."
  (format "%08x-1111-4111-8111-%012x" n n))

(cl-defun romacs-agent-test-index-seed
    (root n harness state &key id (at 1700000000) stamp project title parent request
          status status-harness ring host-run notes-only marker journal failed
          (seen 6) (done 6) settled (input 5) numbered turns)
  "Seed session N (or ID) in ROOT on disk only (no SQLite)."
  (let* ((id (or id (romacs-agent-test-index-id n)))
         (dir (expand-file-name id root))
         (cwd (concat "/work/" (or project "same")))
         (home (expand-file-name (symbol-name harness) root))
         (title (or title (format "Session %s" n)))
         (opts (make-hash-table :test #'equal))
         (path (expand-file-name "manifest.json" dir))
         (session (romacs-agent--make :id id :dir dir :title title :harness harness
                                      :provider (symbol-name harness)
                                      :config-dir home :cwd cwd :state state
                                      :options (append (and parent (list :parent parent))
                                                       (and request (list :request request)))
                                      :input-seq input :seen-seq seen :done-seq done
                                      :settled-seq settled :last-time (float at)
                                      :failed failed)))
    (make-directory dir t)
    (when parent (puthash "parent" parent opts))
    (when request (puthash "request" request opts))
    (romacs-agent--write-json
     path (romacs-mcp--object "id" id "harness" (symbol-name harness) "provider" (symbol-name harness)
                              "configDir" home "cwd" cwd "title" title "created" (float (- at 10))
                              "seenSeq" (or seen :null) "settledSeq" (or settled :null)
                              "argv" [] "options" opts))
    (set-file-times path (seconds-to-time (or stamp at)))
    (when status
      (let ((file (expand-file-name "status.json" dir))
            (run (or host-run (format "fixture-host-%s" (or n id)))))
        (unless notes-only
          (romacs-agent--write-json (expand-file-name "host.json" dir)
                                    (romacs-mcp--object "ring" (if (or ring (eq harness 'claude)) t :false)
                                                        "hostRun" run)))
        (when notes-only
          (romacs-agent--write-json (expand-file-name "host.json" dir)
                                    (romacs-mcp--object "notesOnly" t)))
        (romacs-agent--write-json file (romacs-mcp--object
                                        "harness" (symbol-name (or status-harness harness))
                                        "hostRun" run
                                        "state" status "seq" (or numbered (max input done))
                                        "turnSeq" input "doneSeq" done
                                        "attention" (if (equal status "ask") 1 0)
                                        "failed" (if failed "fixture failure" :null)
                                        "turns" (or turns :null)
                                        "updated" (float at)))
        (set-file-times file (seconds-to-time (or stamp at)))))
    (when journal
      (let ((file (expand-file-name "journal.jsonl" dir)))
        (write-region (format "{\"seq\":1,\"t\":%s,\"note\":{\"type\":\"run\",\"harness\":\"%s\"}}\n"
                              at harness)
                      nil file nil 'silent)
        (set-file-times file (seconds-to-time at))))
    (pcase marker
      ((or 'stopped 'reaped) (romacs-agent--set-stopped session (if (eq marker 'reaped) 'reaped t)))
      ('cancelled (with-temp-file (expand-file-name "cancelled" dir))))
    session))

(provide 'romacs-agent-test-index)
;;; romacs-agent-test-index.el ends here
