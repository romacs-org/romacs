;;; agent-colleagues.el --- scaling probe  -*- lexical-binding: t -*-

;; A round over N sessions, each at work in a worktree of its own with
;; twenty files changed, one of them in every worktree and one in the
;; next's too, and what one of them then hears.
(scaling-probe agent-colleagues :n 100 :k 4
  :setup (progn
           (scaling--agent) (require 'romacs-agent-colleagues)
           (clrhash romacs-agent--sessions)
           (setq romacs-agent-colleagues--places (make-hash-table :test #'equal))
           (dotimes (i n)
             (let ((id (format "%08d-0000-4000-8000-000000000000" i)) (root (format "/scaling/work-%d" i))
                   (files (make-hash-table :test #'equal)))
               (puthash id (romacs-agent--make :id id :harness 'claude :provider "claude" :state 'running :title id)
                        romacs-agent--sessions)
               (puthash id (list (list (list root 9 (float-time)))) romacs-agent-colleagues--places)
               (dolist (file (append (list "everywhere" (format "pair-%d" i) (format "pair-%d" (1+ i)))
                                     (cl-loop for j below 17 collect (format "own-%d-%d" i j))))
                 (puthash file (list ?M (format "blob-%d" i)) files))
               (puthash root (romacs-agent-changes--make :common "/scaling/.git" :files files)
                        romacs-agent-changes--known))))
  :body (progn
          (romacs-agent-colleagues--compare)
          (unless (romacs-agent-colleagues-line "00000001-0000-4000-8000-000000000000")
            (error "agent-colleagues: nothing shared"))))
