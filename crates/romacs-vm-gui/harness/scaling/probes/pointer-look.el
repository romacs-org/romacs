;;; pointer-look.el --- scaling probe  -*- lexical-binding: t -*-

;; What a look finds on a help in the middle of one long line, under N
;; overlays that carry no help: the text's own boundaries, no overlay's.
(scaling-probe pointer-look :n 1000 :k 10 :budget 0.25
  :setup (with-current-buffer (get-buffer-create " scaling-pointer-look")
           (erase-buffer)
           (remove-overlays)
           (insert (make-string 20000 ?x) "\n")
           (put-text-property 1 20001 'help-echo "Help")
           (dotimes (i n)
             (let ((start (1+ (mod (* i 7) 19990))))
               (overlay-put (make-overlay start (+ start 3)) 'category 'romacs-other)))
           (set-window-buffer nil (current-buffer))
           (current-buffer))
  :body (with-current-buffer it
          (dotimes (i 200) (romacs-hover--in-text (selected-window) (+ 10000 i)))))
