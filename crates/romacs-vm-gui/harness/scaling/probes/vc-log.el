;;; vc-log.el --- First page, page down and jump to end of a log  -*- lexical-binding: t -*-

(require 'scaling-probes (expand-file-name "../probes.el" (file-name-directory load-file-name)))

;; Sixteen interleaved histories, the median number of lanes in Romacs.
;; Route each batch once on arrival. The counted work starts from cold
;; pages and must not replay even the unvisited middle on a jump.
(defun scaling--vc-log-feed (n)
  (require 'vc-log-graph)
  (require 'vc-git-log)
  (let ((feed (vc-log-graph--feed-make :parse #'vc-git-log-graph-parse :width (lambda () 85)))
        (fields "abc123456\0\0A Developer\0001796492849\0fix: Follow the selected commit")
        entries)
    (dotimes (i n)
      (push (cons (number-to-string i)
                  (cons (when (< (+ i 16) n) (list (number-to-string (+ i 16)))) fields))
            entries)
      (when (= (% i 64) 63)
        (vc-log-graph--feed-add feed (nreverse entries))
        (setq entries nil)))
    (vc-log-graph--feed-add feed (nreverse entries))
    (vc-log-graph--feed-end feed nil)
    feed))

(defun scaling--vc-log-commit (n)
  "Git output for an import of N files, already in the process buffer."
  (with-current-buffer (generate-new-buffer " *scaling-commit*")
    (insert "abcdef123456\0abcdef\0\0\0Author\0mail\0001730000000\0Author\0001730000000\0Import\0\0\n\n"
            (mapconcat #'identity (make-list n ":000000 100644 0000000 123abcd A\tpath\n") "")
            (mapconcat #'identity (make-list n "1\t0\tpath\n") "")
            (format " %d files changed, %d insertions(+)\n" n n))
    (current-buffer)))

(scaling-probe vc-log :n 25000 :k 4 :budget 0.25
  :setup (let ((feed (scaling--vc-log-feed n)))
           (switch-to-buffer (generate-new-buffer " *scaling-log*"))
           (vc-log-graph-mode)
           (setq vc-log-graph--feed feed)
           (cons (current-buffer) (scaling--vc-log-commit n)))
  :body (progn
          (with-current-buffer (cdr it)
            (let ((info (vc-git--commit-info-parse)))
              (unless (and (= n (plist-get info :file-count) (plist-get info :added))
                           (= 32 (length (plist-get info :files))))
                (error "Log did not bound the preview or count the whole change"))))
          (with-current-buffer (car it)
            (romacs-list-rows-show (vc-log-graph-source vc-log-graph--feed))
            (romacs-list-rows--grow-once 'more)
            (vc-log-graph-last)
            (unless (equal (vc-log-graph--commit-at-point) (number-to-string (1- n)))
              (error "Log did not reach its last row")))))
