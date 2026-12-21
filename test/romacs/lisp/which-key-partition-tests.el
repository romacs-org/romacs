;;; which-key-partition-tests.el --- Tests for which-key list partitioning -*- lexical-binding: t; -*-

(require 'ert)
(require 'which-key)

(ert-deftest which-key-partition-list-keeps-order-and-sizes ()
  (should (equal (which-key--partition-list 3 '(1 2 3 4 5 6 7))
                 '((1 2 3) (4 5 6) (7))))
  (should (equal (which-key--partition-list 3 '(1 2 3 4 5 6))
                 '((1 2 3) (4 5 6))))
  (should (equal (which-key--partition-list 10 '(a b)) '((a b))))
  (should (equal (which-key--partition-list 1 '(a b)) '((a) (b))))
  (should-not (which-key--partition-list 4 nil)))

(ert-deftest which-key-partition-list-copies-and-preserves-elements ()
  (let* ((elements (list (list 'x) (list 'y) (list 'z)))
         (input (copy-sequence elements))
         (parts (which-key--partition-list 2 input)))
    (should (equal input elements))
    (should (eq (car (car parts)) (nth 0 elements)))
    (should (eq (car (cadr parts)) (nth 2 elements)))
    (should-not (eq (car parts) input))
    (should-not (eq (cadr parts) (nthcdr 2 input)))
    (setcar (car parts) 'changed)
    (setcar (cadr parts) 'changed)
    (should (equal input elements))))

(ert-deftest which-key-partition-list-handles-many-columns ()
  (let* ((keys (number-sequence 1 20003))
         (parts (which-key--partition-list 10 keys)))
    (should (= (length parts) 2001))
    (should (equal (car (last parts)) '(20001 20002 20003)))
    (should (equal (apply #'append parts) keys))))

;;; which-key-partition-tests.el ends here
