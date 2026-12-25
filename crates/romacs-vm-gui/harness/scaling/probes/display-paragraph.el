;;; display-paragraph.el --- scaling probe  -*- lexical-binding: t -*-

;; Type and move in the middle of one paragraph of N Greek lines, as an
;; essay with no blank line is.  The Hebrew line at the end keeps the text
;; from being left to right as a whole, so each line shown asks what comes
;; before it: that is kept with the text, not searched for line by line.
(scaling-probe display-paragraph :gui t :n 800 :k 8 :steps 20 :budget 0.1
  :setup (progn
           (switch-to-buffer (get-buffer-create "scaling-paragraph"))
           (erase-buffer)
           (dotimes (_ n) (insert "Ένα κείμενο χωρίς κενές γραμμές.\n"))
           (goto-char (/ (point-max) 2))
           (save-excursion (goto-char (point-max)) (insert "שלום\n"))
           (current-buffer))
  :body (with-current-buffer it
          (forward-line (if (cl-evenp i) 1 -1))
          (insert "α")))
