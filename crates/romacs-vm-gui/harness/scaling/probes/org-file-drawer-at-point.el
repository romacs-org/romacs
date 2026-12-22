;;; org-file-drawer-at-point.el --- scaling probe  -*- lexical-binding: t -*-

;; `org-element-at-point' and `org-element-context' at the end of one
;; section of N paragraphs, in a document that opens with its own property
;; drawer.  A section past 64 KiB, as N paragraphs make at either size, is
;; read through a bounded window around point.  When that drawer turned the
;; native engine off, each read parsed all N paragraphs.
(scaling-probe org-file-drawer-at-point :n 2500 :k 4 :budget 0.25
  :setup (progn
           (require 'org)
           (with-current-buffer (get-buffer-create " scaling-org-drawer")
             (erase-buffer)
             (insert ":PROPERTIES:\n:ID: scaling\n:END:\n#+title: Scaling\n\n* Section\n")
             (dotimes (i n) (insert (format "Paragraph %d of *some* prose.\n\n" i)))
             (org-mode)
             (goto-char (point-max))
             (search-backward "some")
             ;; The first read builds the heading index.
             (org-element-context)
             (current-buffer)))
  :body (with-current-buffer it
          (dotimes (_ 20)
            (unless (eq (org-element-type (org-element-at-point)) 'paragraph) (error "No paragraph"))
            (unless (eq (org-element-type (org-element-context)) 'bold) (error "No emphasis")))))
