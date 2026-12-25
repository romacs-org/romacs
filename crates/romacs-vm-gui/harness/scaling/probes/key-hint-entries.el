;;; key-hint-entries.el --- scaling probe  -*- lexical-binding: t -*-

;; Each distinct hint made once, then found again, the oldest first.
(scaling-probe key-hint-entries :n 1000
  :setup (progn (require 'romacs-key-hint) (scaling--names "\\`C-x' hint" n))
  :body (progn (dolist (text it) (romacs-key-hint text))
               (dolist (text it) (romacs-key-hint text))))
