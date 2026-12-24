;;; syntax-list-propertized-on-the-way.el --- scaling probe  -*- lexical-binding: t -*-

;; A forward match across one list of N lines, none propertized yet, whose
;; `syntax-propertize-function' puts a property on every line: the scan
;; stops for Lisp every 2,000 characters, as `C-M-e' and `C-M-f' do in a
;; fresh Perl or shell buffer.  What each stop reads is what it reached,
;; not every property put before it.
(scaling-probe syntax-list-propertized-on-the-way :n 4000
  :setup (with-current-buffer (get-buffer-create " scaling-list-on-the-way")
           (insert "(\n")
           (dotimes (_ n) (insert "  $a->{x} = \"v\" . $b;\n"))
           (insert ")\n")
           (setq-local parse-sexp-lookup-properties t)
           (setq-local syntax-propertize-function
                       (lambda (start end)
                         (goto-char start)
                         (while (re-search-forward "\\$" end t)
                           (put-text-property (1- (point)) (point) 'syntax-table (list 1)))))
           (current-buffer))
  :body (with-current-buffer it
          (scan-lists 1 1 0)))
