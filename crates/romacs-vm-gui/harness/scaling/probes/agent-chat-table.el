;;; agent-chat-table.el --- scaling probe  -*- lexical-binding: t -*-

;; A reply's table of N rows of wrapped sentences becomes its grid: once with
;; nobody in it, as a chat opens, and once with point in it, as a window is
;; resized.  Its cost stays linear in the table: comparing the source with
;; the grid whole grew with its square.
(scaling-probe agent-chat-table :n 25 :k 4
  :setup (progn (scaling--agent)
                (require 'romacs-agent-log-tables)
                (let ((source (concat "| Finding | Why it matters | Fix |\n|---|---|---|\n"
                                      (mapconcat (lambda (i) (format "| Refresh %d reads the repository again whenever a file is saved | It blocks typing for %d ms with many files open | Ask only for the paths changed since %d |\n" i (* i 7) (* i 13)))
                                                 (number-sequence 1 n) ""))))
                  (cons source (romacs-agent-log-tables--grid source 78))))
  :body (dolist (held '(nil t))
          (with-temp-buffer
            (insert (car it) "\n")
            (when held (goto-char (/ (point-max) 2)))
            (romacs-agent-log-tables--put (point-min) (1- (point-max)) (cdr it)))))
