;;; problems-publish-parts.el --- scaling probe  -*- lexical-binding: t -*-

;; A language server that says N problems one at a time, twice over, each
;; added to those it said before.  Neither what is kept nor the other marks
;; are looked at to add one, so a report costs itself: linear in all.
(scaling-probe problems-publish-parts :n 100 :k 16
  :setup (progn
           (require 'romacs-problems)
           (with-current-buffer (scaling--lines-buffer " scaling-problem-parts" n)
             (romacs-problems-show)
             (current-buffer)))
  :body (with-current-buffer it
          (romacs-problems-publish 'server nil)
          (dotimes (_ 2)
            (goto-char (point-min))
            (dotimes (i n)
              (romacs-problems-publish
               'server
               (list (make-romacs-problem :locus it :beg (point) :end (1+ (point)) :level 'error
                                          :message (format "problem %d" i)))
               t)
              (forward-line 1)))
          (cl-assert (= n (length (romacs-problems)) (length (romacs-problems-found 'server))))))
