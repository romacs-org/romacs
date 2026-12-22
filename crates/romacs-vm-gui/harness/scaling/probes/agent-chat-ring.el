;;; agent-chat-ring.el --- scaling probe  -*- lexical-binding: t -*-

;; Open the chat of a live turn whose host's ring holds N records: it shows
;; the last ones, and draws the rest behind it later, so N costs nothing.
;; Drawing every record first cost 660,000 instructions a record.
(scaling-probe agent-chat-ring :n 1000 :k 8 :slope 1000
  :setup (progn
           (scaling--agent)
           (require 'romacs-agent-log)
           (list :session (romacs-agent--make :id "scaling-ring" :harness 'claude :provider "claude" :title "ring"
                                              :state 'running :cwd "/tmp" :seq n)
                 :records (scaling--claude-ring n)))
  :body (cl-letf (((symbol-function 'romacs-agent--live-host-p) (lambda (_) t))
                  ((symbol-function 'romacs-agent--ring-host-p) (lambda (_) t))
                  ((symbol-function 'romacs-agent--request-ring) #'ignore)
                  ((symbol-function 'romacs-agent--fetch-ring)
                   (lambda (_ &optional query _wait)
                     (list :meta (romacs-mcp--object "ring" t "state" "running" "seq" n "firstSeq" 1
                                                     "logPath" :null "logEnd" 0)
                           :records (unless (plist-get query :meta-only)
                                      (nthcdr (or (plist-get query :after) 0) (plist-get it :records)))))))
          (with-current-buffer (romacs-agent-log-chat (plist-get it :session))
            (unless (string-search (format "found %d" n) (buffer-string))
              (error "The turn's end is not shown")))))
