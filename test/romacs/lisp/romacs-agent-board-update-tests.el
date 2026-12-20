;;; romacs-agent-board-update-tests.el --- Batched board updates  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-agent-board)
(require 'romacs-agent-ui)

(defun romacs-agent-board-update-tests--add (id harness time &optional parent)
  (let ((session (romacs-agent--make :id id :title id :harness harness
                                     :provider (symbol-name harness) :dir default-directory
                                     :cwd "/p/alpha/" :state 'idle :last-time time
                                     :options (and parent (list :parent parent))
                                     :done-seq 3 :seen-seq 3)))
    (puthash id session romacs-agent--sessions)
    (romacs-agent--index session)
    (romacs-agent-ui--announce session)
    session))

(defun romacs-agent-board-update-tests--flush ()
  (when romacs-agent-ui--children-timer
    (cancel-timer romacs-agent-ui--children-timer)
    (romacs-agent-ui--children-flush)))

(defmacro romacs-agent-board-update-tests--with (&rest body)
  (declare (indent 0))
  `(save-window-excursion
     (with-temp-buffer
       (let ((romacs-agent-board--name (buffer-name))
             (dir (make-temp-file "board-update-" t))
             (romacs-agent--sessions (make-hash-table :test #'equal))
             (romacs-agent--children (make-hash-table :test #'equal))
             (romacs-agent--summaries (make-hash-table :test #'equal))
             (romacs-agent-ui--announced (make-hash-table :test #'eq))
             (romacs-agent-ui--children-changed (make-hash-table :test #'eq))
             (romacs-agent-ui--children-timer nil)
             (romacs-agent-event-functions '(romacs-agent-board--listing-event romacs-agent-ui--on-event))
             (romacs-agent-ui-changed-hook '(romacs-agent-board--local-refresh))
             drawn)
         (switch-to-buffer (current-buffer))
         (romacs-agent-board-mode)
         (let ((line romacs-list-line-function))
           (setq-local romacs-list-line-function
                       (lambda (row width)
                         (push (plist-get row :id) drawn)
                         (funcall line row width))))
         (unwind-protect (let ((default-directory (file-name-as-directory dir))) ,@body)
           (when romacs-agent-ui--children-timer (cancel-timer romacs-agent-ui--children-timer))
           (delete-directory dir t))))))

(defun romacs-agent-board-update-tests--finish (session)
  "Deliver a turn end through SESSION's harness."
  (let ((out (pcase (romacs-agent-harness session)
               ('claude (romacs-mcp--object "type" "result" "total_cost_usd" 0))
               ('codex (let ((turn (romacs-mcp--object "id" "t1" "status" "completed")))
                         (romacs-mcp--object "method" "turn/completed"
                                             "params" (romacs-mcp--object "threadId" "th" "turn" turn))))
               ('agy (romacs-mcp--object "jsonrpc" "2.0" "id" "session/prompt:1"
                                        "result" (romacs-mcp--object "stopReason" "end_turn"))))))
    (romacs-agent--record session (romacs-mcp--object "seq" 4 "out" out))
    (romacs-agent-board-update-tests--flush)))

(ert-deftest romacs-agent-board-updates-only-the-seen-thread-across-ranks ()
  (dolist (harness '(codex claude agy))
    (romacs-agent-board-update-tests--with
      (let ((old (romacs-agent-board-update-tests--add "old" harness 10)))
        (romacs-agent-board-update-tests--add "new" harness 20)
        (setf (romacs-agent-state old) 'running
              (romacs-agent-driver-state old)
              (pcase harness
                ('codex (list :thread "th" :turn "t1"))
                ('agy (list :initialized t :session "s" :prompt "session/prompt:1"))))
        (romacs-agent-ui--announce old)
        (romacs-agent-board--render (current-buffer))
        (setq drawn nil)
        (romacs-agent-board-update-tests--finish old)
        (should (equal drawn '("old")))
        (should (eq (plist-get (romacs-list-row) :key) 'completed))
        (let ((other (cadr (romacs-list-shown-rows))))
          (setq drawn nil)
          (romacs-agent-mark-seen old)
          (romacs-agent-board-update-tests--flush)
          (should (equal drawn '("old")))
          (should (eq other (car (romacs-list-shown-rows))))
          (should (equal (plist-get (romacs-list-row) :id) "old"))
          (should (eq (plist-get (romacs-list-row) :key) 'idle))
          (setq drawn nil)
          (romacs-agent--changed old)
          (romacs-agent-board-update-tests--flush)
          (should-not drawn))))))

(ert-deftest romacs-agent-board-updates-worker-rollup-and-coalesces-a-batch ()
  (romacs-agent-board-update-tests--with
    (romacs-agent-board-update-tests--add "parent" 'claude 1)
    (romacs-agent-board-update-tests--add "other" 'agy 2)
    (let ((child (romacs-agent-board-update-tests--add "child" 'codex 3 "parent"))
          (peer (romacs-agent-board-update-tests--add "peer" 'agy 4)))
      (romacs-agent-board--render (current-buffer))
      (setq drawn nil)
      (setf (romacs-agent-state child) 'running
            (romacs-agent-state peer) 'running)
      (romacs-agent--changed child)
      (romacs-agent--changed peer)
      (setf (romacs-agent-title peer) "Renamed")
      (romacs-agent--raise peer '(:type title))
      (romacs-agent-board-update-tests--flush)
      (should (equal (sort drawn #'string<) '("parent" "peer")))
      (should (string-search "Renamed" (buffer-string)))
      (should (romacs-list-goto "parent"))
      (should (equal (plist-get (romacs-list-row) :children) '(working)))
      (should romacs-list--ticker)
      (should (= 1 romacs-agent-board--finished-count)))))

(ert-deftest romacs-agent-board-updates-filter-membership-and-shared-project-labels ()
  (romacs-agent-board-update-tests--with
    (let ((a (romacs-agent-board-update-tests--add "a" 'codex 1))
          (b (romacs-agent-board-update-tests--add "b" 'claude 2)))
      (setq romacs-agent-board--words '("codex"))
      (romacs-agent-board--render (current-buffer))
      (setq drawn nil)
      (setf (romacs-agent-cwd b) "/q/alpha/")
      (romacs-agent--changed b)
      (romacs-agent-board--refresh)
      (should (equal drawn '("a")))
      (should (equal "p/alpha" (plist-get (romacs-list-row) :project)))
      (setq drawn nil)
      (setf (romacs-agent-title b) "Codex notes")
      (romacs-agent--raise b '(:type title))
      (romacs-agent-board-update-tests--flush)
      (should (equal drawn '("b")))
      (should (equal (romacs-agent-id a) (plist-get (romacs-list-row) :id)))
      (setq drawn nil)
      (setf (romacs-agent-title b) "Notes")
      (romacs-agent--raise b '(:type title))
      (romacs-agent-board-update-tests--flush)
      (should-not drawn)
      (should (= (length (romacs-list-shown-rows)) 1)))))

(provide 'romacs-agent-board-update-tests)
;;; romacs-agent-board-update-tests.el ends here
