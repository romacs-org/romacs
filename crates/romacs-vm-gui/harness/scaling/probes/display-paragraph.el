;;; display-paragraph.el --- scaling probe  -*- lexical-binding: t -*-

;; Type and move in the middle of one paragraph of N Hebrew lines, as an
;; essay with no blank line is.  Each line shown takes its direction from
;; the paragraph's start, which is found through what the text keeps of its
;; blank lines, not searched for line by line.
(scaling-probe display-paragraph :gui t :n 800 :k 8 :steps 20 :budget 0.1
  :setup (progn
           (switch-to-buffer (get-buffer-create "scaling-paragraph"))
           (erase-buffer)
           (dotimes (_ n) (insert "טקסט ארוך בלי שורות ריקות.\n"))
           (goto-char (/ (point-max) 2))
           (current-buffer))
  :body (with-current-buffer it
          (forward-line (if (cl-evenp i) 1 -1))
          (insert "א")))
