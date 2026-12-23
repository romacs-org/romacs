;;; display-blocks.el --- scaling probe  -*- lexical-binding: t -*-

;; Typing in a window on a buffer of N cards (`romacs-block'), each of two
;; lines with a chip inside: the window reads the property of the text it
;; shows, so a step costs the same however many cards the buffer holds.
;; Then the same with every card but the last under one fold in the window,
;; which reads none of them.
(defun scaling--cards (name n)
  "Show a new buffer NAME of N cards, point at its end; return it."
  (let ((buffer (switch-to-buffer (get-buffer-create name))))
    (dotimes (i n)
      (let ((card (list 'romacs-block :id i :face 'highlight :edge t :rail 'warning))
            (chip (list 'romacs-block :id 'chip :face 'region :extent 'inline)))
        (insert (propertize "a card's first line\n" 'romacs-block card)
                (propertize "chip" 'romacs-block (list card chip))
                (propertize " and its second\n" 'romacs-block card)
                "\n")))
    buffer))

(scaling-probe display-blocks :gui t :n 200 :k 8 :steps 20 :budget 0.1
  :setup (let ((buffer (scaling--cards "scaling-blocks" n)))
           (goto-char (/ (point-max) 2))
           (recenter)
           buffer)
  :body (with-current-buffer it (insert-and-inherit "x")))

(scaling-probe display-blocks-folded :gui t :n 200 :k 8 :steps 20 :budget 0.1
  :setup (let ((buffer (scaling--cards "scaling-blocks-folded" n)))
           (forward-line -4)
           (setq buffer-invisibility-spec '(folded))
           (overlay-put (make-overlay (point-min) (point)) 'invisible 'folded)
           (goto-char (point-max))
           (set-window-start nil (point-min))
           buffer)
  :body (with-current-buffer it (insert "x")))
