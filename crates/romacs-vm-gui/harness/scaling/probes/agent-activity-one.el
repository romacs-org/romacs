;;; agent-activity-one.el --- scaling probe  -*- lexical-binding: t -*-

;; One progress report among live workers, through the real batch flush
;; and chat refresh.  At 32 and 256 workers the immutable snapshot's
;; list copy and edits cost ~0.02 in exponent.  Allow up to 23% growth,
;; below the 36% measured with a single plist lookup per sibling.
(scaling-probe agent-activity-one :n 32 :k 8 :budget 0.10
  :setup (progn
           (scaling--agent)
           (require 'romacs-agent-log)
           (let* ((session (romacs-agent--make :id "activity" :harness 'claude :provider "claude"
                                               :state 'running :dir temporary-file-directory
                                               :tools (make-hash-table :test #'equal)
                                               :streamed (make-hash-table :test #'equal)))
                  (chat (romacs-agent-log-chat session t)))
             (switch-to-buffer chat)
             (dotimes (j n)
               (let ((id (format "worker-%d" j)))
                 (romacs-agent-ui-track-workers
                  session (list :type 'task :state 'started :subagent t :background t
                                :id id :task id :title id :time j :seq (1+ j)))))
             (romacs-agent-ui--children-flush)
             (unless (and (romacs-agent-log-activity-bounds)
                          (= (count-matches "worker-[0-9]+" (point-min) (point-max)) n))
               (error "Expected %d live worker rows" n))
             (list session chat (format "worker-%d" (/ n 2)))))
  :body (progn
          (romacs-agent-ui-track-workers
           (car it) (list :type 'task :state 'progress :id (nth 2 it)
                          :activity "Checking images" :time n :seq (1+ n)))
          (romacs-agent-ui--children-flush))
  :cleanup (with-current-buffer (cadr it)
             (goto-char (point-min))
             (unless (re-search-forward (concat (nth 2 it) " .*Checking images") nil t)
               (error "Worker progress did not reach the chat"))))
