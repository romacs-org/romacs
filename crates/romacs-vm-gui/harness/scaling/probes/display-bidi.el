;;; display-bidi.el --- Mixed-direction redisplay  -*- lexical-binding: t -*-

;; Flip the paragraph direction while showing a wrapped continuation.
;; Resolving the hard line again should cost at most one linear pass per
;; stage, even when increasing its length adds many more visual rows.
(scaling-probe display-bidi :gui t :n 256 :k 4 :steps 10
  :setup (progn
           (switch-to-buffer (get-buffer-create "scaling-bidi"))
           (erase-buffer)
           (setq-local truncate-lines nil
                       word-wrap t
                       bidi-display-reordering t
                       bidi-paragraph-direction nil)
           (insert "א ")
           (dotimes (_ n) (insert "שלום 123 مرحبا abc "))
           (goto-char (/ (point-max) 2))
           (current-buffer))
  :body (with-current-buffer it
          (save-excursion
            (goto-char (point-min))
            (delete-char 1)
            (insert (if (cl-evenp i) "a" "א")))))
