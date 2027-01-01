;;; document-generations.el --- Look up one retained paper  -*- lexical-binding: t -*-

(require 'scaling-probes
         (expand-file-name "../probes.el" (file-name-directory load-file-name)))

(require 'documents-test-fixture
         (expand-file-name "../../../../../test/romacs/lisp/documents-test-fixture.el"
                           (file-name-directory load-file-name)))

;; One paper among 256 and 4096.  A 15 percent increase over this
;; range gives an exponent of 0.05, well below a scan of all outputs.
(scaling-probe document-generations :n 256 :k 16 :budget 0.05
  :setup (progn
           (documents-tests--with-pdf file
             (dotimes (_ 4)
               (with-temp-buffer
                 (setq documents--generation (documents-make-generation file))
                 (let ((private (plist-get documents--generation :file)))
                   (documents--close)
                   (when (file-exists-p private)
                     (error "A closed document retained %s" private))))))
           (dotimes (i n)
             (puthash (cons (format "/paper/%d" i) "paper.pdf") (list :id i) documents--accepted))
           (format "/paper/%d" (1- n)))
  :body (dotimes (_ 600)
          (unless (eql (1- n) (plist-get (documents-accepted-generation it "paper.pdf") :id))
            (error "Lost the last accepted generation"))))
