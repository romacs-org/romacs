;;; document-generations.el --- Notes shared across document views  -*- lexical-binding: t -*-

(require 'scaling-probes
         (expand-file-name "../probes.el" (file-name-directory load-file-name)))
(require 'documents)

;; Keep each cell live as a view would. Finding one among 4096 should
;; cost about what it does among 256 (15 percent growth gives 0.05).
(scaling-probe document-generations :n 256 :k 16 :budget 0.05
  :setup (let (views)
           (dotimes (i n)
             (push (documents--note-cell (number-to-string i)) views))
           views)
  :body (let ((identity (number-to-string (1- n))))
          (dotimes (_ 600)
            (unless (eq (car it) (documents--note-cell identity))
              (error "Lost the shared note cell")))))
