;;; references-completion.el --- Rank a whole bibliography  -*- lexical-binding: t; -*-

(require 'scaling-probes (expand-file-name "../probes.el" (file-name-directory load-file-name)))
(require 'org)
(require 'oc-basic)
(require 'romacs-fzf)

;; Unlike reading a page, a first query scores the entire collection.
(scaling-probe references-completion :n 5000
  :setup (let* ((file (make-temp-file "references-" nil ".bib"))
                (org-cite-global-bibliography (list file)))
           (with-temp-file file
             (dotimes (i n)
               (insert (format "@book{key%06d,author={Author%d},year=1999,title={A book}}\n" i i))))
           (org-mode)
           (list file (org-cite-basic--key-completion-table)))
  :body (let ((completion-styles '(fzf))
              (table (cadr it)))
          (dolist (q '("zzzqqq" "Author4999"))
            (completion-all-completions q table nil (length q))
            (completion-try-completion q table nil (length q))))
  :cleanup (delete-file (car it)))
