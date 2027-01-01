;;; references-page.el --- Cost of one page and one key  -*- lexical-binding: t; -*-

(require 'scaling-probes (expand-file-name "../probes.el" (file-name-directory load-file-name)))
(require 'references)

(scaling-probe references-page :n 5000 :slope 10
  :setup (let ((file (make-temp-file "references-" nil ".bib")))
           (with-temp-file file
             (dotimes (i n)
               (insert (format "@book{key%06d,title={A book},year=1999}\n" i))))
           (let* ((page (references-rows (list file)))
                  (cursor (plist-get page :cursor)))
             (list file cursor (car (references-open (list file) 'cached)))))
  :body (list (length (plist-get (references-rows nil (cadr it)) :rows))
              (references-lookup (nth 2 it) "key004999"))
  :cleanup (delete-file (car it)))
