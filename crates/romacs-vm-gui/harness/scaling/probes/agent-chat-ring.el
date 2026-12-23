;;; agent-chat-ring.el --- scaling probe  -*- lexical-binding: t -*-

;; Open the chat of a live turn whose host's ring holds N records, all of
;; them past what a chat draws at once, and read a page of earlier ones:
;; N costs neither.  Drawing every record cost 660,000 instructions each.
(scaling-probe agent-chat-ring :n 1000 :k 8 :slope 1000
  :setup (progn
           (scaling--agent)
           (require 'romacs-agent-log)
           (list :session (romacs-agent--make :id "scaling-ring" :harness 'claude :provider "claude" :title "ring"
                                              :state 'running :cwd "/tmp" :seq n)
                 :records (vconcat (scaling--claude-ring n))))
  :body (let ((romacs-agent-log-ring-records 100) (records (plist-get it :records)))
          (cl-letf (((symbol-function 'romacs-agent--live-host-p) (lambda (_) t))
                    ((symbol-function 'romacs-agent--ring-host-p) (lambda (_) t))
                    ((symbol-function 'romacs-agent--fetch-ring)
                     (lambda (_ &optional query _wait)
                       (list :meta (romacs-mcp--object "ring" t "state" "running" "seq" n "firstSeq" 1 "heldSeq" 1
                                                       "logPath" :null "logEnd" 0)
                             :records (unless (plist-get query :meta-only)
                                        (append (seq-subseq records (or (plist-get query :after) 0)
                                                            (min n (or (plist-get query :upto) n)))
                                                nil))))))
            (with-current-buffer (romacs-agent-log-chat (plist-get it :session))
              (unwind-protect
                  (progn
                    (unless (string-search (format "found %d" n) (buffer-string)) (error "The turn's end is not shown"))
                    (romacs-agent-log-earlier)
                    (unless (eq romacs-agent-log--from 'ring) (error "The whole ring was drawn"))
                    (unless (string-search (format "found %d" (- n 160)) (buffer-string)) (error "The page before is not shown")))
                (kill-buffer))))))
