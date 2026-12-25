;;; agent-activity-threads.el --- scaling probe  -*- lexical-binding: t -*-

;; A thread among many says what it does, another asks its user and is
;; answered, each through the real batch flush and chat refresh.  Half the
;; threads ended in a round before.  Allow 0.10 for snapshot copies, as
;; agent-activity-one does.
(scaling-probe agent-activity-threads :n 32 :k 8 :budget 0.10
  :setup (progn
           (scaling--agent)
           (require 'romacs-agent-log)
           (cl-flet ((make (id &rest fields)
                       (let ((session (apply #'romacs-agent--make :id id :title id :title-auto t
                                             :harness 'claude :provider "claude"
                                             :dir temporary-file-directory :tools (make-hash-table :test #'equal)
                                             :streamed (make-hash-table :test #'equal) fields)))
                         (puthash id session romacs-agent--sessions)
                         (romacs-agent--index session)
                         session)))
             (let* ((session (make "lead" :state 'running :round-at 1000.0)) (chat (romacs-agent-log-chat session t)))
               (switch-to-buffer chat)
               (dotimes (j n)
                 (apply #'make (format "thread-%03d" j) :options '(:parent "lead") :created (float j) :last-time j
                        (if (cl-evenp j) '(:state running) '(:state idle :done-seq 1 :ended-at 500.0))))
               (romacs-agent-ui--children-changed session)
               (romacs-agent-ui--children-flush)
               (unless (save-excursion (goto-char (point-min)) (search-forward (format "%d more" (- (/ n 2) 8)) nil t))
                 (error "Expected %d threads under way" (/ n 2)))
               (list (romacs-agent-loaded "thread-004") (romacs-agent-loaded (format "thread-%03d" (/ n 2))) chat))))
  :body (cl-flet ((hear (child &rest event)
                    (romacs-agent--raise child event)
                    (romacs-agent-ui--children-flush)))
          (hear (car it) :type 'title :title "Checking images" :time n)
          (hear (cadr it) :type 'approval :request-id "ask" :time (1+ n))
          (hear (cadr it) :type 'answered :request-id "ask" :time (+ n 2)))
  :cleanup (with-current-buffer (nth 2 it)
             (goto-char (point-min))
             (unless (and (search-forward "Checking images" nil t) (search-forward "thread-006" nil t))
               (error "The thread's progress did not reach the chat"))))
