;;; romacs-list-rows-pending-tests.el --- A list whose rows are still to come  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a list of a source's rows shows, and what is at point in it, before
;; the rows asked for are there, and past the rows it holds as text.

;;; Code:

(require 'ert)
(require 'romacs-list-rows-tests)

(defun romacs-list-rows-pending-tests--turns (done)
  "Take the list's turns until DONE returns non-nil."
  (cl-loop repeat 200 until (funcall done) do (romacs-list-rows--turn (current-buffer)))
  (should (funcall done)))

(defun romacs-list-rows-pending-tests--dim-p ()
  "Whether the list's first row is dim."
  (memq 'romacs-list-pending (mapcar (lambda (overlay) (overlay-get overlay 'face)) (overlays-at (romacs-list-rows--from)))))

(defun romacs-list-rows-pending-tests--none-is-current ()
  "Check that rows still show, and that no command has one."
  (should (get-text-property (pos-bol) 'romacs-list-id))
  (should-not (romacs-list-row))
  (should-not (romacs-list-row-bounds))
  (should-not (romacs-list-rows-held))
  (let ((at (point)))
    (romacs-list-next 1)
    (should (= (point) at)))
  ;; Dim only once it has lasted.
  (should-not (romacs-list-rows-pending-tests--dim-p))
  (should (timerp romacs-list-rows--waiting))
  (timer-event-handler romacs-list-rows--waiting)
  (should (romacs-list-rows-pending-tests--dim-p)))

(ert-deftest romacs-list-rows-of-the-source-before-are-no-rows ()
  "Until the next source has a page; the first of its rows is current then."
  (let* ((ready nil) (rows (romacs-list-rows-tests--rows 9))
         (sparse (romacs-rows-source (lambda (&rest _)
                                       (if ready (list :rows (seq-drop rows 5) :first 5 :last 8 :stamp 1)
                                         (list :rows nil :more t :last 4 :stamp 1))))))
    (romacs-list-rows-tests--with (romacs-rows-sequence rows)
      (romacs-list-goto 7)
      (romacs-list-rows-show sparse)
      (romacs-list-rows-pending-tests--none-is-current)
      ;; Another asked for meanwhile is waited for as long.
      (romacs-list-rows-show sparse)
      (should-not (romacs-list-row))
      (should (romacs-list-rows-pending-tests--dim-p))
      (setq ready t)
      (romacs-list-rows-pending-tests--turns #'romacs-list-row)
      (should (= (plist-get (romacs-list-row) :id) 5))
      (should-not (romacs-list-rows-pending-tests--dim-p)))))

(ert-deftest romacs-list-rows-a-filter-leaves-are-no-rows ()
  "Until one that matches is found."
  (let ((romacs-rows--budget 0))
    (romacs-list-rows-tests--with (romacs-rows-sequence (romacs-list-rows-tests--rows 5000))
      (romacs-list-rows--filter "title 4999" (romacs-list-rows--window-spots))
      (romacs-list-rows-pending-tests--none-is-current)
      (romacs-list-rows-pending-tests--turns #'romacs-list-row)
      (should (= (plist-get (romacs-list-row) :id) 4999))
      (should-not (romacs-list-rows-pending-tests--dim-p)))))

(ert-deftest romacs-list-rows-ends-are-the-sources-past-the-limit ()
  "And the mark goes to the row point was on."
  (romacs-list-rows-tests--with (romacs-rows-sequence [])
    (setq-local romacs-list-rows-limit 100)
    (dolist (case '((romacs-list-rows-first . 0) (romacs-list-rows-last . 899)))
      (romacs-list-rows-show (romacs-rows-sequence (romacs-list-rows-tests--rows 900)) nil '(495 495 0 0))
      (romacs-list-rows-pending-tests--turns (lambda () (not (romacs-list-rows--wants))))
      (should (= (plist-get (romacs-list-row) :id) 495))
      (funcall (car case))
      (should (= (plist-get (romacs-list-row) :id) (cdr case)))
      (should (= (plist-get (romacs-list-row) :id) (get-text-property (window-point) 'romacs-list-id))))))

(ert-deftest romacs-list-rows-a-row-that-comes-late-is-highlighted ()
  "In the window that waited for it, which no command runs in."
  (let ((source (romacs-rows-sequence (romacs-list-rows-tests--rows 900))))
    (romacs-list-rows-tests--with source
      (setq-local romacs-list-multiline t)
      (let ((two (split-window-below)))
        (romacs-list-rows-show source nil `(:windows (,(selected-window) 5 5 0 0) (,two 700 700 0 0)))
        (romacs-list-rows-pending-tests--turns (lambda () (eql (get-text-property (window-point two) 'romacs-list-id) 700)))
        (should (= (overlay-start (cdr (assq two romacs-list--inactive-ovs))) (window-point two)))
        (delete-window two)))))

;;; A stretch in the place of another

(defun romacs-list-rows-pending-tests--sparse (size matches)
  "A source of those of SIZE rows whose id MATCHES; a page looks at 100."
  (romacs-rows-source
   (lambda (_view anchor n _land)
     (let* ((backward (or (eq anchor 'last) (eq (car-safe anchor) 'before)))
            (from (pcase anchor (`(after ,_ . ,key) (1+ key)) (`(at ,_ . ,key) key) ('first 0)))
            (to (if backward (if (eq anchor 'last) size (cddr anchor)) (min size (+ from 100))))
            (from (or from (max 0 (- to 100))))
            (found (seq-filter matches (number-sequence from (1- to))))
            (found (if backward (last found n) (take n found)))
            (full (length= found n))
            (first (if (and backward (not full)) from (or (car found) from)))
            (last (if (or backward full) (or (car (last found)) (1- to)) (1- to))))
       (list :rows (vconcat (mapcar #'romacs-list-rows-tests--row found))
             :first first :last last :less (> first 0) :more (< (1+ last) size) :stamp 1)))
   :key (lambda (row &rest _) (aref row 0))))

(defun romacs-list-rows-pending-tests--id (&optional window)
  "The id of the row WINDOW, the selected one by default, is on."
  (get-text-property (save-excursion (goto-char (window-point window)) (pos-bol)) 'romacs-list-id))

(defun romacs-list-rows-pending-tests--full ()
  "Take the list's turns until it grows no more."
  (romacs-list-rows-pending-tests--turns (lambda () (not (or romacs-list-rows--due (romacs-list-rows--wants))))))

(ert-deftest romacs-list-rows-the-last-row-is-found-past-empty-stretches ()
  "Backward as forward: the end's page may have no row and yet more before."
  (romacs-list-rows-tests--with (romacs-list-rows-pending-tests--sparse 1000 (lambda (i) (< 299 i 500)))
    (setq-local romacs-list-rows-limit 100)
    (romacs-list-rows-pending-tests--full)
    (should (= (romacs-list-rows-pending-tests--id) 300))
    (execute-kbd-macro (kbd "M->"))
    (romacs-list-rows-pending-tests--turns (lambda () (not romacs-list-rows--due)))
    (should (= (romacs-list-rows-pending-tests--id) 499))
    (should (= (plist-get (romacs-list-row) :id) 499))))

(provide 'romacs-list-rows-pending-tests)
;;; romacs-list-rows-pending-tests.el ends here
