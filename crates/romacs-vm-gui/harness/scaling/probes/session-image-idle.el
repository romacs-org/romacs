;;; session-image-idle.el --- scaling probe  -*- lexical-binding: t -*-

;; Two idle rounds of a session of N buffers: one was edited, and only that
;; one is captured again; then nothing changed.  What is left per buffer is
;; its key's and its mark's comparison, and its record's place in the
;; printed form.
(scaling-probe session-image-idle :n 200 :slope 95000
  :setup (progn (scaling--session n) (require 'romacs-checkpoint) (romacs-checkpoint-now)
                (get-buffer (car (scaling--names "scaling-session" n))))
  :body (cl-flet ((round () (prog1 (plist-get (romacs-checkpoint-now t) :status) (romacs-checkpoint--collect t))))
          (with-current-buffer it (insert "typed"))
          (unless (equal (list (round) (round)) '(writing skipped))
            (error "Expected one image, then none"))))
