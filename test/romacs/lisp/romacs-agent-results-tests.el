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

(provide 'romacs-agent-results-tests)
;;; romacs-agent-results-tests.el ends here
