;;; agent-shell-title.el --- scaling probe  -*- lexical-binding: t -*-

;; Chat titles a call at its start and end.  Here the shell invocation
;; continues past the quoted script, so the wrapper must stay.
;; On the matcher in use before d26a0c073b, the old wrapper regexp took
;; 36 G instructions at 8,192 characters and 184 G at 12,288 as it
;; backtracked past what the matcher remembered.  Today's matcher no
;; longer reproduces that cost with the same regexp.
;; Both commands must fit the 65,536-character limit for unwrapping.
(scaling-probe agent-shell-title :n 30720 :k 2 :slope 40
  :setup (progn
           (require 'romacs-agent-shell)
           (let ((input (make-hash-table :test #'equal)))
             (puthash "command" (concat "/bin/bash -lc 'echo $HOME " (make-string n ?x) "' || true") input)
             input))
  :body (dotimes (_ 2) (romacs-agent-shell-title it)))
