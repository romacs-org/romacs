;;; agent-chat-link-quote.el --- scaling probe  -*- lexical-binding: t -*-

;; A message of N links comes from another session, and one is sent: each
;; shows as its first lines, whose links are known.  What is read is a few
;; thousand characters at its start and its end, whatever N.
(scaling-probe agent-chat-link-quote :n 20000 :k 4 :budget 0.25
  :setup (progn (scaling--agent)
                (let ((session (romacs-agent--make :id "scaling-link" :harness 'claude :title "scaling link"
                                                   :dir temporary-file-directory))
                      (input (make-hash-table :test #'equal))
                      (text (concat "See [the plan][p].\n"
                                    (mapconcat (lambda (i) (format "- [link %d](https://example.org/%d)" i i))
                                               (number-sequence 1 n) "\n")
                                    "\n\n[p]: https://example.org/plan\n")))
                  (puthash "message" text input)
                  (puthash "to" "b" input)
                  (romacs-agent-show session)
                  (list session input text)))
  :body (pcase-let ((`(,session ,input ,text) it))
          (romacs-agent-log--on-event session (list :type 'arrival :from "peer" :text text :seq 1 :last t))
          (romacs-agent-log--on-event session (list :type 'tool :state 'started :id "s" :name "SendMessage" :input input
                                                    :seq 2 :last t))
          (romacs-agent-log--on-event session (list :type 'tool :state 'completed :id "s" :output "{}" :seq 3 :last t))))
