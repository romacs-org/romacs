;;; agent-chat-ring.el --- scaling probe  -*- lexical-binding: t -*-

;; Open a live session's chat whose host holds one turn of N records, all of
;; them past what a chat draws at once: it reads and draws its last ones.
(scaling-probe agent-chat-ring :n 1000 :slope 200
  :setup (let ((records nil)
               (record (lambda (seq out) (romacs-mcp--object "seq" seq "t" 1 "out" out))))
           (scaling--agent)
           (dotimes (i n)
             (push (funcall record (1+ i)
                            (romacs-mcp--object
                             "type" "user" "uuid" (format "r%d" i)
                             "message" (romacs-mcp--object
                                        "role" "user"
                                        "content" (vector (romacs-mcp--object "type" "tool_result" "tool_use_id" (format "c%d" i)
                                                                              "content" "done")))))
                   records))
           (list :records (vconcat (nreverse records))
                 :session (romacs-agent--make :id "scaling-ring" :harness 'claude :provider "claude" :title "ring"
                                              :dir temporary-file-directory)))
  :body (let* ((records (plist-get it :records))
               (romacs-agent-log-ring-records 100)
               (meta (romacs-mcp--object "ring" t "seq" n "firstSeq" 1 "state" "running")))
          (cl-letf (((symbol-function 'romacs-agent--live-host-p) (lambda (_) t))
                    ((symbol-function 'romacs-agent--ring-host-p) (lambda (_) t))
                    ((symbol-function 'romacs-agent--fetch-ring)
                     (lambda (_ &optional query)
                       (list :meta (copy-hash-table meta)
                             :records (unless (plist-get query :meta-only)
                                        (append (seq-subseq records (or (plist-get query :after) 0)) nil))))))
            (let ((chat (romacs-agent-log-chat (plist-get it :session))))
              (unless (with-current-buffer chat (eq romacs-agent-log--from 'ring))
                (error "The whole ring was drawn"))
              (kill-buffer chat)))))
