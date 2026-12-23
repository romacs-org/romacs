;;; agent-service-ring-history.el --- scaling probe  -*- lexical-binding: t -*-

;; Ask a service for the history of a live turn whose host's ring holds N
;; records.  The answer comes once they are replayed, a batch between the
;; editor's other work, so what the request itself holds the editor for is
;; one batch.  Replaying them all in it cost 480,000 instructions a record.
(scaling-probe agent-service-ring-history :n 1000 :k 8 :slope 1000
  :setup (progn
           (scaling--agent)
           (require 'romacs-agent-service)
           (list :session (romacs-agent--make :id "scaling-ring" :harness 'claude :provider "claude"
                                              :state 'running :cwd "/tmp" :seq n)
                 :records (scaling--claude-ring n)))
  :body (let ((romacs-agent-service--replay-seconds 60)
              (meta (romacs-mcp--object "ring" t "state" "running" "seq" n "firstSeq" 1 "logPath" :null "logEnd" 0)))
          (cl-letf (((symbol-function 'romacs-agent--live-host-p) (lambda (_) t))
                    ((symbol-function 'romacs-agent--ring-host-p) (lambda (_) t))
                    ((symbol-function 'romacs-agent--request-ring)
                     (lambda (_ _ then)
                       (let ((left (plist-get it :records)))
                         (funcall then (list :meta meta :next (lambda () (pop left)))))))
                    ((symbol-function 'romacs-agent--fetch-ring)
                     (lambda (_ &optional query _wait)
                       (list :meta meta :records (unless (plist-get query :meta-only) (plist-get it :records))))))
            (let ((reply (romacs-agent-service-history-read
                          nil (list :unit-budget 1000000 :live-peer-p (lambda (_) t) :epoch (lambda (_) 1)
                                    :adapter (lambda (_) "claude") :bounded #'romacs-agent-service--bounded
                                    :token (lambda (_ _) "tok"))
                          (plist-get it :session) n nil 3 20000)))
              (when (functionp reply) (funcall reply #'ignore))))))
