;;; list-rows-renew.el --- scaling probe  -*- lexical-binding: t -*-

(require 'scaling-list-rows
         (expand-file-name "../list-rows.el" (file-name-directory load-file-name)))

;; A list of N rows told that one, in its middle, changed
;; (romacs-list-rows.el): its line alone is written anew, found by a native
;; pass over the lines before it.  Drawing the list again and growing it
;; back takes over 6,000 instructions a row.
(scaling-probe list-rows-renew :n 20000 :slope 250
  :setup (scaling--list-of-rows-grown n)
  :body (with-current-buffer (car it)
          (romacs-rows-changed (cdr it) (list (/ n 2)))
          (romacs-list-rows--freshen t)))
