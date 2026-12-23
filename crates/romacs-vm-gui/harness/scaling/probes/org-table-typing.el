;;; org-table-typing.el --- scaling probe  -*- lexical-binding: t -*-

;; Characters typed in the middle row of an Org table of N rows already
;; raw, through the table display's command and change hooks.  A key reads
;; the rows at the raw range's ends, never those between.  An exponent
;; near 1 is a walk to the table's ends.
(defvar org-presentation)
(defvar romacs-org-table--editing)

(scaling-probe org-table-typing :n 500 :k 4 :budget 0.1
  :setup (progn
           (require 'org)
           (switch-to-buffer (get-buffer-create " scaling-table-typing.org"))
           (insert (apply #'concat (make-list n "| cell | 12 |\n")))
           (let ((org-presentation t)) (org-mode))
           (goto-char (point-min))
           (forward-line (/ n 2))
           (search-forward "cell")
           (let ((this-command 'org-self-insert-command))
             (run-hooks 'pre-command-hook)
             (insert "x")
             (run-hooks 'post-command-hook))
           (unless romacs-org-table--editing (error "The table is not raw"))
           (current-buffer))
  :body (with-current-buffer it
          (dotimes (_ 20)
            (let ((this-command 'org-self-insert-command))
              (run-hooks 'pre-command-hook)
              (insert "x")
              (run-hooks 'post-command-hook)))))
