;;; romacs-agent-settle-tests.el --- Settlement at a successful end  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-log)
(require 'romacs-agent-settle)
(require 'romacs-agent-watch)

(defmacro romacs-agent-settle-tests--with (&rest body)
  "Run BODY with a private root, a child and a controlled timer queue."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "settle" t))
          (romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--children (make-hash-table :test #'equal))
          (romacs-agent--summaries (make-hash-table :test #'equal))
          (romacs-agent-event-functions '(romacs-agent-settle--event))
          (romacs-agent-tools--answered (make-hash-table :test #'equal))
          (romacs-agent-tools--pending (make-hash-table :test #'equal))
          (root (romacs-agent--make :id "root" :dir dir :state 'running :harness 'claude :caught-up t :input-seq 3))
          (child (romacs-agent--make :id "child" :dir (expand-file-name "child" dir) :harness 'claude
                                     :options '(:parent "root") :state 'running :caught-up t :input-seq 1))
          (romacs-agent-watch--watches (make-hash-table :test #'equal))
          (romacs-mcp-deferred-finish-function nil)
          (later nil)
          (request (lambda () (romacs-agent-tools--settle (romacs-mcp--object))))
          (write (lambda (text user)
                   (let ((item (romacs-agent-item text :user user)))
                     (setf (romacs-agent-item-held item) 'written)
                     (setf (romacs-agent-queue root) (list item) (romacs-agent-queue-length root) 1)
                     (romacs-agent--dequeue root item t))))
          (drain (lambda () (while later (apply #'funcall (pop later))))))
     (make-directory (romacs-agent-dir child))
     (dolist (s (list root child))
       (puthash (romacs-agent-id s) s romacs-agent--sessions)
       (write-region "{}" nil (expand-file-name "manifest.json" (romacs-agent-dir s)) nil 'silent))
     (cl-letf (((symbol-function 'romacs-agent-tools--caller) (lambda () "root"))
               ((symbol-function 'romacs-agent--marks-dir) (lambda () (expand-file-name "marks" dir)))
               ((symbol-function 'run-at-time)
                (lambda (_ _repeat fn &rest args)
                  (when (eq fn 'romacs-agent-settle--finish) (push (cons fn args) later)))))
       (unwind-protect (progn ,@body) (delete-directory dir t)))))

(ert-deftest romacs-agent-settle-retires-delegated-timers ()
  (dolist (driver '(codex claude agy))
    (romacs-agent-settle-tests--with
      (ignore write request drain)
      (let ((romacs-agent-watch--schedules (make-hash-table :test #'equal))
            (romacs-agent-watch--timer nil)
            (romacs-agent-event-functions '(romacs-agent-watch--settled)))
        (setf (romacs-agent-harness child) driver (romacs-agent-state root) 'idle
              (romacs-agent-state child) 'idle)
        (romacs-agent--index child)
        (romacs-agent-watch--watch
         (romacs-mcp--object "taskId" "child" "interval" "audit" "everySeconds" 600 "prompt" "Review"))
        (romacs-agent-watch--schedule-tool
         (romacs-mcp--object "action" "create" "taskId" "child" "everySeconds" 600 "prompt" "Check"))
        (let ((saved (gethash "child" romacs-agent-watch--watches))
              (jobs '((:unit "check.service") (:file "notes"))))
          (should saved)
          (should (gethash "child" romacs-agent-watch--schedules))
          (should (romacs-agent-settle-recorded "root"))
          (should-not (gethash "child" romacs-agent-watch--schedules))
          (should-not (gethash "child" romacs-agent-watch--watches))
          (should-not (file-exists-p (romacs-agent-watch--file child)))
          ;; A pre-fix watch restored alongside unrelated file and unit watches.
          (romacs-agent-watch--change child (lambda (_) (append jobs saved)))
          (romacs-agent-watch--check-intervals (romacs-agent-watch--all) (+ (float-time) 700))
          (should (equal (gethash "child" romacs-agent-watch--watches) jobs)))))))

(ert-deftest romacs-agent-settle-user-only ()
  (romacs-agent-settle-tests--with
    (should-error (romacs-agent-settle-request nil) :type 'user-error)
    (funcall write "from a task\n/settle" nil)
    (should-error (funcall request) :type 'user-error)
    (funcall write "explain /settle" t)
    (should-error (funcall request) :type 'user-error)
    (funcall write "fix it\n/settle" t)
    (should-error (romacs-agent-settle-request "child") :type 'user-error)
    (funcall write "keep open" t)
    (should-error (funcall request) :type 'user-error)))

(ert-deftest romacs-agent-settle-recorded-and-recoverable ()
  (romacs-agent-settle-tests--with
    (funcall write "fix it\n/settle" t)
    (should (gethash "scheduled" (funcall request)))
    (should-not (romacs-agent-settled-p root))
    (romacs-agent--raise root '(:type done :text "Fixed" :seq 4))
    (should (equal "Fixed" (romacs-agent-reply root)))
    (should-not (romacs-agent-settled-p root))
    (funcall drain)
    (should (romacs-agent-settled-p root))
    (should (romacs-agent-settle-recorded "root" t))
    (should-not (romacs-agent-settled-p root))
    (should (equal "Fixed" (romacs-agent-reply root)))))

(ert-deftest romacs-agent-settle-refuses-pending-work ()
  (romacs-agent-settle-tests--with
    (funcall write "/settle" t)
    (puthash "ask" t (romacs-agent-approvals root))
    (should-error (funcall request) :type 'user-error)
    (clrhash (romacs-agent-approvals root))
    (setf (romacs-agent-queue root) (list (romacs-agent-item "queued")))
    (should-error (funcall request) :type 'user-error)
    (setf (romacs-agent-queue root) nil)
    (romacs-agent--index child)
    (should-error (funcall request) :type 'user-error)
    (romacs-agent--raise child '(:type done :seq 2 :text "result"))
    (should-error (funcall request) :type 'user-error)))

(ert-deftest romacs-agent-settle-drops-stale-requests ()
  (dolist (case '(failed empty late steer replay))
    (romacs-agent-settle-tests--with
      (funcall write "/settle" t)
      (funcall request)
      (pcase case
        ('steer (funcall write "wait" t))
        ('replay (setf (romacs-agent-caught-up root) nil)))
      (romacs-agent--raise root (list :type 'done :seq 4 :error (eq case 'failed)
                                      :text (if (eq case 'empty) " " "ok")))
      (when (eq case 'late) (setf (romacs-agent-queue root) (list (romacs-agent-item "wait"))))
      (funcall drain)
      (should-not (romacs-agent-settled-p root)))))

(ert-deftest romacs-agent-settle-child-after-delivery ()
  (dolist (way '(wake wait newer))
    (romacs-agent-settle-tests--with
      (romacs-agent--index child)
      (romacs-agent--raise child '(:type done :seq 2 :text "result"))
      (should-not (romacs-agent-settled-p child))
      (if (eq way 'wait)
          (let ((answer (funcall (cadr (romacs-agent-tools--wait child 5000 (float-time))))))
            (should (equal "result" (gethash "result" (car answer))))
            (should (romacs-agent-tools--wanted-p child 2))
            (should-not later)
            (funcall romacs-mcp-deferred-finish-function t))
        (romacs-agent-tools--delivered-ends "root" (list (cons child '(2 "result" nil)))))
      (when (eq way 'newer) (romacs-agent--raise child '(:type input :seq 3 :text "continue")))
      (funcall drain)
      (should (eq (not (romacs-agent-settled-p child)) (eq way 'newer)))
      (should-not (romacs-agent-settled-p root)))))

(ert-deftest romacs-agent-settle-wait-excludes-concurrent-wake ()
  (dolist (sent '(nil t))
    (romacs-agent-settle-tests--with
      (romacs-agent--index child)
      (romacs-agent--raise child '(:type done :seq 2 :text "result"))
      (let* ((romacs-agent-tools--waking (make-hash-table :test #'equal))
             (state (list (list (cons child '(2 "result" nil)))))
             (poll (cadr (romacs-agent-tools--wait child 5000 (float-time)))))
        (should (gethash "result" (car (funcall poll))))
        (should-not (romacs-agent-tools--wake-still root nil state))
        (should-not (car state))
        (funcall romacs-mcp-deferred-finish-function sent)
        (let ((retry (list (gethash "root" romacs-agent-tools--pending))))
          (should (eq (not (romacs-agent-tools--wake-still root nil retry)) sent)))
        (funcall drain)
        (should (eq (not (romacs-agent-settled-p child)) (not sent)))))))

(ert-deftest romacs-agent-settle-protects-future-work ()
  (dolist (work '(interval resume moving))
    (romacs-agent-settle-tests--with
      (funcall write "/settle" t)
      (romacs-agent--index child)
      (romacs-agent--raise child '(:type done :seq 2 :text "checkpoint"))
      (romacs-agent-tools--delivered-ends "root" (list (cons child '(2 "checkpoint" nil))))
      (pcase work
        ('interval (puthash "child" '((:interval 60)) romacs-agent-watch--watches))
        ('resume (setf (romacs-agent-options child) '(:parent "root" :resume-at 9999999999)))
        ('moving (setf (romacs-agent-limited child) '(:moving 2))))
      (funcall drain)
      (should-not (romacs-agent-settled-p child))
      (should-error (funcall request) :type 'user-error))))

(ert-deftest romacs-agent-settle-keeps-drafts ()
  (dolist (draft '(nil "one more thing"))
    (romacs-agent-settle-tests--with
      (let ((chat (romacs-agent-log-chat root t)))
        (unwind-protect
            (progn
              (when draft (with-current-buffer chat (goto-char (point-max)) (insert draft)))
              (funcall write "/settle" t)
              (funcall request)
              (romacs-agent--raise root '(:type done :seq 4 :text "ok"))
              (funcall drain)
              (should (romacs-agent-settled-p root))
              (if draft
                  (should (equal draft (with-current-buffer chat (romacs-agent-log--draft-raw))))
                (should-not (buffer-live-p chat))))
          (when (buffer-live-p chat) (kill-buffer chat)))))))

(ert-deftest romacs-agent-settle-waits-for-inflight-control-echo ()
  (dolist (driver '(claude codex agy))
    (let ((control (pcase driver
                     ('claude (romacs-mcp--object "type" "control_request"
                                                  "request_id" "romacs-title-3"
                                                  "request" (romacs-mcp--object "subtype" "generate_session_title")))
                     ('codex (romacs-mcp--object "method" "thread/sample" "id" 3
                                                 "params" (romacs-mcp--object "expectedTurnId" "turn-1")))
                     ('agy (romacs-mcp--object "method" "session/set_config_option" "id" 3
                                               "params" (romacs-mcp--object "configId" "mode" "value" "default"))))))
      (romacs-agent-settle-tests--with
        (ignore write request)
        (let ((romacs-agent-event-functions '(romacs-agent-settle--event)))
          (setf (romacs-agent-harness child) driver
                (romacs-agent-requests child) 4 (romacs-agent-inputs child) 2)
          (romacs-agent--index child)
          (romacs-agent--raise child '(:type done :seq 2 :text "result"))
          (romacs-agent-tools--delivered-ends "root" (list (cons child '(2 "result" nil))))
          (funcall drain)
          (should-not (romacs-agent-settled-p child))
          ;; First of two in-flight requests echoes: still waiting.
          (romacs-agent--record child (romacs-mcp--object "seq" 3 "in" control))
          (funcall drain)
          (should-not (romacs-agent-settled-p child))
          ;; Second echoes: settles cleanly.
          (romacs-agent--record child (romacs-mcp--object "seq" 4 "in" control))
          (funcall drain)
          (should (romacs-agent-settled-p child)))))))

(ert-deftest romacs-agent-settle-cancels-when-inflight-echo-starts-turn ()
  (dolist (driver '(claude codex agy))
    (let ((prompt (pcase driver
                    ('claude (romacs-mcp--object "type" "user" "romacsRequest" 3
                                                 "message" (romacs-mcp--object "role" "user" "content" "continue")))
                    ('codex (romacs-mcp--object "method" "turn/start" "id" 3 "romacsRequest" 3
                                                "params" (romacs-mcp--object "input" (vector (romacs-mcp--object "type" "text" "text" "continue")))))
                    ('agy (romacs-mcp--object "method" "session/prompt" "id" 3 "romacsRequest" 3
                                              "params" (romacs-mcp--object "prompt" (vector (romacs-mcp--object "type" "text" "text" "continue"))))))))
      (romacs-agent-settle-tests--with
        (ignore write request)
        (let ((romacs-agent-event-functions '(romacs-agent-settle--event)))
          (setf (romacs-agent-harness child) driver
                (romacs-agent-requests child) 3 (romacs-agent-inputs child) 2)
          (romacs-agent--index child)
          (romacs-agent--raise child '(:type done :seq 2 :text "result"))
          (romacs-agent-tools--delivered-ends "root" (list (cons child '(2 "result" nil))))
          (funcall drain)
          (should (gethash child romacs-agent-settle--waiting))
          (romacs-agent--record child (romacs-mcp--object "seq" 3 "in" prompt))
          (should-not (gethash child romacs-agent-settle--waiting))
          (funcall drain)
          (should-not (romacs-agent-settled-p child)))))))

(ert-deftest romacs-agent-settle-root-and-parent-wait-for-control-echo ()
  (romacs-agent-settle-tests--with
    (let ((romacs-agent-event-functions '(romacs-agent-settle--event))
          (title (romacs-mcp--object "type" "control_request" "request_id" "romacs-title-4"
                                     "request" (romacs-mcp--object "subtype" "generate_session_title"))))
      (romacs-agent--index child)
      (romacs-agent--raise child '(:type done :seq 2 :text "result"))
      (romacs-agent-tools--delivered-ends "root" (list (cons child '(2 "result" nil))))
      (setf (romacs-agent-requests child) 3 (romacs-agent-inputs child) 2
            (romacs-agent-requests root) 4 (romacs-agent-inputs root) 3)
      ;; Requesting /settle succeeds despite un-echoed control requests on root and delivered child.
      (funcall write "fix it\n/settle" t)
      (should (gethash "scheduled" (funcall request)))
      (romacs-agent--raise root '(:type done :seq 4 :text "Fixed"))
      (funcall drain)
      (should-not (romacs-agent-settled-p child))
      (should-not (romacs-agent-settled-p root))
      ;; Root's control echoes first: root still waits on child's echo.
      (romacs-agent--record root (romacs-mcp--object "seq" 5 "in" title))
      (funcall drain)
      (should-not (romacs-agent-settled-p root))
      ;; Child's control echoes: both child and root settle.
      (romacs-agent--record child (romacs-mcp--object "seq" 3 "in" title))
      (funcall drain)
      (should (romacs-agent-settled-p child))
      (should (romacs-agent-settled-p root)))))

(ert-deftest romacs-agent-settle-survives-reconnect-replay-and-stale-timer ()
  (romacs-agent-settle-tests--with
    (ignore write request)
    (let ((romacs-agent-event-functions '(romacs-agent-settle--event))
          (title (romacs-mcp--object "type" "control_request" "request_id" "romacs-title-3"
                                     "request" (romacs-mcp--object "subtype" "generate_session_title"))))
      (setf (romacs-agent-requests child) 3 (romacs-agent-inputs child) 2)
      (romacs-agent--index child)
      (romacs-agent--raise child '(:type done :seq 2 :text "result"))
      (romacs-agent-tools--delivered-ends "root" (list (cons child '(2 "result" nil))))
      (funcall drain)
      (should (equal (gethash child romacs-agent-settle--waiting) '(2 . "root")))
      ;; A stale timer for an older seq must not clobber the newer waiting entry.
      (romacs-agent-settle--finish child 1 "root")
      (should (equal (gethash child romacs-agent-settle--waiting) '(2 . "root")))
      ;; During reconnect replay (caught-up nil), echoed input must not drop waiting.
      (setf (romacs-agent-caught-up child) nil)
      (romacs-agent--record child (romacs-mcp--object "seq" 3 "in" title))
      (should (equal (gethash child romacs-agent-settle--waiting) '(2 . "root")))
      (funcall drain)
      (should-not (romacs-agent-settled-p child))
      ;; Once replay catches up, caught-up hook retries and settles.
      (setf (romacs-agent-caught-up child) t)
      (romacs-agent-settle--recheck child)
      (funcall drain)
      (should (romacs-agent-settled-p child)))))

(provide 'romacs-agent-settle-tests)
;;; romacs-agent-settle-tests.el ends here
