;;; display-blocks-folded.el --- scaling probe  -*- lexical-binding: t -*-

;; Typing below N cards (`romacs-block') under one fold in the window, which
;; reads none of them.

(scaling-probe display-blocks-folded :gui t :n 200 :k 8 :steps 20 :budget 0.1
  :setup (let ((buffer (scaling--cards "scaling-blocks-folded" n)))
           (forward-line -4)
           (setq buffer-invisibility-spec '(folded))
           (overlay-put (make-overlay (point-min) (point)) 'invisible 'folded)
           (goto-char (point-max))
           (set-window-start nil (point-min))
           buffer)
  :body (with-current-buffer it (insert "x")))
