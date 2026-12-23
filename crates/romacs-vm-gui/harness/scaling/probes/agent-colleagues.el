;;; agent-colleagues.el --- scaling probe  -*- lexical-binding: t -*-

;; What N sessions share, each at work in a worktree of its own with
;; twenty files changed, one of them in every worktree and one in the
;; next's too: assigned and compared once a round, then asked for by each
;; session's next tool call.
(scaling-probe agent-colleagues :n 100 :k 4
  :setup (progn
           (scaling--agent) (require 'romacs-agent-colleagues)
           (clrhash romacs-agent--sessions)
           (cl-loop
            for i below n for id = (format "%08d-0000-4000-8000-000000000000" i)
            for root = (format "/scaling/work-%d" i) collect id do
            (puthash id (romacs-agent--make :id id :harness 'claude :provider "claude" :state 'running :title id)
                     romacs-agent--sessions)
            (puthash id (romacs-agent-places--make :used (list (cl-list* root 9 (float-time)))) romacs-agent-places--known)
            (let ((files (make-hash-table :test #'equal)))
              (dolist (file (append (list "everywhere" (format "pair-%d" i) (format "pair-%d" (1+ i)))
                                    (cl-loop for j below 17 collect (format "own-%d-%d" i j))))
                (puthash file (list ?M "old" (format "new-%d" i)) files))
              (puthash root (romacs-agent-changes--make :common "/scaling/.git" :trunk "t" :base "b" :files files)
                       romacs-agent-changes--known))))
  :body (progn
          (romacs-agent-colleagues--assign)
          (romacs-agent-colleagues--compare t)
          (dolist (id it) (romacs-agent-colleagues-line id))))
