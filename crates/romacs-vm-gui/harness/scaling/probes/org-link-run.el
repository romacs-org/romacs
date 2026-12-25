;;; org-link-run.el --- scaling probe  -*- lexical-binding: t -*-

;; `org-element-parse-buffer' over one paragraph of N links with no blank
;; between them, then one of N links opened inside each other.  The engine
;; checks that each link ends where Lisp ends it.  When the check read on to
;; the next blank or bracket, every link read all links after it.
(scaling-probe org-link-run :n 2500 :k 4 :budget 1.15
  :setup (progn
           (require 'org)
           (with-current-buffer (get-buffer-create " scaling-org-links")
             (erase-buffer)
             (dotimes (_ n) (insert "[[https://x]]"))
             (insert "\n\n")
             (dotimes (_ n) (insert "[[https:x"))
             (insert "]]\n")
             (org-mode)
             (current-buffer)))
  :body (with-current-buffer it
          (unless (eq (org-element-type (org-element-parse-buffer)) 'org-data) (error "No tree"))))
