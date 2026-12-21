;;; esh-opt-args-tests.el --- Argument walk in eshell--process-args -*- lexical-binding: t; -*-

;; `eshell--process-args' removes switches from its argument list in
;; place.  These tests pin the result, the cells it shares with the
;; input and the input's mutation while the walk keeps a cursor cell.

(require 'ert)
(require 'esh-opt)

(defconst esh-opt-args-tests--options
  '((?a "all" nil show-all "show all")
    (?b "brief" nil brief "brief")
    (?e "regexp" t pattern "pattern")
    (?h "human" 1024 human "human")))

(defun esh-opt-args-tests--parse (args &optional extra)
  "Parse ARGS with the test options plus EXTRA keywords."
  (eshell--process-args "probe" args
                        (append esh-opt-args-tests--options extra)
                        '(show-all brief pattern human)))

(ert-deftest esh-opt-args-switches-anywhere ()
  (let* ((args (list "x" "-a" "y" "--regexp" "R" "z" "-h"))
         (cells (list (nthcdr 0 args) (nthcdr 2 args) (nthcdr 5 args))))
    (should (equal (esh-opt-args-tests--parse args)
                   '(t nil "R" 1024 "x" "y" "z")))
    ;; The leading positional stays the head and its cells are spliced.
    (should (equal args '("x" "y" "z")))
    (should (eq (car cells) args))
    (should (eq (cdr args) (nth 1 cells)))
    (should (eq (cddr args) (nth 2 cells)))))

(ert-deftest esh-opt-args-leading-switches-keep-tail ()
  (let* ((args (list "-a" "-b" "-eP" "x" "y"))
         (tail (nthcdr 3 args))
         (result (esh-opt-args-tests--parse args)))
    (should (equal result '(t t "P" nil "x" "y")))
    (should (eq (nthcdr 4 result) tail))
    ;; Head removal pops without touching the input cells.
    (should (equal args '("-a" "-b" "-eP" "x" "y")))))

(ert-deftest esh-opt-args-short-clusters-and-values ()
  (should (equal (esh-opt-args-tests--parse (list "-ab" "x"))
                 '(t t nil nil "x")))
  (should (equal (esh-opt-args-tests--parse (list "-ae" "V" "x"))
                 '(t nil "V" nil "x")))
  (should (equal (esh-opt-args-tests--parse (list "x" "-e" "-a"))
                 '(nil nil "-a" nil "x")))
  (should (equal (esh-opt-args-tests--parse (list "--regexp=V" "x"))
                 '(nil nil "V" nil "x"))))

(ert-deftest esh-opt-args-value-option-last ()
  (should (equal (esh-opt-args-tests--parse (list "x" "-e"))
                 '(nil nil nil nil "x")))
  (should (equal (esh-opt-args-tests--parse (list "-e"))
                 '(nil nil nil nil))))

(ert-deftest esh-opt-args-double-dash-ends-parsing ()
  (let ((args (list "x" "--" "-a" "--" "y")))
    (should (equal (esh-opt-args-tests--parse args)
                   '(nil nil nil nil "x" "-a" "--" "y")))
    (should (equal args '("x" "-a" "--" "y"))))
  (should (equal (esh-opt-args-tests--parse (list "--" "-a"))
                 '(nil nil nil nil "-a")))
  (should (equal (esh-opt-args-tests--parse (list "-" "-a"))
                 '(t nil nil nil "-"))))

(ert-deftest esh-opt-args-non-string-positionals ()
  (should (equal (esh-opt-args-tests--parse (list nil "-a" 3 nil))
                 '(t nil nil nil nil 3 nil))))

(ert-deftest esh-opt-args-leading-options-only ()
  (let ((args (list "-a" "x" "-b" "y")))
    (should (equal (esh-opt-args-tests--parse
                    args '(:parse-leading-options-only))
                   '(t nil nil nil "x" "-b" "y")))))

(ert-deftest esh-opt-args-errors-after-splice ()
  (let ((args (list "x" "--all=1" "y")))
    (should-error (esh-opt-args-tests--parse args) :type 'error)
    (should (equal args '("x" "y"))))
  (let ((args (list "x" "-q" "y")))
    (should-error (esh-opt-args-tests--parse args) :type 'error)
    (should (equal args '("x" "y")))))

(ert-deftest esh-opt-args-many-positionals ()
  (let* ((files (mapcar #'number-to-string (number-sequence 1 3000)))
         (args (append files (list "-a" "-e" "P"))))
    (should (equal (esh-opt-args-tests--parse args)
                   (append '(t nil "P" nil) files)))))

;;; esh-opt-args-tests.el ends here
