;;; list-rows-shown-again.el --- scaling probe  -*- lexical-binding: t -*-

(require 'scaling-list-rows
         (expand-file-name "../list-rows.el" (file-name-directory load-file-name)))

;; A list of N rows, all of them text, shown again a hundred times with
;; nothing changed (romacs-list-rows.el): the rows stay.  Held by its slope,
;; instructions a row of the list.
(scaling-probe list-rows-shown-again :n 20000 :slope 2
  :setup (scaling--list-of-rows-grown n)
  :body (with-current-buffer (car it)
          (dotimes (_ 100) (romacs-list-rows--shown))))
