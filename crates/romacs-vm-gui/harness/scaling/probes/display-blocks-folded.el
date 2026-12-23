;;; display-blocks-folded.el --- scaling probe  -*- lexical-binding: t -*-

;; Typing below N cards (`romacs-block') under one fold in the window, which
;; reads none of them.  The fold's own text costs a step about 365
;; instructions a card without any box: reading a hidden box shows above it.

(scaling-probe display-blocks-folded :gui t :n 200 :k 8 :steps 20 :slope 500
  :setup (let ((buffer (scaling--cards "scaling-blocks-folded" n)))
           (forward-line -4)
           (setq buffer-invisibility-spec '(folded))
           (overlay-put (make-overlay (point-min) (point)) 'invisible 'folded)
           (goto-char (point-max))
           (set-window-start nil (point-min))
           buffer)
  :body (with-current-buffer it (insert "x")))
