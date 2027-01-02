;;; document-generations.el --- Notes and places across document views  -*- lexical-binding: t -*-

(require 'scaling-probes
         (expand-file-name "../probes.el" (file-name-directory load-file-name)))
(require 'bookmark)
(require 'documents)
(require 'documents-places)

(defun scaling--document-open (name)
  "Open NAME and ask for its place as the Library does on each visit."
  (let ((buffer-file-name (concat name ".pdf")))
    (documents--open)
    (bookmark-make-record)))

;; Keep each cell live as a view would. Opening one more and finding
;; a cell should cost about the same at either size (15 percent growth gives 0.05).
(scaling-probe document-generations :n 256 :k 16 :budget 0.05
  :setup (with-temp-buffer
           (let (views)
             (dotimes (i n)
               (scaling--document-open (number-to-string i))
               (push (documents--note-cell (number-to-string i)) views))
             views))
  :body (let ((identity (number-to-string (1- n))))
          (with-temp-buffer (scaling--document-open "next"))
          (dotimes (_ 600)
            (unless (eq (car it) (documents--note-cell identity))
              (error "Lost the shared note cell")))))
