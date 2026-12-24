;;; manuals-filter.el --- scaling probe  -*- lexical-binding: t -*-

;; A key typed in the filter of the list of manuals (romacs-manuals.el) on a
;; system of N man pages, each of which matches: every one is looked at.
(scaling-probe manuals-filter :n 2000
  :setup (progn
           (require 'romacs-manuals)
           (list (cons 'programming
                       (vconcat (cl-loop for i below n for name = (format "page-%d" i)
                                         collect (romacs-manuals-read-row 'man name name "3" "what it does"))))))
  :body (unless (= (length (romacs-manuals--rows it "a")) (1+ n))
          (error "manuals-filter: rows are missing")))
