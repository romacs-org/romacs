;;; org-plot-grid-data-tests.el --- Org plot grid data file  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; `org-plot/gnuplot-to-grid-data' writes one back and one front edge per
;; column, walking every row.  It walks row tails once per column and
;; joins each edge once, so these cases pin its output, its return value,
;; the caller's table it edits or leaves alone, its buffer changes, its
;; string allocation relative to output and its error on short rows.

(require 'ert)
(require 'org-plot)
(require 'cl-lib)

(defun org-plot-grid-data-tests--write (table params)
  "Return (ROW-VALS . FILE-TEXT) from writing TABLE with PARAMS."
  (let ((file (make-temp-file "org-plot-grid")))
    (unwind-protect
        (let ((row-vals (org-plot/gnuplot-to-grid-data table file params)))
          (cons row-vals
                (with-temp-buffer
                  (insert-file-contents file)
                  (buffer-string))))
      (delete-file file))))

(ert-deftest org-plot-grid-data-writes-edges-and-edits-rows ()
  "Selected columns become edges in column order; rows lose the rest."
  (let* ((table (list (list "a" "1" "2" "9") (list "b" "3" "4" "9")))
         (rows (copy-sequence table))
         (result (org-plot-grid-data-tests--write
                  table '(:ind 1 :deps (3 2)))))
    (should (equal (car result) '((1 . "a") (2 . "b"))))
    (should (equal (cdr result)
                   (concat
                    "0.000000  0.500000  1.000000\n0.000000  1.500000  1.000000\n"
                    "0.000000  1.500000  3.000000\n0.000000  2.500000  3.000000\n\n"
                    "1.000000  0.500000  1.000000\n1.000000  1.500000  1.000000\n"
                    "1.000000  1.500000  3.000000\n1.000000  2.500000  3.000000\n\n"
                    "1.000000  0.500000  2.000000\n1.000000  1.500000  2.000000\n"
                    "1.000000  1.500000  4.000000\n1.000000  2.500000  4.000000\n\n"
                    "2.000000  0.500000  2.000000\n2.000000  1.500000  2.000000\n"
                    "2.000000  1.500000  4.000000\n2.000000  2.500000  4.000000\n\n")))
    ;; As in GNU, the caller's rows are edited in place.
    (should (equal rows '((nil "1" "2") (nil "3" "4"))))))

(ert-deftest org-plot-grid-data-keeps-row-order-on-tall-wide-tables ()
  "Each cell lands in its own column block at its own row."
  (let* ((nrows 120) (ncols 40) table)
    (dotimes (r nrows)
      (let (row)
        (dotimes (c ncols)
          (push (number-to-string (+ (* r 1000) c)) row))
        (push (nreverse row) table)))
    (setq table (nreverse table))
    (let* ((blocks (split-string
                    (cdr (org-plot-grid-data-tests--write table '(:ind 0)))
                    "\n\n" t)))
      ;; A back and a front block per column.
      (should (= (length blocks) (* 2 ncols)))
      (dotimes (c ncols)
        (let ((back (split-string (nth (* 2 c) blocks) "\n" t))
              (front (split-string (nth (1+ (* 2 c)) blocks) "\n" t)))
          (should (= (length back) (* 2 nrows)))
          (dolist (r (list 0 1 (/ nrows 2) (1- nrows)))
            (should (equal (nth (* 2 r) back)
                           (format "%f  %f  %f" c (+ r 0.5) (+ (* r 1000) c))))
            (should (equal (nth (1+ (* 2 r)) front)
                           (format "%f  %f  %f" (1+ c) (+ r 1.5)
                                   (+ (* r 1000) c))))))))))

(ert-deftest org-plot-grid-data-leaves-unfiltered-table-alone ()
  "Without an index or selected columns, the caller's table is untouched."
  (let* ((table (list (list "1" "2") (list "3" "4")))
         (rows (copy-sequence table))
         (snapshot (copy-tree table)))
    (org-plot-grid-data-tests--write table '(:ind 0 :deps nil))
    (should (equal table snapshot))
    (should (cl-every #'eq table rows))))

(ert-deftest org-plot-grid-data-inserts-each-edge-once ()
  "Each column inserts its back edge, its front edge and two newlines."
  (let ((file (make-temp-file "org-plot-grid"))
        (changes 0))
    (unwind-protect
        ;; A fresh buffer has no local hook, so `let' binds the default
        ;; value the file's temporary buffer runs.
        (with-temp-buffer
          (let ((after-change-functions
                 (list (lambda (&rest _) (setq changes (1+ changes))))))
            (org-plot/gnuplot-to-grid-data
             (list (list "a" "1" "2") (list "b" "3" "4") (list "c" "5" "6"))
             file '(:ind 1))))
      (delete-file file))
    (should (= changes 8))))

(ert-deftest org-plot-grid-data-allocates-in-proportion-to-output ()
  "Writing a 120x40 table allocates a few times its output in strings.
Growing each edge by `concat' allocated about sixty times the output."
  (let ((file (make-temp-file "org-plot-grid"))
        table)
    (dotimes (r 120)
      (let (row)
        (dotimes (c 40)
          (push (number-to-string (+ (* r 1000) c)) row))
        (push (nreverse row) table)))
    (unwind-protect
        (let ((before (nth 4 (memory-use-counts))))
          (org-plot/gnuplot-to-grid-data (nreverse table) file '(:ind 0))
          (let ((chars (- (nth 4 (memory-use-counts)) before))
                (output (file-attribute-size (file-attributes file))))
            (should (> output 0))
            (should (< chars (* 4 output)))))
      (delete-file file))))

(ert-deftest org-plot-grid-data-short-row-signals-like-gnu ()
  "A row missing a cell reaches `string-to-number' with nil."
  (let ((file (make-temp-file "org-plot-grid")))
    (unwind-protect
        (should (equal (should-error
                        (org-plot/gnuplot-to-grid-data
                         (list (list "1" "2") (list "3")) file '(:ind 0))
                        :type 'wrong-type-argument)
                       '(wrong-type-argument stringp nil)))
      (delete-file file))))

;;; org-plot-grid-data-tests.el ends here
