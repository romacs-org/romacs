;;; problems-publish.el --- scaling probe  -*- lexical-binding: t -*-

;; A checker that finds N problems says so four times: first, twice the
;; same and once with one of them changed.  Each list is matched with the
;; marks by key, so a list costs its length: linear.  A list that changes
;; nothing must also leave every mark and tell no reader.
(scaling-probe problems-publish :n 200 :k 16
  :setup (progn
           (require 'romacs-problems)
           (with-current-buffer (scaling--lines-buffer " scaling-problems" n)
             (romacs-problems-show)
             (current-buffer)))
  :body (with-current-buffer it
          (let* ((told 0)
                 (romacs-problems-changed-hook (list (lambda () (cl-incf told))))
                 (list-of (lambda (message)
                            (save-excursion
                              (goto-char (point-min))
                              (cl-loop for i below n
                                       collect (make-romacs-problem
                                                :locus it :beg (point) :end (1+ (point)) :level 'error
                                                :message (if (zerop i) message (format "problem %d" i)))
                                       do (forward-line 1))))))
            (dolist (message '("one" "one" "one" "two"))
              (romacs-problems-publish 'lint (funcall list-of message)))
            (cl-assert (= n (length (romacs-problems))))
            (cl-assert (= told 2)))))
