;;; agent-messages.el --- scaling probe  -*- lexical-binding: t -*-

;; The first page in the correspondence worker must use the kind index,
;; even as the week fills.  Unfiltered by text, the default page reads
;; just ten independent contacts and the next cursor's lookahead.
(scaling-probe agent-messages :n 1000 :slope 100
  :setup (progn
           (require 'romacs-agent-messages-store)
           (let ((db (sqlite-open)) (batch nil))
             (dotimes (i n)
               (push (vector (number-to-string i) i "a" "b" (if (< i 11) "external" "parent") 0 nil "hello" "queued") batch))
             (romacs-agent-messages-store--write db batch 0)
             db))
  ;; Two reads clear the instruction floor on the optimized host.
  :body (dotimes (_ 2)
          (unless (= 11 (length (romacs-agent-messages-store--read it 0 '("external" nil 0 nil nil nil 0 10))))
            (error "Short message page")))
  :cleanup (sqlite-close it))
