;;; session-image-idle.el --- scaling probe  -*- lexical-binding: t -*-

;; Two idle rounds of a session of N saved buffers and one unsaved one: it
;; was edited, then nothing changed.  Only the unsaved one is written, so a
;; saved buffer costs a round no more than the look that finds it saved:
;; 3,000 for the two.
(scaling-probe session-image-idle :n 200 :slope 5000
  :setup (progn (scaling--session n) (require 'romacs-checkpoint)
                (dolist (name (scaling--names "scaling-session" n))
                  (with-current-buffer name (set-buffer-modified-p nil)))
                (prog1 (with-current-buffer (get-buffer-create "scaling-draft") (insert "typed") (current-buffer))
                  (romacs-checkpoint-now)))
  :body (scaling--idle-rounds it))
