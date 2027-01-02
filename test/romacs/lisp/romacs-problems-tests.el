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
        ;; A record with something new in it is the one read.
        (setf (romacs-problem-data (car again)) 'new)
        (should-not (romacs-problems-publish 'lint again))
        (should (equal marks (overlays-in 1 14)))
        (should (equal '(new nil) (sort (mapcar #'romacs-problem-data (romacs-problems)))))))))

(ert-deftest romacs-problems-lists-are-their-sources ()
  "A source may say its own list and records again, and finds them as they were."
  (romacs-problems-tests--with "one two three"
    (let* ((pulled (romacs-problems-tests--here '(1 4 "a") '(5 8 "b")))
           (pushed (romacs-problems-tests--here '(9 14 "c")))
           (lists (list (copy-sequence pulled) (copy-sequence pushed))) marks)
      (dotimes (_ 3)
        (romacs-problems-publish 'lint pulled)
        (romacs-problems-publish 'lint pushed t)
        (should (equal '((1 4 "a") (5 8 "b") (9 14 "c")) (romacs-problems-tests--shown)))
        (should (= 3 (length (romacs-problems-found 'lint)))))
      (setq marks (overlays-in 1 14))
      (romacs-problems-publish 'lint (append pulled pushed))
      (should (equal marks (overlays-in 1 14)))
      (should (equal lists (list pulled pushed)))
      ;; Said again after the text moved, a record's old mark goes.
      (goto-char 1) (insert "0 ")
      (romacs-problems-publish 'lint pulled)
      (should (equal '((1 4 "a") (5 8 "b")) (romacs-problems-tests--shown))))))

(ert-deftest romacs-problems-add-at-several-starts ()
  "An addition can repeat a later mark while leaving others alone."
  (romacs-problems-tests--with "one two three four"
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 4 "a") '(9 14 "c") '(15 19 "d")))
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(5 8 "b") '(9 14 "c")) t)
    (should (equal '((1 4 "a") (5 8 "b") (9 14 "c") (15 19 "d"))
                   (romacs-problems-tests--shown)))
    (should (= 4 (length (romacs-problems-found 'lint))))))

(ert-deftest romacs-problems-in-the-order-said ()
  "Of those at one place the first said is marked first."
  (romacs-problems-tests--with "one two"
    (let ((said (romacs-problems-tests--here '(1 4 "a") '(1 4 "b") '(1 4 "c"))) one-by-one)
      (dolist (problem said) (overlay-put (make-overlay 1 4) 'one (romacs-problem-message problem)))
      (setq one-by-one (delq nil (mapcar (lambda (mark) (overlay-get mark 'one)) (overlays-in 1 4))))
      (romacs-problems-publish 'lint said)
      (should (equal one-by-one (mapcar #'romacs-problem-message (romacs-problems))))
      (should (equal '("a" "b" "c") (mapcar #'romacs-problem-message (romacs-problems-found 'lint)))))))

(ert-deftest romacs-problems-a-failing-reader ()
  "It keeps neither the others nor the list from being told and kept."
  (romacs-problems-tests--with "one two"
    (let ((debug-on-error nil) (inhibit-message t))
      (push (lambda () (error "No")) romacs-problems-changed-hook)
      (should (equal (list here) (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 4 "a")))))
      (should (= 1 changes))
      (should (= 1 (length (romacs-problems-found 'lint)))))))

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
      (dolist (look (list 'shadow (propertize "!" 'face 'error) (propertize "!" 'face 'shadow)))
        ;; In place, as Flymake settles a record it is given again.
        (setf (romacs-problem-properties problem) `((look . ,look)))
        (should (romacs-problems-publish 'lint (list problem)))
        (should (cl-every #'equal-including-properties
                          (list look) (mapcar (lambda (mark) (overlay-get mark 'look)) (overlays-at 1))))
        (should (= 1 (length (overlays-at 1))))))))

(ert-deftest romacs-problems-one-mark-for-one-problem ()
  (romacs-problems-tests--with "one two"
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 4 "a") '(1 4 "a")))
    (should (equal '((1 4 "a")) (romacs-problems-tests--shown)))
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 4 "a")) t)
    (should (= 1 (length (romacs-problems-found 'lint))))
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
    (should (= 3 (length (romacs-problems-found 'lint))))
    ;; One that is nowhere is an error, before anything changes.
    (should-error (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 2 "d") '(nil nil "e"))))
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
    (should (equal (list file) (mapcar #'romacs-problem-locus (romacs-problems-found 'cc))))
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
    ;; Past the end of its line and of the file it is on the line.
    (romacs-problems-publish 'cc (list (romacs-problems-tests--problem file '(2 . 99) nil "c")
                                       (romacs-problems-tests--problem file '(1 . 1) '(9 . 99) "d")))
    (with-current-buffer other
      (should (equal '((1 8 "d") (8 14 "c")) (romacs-problems-tests--shown))))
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
      (should (equal (list other) (loci)))
      ;; The one that lost is shown once the other is cleared.
      (from-here)
      (with-current-buffer other (romacs-problems-publish 'cc nil))
      (should (equal (list file) (loci)))
      ;; What the text took along does not.
      (with-current-buffer other (delete-region 5 6) (romacs-problems-show))
      (should-not (loci)))))

(ert-deftest romacs-problems-two-files-find-one ()
  "It is marked once, and still is when the first no longer finds it."
  (romacs-problems-tests--with-files
    (with-current-buffer other (romacs-problems-show))
    (cl-flet ((from (buffer rows)
                (with-current-buffer buffer
                  (romacs-problems-publish
                   'cc (mapcar (lambda (row) (apply #'romacs-problems-tests--problem file row)) rows))))
              (count () (with-current-buffer other (length (romacs-problems)))))
      (with-temp-buffer
        (romacs-problems-show)
        (from here '((5 6 "a")))
        (from (current-buffer) '((5 6 "a")))
        (should (= 1 (count)))
        (from here nil)
        (should (= 1 (count)))
        (romacs-problems-hide)
        (should (= 0 (count)))))))

(ert-deftest romacs-problems-a-report-within-another ()
  "Finding a remote file's buffer can wait, and another report arrive."
  (romacs-problems-tests--with "one two"
    (let ((visiting (symbol-function 'find-buffer-visiting)) (inner t))
      (cl-letf (((symbol-function 'find-buffer-visiting)
                 (lambda (&rest arguments)
                   (when inner
                     (setq inner nil)
                     (romacs-problems-publish 'lint (romacs-problems-tests--here '(5 8 "b"))))
                   (apply visiting arguments))))
        (romacs-problems-publish 'lint (cons (romacs-problems-tests--problem "/none/a.c" 1 2 "c")
                                             (romacs-problems-tests--here '(1 4 "a"))))))
    (should (equal '((1 4 "a")) (romacs-problems-tests--shown)))
    (romacs-problems-publish 'lint nil)
    (should-not (romacs-problems))))

(ert-deftest romacs-problems-clone-has-its-own ()
  (romacs-problems-tests--with "one two"
    (romacs-problems-publish 'lint (romacs-problems-tests--here '(1 4 "a")))
    (let ((clone (make-indirect-buffer (current-buffer) " *problems clone*" t)))
      (unwind-protect
          (progn
            (with-current-buffer clone
              ;; It has copies of the marks, and reading changes nothing.
              (should (equal '(1 0 0) (romacs-problems-counts)))
              (should-not (romacs-problems-found 'lint))
              (should (= 1 (length (romacs-problems))))
              (romacs-problems-publish 'lint nil)
              (should-not (romacs-problems)))
            (should (equal '((1 4 "a")) (romacs-problems-tests--shown))))
        (kill-buffer clone)))))

(provide 'romacs-problems-tests)
;;; romacs-problems-tests.el ends here
