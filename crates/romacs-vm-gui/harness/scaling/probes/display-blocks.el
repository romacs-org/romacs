;;; display-blocks.el --- scaling probe  -*- lexical-binding: t -*-

;; Typing in a window on a buffer of N cards (`romacs-block'), each of two
;; lines with a chip inside: the window reads the property of the text it
;; shows, so a step costs the same however many cards the buffer holds.
(scaling-probe display-blocks :gui t :n 200 :k 8 :steps 20 :budget 0.1
  :setup (let ((buffer (switch-to-buffer (get-buffer-create "scaling-blocks"))))
           (dotimes (i n)
             (let ((card (list 'romacs-block :id i :face 'highlight :edge t :rail 'warning))
                   (chip (list 'romacs-block :id 'chip :face 'region :extent 'inline)))
               (insert (propertize "a card's first line\n" 'romacs-block card)
                       (propertize "chip" 'romacs-block (list card chip))
                       (propertize " and its second\n" 'romacs-block card)
                       "\n")))
           (goto-char (/ (point-max) 2))
           (recenter)
           buffer)
  :body (with-current-buffer it (insert-and-inherit "x")))
