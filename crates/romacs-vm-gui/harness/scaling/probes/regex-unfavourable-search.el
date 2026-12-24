;;; regex-unfavourable-search.el --- scaling probe  -*- lexical-binding: t -*-

;; Searches that fail everywhere, by patterns that can split a run of N `a's
;; in exponentially or polynomially many ways, forward and backward.  Each
;; must cost the pattern times the text (:budget 1.25); a matcher that
;; tries a failed state again at the same position does not finish.
(scaling-probe regex-unfavourable-search :n 8000 :k 8 :budget 1.25
  :setup (with-current-buffer (get-buffer-create " *scaling-regex-unfavourable*")
           (erase-buffer)
           (insert (make-string n ?a))
           (current-buffer))
  :body (with-current-buffer it
          (dolist (pattern '("a*a*a*;" "\\(\\(a*\\)*\\|b\\)*;" "\\(?:a\\|aa\\)*;"
                             "a\\{2,9\\}a\\{2,9\\};" "\\(?:a\\|[^;]\\)*?;"))
            (goto-char (point-min))
            (when (re-search-forward pattern nil t) (error "%s matched forward" pattern))
            (goto-char (point-max))
            (when (re-search-backward pattern nil t) (error "%s matched backward" pattern)))))
