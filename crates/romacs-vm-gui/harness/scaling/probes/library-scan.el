;;; library-scan.el --- scaling probe  -*- lexical-binding: t -*-

;; What the session does at once for a first scan that found N items: it
;; takes in the largest message the worker sends and writes what is in it
;; (library.el, `library--sent').  That is a piece of the scan, so it costs
;; the same however much was found; held by its slope, instructions an item.
;; A scan sent as one message takes some 9,000 an item in, before it is
;; written.
(scaling-probe library-scan :n 5000 :slope 100
  :setup (progn
           (require 'library)
           (setq library-database (make-temp-file "scaling-library-" nil ".sqlite"))
           (sqlite-pragma (library--database) "synchronous = OFF")
           (defalias 'scaling--shelf
             (lambda (_plist)
               (mapcar (lambda (i) (library-scan--row "/s/" (format "/s/%d/%d-Common_Title_%06d--Ann_Smith.pdf" (% i 100) (+ 1950 (% i 70)) i)))
                       (number-sequence 1 n))))
           (let ((largest nil))
             (cl-letf (((symbol-function 'isolate-send) (lambda (_ message) (when (length> message (length largest)) (setq largest message))))
                       ((symbol-function 'isolate-receive) #'ignore) ((symbol-function 'library-scan-checkpoint) #'ignore))
               (library-scan-tell library-database '(("Shelf" :type book :scan scaling--shelf :extensions (("pdf") ("mp4"))))))
             (freeze largest)))
  :body (with-sqlite-transaction (library--database) (mapc #'library--step (cdr (thaw it))))
  :cleanup (progn (sqlite-close (cdr library--connection)) (delete-file library-database)))
