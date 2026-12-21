;;; romacs-vc-tail-tests.el --- vc-annotate-compcar walks its list once  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; `vc-annotate-compcar' used to restart `nthcdr' from the head for each
;; element.  These tests compare it with that definition, kept below as
;; the oracle, on results (by `eq'), stops and signalled errors.

(require 'ert)
(require 'cl-lib)
(require 'vc-annotate)

(defun romacs-vc-tail-tests--oracle (threshold a-list)
  "The `vc-annotate-compcar' definition inherited from GNU, for THRESHOLD, A-LIST."
  (let ((i 1)
        (tmp-cons (car a-list)))
    (while (and tmp-cons (< (car tmp-cons) threshold))
      (setq tmp-cons (car (nthcdr i a-list)))
      (setq i (+ i 1)))
    tmp-cons))

(defun romacs-vc-tail-tests--outcome (fn threshold a-list)
  "Call FN on THRESHOLD and A-LIST; return (:value V) or (:error DATA)."
  (condition-case err
      (list :value (funcall fn threshold a-list))
    (error (list :error err))))

(defun romacs-vc-tail-tests--same (threshold a-list)
  "Assert the new and inherited definitions agree on THRESHOLD and A-LIST."
  (let ((new (romacs-vc-tail-tests--outcome
              #'vc-annotate-compcar threshold a-list))
        (old (romacs-vc-tail-tests--outcome
              #'romacs-vc-tail-tests--oracle threshold a-list)))
    (should (eq (car new) (car old)))
    (if (eq (car old) :value)
        (should (eq (cadr new) (cadr old)))
      (should (equal (cadr new) (cadr old))))
    new))

(ert-deftest romacs-vc-tail-returns-the-first-cell-not-below ()
  (let ((map (list (cons 20.0 "a") (cons 40 "b") (cons 60.0 "c"))))
    (should (eq (vc-annotate-compcar 30 map) (nth 1 map)))
    (should (eq (vc-annotate-compcar 40 map) (nth 1 map)))
    (should (eq (vc-annotate-compcar -1 map) (car map)))
    (should-not (vc-annotate-compcar 61 map))
    (dolist (threshold '(-5 20 20.5 40 59.9 60 61 1.0e+INF 0.0e+NaN))
      (romacs-vc-tail-tests--same threshold map))))

(ert-deftest romacs-vc-tail-stops-at-a-nil-element ()
  (let ((map (list (cons 1 'a) nil (cons 5 'b))))
    (should (equal (romacs-vc-tail-tests--same 3 map) '(:value nil)))
    (romacs-vc-tail-tests--same 0 map)))

(ert-deftest romacs-vc-tail-keeps-order-on-unsorted-lists ()
  (let ((map (list (cons 50 'a) (cons 10 'b) (cons 70 'c) (cons 30 'd))))
    (dolist (threshold '(5 10 40 50 60 70 80))
      (romacs-vc-tail-tests--same threshold map))))

(ert-deftest romacs-vc-tail-signals-the-same-errors ()
  (romacs-vc-tail-tests--same 'not-a-number nil)
  (dolist (case `((3 . foo)
                  (3 . ((1 . a) 5))
                  (3 . ((1 . a) . tail))
                  (0 . ((1 . a) . tail))
                  (3 . ((x . a)))
                  (not-a-number . ((1 . a)))
                  (3 . "string")))
    (romacs-vc-tail-tests--same (car case) (cdr case))))

(ert-deftest romacs-vc-tail-finds-a-hit-in-a-circular-list ()
  (let ((map (list (cons 1 'a) (cons 2 'b) (cons 9 'c))))
    (setcdr (last map) map)
    (should (eq (vc-annotate-compcar 5 map) (nth 2 map)))))

(defvar romacs-vc-tail-tests--steps 0
  "List cells indexed through `romacs-vc-tail-tests--nthcdr'.")

(defun romacs-vc-tail-tests--nthcdr (n list)
  "Count N indexing steps, then return `nthcdr' of N and LIST."
  (setq romacs-vc-tail-tests--steps (+ romacs-vc-tail-tests--steps n))
  (nthcdr n list))

(defun romacs-vc-tail-tests--nth (n list)
  "Count N indexing steps, then return `nth' of N and LIST."
  (car (romacs-vc-tail-tests--nthcdr n list)))

(defun romacs-vc-tail-tests--counted ()
  "The library's `vc-annotate-compcar', its indexing counted.
Functions bind primitives when defined, so count in a copy of the source."
  (with-temp-buffer
    (insert-file-contents (find-library-name "vc-annotate"))
    (re-search-forward "^(defun vc-annotate-compcar ")
    (goto-char (match-beginning 0))
    (let ((form (read (current-buffer))))
      (setf (cadr form) 'romacs-vc-tail-tests--compcar)
      (eval (cl-sublis '((nthcdr . romacs-vc-tail-tests--nthcdr)
                         (nth . romacs-vc-tail-tests--nth))
                       form)
            t))))

(ert-deftest romacs-vc-tail-walks-each-cell-once ()
  "A miss on 64 cells indexes at most 64 cells, not 64*63/2."
  (let ((map (mapcar #'list (number-sequence 1 64)))
        (romacs-vc-tail-tests--steps 0))
    (should-not (funcall (romacs-vc-tail-tests--counted) 65 map))
    (should (<= romacs-vc-tail-tests--steps (length map)))))

(ert-deftest romacs-vc-tail-handles-long-lists ()
  (let ((map (mapcar #'list (number-sequence 1 100000))))
    (should (eq (vc-annotate-compcar 100000 map) (car (last map))))
    (should-not (vc-annotate-compcar 100001 map))))

;;; romacs-vc-tail-tests.el ends here
