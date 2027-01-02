;;; cl-seq-tests.el --- Common Lisp sequence operations  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-seq)

(ert-deftest cl-seq-substitute-from-end-respects-count-and-range ()
  (let ((source '(1 -1 1 -1 1 -1 1 -1 1 1)))
    (dolist (count '(0 2 6 12))
      (dolist (bounds '(nil (:start 1 :end 9)))
        (let* ((keys (append (list :from-end t :count count :key #'abs :test #'=) bounds))
               (expected (append (apply #'cl-nsubstitute 9 1 (vconcat source) keys) nil))
               (input (copy-sequence source)))
          (should (equal (apply #'cl-substitute 9 1 input keys) expected))
          (should (equal input source))
          (should (eq (apply #'cl-nsubstitute 9 1 input keys) input))
          (should (equal input expected)))))))

(defun cl-seq-tests--reverse-cost (n)
  "Count instructions or key visits to find the only match at the head of N cells."
  (let* ((input (cons 1 (make-list (1- n) 0)))
         (before (romacs-instructions))
         (visits 0))
    (cl-nsubstitute 2 1 input :from-end t :count 1
                    :key (unless before (lambda (item) (cl-incf visits) item)))
    (prog1 (if before (- (romacs-instructions) before) visits)
      (unless before (should (= visits n)))
      (should (= (car input) 2)))))

(ert-deftest cl-seq-nsubstitute-from-end-scales-linearly ()
  (let ((gc-cons-threshold most-positive-fixnum))
    (cl-seq-tests--reverse-cost 32)
    (let ((small (cl-loop repeat 3 minimize (cl-seq-tests--reverse-cost 2048)))
          (large (cl-loop repeat 3 minimize (cl-seq-tests--reverse-cost 4096))))
      (should (< large (* 3 small))))))

;;; cl-seq-tests.el ends here
