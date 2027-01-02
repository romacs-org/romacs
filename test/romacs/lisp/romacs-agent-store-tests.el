;;; romacs-agent-store-tests.el --- Tests for shared SQLite store and row helpers -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Tests the read-only SQLite store plumbing (`queued', `commands', open
;; and WAL bounds) and pure row-projection / startup-mark helpers.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-store)
(require 'romacs-agent-index)
(require 'romacs-agent-fold)
(require 'romacs-agent-events)
(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (require 'romacs-agent-test-stored)
  (require 'romacs-test-socket))

(defmacro romacs-agent-store-tests--with (&rest body)
  "Run BODY in an isolated state/runtime root with fresh store state."
  (declare (indent 0))
  `(let* ((root (file-name-as-directory (make-temp-file "romacs-store-" t)))
          (run (romacs-test-socket-directory "store"))
          (romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--summaries (make-hash-table :test #'equal))
          (romacs-agent-store--db nil)



)
     (cl-letf (((symbol-function 'romacs-agent--state-root) (lambda () root))
               ((symbol-function 'romacs-agent--runtime-root) (lambda () run)))
       (unwind-protect (progn ,@body)
         (when (cdr romacs-agent-store--db)
           (ignore-errors (sqlite-close (cdr romacs-agent-store--db))))
         (delete-directory root t)
         (delete-directory run t)))))

(ert-deftest romacs-agent-store-running-row-with-dead-supervisor-reads-ended ()
  (romacs-agent-store-tests--with
    (let* ((id "aaaaaaaa-0000-4000-8000-000000000101")
           (session (romacs-agent--make :id id :harness 'claude :provider "claude" :state 'running :cwd "/tmp"))
           (dir (romacs-agent-test-write-row session 'running)))
      (romacs-agent--write-json (expand-file-name "host.json" dir)
                                (romacs-mcp--object "ring" t "pid" 999999999 "hostRun" "test-run"))
      (let ((projected (romacs-agent-index-session id)))
        (should projected)
        (should (eq (romacs-agent-state projected) 'ended))))))

(ert-deftest romacs-agent-store-gui-start-restores-marks-without-a-supervisor ()
  (let* ((root (make-temp-file "romacs-cold-start-" t))
         (process-environment (copy-sequence process-environment))
         (noninteractive nil)
         (restored nil))
    (setenv "XDG_STATE_HOME" (expand-file-name "state" root))
    (setenv "XDG_RUNTIME_DIR" (expand-file-name "run" root))
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time) (lambda (_time _repeat then) (funcall then)))
                  ((symbol-function 'romacs-agent-restore-soon) (lambda () (setq restored t))))
          (romacs-agent--restore-at-startup)
          (should-not restored)
          (romacs-agent-mark "aaaaaaaa-0000-4000-8000-000000000001" 'watches t)
          (romacs-agent--restore-at-startup)
          (should restored))
      (delete-directory root t))))

(ert-deftest romacs-agent-store-settle-recorded-leaves-session-unloaded ()
  (romacs-agent-store-tests--with
    (let* ((id "aaaaaaaa-0000-4000-8000-000000000202")
           (session (romacs-agent--make :id id :harness 'claude :provider "claude" :state 'idle :cwd "/tmp" :done-seq 4)))
      (romacs-agent-test-write-row session 'idle)
      (should (romacs-agent-settle-recorded id))
      (should-not (gethash id romacs-agent--sessions))
      (should (romacs-agent-settled-p (romacs-agent-index-session id)))
      (should (romacs-agent-settle-recorded id t))
      (should-not (romacs-agent-settled-p (romacs-agent-index-session id))))))

(ert-deftest romacs-agent-store-unloaded-task-keeps-cancellation ()
  (romacs-agent-store-tests--with
    (let* ((id (romacs-agent--uuid))
           (child (romacs-agent--make :id id :harness 'codex :options (list :parent (romacs-agent--uuid))))
           (dir (romacs-agent-test-write-row child 'running)))
      (with-temp-file (expand-file-name "cancelled" dir))
      (should (equal (romacs-agent-tools--status (romacs-agent-summary id)) "cancelled"))
      (should-not (gethash id romacs-agent--sessions)))))

(ert-deftest romacs-agent-store-restore-loads-only-unacknowledged-child-ends ()
  (dolist (harness '(claude codex agy))
    (romacs-agent-store-tests--with
      (let* ((romacs-agent-tools--answered (make-hash-table :test #'equal))
             (romacs-agent--quiet (make-hash-table :test #'equal))
             (romacs-agent--quiet-timer nil)
             (parent (romacs-agent--uuid))
             (pending nil) (dirs nil))
        (romacs-agent-test-write-row (romacs-agent--make :id parent :harness harness) 'idle)
        (unwind-protect
            (progn
              (dolist (kind '(pending delivered answered cancelled "none" "failure"))
                (let* ((id (romacs-agent--uuid))
                       (child (romacs-agent--make :id id :harness harness :done-seq 18
                                                  :options (list :parent parent)))
                       (dir (romacs-agent-test-write-row child 'idle))
                       (socket (romacs-agent--host-socket id)))
                  (make-directory (file-name-directory socket) t)
                  (with-temp-file socket)
                  (push dir dirs)
                  (pcase kind
                    ('pending (setq pending dir)
                              (with-temp-file (romacs-agent-tools--woken-file child) (insert "7")))
                    ('delivered (with-temp-file (romacs-agent-tools--woken-file child) (insert "18")))
                    ('answered (romacs-agent-tools--write-answered child 18))
                    ('cancelled (with-temp-file (expand-file-name "cancelled" dir)))
                    ((pred stringp) (romacs-agent--set-options child (list :parent parent :wake kind))))))
              (should (equal (romacs-agent--to-load dirs) (list pending)))
              (should (= (hash-table-count romacs-agent--quiet) 5))
              (should-not (gethash (file-name-nondirectory pending) romacs-agent--quiet)))
          (romacs-agent--quiet-stop))))))

(ert-deftest romacs-agent-store-start-asks-of-marked-and-live-alone ()
  (romacs-agent-store-tests--with
    (let* ((ids (cl-loop for i from 1 to 6 collect (format "aaaaaaaa-0000-4000-8000-00000000060%d" i)))
           (romacs-agent--quiet (make-hash-table :test #'equal))
           (romacs-agent--quiet-timer nil)
           (romacs-agent--rows-seen nil)
           (noninteractive nil))
      (cl-flet ((id (n) (nth (1- n) ids))
                (dir (n) (expand-file-name (nth (1- n) ids) root)))
        (dotimes (i 6)
          (let ((s (romacs-agent--make :id (id (1+ i)) :harness 'claude :provider "claude" :state 'idle :cwd "/tmp")))
            (romacs-agent-test-write-row s 'idle)
            (when (memq i '(2 5))
              (let ((sock (romacs-agent--host-socket (id (1+ i)))))
                (make-directory (file-name-directory sock) t)
                (write-region "" nil sock nil 'silent)))))
        (romacs-agent-mark (id 4) 'watches t)
        (cl-letf (((symbol-function 'romacs-agent--read-json) (lambda (&rest _) (error "A manifest read")))
                  ((symbol-function 'romacs-agent--new-session-dirs) (lambda () (error "Every session listed"))))
          (should (equal (sort (car (romacs-agent--start-choice)) #'string<)
                         (list (dir 3) (dir 4) (dir 6)))))))))

(ert-deftest romacs-agent-store-start-looks-up-every-socket-in-one-scan ()
  ;; A socket each for a session with a row, one with none yet, and one
  ;; gone; and a session sharing a live one's short form.
  (romacs-agent-store-tests--with
    (let* ((row "aaaaaaaa-0000-4000-8000-000000000701") (twin "aaaaaaaa-0000-4000-8000-000000000702")
           (bare "bbbbbbbb-0000-4000-8000-000000000703") (gone "cccccccc-0000-4000-8000-000000000704")
           (made "dddddddd-0000-4000-8000-000000000705")
           (lookup romacs-agent-prefixed-ids) (scans 0) (noninteractive nil)
           (romacs-agent--rows-seen nil)
           (romacs-agent-prefixed-ids
            (lambda (&rest args)
              (cl-incf scans)
              (prog1 (apply lookup args)
                ;; While the scan waits: one session deleted, one marked.
                (delete-directory (expand-file-name bare root) t)
                (make-directory (expand-file-name made root))
                (write-region "{}" nil (expand-file-name (concat made "/manifest.json") root) nil 'silent)
                (romacs-agent-mark made 'watches t)))))
      (dolist (id (list row twin))
        (romacs-agent-test-write-row (romacs-agent--make :id id :harness 'claude :state 'idle :cwd "/tmp") 'idle))
      (make-directory (expand-file-name bare root))
      (dolist (id (list row bare gone))
        (let ((socket (romacs-agent--host-socket id)))
          (make-directory (file-name-directory socket) t)
          (write-region "" nil socket nil 'silent)))
      (should (equal (sort (funcall lookup (list "aaaaaaaa" "bbbbbbbb") t) #'string<) (list row twin bare)))
      (should (equal (sort (car (romacs-agent--start-choice)) #'string<)
                     (list (expand-file-name row root) (expand-file-name made root))))
      (should (= scans 1)))))

(ert-deftest romacs-agent-store-row-without-harness-reads-unknown ()
  ;; A row plist with a nil or empty harness must project cleanly
  ;; as `unknown' instead of signaling (wrong-type-argument stringp nil).
  (dolist (raw '(nil ""))
    (let* ((row (append (list :id "id-1" :dir "/tmp/id-1" :provider "claude" :model "claude-x"
                              :title "t" :cwd "/tmp" :state "idle" :last-time 1700000000.0 :done-seq 0)
                        (and raw (list :harness raw))))
           (session (romacs-agent-store--row-of row)))
      (should (eq (romacs-agent-harness session) 'unknown))
      (should (eq (romacs-agent-state session) 'idle)))))

(ert-deftest romacs-agent-store-reads-a-store-a-writer-left-open ()
  ;; A store an earlier build's writer still held, or left when killed:
  ;; its -wal not checkpointed, no -shm beside it.  Opened to read, its
  ;; rows in the -wal are read.
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (let* ((from (make-temp-file "romacs-store-wal-" t))
         (to (make-temp-file "romacs-store-left-" t))
         (writer (sqlite-open (expand-file-name "sessions.sqlite" from))))
    (unwind-protect
        (progn
          (sqlite-pragma writer "journal_mode = WAL")
          (sqlite-pragma writer "wal_autocheckpoint = 0")
          (sqlite-execute writer "create table imported (session text primary key, at real) without rowid")
          (sqlite-execute writer "insert into imported values ('s', 1.0)")
          (dolist (name '("sessions.sqlite" "sessions.sqlite-wal"))
            (copy-file (expand-file-name name from) (expand-file-name name to)))
          (should-not (file-exists-p (expand-file-name "sessions.sqlite-shm" to)))
          (let ((db (sqlite-open (expand-file-name "sessions.sqlite" to) t)))
            (unwind-protect (should (equal (sqlite-select db "select session from imported") '(("s"))))
              (sqlite-close db))))
      (sqlite-close writer)
      (delete-directory from t)
      (delete-directory to t))))

(ert-deftest romacs-agent-store-quiet-tick-loads-what-moved ()
  "A quiet session's status is read only when its file moved, and each
change of its files or its supervisor's loads it at the next look."
  (romacs-agent-store-tests--with
    (let* ((romacs-agent--quiet (make-hash-table :test #'equal)) (romacs-agent--quiet-timer nil)
           (id "aaaaaaaa-0000-4000-8000-000000000801") (dir (expand-file-name id root))
           (status (expand-file-name "status.json" dir)) (journal (expand-file-name "journal.jsonl" dir))
           (socket (romacs-agent--host-socket id)) (read-json (symbol-function 'romacs-agent--read-json))
           (idle "{\"state\":\"idle\",\"seq\":120}") (reads 0) (loaded nil))
      (cl-letf (((symbol-function 'romacs-agent-load-session) (lambda (id) (push id loaded)))
                ((symbol-function 'romacs-agent--read-json)
                 (lambda (file) (cl-incf reads) (funcall read-json file))))
        (cl-labels ((put (text)
                      ;; As its host writes it: whole, by a rename.
                      (write-region text nil (concat status ".new") nil 'silent)
                      (rename-file (concat status ".new") status t))
                    (look () (setq loaded nil reads 0) (romacs-agent--quiet-tick) loaded)
                    (leave (mark text)
                      (clrhash romacs-agent--quiet)
                      (write-region "" nil socket nil 'silent)
                      (when (file-exists-p journal) (delete-file journal))
                      (if text (put text) (when (file-exists-p status) (delete-file status)))
                      (romacs-agent--quiet-watch dir mark)
                      (should-not (look))))
          (make-directory dir t)
          (make-directory (file-name-directory socket) t)
          (unwind-protect
              (progn
                (leave 120 idle)
                (should-not (look))
                (should (= reads 0))
                ;; More written, of the same size and time: another file.
                (let ((time (file-attribute-modification-time (file-attributes status))))
                  (put "{\"state\":\"idle\",\"seq\":121}")
                  (set-file-times status time)
                  (should (equal time (file-attribute-modification-time (file-attributes status)))))
                (should (equal (look) (list id)))
                (should (zerop (hash-table-count romacs-agent--quiet)))
                (should-not romacs-agent--quiet-timer)
                ;; A turn begins, or asks, at the same place.
                (dolist (text '("{\"state\":\"running\",\"seq\":120}" "{\"state\":\"idle\",\"seq\":120,\"attention\":1}"))
                  (leave 120 idle)
                  (put text)
                  (should (equal (look) (list id))))
                ;; Half written, then whole.
                (leave 120 idle)
                (write-region "{\"state\":\"idle\",\"se" nil status nil 'silent)
                (should-not (look))
                (write-region "{\"state\":\"idle\",\"seq\":121}" nil status nil 'silent)
                (should (equal (look) (list id)))
                ;; Its status gone, its journal tells.
                (leave 120 idle)
                (delete-file status)
                (should-not (look))
                (write-region (make-string 121 ?x) nil journal nil 'silent)
                (should (equal (look) (list id)))
                ;; A journal alone.
                (leave 0 nil)
                (write-region "{}\n" nil journal nil 'silent)
                (should (equal (look) (list id)))
                ;; Its supervisor gone, its exit written: read.  Nothing
                ;; written, there is nothing to read: let go, not loaded.
                (leave 120 idle)
                (put "{\"state\":\"idle\",\"seq\":121}")
                (delete-file socket)
                (should (equal (look) (list id)))
                ;; What its harness said after its turn is in its journal
                ;; alone: nothing to load it for.
                (leave 120 idle)
                (write-region "{\"out\":{},\"seq\":121,\"t\":1.5}\n" nil journal nil 'silent)
                (delete-file socket)
                (should-not (look))
                (should (zerop (hash-table-count romacs-agent--quiet)))
                (dolist (text (list idle nil))
                  (leave 120 text)
                  (delete-file socket)
                  (should-not (look))
                  (should (zerop (hash-table-count romacs-agent--quiet)))
                  (should-not romacs-agent--quiet-timer))
                ;; Loaded meanwhile: let go, not loaded again.
                (leave 120 idle)
                (puthash id t romacs-agent--sessions)
                (put "{\"state\":\"idle\",\"seq\":121}")
                (should-not (look))
                (should (zerop (hash-table-count romacs-agent--quiet))))
            (romacs-agent--quiet-stop)))))))

(ert-deftest romacs-agent-store-an-unusable-state-variable-counts-as-unset ()
  "Else sessions would be recorded beside the buffer that is current."
  (let ((process-environment (cons "XDG_STATE_HOME" process-environment)) (default-directory "/usr/"))
    (let ((unset (romacs-agent--state-root)))
      (dolist (value '("" "state" "~/state"))
        (setenv "XDG_STATE_HOME" value)
        (should (equal (romacs-agent--state-root) unset))))
    (setenv "XDG_STATE_HOME" "/var/state")
    (should (equal (romacs-agent--state-root) "/var/state/romacs/agents/"))))

(ert-deftest romacs-agent-store-fold-uses-index-row-and-falls-back ()
  "Fold activity and quiet-status checks use indexed rows first and fall back
to disk status/journal when `host.json' is absent or unmatched."
  (romacs-agent-store-tests--with
    (let* ((id "aaaaaaaa-0000-4000-8000-000000000901")
           (session (romacs-agent--make :id id :harness 'claude :provider "claude"
                                        :state 'idle :input-seq 5 :done-seq 7))
           (dir (romacs-agent-test-write-row session 'idle))
           (manifest (romacs-agent--read-json (expand-file-name "manifest.json" dir)))
           (look (romacs-agent--quiet-look-make :mark 7 :dir dir :socket (romacs-agent--host-socket id)))
           (reads 0) (read-json (symbol-function 'romacs-agent--read-json)))
      ;; Warm index, then prove steady-state calls read zero JSON files in Lisp.
      (should (romacs-agent-index-one id))
      ;; SMELL(test-stub): verify index-first quiet/activity paths skip JSON disk reads
      (cl-letf (((symbol-function 'romacs-agent--read-json)
                 (lambda (file) (cl-incf reads) (funcall read-json file))))
        (should (eql (romacs-agent--dir-activity dir manifest) 7))
        (should (eql (romacs-agent--quiet-status-end look) 5))
        ;; Pending asksBytes in validated status reports active end from the index.
        (romacs-agent--write-json
         (expand-file-name "status.json" dir)
         (romacs-mcp--object "harness" "claude" "hostRun" "test-run" "state" "idle"
                             "seq" 7 "doneSeq" 7 "attention" 0 "asksBytes" 96))
        (should (eql (romacs-agent--quiet-status-end look) most-positive-fixnum))
        (should (= reads 0)))
      ;; Remove host.json -> status_seq becomes nil -> falls back to status.json.
      (delete-file (expand-file-name "host.json" dir))
      (should-not (romacs-agent-row-status-seq (romacs-agent-index-one id)))
      (should (eql (romacs-agent--dir-activity dir manifest) 7))
      (should (eql (romacs-agent--quiet-status-end look) most-positive-fixnum)))))

(ert-deftest romacs-agent-store-markers-fall-back-to-host-status ()
  "Stopped/reaped markers clear indexed `:status-seq' so quiet checks read `status.json'."
  (romacs-agent-store-tests--with
    ;; 1. User Stop (`stopped' = "") beside idle status: still quiet (stays unloaded).
    (let* ((id1 "aaaaaaaa-0000-4000-8000-000000000902")
           (s1 (romacs-agent--make :id id1 :harness 'claude :provider "claude"
                                   :state 'idle :input-seq 7 :done-seq 7))
           (dir1 (romacs-agent-test-write-row s1 'idle)))
      (write-region "" nil (expand-file-name "stopped" dir1) nil 'silent)
      (let ((row (romacs-agent-index-one id1)))
        (should (equal (romacs-agent-row-state row) "ended"))
        (should-not (romacs-agent-row-status-seq row)))
      (should (eql (romacs-agent-index-quiet-p dir1) 7)))
    ;; 2. Stale `reaped' marker beside running status (even with inactive settlement): active!
    (let* ((id2 "aaaaaaaa-0000-4000-8000-000000000903")
           (s2 (romacs-agent--make :id id2 :harness 'claude :provider "claude"
                                   :state 'running :input-seq 9 :done-seq 9
                                   :settled-seq romacs-agent--inactive-settlement))
           (dir2 (romacs-agent-test-write-row s2 'running))
           (look (romacs-agent--quiet-look-make :mark 9 :dir dir2 :socket (romacs-agent--host-socket id2))))
      (write-region "reaped" nil (expand-file-name "stopped" dir2) nil 'silent)
      (let ((row (romacs-agent-index-one id2)))
        (should (equal (romacs-agent-row-state row) "idle"))
        (should-not (romacs-agent-row-status-seq row)))
      (should-not (romacs-agent-index-quiet-p dir2))
      (should (eql (romacs-agent--quiet-status-end look) most-positive-fixnum)))
    ;; 3. Journal scanners propagate EISDIR as `file-error' rather than returning nil.
    (let ((dir (romacs-agent--state-root)))
      (make-directory dir t)
      (should-error (romacs--journal-notes dir "run") :type 'file-error)
      (should-error (romacs--journal-after-seq dir 1) :type 'file-error)
      (should-error (romacs--journal-last-seq dir) :type 'file-error))))

(provide 'romacs-agent-store-tests)
;;; romacs-agent-store-tests.el ends here
