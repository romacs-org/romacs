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

;; Each test below hung before the guards; the runner's file timeout
;; catches a regression.

(defconst which-key-partition-tests--keys
  '(("a" " → " "alpha" nil) ("b" " → " "beta" nil)))

(ert-deftest which-key-partition-list-rejects-nonpositive-size ()
  (should (equal (should-error (which-key--partition-list 0 '(1 2))
                               :type 'args-out-of-range)
                 '(args-out-of-range 0)))
  (should-error (which-key--partition-list -3 '(1 2)) :type 'args-out-of-range)
  (should-not (which-key--partition-list 0 nil)))

(ert-deftest which-key-create-pages-1-without-lines-has-no-layout ()
  (should-not (which-key--create-pages-1 which-key-partition-tests--keys 0 80))
  (should-not (which-key--create-pages-1 which-key-partition-tests--keys -1 80 0)))

(ert-deftest which-key-create-pages-1-search-stops-at-one-line ()
  (let ((pages (which-key--create-pages-1
                which-key-partition-tests--keys 2 80 0)))
    (should (= (which-key--pages-num-pages pages) 1))
    (should (= (which-key--pages-height pages) 1))
    (should (= (which-key--pages-total-keys pages) 2))))

(ert-deftest which-key-create-pages-1-keeps-fitting-search ()
  (let ((keys (mapcar (lambda (i) (list (format "C-%d" i) " → "
                                        (format "command-%d" i) nil))
                      (number-sequence 1 12))))
    (let ((pages (which-key--create-pages-1 keys 10 40 0)))
      (should (= (which-key--pages-num-pages pages) 1))
      (should (= (which-key--pages-height pages) 6))
      (should (= (which-key--pages-total-keys pages) 12)))))

(defun which-key-partition-tests--create (lines show-prefix min-lines)
  "Create pages for the test keys in a LINES by 80 popup."
  (let ((which-key-show-prefix show-prefix)
        (which-key-min-display-lines min-lines)
        (which-key-popup-type 'side-window)
        (which-key-side-window-location 'bottom))
    (cl-letf (((symbol-function 'which-key--popup-max-dimensions)
               (lambda () (cons lines 80))))
      (which-key--create-pages which-key-partition-tests--keys))))

(ert-deftest which-key-create-pages-on-tiny-displays ()
  (should-not (which-key-partition-tests--create 1 'top 1))
  (should-not (which-key-partition-tests--create 1 'bottom 0))
  (should-not (which-key-partition-tests--create 0 'echo 0))
  (let ((pages (which-key-partition-tests--create 1 'echo 0)))
    (should (= (which-key--pages-num-pages pages) 1))
    (should (= (which-key--pages-height pages) 1)))
  (let ((pages (which-key-partition-tests--create 3 'top 0)))
    (should (= (which-key--pages-num-pages pages) 1))
    (should (= (which-key--pages-height pages) 3))))

;;; which-key-partition-tests.el ends here
