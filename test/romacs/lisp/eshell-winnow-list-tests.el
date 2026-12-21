;;; eshell-winnow-list-tests.el --- Tests for eshell-winnow-list  -*- lexical-binding: t; -*-

(require 'ert)
(require 'esh-util)

(ert-deftest eshell-winnow-list-keeps-order-and-identity ()
  (let* ((entries (list "a.txt" "b.el" "c.txt" "d.txt"))
         (copy (copy-sequence entries))
         (result (eshell-winnow-list
                  entries nil (list (lambda (f) (string-suffix-p ".txt" f))))))
    (should (equal result '("a.txt" "c.txt" "d.txt")))
    (should (eq (nth 0 result) (nth 0 entries)))
    (should (eq (nth 1 result) (nth 2 entries)))
    (should (eq (nth 2 result) (nth 3 entries)))
    (should (equal entries copy))
    (should-not (eq result entries))))

(ert-deftest eshell-winnow-list-excludes-and-requires-every-predicate ()
  (let (calls)
    (should (equal (eshell-winnow-list
                    '("a1" "b2" "b1" "a4" "a3" "a22")
                    "2\\'"
                    (list (lambda (f) (push (list 'first f) calls)
                            (string-prefix-p "a" f))
                          (lambda (f) (push (list 'second f) calls)
                            (not (equal f "a4")))))
                   '("a1" "a3")))
    (should (equal (nreverse calls)
                   '((first "a1") (second "a1") (first "b1")
                     (first "a4") (second "a4") (first "a3") (second "a3"))))))

(ert-deftest eshell-winnow-list-without-predicates-keeps-all-but-excluded ()
  (should (equal (eshell-winnow-list '("x" "y" "z") "y") '("x" "z")))
  (should-not (eshell-winnow-list nil nil (list #'ignore)))
  (should-not (eshell-winnow-list '("x") nil (list #'ignore))))

(ert-deftest eshell-winnow-list-non-list-entry-returns-the-element ()
  (let ((entry (copy-sequence "only")))
    (should (eq (eshell-winnow-list entry nil (list #'stringp)) entry))
    (should-not (eshell-winnow-list entry "only" nil))))

(ert-deftest eshell-winnow-list-propagates-predicate-errors ()
  (let (seen)
    (should (equal (should-error
                    (eshell-winnow-list
                     '("a" "b" "c")
                     nil (list (lambda (f) (push f seen)
                                 (when (equal f "b") (signal 'file-error '("b")))
                                 t))))
                   '(file-error "b")))
    (should (equal seen '("b" "a")))))

(ert-deftest eshell-winnow-list-large-list-keeps-order ()
  (let* ((entries (mapcar #'number-to-string (number-sequence 1 20000)))
         (result (eshell-winnow-list
                  entries nil (list (lambda (s) (string-suffix-p "7" s))))))
    (should (= (length result) 2000))
    (should (equal (car result) "7"))
    (should (equal (car (last result)) "19997"))
    (should (equal result (seq-filter (lambda (s) (string-suffix-p "7" s))
                                      entries)))))

;;; eshell-winnow-list-tests.el ends here
