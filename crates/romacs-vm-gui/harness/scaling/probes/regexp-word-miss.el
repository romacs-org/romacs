;;; regexp-word-miss.el --- Missing suffix after a word  -*- lexical-binding: t -*-

;; The word test consults the syntax table. A long run can fail with few retries.
;; Half a million instructions are the pattern's own; the run must cost far more.
(scaling-probe regexp-word-miss :n 131072 :k 4 :budget 1.25
  :setup (make-string n ?a)
  :body (let ((case-fold-search nil))
          (dotimes (_ 3)
            (when (string-match "\\w[a-z]+!" it) (error "Spurious suffix")))))
