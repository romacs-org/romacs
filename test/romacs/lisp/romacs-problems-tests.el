;;; romacs-problems-tests.el --- Problems marked where they are  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'romacs-problems)

(defun romacs-problems-tests--problem (locus beg end message &optional level)
  "A problem of LEVEL from BEG to END of LOCUS that says MESSAGE."
  (make-romacs-problem :locus locus :beg beg :end end :level (or level 'error) :message message
                       :properties '((face . error))))

(defun romacs-problems-tests--here (&rest rows)
  "This buffer's problems from ROWS, (BEG END MESSAGE LEVEL) each."
  (mapcar (lambda (row) (apply #'romacs-problems-tests--problem (current-buffer) row)) rows))

(defun romacs-problems-tests--shown ()
  "This buffer's marks, (BEG END MESSAGE) each, in order."
  (sort (mapcar (lambda (problem)
                  (let ((mark (romacs-problem-overlay problem)))
                    (list (overlay-start mark) (overlay-end mark) (romacs-problem-message problem))))
                (romacs-problems))))

(defmacro romacs-problems-tests--with (text &rest body)
  "Run BODY in a buffer of TEXT that marks problems.
`changes' counts the times its readers were told of a change."
  (declare (indent 1))
  `(with-temp-buffer
     (insert ,text)
     (romacs-problems-show)
     (let* ((changes 0) (here (current-buffer))
            (romacs-problems-changed-hook
             (list (lambda () (when (eq (current-buffer) here) (cl-incf changes))))))
       ,@body)))

(ert-deftest romacs-problems-same-list-touches-nothing ()
  (romacs-problems-tests--with "one two three"
    (cl-flet ((rows () (romacs-problems-tests--here '(1 4 "a") '(5 8 "b" warning))))
      (should (romacs-problems-publish 'lint (rows)))
      (let ((marks (overlays-in 1 14)) (again (rows)))
        (should (= 1 changes))
        (should-not (romacs-problems-publish 'lint again))
        (should (= 1 changes))
        (should (equal marks (overlays-in 1 14)))
        ;; The new records are the ones read, with what their source put in them.
        (should (cl-every (lambda (problem) (memq problem again)) (romacs-problems)))))))

(ert-deftest romacs-problems-only-what-changed-moves ()
  (romacs-problems-tests--with "(one two three"
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(2 5 "a") '(6 9 "b")))
    (let ((kept (car (overlays-at 2))))
      ;; What was typed before a problem moves its mark, which is still its own.
      (goto-char 1) (insert "> ")
      (romacs-problems-publish 'lint (romacs-problems-tests--here '(4 7 "a") '(8 11 "c")))
      (should (eq kept (car (overlays-at 4))))
      (should (equal '((4 7 "a") (8 11 "c")) (romacs-problems-tests--shown)))
      (should (= 2 changes)))))

(ert-deftest romacs-problems-looks-are-part-of-a-problem ()
  (romacs-problems-tests--with "one two"
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 4 "a")))
    (let ((problem (car (romacs-problems-tests--here '(1 4 "a")))))
      (setf (romacs-problem-properties problem) '((face . shadow)))
      (should (romacs-problems-publish 'lint (list problem)))
      (should (equal '(shadow) (mapcar (lambda (mark) (overlay-get mark 'face)) (overlays-at 1)))))))

(ert-deftest romacs-problems-one-mark-for-one-problem ()
  (romacs-problems-tests--with "one two"
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 4 "a") '(1 4 "a")))
    (should (equal '((1 4 "a")) (romacs-problems-tests--shown)))
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 4 "a")) #'always)
    (should (equal '((1 4 "a")) (romacs-problems-tests--shown)))
    ;; Another source's is another problem.
    (romacs-problems-publish 'server (romacs-problems-tests--here '(1 4 "a")))
    (should (= 2 (length (romacs-problems))))
    (romacs-problems-publish 'lint nil)
    (should (equal '(server) (mapcar #'romacs-problem-source (romacs-problems))))))

(ert-deftest romacs-problems-counts-follow-the-marks ()
  (romacs-problems-tests--with "one two three"
    (should (equal '(0 0 0) (romacs-problems-counts)))
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 4 "a") '(5 8 "b" warning) '(9 14 "c" note)))
    (should (equal '(1 1 1) (romacs-problems-counts)))
    ;; A mark whose text is gone is gone at the next list.
    (delete-region 1 5)
    (should (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 4 "b" warning) '(5 10 "c" note))))
    (should (equal '(0 1 1) (romacs-problems-counts)))))

(ert-deftest romacs-problems-narrowing-hides-none ()
  (romacs-problems-tests--with "one two three"
    (narrow-to-region 5 8)
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 4 "a") '(5 8 "b")))
    (should (= 2 (length (romacs-problems))))
    (romacs-problems-publish 'lint nil)
    (should-not (romacs-problems))))

(ert-deftest romacs-problems-bad-places ()
  "Ends in any order, past the text or at one place."
  (romacs-problems-tests--with "one two"
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(4 1 "a") '(5 99 "b") '(3 3 "c")))
    (should (equal '((1 4 "a") (5 8 "b")) (romacs-problems-tests--shown)))
    (should (= 3 (length (romacs-problems-found 'lint))))))

(defmacro romacs-problems-tests--with-files (&rest body)
  "Run BODY in a buffer beside `other', which visits the file `file'."
  (declare (indent 0))
  `(let* ((file (make-temp-file "romacs-problems" nil ".h" "int a;\nint b;\n"))
          (other (find-file-noselect file)))
     (unwind-protect (romacs-problems-tests--with "main" ,@body)
       (when (buffer-live-p other) (kill-buffer other))
       (delete-file file))))

(ert-deftest romacs-problems-in-another-file ()
  "They are marked there once it marks problems, and go with their source."
  (romacs-problems-tests--with-files
    (romacs-problems-publish 'cc (list (romacs-problems-tests--problem file '(2 . 5) nil "b")))
    (should (equal (list file) (mapcar #'car (romacs-problems-elsewhere))))
    (with-current-buffer other
      (should-not (romacs-problems))
      (romacs-problems-show)
      (should (equal '((12 13 "b")) (romacs-problems-tests--shown)))
      ;; Visited anew they are marked where they were found.
      (goto-char 1) (insert "\n")
      (romacs-problems-hide)
      (should-not (romacs-problems))
      (delete-region 1 2)
      (romacs-problems-show)
      (should (equal '((12 13 "b")) (romacs-problems-tests--shown))))
    (romacs-problems-hide)
    (with-current-buffer other
      (should-not (romacs-problems))
      (should (equal '(0 0 0) (romacs-problems-counts))))))

(ert-deftest romacs-problems-own-before-anothers ()
  "A file's own checker and another file's find one problem in it."
  (romacs-problems-tests--with-files
    (with-current-buffer other (romacs-problems-show))
    (cl-flet ((from-here () (romacs-problems-publish 'cc (list (romacs-problems-tests--problem file 5 6 "a"))))
              (from-there () (with-current-buffer other
                               (romacs-problems-publish 'cc (romacs-problems-tests--here '(5 6 "a")))))
              (loci () (with-current-buffer other (mapcar #'romacs-problem-locus (romacs-problems)))))
      (from-here)
      (should (equal (list file) (loci)))
      (from-there)
      (should (equal (list other) (loci)))
      (from-here)
      (should (equal (list other) (loci)))
      (romacs-problems-publish 'cc nil)
      (should (equal (list other) (loci))))))

(ert-deftest romacs-problems-clone-has-its-own ()
  (romacs-problems-tests--with "one two"
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 4 "a")))
    (let ((clone (make-indirect-buffer (current-buffer) " *problems clone*" t)))
      (unwind-protect
          (progn
            (with-current-buffer clone
              ;; As `clone-indirect-buffer' has it, copies of the marks included.
              (dolist (mark (with-current-buffer here (overlays-in 1 8))) (move-overlay (copy-overlay mark) 1 4 clone))
              (should-not (romacs-problems-found 'lint))
              (romacs-problems-publish 'lint nil))
            (should (equal '((1 4 "a")) (romacs-problems-tests--shown))))
        (kill-buffer clone)))))

(provide 'romacs-problems-tests)
;;; romacs-problems-tests.el ends here
