;;; syntax-parse-dense.el --- scaling probe  -*- lexical-binding: t -*-

;; The state at every fourth character of N past the first few hundred, each
;; parsed from the same start, as `syntax-ppss' parses for a
;; `syntax-propertize-function' that asks at every match: each parse goes on
;; from the last, so all of them read the text once.
(scaling-probe syntax-parse-dense :n 700
  :setup (with-current-buffer (get-buffer-create " scaling-parse-dense")
           (while (< (buffer-size) (+ n 260)) (insert "f (a[1], \"b (\") {c = 'd';}\n"))
           (setq-local parse-sexp-lookup-properties t)
           (setq-local syntax-propertize--done most-positive-fixnum)
           (current-buffer))
  :body (with-current-buffer it
          (dotimes (_ 10)
            (dotimes (i (/ n 4))
              (parse-partial-sexp 1 (+ 260 (* 4 i)))))))
