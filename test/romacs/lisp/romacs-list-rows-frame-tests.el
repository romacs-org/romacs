;;; romacs-list-rows-frame-tests.el --- A list of rows' selection, head and foot  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a list of a source's rows shows beside the rows: the box behind the
;; selected one, and the text before the first and after the last.

;;; Code:

(require 'ert)
(require 'romacs-list-selection)
(require 'romacs-list-rows-tests)

(ert-deftest romacs-list-rows-a-selected-row-is-one-line ()
  "In a multi-line list too, where a row was itself and the one after."
  (romacs-list-rows-tests--with (romacs-rows-sequence (romacs-list-rows-tests--rows 9))
    (setq-local romacs-list-multiline t)
    (dolist (id '(0 4 8))
      (let ((at (romacs-list-goto id)))
        (romacs-list-highlight)
        (dolist (bounds (list (romacs-list-row-bounds)
                              (cons (overlay-start romacs-list--selection-ov) (overlay-end romacs-list--selection-ov))))
          (should (equal bounds (cons at (pos-bol 2)))))))))

;;; A box inside a row, drawn on the selected row's

(defun romacs-list-rows-frame-tests--drawn (window id)
  "What the overlays there have WINDOW show at the word \"kind\" of the row ID:
its `romacs-block' and then its face, or nil."
  (let ((at (save-excursion (goto-char (romacs-list--find id)) (search-forward "kind") (match-beginning 0))))
    (cdar (sort (cl-loop for ov in (overlays-at at)
                         when (and (eq (overlay-get ov 'window) window) (overlay-get ov 'romacs-block))
                         collect (cons (overlay-get ov 'priority)
                                       (append (overlay-get ov 'romacs-block) (list (overlay-get ov 'face)))))
                (lambda (a b) (> (car a) (car b)))))))

(ert-deftest romacs-list-rows-a-box-in-the-selected-row-stays-in-each-window ()
  "The row's box would hide it; only the windows on the row draw it anew."
  (let ((rows (romacs-list-rows-tests--rows 9)) (row '(romacs-block :id row)) (own '(romacs-block :id own)))
    (cl-loop for at from 0 below 9
             do (aset (aref rows at) 2 (propertize "kind" 'romacs-block '(romacs-block :id plain) 'romacs-list-selected own
                                                      'romacs-list-selected-face 'bold)))
    (romacs-list-rows-tests--with (romacs-rows-sequence rows)
      (setq-local romacs-list-multiline t romacs-list-selection-box (lambda (_) row))
      (let ((one (selected-window)) (two (split-window-below)))
        (romacs-list-goto 3)
        (set-window-point one (point))
        (set-window-point two (romacs-list--find 6))
        (romacs-list-highlight)
        (dolist (case `((,one 3 6) (,two 6 3)))
          (should (equal (romacs-list-rows-frame-tests--drawn (car case) (cadr case)) (list row own 'bold)))
          (should-not (romacs-list-rows-frame-tests--drawn (car case) (caddr case))))
        ;; Moved, and with one window left, none is left behind.
        (romacs-list-goto 4)
        (delete-window two)
        (romacs-list-highlight)
        (should (equal (romacs-list-rows-frame-tests--drawn one 4) (list row own 'bold)))
        (should (= 2 (length (seq-filter (lambda (ov) (overlay-get ov 'romacs-block)) (overlays-in (point-min) (point-max))))))))))

;;; The head and the foot

(defun romacs-list-rows-frame-tests--rows-text ()
  "The text of the rows, without the head and the foot, which must be there."
  (let ((text (buffer-string)))
    (should (string-prefix-p "\nfind\n\n" text))
    (should (string-suffix-p "\npreview\n" text))
    (substring text (length "\nfind\n\n") (- (length "\npreview\n")))))

(ert-deftest romacs-list-rows-between-a-head-and-a-foot-are-as-without ()
  "Growth, motion, a row changed and a page before the first shown."
  (let* ((rows (romacs-list-rows-tests--rows 900)) (source (romacs-rows-sequence rows)))
    (romacs-list-rows-tests--with source
      (romacs-list-rows-frame 'head "\nfind\n\n")
      (romacs-list-rows-frame 'foot "\npreview\n")
      (should (= (romacs-list-rows-tests--reads (romacs-list-rows-frame 'head "\nfind\n\n")
                                                (romacs-list-rows-frame 'foot "\nlonger\nstill\n")
                                                (romacs-list-rows-frame 'foot "\npreview\n"))
                 0))
      (romacs-list-rows-first)
      (should (= (plist-get (romacs-list-row) :id) 0))
      (romacs-list-previous)
      (should (= (plist-get (romacs-list-row) :id) 0))
      (romacs-list-rows-grow)
      (romacs-list-rows-tests--same (romacs-list-rows-frame-tests--rows-text) rows)
      (romacs-list-rows-last)
      (romacs-list-next)
      (should (= (plist-get (romacs-list-row) :id) 899))
      (romacs-list-rows-goto 500)
      (should (= (plist-get (romacs-list-row) :id) 499))
      (aset rows 499 (vector 499 "changed" nil))
      (romacs-rows-changed source '(499))
      (should (= 1 (romacs-list-rows-tests--reads (romacs-list-rows--turn (current-buffer)))))
      ;; From a page in the middle, at the same line of the window.
      (set-window-start nil (save-excursion (forward-line -7) (point)))
      (romacs-list-rows-redraw)
      (should (= 7 (count-lines (window-start) (point))))
      (should (< (length (romacs-list-rows-tests--ids)) 900))
      (while (romacs-list-rows--wants)
        (romacs-list-rows--turn (current-buffer))
        (should (= 7 (count-lines (window-start) (point)))))
      (should (= (plist-get (romacs-list-row) :id) 499))
      (romacs-list-rows-tests--same (romacs-list-rows-frame-tests--rows-text) rows))))

(ert-deftest romacs-list-rows-point-leaves-the-head-and-the-foot ()
  "A click may put it there; then the row next to it is point's."
  (romacs-list-rows-tests--with (romacs-rows-sequence (romacs-list-rows-tests--rows 9))
    (romacs-list-rows-frame 'head "\nfind\n\n")
    (romacs-list-rows-frame 'foot "\npreview\n")
    (dolist (case `((,(point-min) . 0) (,(point-max) . 8) (,(romacs-list--find 4) . 4)))
      (goto-char (car case))
      (run-hooks 'post-command-hook)
      (should (= (plist-get (romacs-list-row) :id) (cdr case))))
    ;; With no row there is none to go to, and the list says so between them.
    (setq romacs-list-empty-function (lambda () "None."))
    (romacs-list-rows-show (romacs-rows-sequence []))
    (should (equal (buffer-string) "\nfind\n\nNone.\n\npreview\n"))
    (goto-char (point-min))
    (run-hooks 'post-command-hook)
    (should (bobp))))

(ert-deftest romacs-list-rows-anew-start-with-their-head ()
  "However far down the rows before were scrolled."
  (romacs-list-rows-tests--with (romacs-rows-sequence (romacs-list-rows-tests--rows 200))
    (romacs-list-rows-frame 'head "\nfind\n\n")
    (romacs-list-goto 50)
    (set-window-start nil (point))
    (romacs-list-rows-frame 'head "\nfind it\n\n")
    (should (= (get-text-property (window-start) 'romacs-list-id) 50))
    (romacs-list-rows-show (romacs-rows-sequence (romacs-list-rows-tests--rows 100)))
    (should (= (window-start) (point-min)))
    (should (= (plist-get (romacs-list-row) :id) 0))))

(ert-deftest romacs-list-rows-held-is-told-as-it-grows ()
  (let ((told nil) (lists 0))
    (let ((romacs-list-rows-held-hook (list (lambda () (push (romacs-list-rows-held) told)))))
      (romacs-list-rows-tests--with (romacs-rows-sequence (romacs-list-rows-tests--rows 900))
        (should-not (cdr (car told)))
        (should (= (caar told) (length (romacs-list-rows-tests--ids))))
        (romacs-list-rows-grow)
        (should (equal (car told) '(900 . t)))
        (setq-local romacs-list-rows-limit 200)
        (romacs-list-rows-show (romacs-rows-sequence (romacs-list-rows-tests--rows 900)))
        (romacs-list-rows-grow)
        (should (equal (car told) '(200)))
        (setq lists (length told))
        (kill-local-variable 'romacs-list-rows-limit)))
    (should (> lists 3))))

;;; Every window put back

(ert-deftest romacs-list-rows-reach-has-the-rows-motion-is-to-pass ()
  "Those that are not text yet, as many as there are, and not all of them."
  (romacs-list-rows-tests--with (romacs-rows-sequence (romacs-list-rows-tests--rows 5000))
    (romacs-list-rows-frame 'foot "\nafter\n")
    (romacs-list-goto 0)
    (romacs-list-rows-reach 400)
    (romacs-list-next 400)
    (should (eql (plist-get (romacs-list-row) :id) 400))
    (should (< (car (romacs-list-rows-held)) 2000))
    (romacs-list-rows-reach 9999)
    (romacs-list-next 9999)
    (should (eql (plist-get (romacs-list-row) :id) 4999))))

(ert-deftest romacs-list-rows-windows-go-back-to-their-rows ()
  "After other rows, each still there: also the first of them deleted."
  (dolist (delete '(nil t))
    (romacs-list-rows-tests--with (romacs-rows-sequence (romacs-list-rows-tests--rows 900))
      (romacs-list-rows-grow)
      (let ((source romacs-list-rows--source) (one (selected-window)) (two (split-window-below)))
        (cl-loop for (window id) in `((,one 700) (,two 300))
                 do (set-window-start window (romacs-list--find (- id 2)))
                 (set-window-point window (romacs-list--find id)))
        (goto-char (window-point one))
        (let ((spots (romacs-list-rows-spots)))
          (romacs-list-rows-show (romacs-rows-sequence (romacs-list-rows-tests--rows 5)))
          (when delete (select-window two) (delete-window one))
          (romacs-list-rows-show source nil spots)
          (romacs-list-rows-grow)
          (cl-loop for (window id) in `(,@(unless delete `((,one 700))) (,two 300))
                   do (should (= (get-text-property (window-point window) 'romacs-list-id) id))
                   (should (= (get-text-property (window-start window) 'romacs-list-id) (- id 2)))))))))

(provide 'romacs-list-rows-frame-tests)
;;; romacs-list-rows-frame-tests.el ends here
