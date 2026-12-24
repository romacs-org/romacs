;;; romacs-agent-results-tests.el --- Delegated results across workers and queues -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Follow a coordinator's result through quiet workers, and sibling
;; results from the parent's queue through its harness's input echo.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-test-attached)

(defun romacs-agent-results-tests--task (root parent &optional wake)
  "Make a session under ROOT, delegated by PARENT with rule WAKE."
  (let* ((id (romacs-agent--uuid)) (dir (expand-file-name id root))
         (session (romacs-agent--make :id id :dir dir :title id :cwd root :harness 'claude
                                      :state 'running :harness-session "native"
                                      :options (and parent (list :parent (romacs-agent-id parent) :wake wake)))))
    (make-directory dir)
    (puthash id session romacs-agent--sessions)
    (puthash id t romacs-agent-tools--waking)
    (romacs-agent--index session)
    session))

(defmacro romacs-agent-results-tests--with (&rest body)
  "Run BODY with a private task tree rooted at PARENT."
  (declare (indent 0))
  `(let* ((root (make-temp-file "romacs-results-" t))
          (process-environment (cons (concat "XDG_STATE_HOME=" root) process-environment))
          (romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--children (make-hash-table :test #'equal))
          (romacs-agent--worker-alarm nil)
          (romacs-agent-reap-after nil)
          (romacs-agent-tools--held (make-hash-table :test #'eq))
          (romacs-agent-tools--waking (make-hash-table :test #'equal))
          (romacs-agent-tools--scheduled (make-hash-table :test #'equal))
          (romacs-agent-tools--pending (make-hash-table :test #'equal))
          (parent (romacs-agent-results-tests--task root nil)))
     (unwind-protect (progn ,@body)
       (when romacs-agent--worker-alarm (cancel-timer (cdr romacs-agent--worker-alarm)))
       (when-let* ((conn (romacs-agent-connection parent))) (delete-process conn))
       (delete-directory root t))))

(defun romacs-agent-results-tests--done (child seq text)
  "Hand on CHILD's end at SEQ with TEXT."
  (setf (romacs-agent-state child) 'running)
  (romacs-agent--raise child (list :type 'done :seq seq :text text))
  (romacs-agent-ui--children-flush)
  (romacs-agent-tools--wake child))

(defun romacs-agent-results-tests--worker (child expire)
  "Give CHILD a continuing worker, near its cutoff when EXPIRE."
  (let ((event (car (romacs-agent--claude-task
                     (romacs-mcp--object "subtype" "task_started" "task_id" "job" "tool_use_id" "tool"
                                         "is_backgrounded" t "task_type" "local_agent")))))
    (romacs-agent--raise child (plist-put event :time (- (float-time) (if expire 21599 0))))
    (romacs-agent-ui--children-flush)))

(defun romacs-agent-results-tests--finish-worker (child)
  "Finish CHILD's continuing worker."
  (romacs-agent--raise child '(:type task :id "tool" :state completed :seq 6))
  (romacs-agent-ui--children-flush))

(defun romacs-agent-results-tests--quiet (rule expire nested)
  "Let a quiet task's worker finish under RULE, by timeout if EXPIRE.
With NESTED, another quiet coordinator sits between it and the held end."
  (romacs-agent-results-tests--with
    (let* ((coord (romacs-agent-results-tests--task root parent))
           (middle (if nested (romacs-agent-results-tests--task root coord) coord))
           (child (romacs-agent-results-tests--task root middle rule))
           (waits (member rule '("end" "all"))))
      (romacs-agent-ui--flush-rows (list child middle coord))
      (romacs-agent-results-tests--done coord 3 "report")
      (should (eq (and (gethash coord romacs-agent-tools--held) t) (and waits t)))
      (when nested (romacs-agent-results-tests--done middle 4 "[quiet] delegated"))
      (romacs-agent-results-tests--worker child expire)
      (romacs-agent-results-tests--done child 5 "[quiet] working")
      (when waits (should (gethash coord romacs-agent-tools--held)))
      (if expire
          (let ((limit (+ (float-time) 5)))
            (while (and romacs-agent--worker-alarm (< (float-time) limit))
              (accept-process-output nil 0.05)))
        (romacs-agent-results-tests--finish-worker child))
      (should-not (gethash coord romacs-agent-tools--held))
      (should (equal (mapcar #'cadr (gethash (romacs-agent-id parent) romacs-agent-tools--pending)) '(3)))
      (should-not (gethash (romacs-agent-id middle) romacs-agent-tools--pending)))))

(ert-deftest romacs-agent-results-quiet-worker-completes ()
  (dolist (rule '("end" "all" "none" "failure"))
    (ert-info (rule) (romacs-agent-results-tests--quiet rule nil nil)))
  (romacs-agent-results-tests--quiet "end" nil t))

(ert-deftest romacs-agent-results-quiet-worker-expires ()
  (dolist (rule '("end" "all"))
    (ert-info (rule) (romacs-agent-results-tests--quiet rule t nil))))

(defun romacs-agent-results-tests--unload (middle child)
  "Unload MIDDLE after its wake timers drain, then expire CHILD's worker."
  (romacs-agent--manifest middle nil)
  (let ((limit (+ (float-time) 3)))
    (while (and (> (hash-table-count romacs-agent-tools--scheduled) 0) (< (float-time) limit))
      (accept-process-output nil 0.02)))
  (romacs-agent-unload-idle)
  (should-not (romacs-agent-loaded (romacs-agent-id middle)))
  (remhash (romacs-agent-id middle) romacs-agent-tools--waking)
  (cancel-timer (cdr romacs-agent--worker-alarm))
  (maphash (lambda (_ row) (setf (plist-get row :time) (- (float-time) 21601)))
           (romacs-agent-subagents child))
  ;; Rows changed in place: the summary keeps what it made of the old list.
  (romacs-agent-ui--make-rows child)
  (romacs-agent--expire-workers))

(ert-deftest romacs-agent-results-quiet-worker-unloaded-middle ()
  (romacs-agent-results-tests--with
    (let* ((dir (file-name-as-directory (romacs-agent--state-root)))
           (_ (make-directory dir t))
           (coord (romacs-agent-results-tests--task dir parent))
           (middle (romacs-agent-results-tests--task dir coord))
           (child (romacs-agent-results-tests--task dir middle "end")))
      (romacs-agent-ui--flush-rows (list child middle coord))
      (romacs-agent-results-tests--done coord 3 "report")
      (romacs-agent-results-tests--done middle 4 "[quiet] delegated")
      (romacs-agent-results-tests--worker child nil)
      (romacs-agent-results-tests--done child 5 "[quiet] working")
      (should (gethash coord romacs-agent-tools--held))
      (romacs-agent-results-tests--unload middle child)
      (should-not (gethash coord romacs-agent-tools--held))
      (should-not (romacs-agent-loaded (romacs-agent-id middle)))
      (should (equal (mapcar #'cadr (gethash (romacs-agent-id parent) romacs-agent-tools--pending)) '(3))))))

(ert-deftest romacs-agent-results-all-unloaded-parent ()
  (romacs-agent-results-tests--with
    (let* ((dir (file-name-as-directory (romacs-agent--state-root)))
           (_ (make-directory dir t))
           (middle (romacs-agent-results-tests--task dir parent))
           (id (romacs-agent-id middle))
           (child (romacs-agent-results-tests--task dir middle "all"))
           (sibling (romacs-agent-results-tests--task dir middle "all")))
      (romacs-agent-ui--flush-rows (list child middle sibling))
      (romacs-agent-results-tests--done middle 3 "[quiet] delegated")
      (romacs-agent-results-tests--worker child nil)
      (romacs-agent-results-tests--done child 4 "[quiet] working")
      (romacs-agent-results-tests--done sibling 5 "report")
      (romacs-agent-tools--flush middle)
      (should (gethash id romacs-agent-tools--pending))
      (romacs-agent-results-tests--unload middle child)
      (should (gethash id romacs-agent-tools--waking))
      ;; The recipient can unload again before the scheduled wake.
      (romacs-agent-unload-idle)
      (let ((limit (+ (float-time) 3)) sent)
        (cl-letf (((symbol-function 'romacs-agent-tools--deliver)
                   (lambda (to text delivered &rest _)
                     (push (cons (romacs-agent-id to) text) sent)
                     (funcall delivered))))
          (while (and (gethash id romacs-agent-tools--waking) (< (float-time) limit))
            (accept-process-output nil 0.02)))
        (should (equal (mapcar #'car sent) (list id)))
        (should (string-search "report" (cdar sent)))))))

(defun romacs-agent-results-tests--dispatch (parent driver)
  "Dispatch PARENT's queued wakes through DRIVER and return the input."
  (let ((send (symbol-function 'process-send-string)) wire text)
    (if (eq driver 'per-turn)
        (progn (delete-process (romacs-agent-connection parent))
               (setf (romacs-agent-connection parent) nil (romacs-agent-state parent) 'idle))
      (setf (romacs-agent-caught-up parent) t
            (romacs-agent-state parent) (if (eq driver 'codex) 'running 'idle)
            (romacs-agent-harness parent) driver
            (romacs-agent-driver-state parent) '(:ready t :thread "native" :turn "active")))
    (cl-letf (((symbol-function 'romacs-agent--per-turn-p)
               (lambda (session) (and (eq session parent) (eq driver 'per-turn))))
              ((symbol-function 'romacs-agent--turn) (lambda (_ input &rest _) (setq text input)))
              ((symbol-function 'process-send-string)
               (lambda (peer line)
                 (when-let* ((journal (gethash "journal" (json-parse-string line))))
                   (should-not wire)
                   (setq wire (json-parse-string journal)))
                 (funcall send peer line))))
      (romacs-agent--dispatch parent)
      (when wire
        (romacs-agent--record parent (romacs-mcp--object "seq" (1+ (romacs-agent-seq parent)) "in" wire))
        (setq text (json-serialize wire)))
      text)))

(defun romacs-agent-results-tests--queue (parent)
  "Have PARENT wait for replay before sending wakes."
  (romacs-agent-test-attach parent t)
  (setf (romacs-agent-caught-up parent) nil (romacs-agent-state parent) 'idle))

(defun romacs-agent-results-tests--sibling (driver)
  "A worker resumes before DRIVER can send its sibling's two results."
  (romacs-agent-results-tests--with
    (let ((a (romacs-agent-results-tests--task root parent))
          (b (romacs-agent-results-tests--task root parent)))
      (romacs-agent-results-tests--queue parent)
      (romacs-agent-results-tests--worker a nil)
      (romacs-agent-results-tests--done a 5 "interim")
      (romacs-agent-results-tests--finish-worker a)
      (romacs-agent-results-tests--done b 7 "first report")
      (romacs-agent-tools--flush parent)
      (should (= (length (romacs-agent-item-messages (car (romacs-agent-queue parent)))) 2))
      (setf (romacs-agent-state a) 'running)
      (romacs-agent-results-tests--done b 9 "second report")
      (romacs-agent-tools--flush parent)
      (should (= 2 (romacs-agent-queue-length parent)))
      (let ((input (romacs-agent-results-tests--dispatch parent driver)))
        (should (string-match-p "first report.*second report" (replace-regexp-in-string "\n" " " input)))
        (should-not (string-search "interim" input))
        (should (= (romacs-agent-tools--woken b) 9))
        (should (= (romacs-agent-tools--woken a) 0))
        (should (equal (mapcar #'cadr (gethash (romacs-agent-id parent) romacs-agent-tools--pending)) '(5)))))))

(ert-deftest romacs-agent-results-siblings-stay-in-order ()
  (dolist (driver '(claude codex agy per-turn))
    (ert-info ((symbol-name driver)) (romacs-agent-results-tests--sibling driver))))

(defun romacs-agent-results-tests--claim (requeue)
  "Fail a wait after one wake goes back to pending.  REQUEUE it before dispatch."
  (romacs-agent-results-tests--with
    (let ((a (romacs-agent-results-tests--task root parent))
          (romacs-mcp-deferred-finish-function nil))
      (romacs-agent-results-tests--queue parent)
      (romacs-agent-results-tests--done a 5 "older report")
      (romacs-agent-tools--flush parent)
      (should (romacs-agent-tools--claim-end a 5 (romacs-agent-id parent)))
      (romacs-agent-results-tests--done a 7 "newer report")
      (romacs-agent-tools--flush parent)
      (setf (romacs-agent-caught-up parent) t)
      (should (romacs-agent--dispatch-one parent))
      (should (= 1 (romacs-agent-queue-length parent)))
      (funcall romacs-mcp-deferred-finish-function nil)
      (setf (romacs-agent-caught-up parent) nil)
      (when requeue (romacs-agent-tools--flush parent))
      (let ((first (romacs-agent-results-tests--dispatch parent 'claude)))
        (when first
          (should (string-search "older report" first))
          (should-not (string-search "newer report" first))
          (should (= (romacs-agent-tools--woken a) 5))
          (romacs-agent--raise parent '(:type done :seq 2 :text "received")))
        (setf (romacs-agent-caught-up parent) nil)
        (romacs-agent-tools--flush parent)
        (let ((next (romacs-agent-results-tests--dispatch parent 'claude)))
          (should (string-search "newer report" next))
          (if first (should-not (string-search "older report" next))
            (should (< (string-search "older report" next) (string-search "newer report" next))))
          (should (= (romacs-agent-tools--woken a) 7)))))))

(ert-deftest romacs-agent-results-claim-released-between-queued-wakes ()
  (dolist (requeue '(nil t)) (romacs-agent-results-tests--claim requeue)))

(ert-deftest romacs-agent-results-claim-splits-during-admission ()
  (romacs-agent-results-tests--with
    (let ((a (romacs-agent-results-tests--task root parent))
          (b (romacs-agent-results-tests--task root parent))
          (romacs-mcp-deferred-finish-function nil) (romacs-agent-tools--copies (make-hash-table :test #'equal)))
      (romacs-agent-results-tests--queue parent)
      (romacs-agent-results-tests--done a 5 "waited")
      (should (romacs-agent-tools--claim-end a 5 (romacs-agent-id parent)))
      (romacs-agent-results-tests--done b 7 "sibling")
      (puthash (romacs-agent-id parent) (list (list a b 'queue "a copy")) romacs-agent-tools--copies)
      (setf (romacs-agent-caught-up parent) t)
      (let (text)
        (cl-letf (((symbol-function 'romacs-agent--input) (lambda (_ input &rest _) (setq text input))))
          (romacs-agent-tools--flush parent))
        (should (string-search "sibling" text))
        (should (string-search "a copy" text))
        (should-not (string-search "waited" text))
        (should (= (romacs-agent-tools--woken b) 7))
        (funcall romacs-mcp-deferred-finish-function t)
        (romacs-agent-tools--flush parent)
        (should-not (gethash (romacs-agent-id parent) romacs-agent-tools--pending))))))

(defun romacs-agent-results-tests--joined (driver)
  "Retry the last child's wait while DRIVER records the first receipt."
  (romacs-agent-results-tests--with
    (let* ((a (romacs-agent-results-tests--task root parent))
           (b (romacs-agent-results-tests--task root parent))
           (romacs-agent--requests (make-hash-table :test #'equal))
           (romacs-mcp-deferred-finish-function nil)
           (temp (symbol-function 'romacs-mcp-private-temporary)) (result 'untried))
      (romacs-agent-results-tests--queue parent)
      (puthash (cons (romacs-agent-id parent) "same") (romacs-agent-id b) romacs-agent--requests)
      (romacs-agent-results-tests--done a 5 "first report")
      (romacs-agent-tools--flush parent)
      (romacs-agent-results-tests--done b 7 "second report")
      (romacs-agent-tools--flush parent)
      (should (= (romacs-agent-queue-length parent) 2))
      (cl-letf (((symbol-function 'romacs-agent-tools--caller) (lambda () (romacs-agent-id parent)))
                ((symbol-function 'romacs-mcp-private-temporary)
                 (lambda (path)
                   (when (equal path (romacs-agent-tools--woken-file a))
                     (let* ((args (romacs-mcp--object "task" "go" "mode" "wait" "clientRequestId" "same"))
                            (reply (car (funcall (cadr (romacs-agent-tools--delegate args))))))
                       (should (equal (gethash "taskId" reply) (romacs-agent-id b)))
                       (setq result (gethash "result" reply))
                       (when romacs-mcp-deferred-finish-function (funcall romacs-mcp-deferred-finish-function t))))
                   (funcall temp path))))
        (should (string-search "second report" (romacs-agent-results-tests--dispatch parent driver))))
      (should (= (romacs-agent-tools--woken b) 7))
      (should-not result)
      (should-not (gethash 7 (romacs-agent-tools--answered-table b))))))

(ert-deftest romacs-agent-results-joined-echo-excludes-retry ()
  (dolist (driver '(claude codex agy per-turn))
    (ert-info ((symbol-name driver)) (romacs-agent-results-tests--joined driver))))

(provide 'romacs-agent-results-tests)
;;; romacs-agent-results-tests.el ends here
