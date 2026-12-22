;;; session-image-idle-unsaved.el --- scaling probe  -*- lexical-binding: t -*-

;; Two idle rounds of a session of N unsaved buffers: one was edited, then
;; nothing changed.  Each write captures every unsaved buffer again, so a
;; round after an edit costs each of them its whole record: 443,000 a buffer
;; for the two, the same within 200 in five runs, and room for a field more.
(scaling-probe session-image-idle-unsaved :n 200 :slope 480000
  :setup (progn (scaling--session n) (require 'romacs-checkpoint) (romacs-checkpoint-now)
                (get-buffer (car (scaling--names "scaling-session" n))))
  :body (scaling--idle-rounds it))
