;;; problems-publish-parts.el --- scaling probe  -*- lexical-binding: t -*-

;; A language server that says N problems one at a time, twice over, each
;; added to those it said before.  Then it reports N nested ranges and
;; repeats all but one together.  Scanning every mark for each addition
;; or visiting a nested mark at each start would make the work quadratic.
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
          (cl-assert (= n (length (romacs-problems)) (length (romacs-problems-found 'server))))
          (let ((nested (cl-loop for beg from 1 to n
                                 collect (make-romacs-problem :locus it :beg beg :end (point-max)
                                                              :level 'error :message "nested"))))
            (romacs-problems-publish 'server nested)
            (romacs-problems-publish 'server (cdr nested) t)
            (cl-assert (= n (length (romacs-problems)) (length (romacs-problems-found 'server)))))))
