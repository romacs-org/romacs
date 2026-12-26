;;; romacs-film-tests.el --- Films  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'romacs-film)

(ert-deftest romacs-film-a-drawing-is-read-by-its-digits ()
  (let ((name (make-symbol "film")))
    (should (eq (define-film name :columns 2 :still 1 :frames '((30 "0 8f" "F  1") (45 "    " "ffff"))) name))
    (should (equal (get name 'romacs-film)
                   `(2 2 2 1 (30 . ,(unibyte-string 0 0 136 255 255 0 0 17))
                       (45 . ,(unibyte-string 0 0 0 0 255 255 255 255)))))))

(ert-deftest romacs-film-strokes-are-kept-to-a-thousandth ()
  (let ((name (make-symbol "film")))
    (define-film name :columns 2 :frames '((30 (0 (0.5 -1 0.25 1)) (0.125 (2 0 0 0.2) (0 0 1 0))) (45)))
    (should (equal (get name 'romacs-film)
                   `(2 0 0 0 (30 . ,(unibyte-string 0 0 1 0  0 2 0 #xfc 0 1 255
                                                    128 0 2 0  0 8 0 0 0 0 51  0 0 0 0 0 4 0))
                       (45 . ""))))))

(ert-deftest romacs-film-a-bad-one-signals-and-leaves-the-old ()
  (let* ((name (make-symbol "film"))
         (define (lambda (&rest film) (apply #'define-film name film)))
         (kept (progn (funcall define :columns 1 :frames '((60 "f"))) (get name 'romacs-film))))
    (pcase-dolist (`(,why . ,film)
                   `(("held 16 ms" :columns 1 :frames ((16 "f")))
                     ("do not divide" :columns 2 :frames ((30 "fff")))
                     ("frame 1 is not drawn as large" :columns 1 :frames ((30 "ff" "ff") (30 "ffff")))
                     ("frame 0 are not equally long" :columns 1 :frames ((30 "ff" "f" "fff")))
                     ("frame 0 has no rows" :columns 1 :frames ((30)))
                     ("frame 0 has an empty row" :columns 1 :frames ((30 "" "")))
                     ("no hexadecimal digit" :columns 1 :frames ((30 "#")))
                     ("no frame 1" :columns 1 :still 1 :frames ((30 "f")))
                     ("1 to 16 columns" :columns 0 :frames ((30 "f")))
                     ("point that is not X, Y" :columns 1 :frames ((30 (0 (1 0 0.1)))))
                     ("point that is not X, Y" :columns 1 :frames ((30 (0 (0 9 0.1 1)))))
                     ("more than X, Y" :columns 1 :frames ((30 (0 (0 0 0.1 1 1)))))
                     ("stroke with no point" :columns 1 :frames ((30 (0))))
                     ("clearing not 0 to 1" :columns 1 :frames ((30 (-1 (0 0 0.1 1)))))
                     ("at most 4096 points" :columns 1 :frames ,(make-list 3 `(30 (0 . ,(make-list 1400 '(0 0 0.1 1))))))
                     ("1 to 64 frames" :columns 1)))
      (should (string-match-p why (cadr (should-error (apply define film) :type 'error)))))
    (should-error (funcall define :columns 1 :frames '((30 . "f"))) :type 'wrong-type-argument)
    ;; Rows and strokes do not mix.
    (should-error (funcall define :columns 1 :frames '((30 "f") (30 (0 (0 0 0.1 1))))) :type 'wrong-type-argument)
    ;; Nor is a stroke of no end read to it.
    (let ((points (list '(0 0 0.1 1))))
      (nconc points points)
      (should (string-match-p "at most 4096 points" (cadr (should-error (funcall define :columns 1 :frames `((30 (0 . ,points)))))))))
    ;; Rows, or frames, sharing one string: refused at the third.
    (let ((row (make-string 30000 ?f)))
      (dolist (frames (list `((30 . ,(make-list 60 row))) (make-list 60 (list 30 row))))
        (should (string-match-p "not 90000" (cadr (should-error (funcall define :columns 1 :frames frames)))))))
    ;; More than a film can have is not read to its end, which can be none.
    (let ((frames (list '(30 "f"))) (rows (list "f")))
      (nconc frames frames)
      (nconc rows rows)
      (should (string-match-p "more than 64 frames" (cadr (should-error (funcall define :columns 1 :frames frames)))))
      (should (string-match-p "frame 1 has more than 64 rows"
                              (cadr (should-error (funcall define :columns 1 :frames `((30 "f") (30 . ,rows))))))))
    (should (eq (get name 'romacs-film) kept))))

(ert-deftest romacs-film-loads-where-yanking-keeps-no-property ()
  (let ((yank-excluded-properties t)
        (text-property-default-nonsticky (copy-sequence text-property-default-nonsticky)))
    (should (load "romacs-film" nil t))))

(ert-deftest romacs-film-typed-and-yanked-text-is-no-mark ()
  (with-temp-buffer
    (insert "a" (propertize "⠤⠤" 'romacs-film 'wave 'face 'success))
    (let ((last-command-event ?x)) (self-insert-command 1))
    (should-not (get-text-property (1- (point)) 'romacs-film))
    (kill-ring-save 2 4)
    (yank)
    (should (equal (buffer-substring-no-properties (- (point) 2) (point)) "⠤⠤"))
    (should-not (text-property-not-all (- (point) 3) (point) 'romacs-film nil))
    (should (eq (get-text-property 2 'romacs-film) 'wave))))
