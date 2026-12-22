;;; agent-service-unit-keys.el --- scaling probe  -*- lexical-binding: t -*-

;; Bound one event whose harness JSON holds N keys and one string over the
;; limit, as a service sends it.  Only the cut string is named and only the
;; tables holding it are copied: about 3,700 instructions a key to look at
;; every value and encode it.  A pointer made for each key cost 33,000.
(scaling-probe agent-service-unit-keys :n 256 :k 8 :slope 9000
  :setup (let ((input (make-hash-table :test #'equal)))
           (scaling--agent)
           (require 'romacs-agent-service)
           (dotimes (i n) (puthash (format "key/%d" i) "value" input))
           (puthash "long" (make-string 70000 ?x) input)
           (list (list :type 'tool :id "call" :name "Edit" :input input :seq 1 :last t)))
  :body (let ((sent (romacs-agent-service--bounded it)))
          (unless (equal '(70000) (hash-table-values (gethash "truncated" (aref sent 0))))
            (error "The long string was not cut"))))
