;;; agent-activity-drain.el --- scaling probe  -*- lexical-binding: t -*-

;; Every thread was heard since the chat was last drawn, then one says what
;; it does: all are ranked, counted and drawn in one batch.  An own copy of
;; the snapshot for each is quadratic.
(scaling-probe agent-activity-drain :n 256 :k 4 :budget 1.0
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
             (let* ((lead (make "lead" :state 'running :round-at 1000.0)) (chat (romacs-agent-log-chat lead t)) (threads nil))
               (switch-to-buffer chat)
               (dotimes (j n)
                 (push (make (format "thread-%04d" j) :options '(:parent "lead") :created (float j) :last-time j :state 'running) threads))
               (romacs-agent-ui--children-changed lead)
               (romacs-agent-ui--children-flush)
               (dolist (thread threads) (romacs-agent--raise thread (list :type 'delta :text "x" :time (+ n (float-time)))))
               (romacs-agent--raise (romacs-agent-loaded "thread-0004") (list :type 'title :title "Checking images" :time n))
               chat)))
  :body (romacs-agent-ui--children-flush)
  :cleanup (with-current-buffer it
             (goto-char (point-min))
             (unless (search-forward "Checking images" nil t)
               (error "The thread's progress did not reach the chat"))))
