;;; references-page.el --- Cost of one page and one key  -*- lexical-binding: t; -*-

(require 'scaling-probes (expand-file-name "../probes.el" (file-name-directory load-file-name)))
(require 'references)

;; Measure two page and key lookups together to clear the instruction
;; floor.  Allow one instruction per additional entry for each pair,
;; or 30k in total between 5k and 20k.  Always look up the last key.
(scaling-probe references-page :n 5000 :slope 2
  :setup (let ((file (make-temp-file "references-" nil ".bib")))
           (with-temp-file file
             (dotimes (i n)
               (insert (format "@book{key%06d,title={A book},year=1999}\n" i))))
           (let* ((page (references-rows (list file)))
                  (cursor (plist-get page :cursor)))
             (list file cursor (car (references-open (list file) 'cached))
                   (format "key%06d" (1- n)))))
  :body (dotimes (_ 2)
          (unless (and (plist-get (references-rows nil (cadr it)) :rows)
                       (references-lookup (nth 2 it) (nth 3 it)))
            (error "Missing bibliography page or entry")))
  :cleanup (delete-file (car it)))
