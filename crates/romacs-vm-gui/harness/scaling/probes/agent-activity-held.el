;;; agent-activity-held.el --- scaling probe  -*- lexical-binding: t -*-

;; Four delegated tasks of N heard of, each in a batch of its own, while the
;; end of the coordinator that delegated them is held for them: whether they
;; hold it still is asked of the one that did last, whatever the number of
;; the others.
(scaling-probe agent-activity-held :n 256 :k 16 :budget 0.05
  :setup (progn
           (scaling--agent)
           (clrhash romacs-agent--sessions)
           (cl-flet ((make (id parent state)
                       (let ((session (romacs-agent--make :id id :title id :title-auto t :harness 'codex :state state :last-time 1.0
                                                          :dir (expand-file-name id (romacs-agent--state-root))
                                                          :options (and parent (list :parent parent)))))
                         (puthash id session romacs-agent--sessions)
                         (romacs-agent--index session)
                         session)))
             (make "scaling-lead" nil 'idle)
             (let* ((coordinator (make "scaling-coordinator" "scaling-lead" 'idle))
                    (tasks (mapcar (lambda (id) (make id "scaling-coordinator" 'running)) (scaling--names "scaling-task" n))))
               (romacs-agent-ui--flush-rows (list coordinator))
               (puthash coordinator (list 1 "delegated" nil) romacs-agent-tools--held)
               (romacs-agent-tools--release-held coordinator)
               (let ((it (cons coordinator (mapcar (lambda (eighth) (nth (/ (* eighth n) 8) tasks)) '(1 3 5 7)))))
                 ;; One event first: what only the first loads is not counted.
                 (funcall (plist-get (scaling--probe 'agent-activity-held) :body) n it)
                 it))))
  :body (dolist (task (cdr it))
          (romacs-agent--raise task (list :type 'title :title "Checking images" :time 2.0))
          (romacs-agent-ui--children-flush)
          (romacs-agent-tools--release-held (car it)))
  :cleanup (unless (and (gethash (car it) romacs-agent-tools--held)
                        (seq-every-p (lambda (task) (equal (romacs-agent-title task) "Checking images")) (cdr it)))
             (error "The coordinator's end was let go, or a task not heard")))
