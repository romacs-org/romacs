;;; flymake-report-tests.el --- What a Flymake backend's reports do  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'flymake)

(defvar flymake-report-tests--report nil "The report function of the last run.")

(defun flymake-report-tests--backend (report &rest _)
  "Keep REPORT for the test to call."
  (setq flymake-report-tests--report report))
(put 'flymake-report-tests--backend 'flymake-always-safe t)

(defmacro flymake-report-tests--with (text &rest body)
  "Run BODY in a buffer of TEXT that the backend was asked to check."
  (declare (indent 1))
  `(with-temp-buffer
     (insert ,text)
     (let ((flymake-start-on-flymake-mode nil))
       (setq-local flymake-diagnostic-functions '(flymake-report-tests--backend))
       (flymake-mode 1)
       (flymake-start)
       ,@body)))

(defun flymake-report-tests--say (rows &rest arguments)
  "Report ROWS, (BEG END TYPE TEXT) each, with ARGUMENTS."
  (apply flymake-report-tests--report
         (mapcar (lambda (row) (apply #'flymake-make-diagnostic (current-buffer) row)) rows)
         arguments))

(defun flymake-report-tests--texts ()
  "What is marked in this buffer, in order."
  (mapcar #'flymake-diagnostic-message (sort (flymake-diagnostics) :key #'flymake-diagnostic-beg)))

(ert-deftest flymake-report-later-ones-of-a-run-add ()
  (flymake-report-tests--with "one two three"
    (flymake-report-tests--say '((1 4 :error "a")))
    (flymake-report-tests--say '((5 8 :warning "b")))
    (should (equal '("a" "b") (flymake-report-tests--texts)))
    (flymake-start)
    (should (equal '("a" "b") (flymake-report-tests--texts)))
    (flymake-report-tests--say '((9 14 :note "c")))
    (should (equal '("c") (flymake-report-tests--texts)))))

(ert-deftest flymake-report-of-a-region-replaces-what-it-touches ()
  (flymake-report-tests--with "one two three"
    (flymake-report-tests--say '((1 4 :error "a") (5 8 :error "b")))
    (goto-char 1) (insert "> ")
    (flymake-report-tests--say nil :region '(0 . 0))
    (should (equal '("a" "b") (flymake-report-tests--texts)))
    (flymake-report-tests--say '((8 9 :error "c")) :region '(7 . 9))
    (should (equal '("a" "c") (flymake-report-tests--texts)))))

(ert-deftest flymake-report-of-a-removed-backend-goes ()
  (flymake-report-tests--with "one two three"
    (flymake-report-tests--say '((1 4 :error "a")))
    (setq-local flymake-diagnostic-functions nil)
    (flymake-start)
    (should-not (flymake-diagnostics))))

(ert-deftest flymake-report-panic-keeps-the-marks ()
  (flymake-report-tests--with "one two three"
    (flymake-report-tests--say '((1 4 :error "a")))
    (let ((warning-minimum-log-level :emergency))
      (funcall flymake-report-tests--report :panic :explanation "gone"))
    (should (equal '(flymake-report-tests--backend) (flymake-disabled-backends)))
    (should (equal '("a") (flymake-report-tests--texts)))))

(put 'flymake-report-tests-type 'flymake-category 'flymake-warning)
(put 'flymake-report-tests-type 'flymake-overlay-control '((face . shadow) (face . bold) (mouse-face . highlight)))

(ert-deftest flymake-report-marks-look-as-their-type-says ()
  (flymake-report-tests--with "one two three"
    (flymake-report-tests--say '((1 4 flymake-report-tests-type "a") (5 8 :warning "b" nil ((face . italic)))))
    (cl-flet ((at (position property) (overlay-get (car (overlays-at position)) property)))
      (should (eq 'shadow (at 1 'face)))
      (should (eq 'highlight (at 1 'mouse-face)))
      (should (eq 'flymake-warning (at 1 'category)))
      (should (eq 'italic (at 5 'face)))
      (should (equal (at 1 'severity) (at 5 'severity)))
      (should (equal (cons nil (+ 40 (warning-numeric-level :warning))) (at 5 'priority)))
      (should (equal "!" (at 5 'before-string)))
      (should (at 5 'evaporate)))
    (should (equal '(warning warning) (mapcar #'romacs-problem-level (flymake-diagnostics))))))

(defun flymake-report-tests--annotations ()
  "What is shown after this buffer's lines, (LINE . TEXT) each."
  (sort (cl-loop for overlay in (overlays-in (point-min) (point-max))
                 when (overlay-get overlay 'flymake--eol-overlay)
                 collect (cons (line-number-at-pos (overlay-start overlay))
                               (string-trim (substring-no-properties (overlay-get overlay 'display)))))))

(ert-deftest flymake-report-says-it-after-the-line ()
  (flymake-report-tests--with "one two\nthree\nfour"
    (setq-local flymake-inline-diagnostics 'short)
    (flymake-report-tests--say '((1 4 :error "a") (5 8 :error "b") (9 14 :error "c")))
    (should (equal '(1 2) (mapcar #'car (flymake-report-tests--annotations))))
    (should (string-search "(1 more)" (cdar (flymake-report-tests--annotations))))
    (flymake-start)
    (flymake-report-tests--say '((9 14 :error "c") (15 19 :error "d")))
    (should (equal '((2 . "c") (3 . "d")) (flymake-report-tests--annotations)))
    (flymake-mode -1)
    (should-not (overlays-in 1 (point-max)))))

(provide 'flymake-report-tests)
;;; flymake-report-tests.el ends here
