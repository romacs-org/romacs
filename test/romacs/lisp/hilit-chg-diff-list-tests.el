;;; hilit-chg-diff-list-tests.el --- Ediff extents for Highlight Changes  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'hilit-chg)
(require 'ediff)

(defvar ediff-number-of-differences)
(defvar hilit-e)
(defvar hilit-x)
(defvar hilit-y)

(ert-deftest hilit-chg-diff-list-keeps-region-and-fine-diff-order ()
  "Extents follow region order, then fine-diff order, on each side.
A region without fine diffs contributes its unrefined overlay."
  (with-temp-buffer
    (insert (make-string 40 ?x))
    (let* ((ov (lambda (beg end) (make-overlay beg end)))
           ;; Ediff diff records: [OVERLAY FINE-DIFF-VECTOR NO-FINE-DIFFS STATE].
           (rec (lambda (whole fine) (vector whole fine nil nil)))
           (calls nil)
           (buffer (current-buffer))
           (hilit-e nil) (hilit-x '(stale)) (hilit-y '(stale)))
      (setq-local ediff-number-of-differences 3)
      (setq-local ediff-difference-vector-A
                  (vector (funcall rec (funcall ov 1 6)
                                   (vector (funcall ov 1 2) (funcall ov 3 5)))
                          (funcall rec (funcall ov 6 8) nil)
                          (funcall rec (funcall ov 19 22)
                                   (vector (funcall ov 20 21)))))
      (setq-local ediff-difference-vector-B
                  (vector (funcall rec (funcall ov 2 5)
                                   (vector (funcall ov 2 4)))
                          (funcall rec (funcall ov 9 13)
                                   (vector (funcall ov 9 10) (funcall ov 11 12)))
                          (funcall rec (funcall ov 30 33) nil)))
      (cl-letf (((symbol-function 'ediff-make-fine-diffs)
                 (lambda (n &rest _) (push n calls))))
        (hilit-chg-get-diff-list-hk))
      (should (eq hilit-e buffer))
      (should (equal (nreverse calls) '(0 1 2)))
      (should (equal hilit-x '((1 2) (3 5) (6 8) (20 21))))
      (should (equal hilit-y '((2 4) (9 10) (11 12) (30 33)))))))

(ert-deftest hilit-chg-diff-list-from-ediff-buffers ()
  "Comparing two buffers through Ediff lists each changed word once, in order."
  (skip-unless (executable-find ediff-diff-program))
  (let ((a (generate-new-buffer " hilit-a"))
        (b (generate-new-buffer " hilit-b"))
        files)
    (unwind-protect
        (progn
          (with-current-buffer a
            (dotimes (i 6) (insert (format "line %d alpha beta gamma\n" i))))
          (with-current-buffer b
            (dotimes (i 6)
              (insert (if (cl-oddp i)
                          (format "line %d ALPHA beta GAMMA\n" i)
                        (format "line %d alpha beta gamma\n" i)))))
          (setq files (list (ediff-make-temp-file a nil)
                            (ediff-make-temp-file b nil)))
          (let ((expected '((32 37) (43 48) (80 85) (91 96)
                            (128 133) (139 144))))
            (should (equal (hilit-chg-get-diff-info a (nth 0 files)
                                                    b (nth 1 files))
                           (list expected expected)))))
      (mapc #'delete-file files)
      (kill-buffer a)
      (kill-buffer b))))

;;; hilit-chg-diff-list-tests.el ends here
