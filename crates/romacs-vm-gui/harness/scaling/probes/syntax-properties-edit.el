;;; syntax-properties-edit.el --- scaling probe  -*- lexical-binding: t -*-

;; An edit near the top of a text of N faced runs and one `syntax-table'
;; property, then the state at the end with properties honoured: the edit
;; writes no syntax value, so no run is read again for one.
(scaling-probe syntax-properties-edit :n 4000 :budget 0.5
  :setup (with-current-buffer (scaling--syntax-buffer " scaling-syntax-properties" n)
           (let ((inhibit-modification-hooks t) (buffer-undo-list t))
             (goto-char (point-min))
             (while (re-search-forward "int\\|return" nil t)
               (put-text-property (match-beginning 0) (match-end 0) 'face (list 'bold)))
             (put-text-property 200 201 'syntax-table (list 2)))
           (setq-local parse-sexp-lookup-properties t)
           (setq-local syntax-propertize--done most-positive-fixnum)
           (parse-partial-sexp (point-min) (point-max))
           (current-buffer))
  :body (with-current-buffer it
          (dotimes (_ 20)
            (goto-char 100)
            (insert "x")
            (parse-partial-sexp (point-min) (point-max)))))
