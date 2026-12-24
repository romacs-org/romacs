;;; agent-activity-membership.el --- scaling probe  -*- lexical-binding: t -*-

;; Insert in the middle, then finish the adjacent worker in a separate
;; batch.  Each must update its own line and the count.  The shared
;; scheduler still scans every animation on both start and stop.
;; Without registration this costs 4.0M -> 4.4M instructions, exponent
;; 0.05.  Allow 0.10 for snapshot copies and binary searches.
(scaling-probe agent-activity-membership :n 32 :k 8 :budget 0.10 :known "romacs#441"
  :setup (funcall (plist-get (scaling--probe 'agent-activity-one) :setup) n)
  :body (progn
          (romacs-agent-ui-track-workers
           (car it) (list :type 'task :state 'started :background t :subagent t
                          :id "extra" :title "Extra" :time (/ (1- n) 2.0) :seq (1+ n)))
          (romacs-agent-ui--children-flush)
          (romacs-agent-ui-track-workers
           (car it) (list :type 'task :state 'completed :id (nth 2 it) :time n :seq (+ n 2)))
          (romacs-agent-ui--children-flush))
  :cleanup (with-current-buffer (cadr it)
             (goto-char (point-min))
             (unless (and (search-forward (format "Subagents (%d)" n) nil t)
                          (search-forward (format "worker-%d " (1- (/ n 2))) nil t)
                          (zerop (forward-line 1)) (search-forward "Extra" (line-end-position) t)
                          (zerop (forward-line 1))
                          (search-forward (format "worker-%d " (1+ (/ n 2))) (line-end-position) t)
                          (not (save-excursion (goto-char (point-min)) (search-forward (concat (nth 2 it) " ") nil t))))
               (error "Worker insertion, completion or order did not reach the chat"))))
