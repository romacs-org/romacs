;;; org-list-insert-tests.el --- Splitting an Org item keeps its sub-items  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `org-list-insert-item' moves the known positions of all items itself.  A wrong
;; one makes the next step change other lines than it should, or never end.

;;; Code:

(require 'ert)
(require 'org)

(defun org-list-insert-tests--split (text before checkbox)
  "Return TEXT with the item split after BEFORE, the new one with a CHECKBOX or not."
  (with-temp-buffer
    (insert text)
    (let ((inhibit-message t)) (org-mode))
    (goto-char (point-min))
    (search-forward before)
    (org-insert-item checkbox)
    (buffer-string)))

(ert-deftest org-list-insert-below-a-sublist ()
  "Splitting an item in the text below its sublist leaves the sublist alone."
  (should (equal (org-list-insert-tests--split
                  "- a\n  - b\n  - c\n  long text here\n- d\n" "long" nil)
                 "- a\n  - b\n  - c\n  long\n- text here\n- d\n")))

(ert-deftest org-list-insert-below-a-sublist-and-a-blank-line ()
  "The text cut below a sublist and a blank line goes to the new item."
  (should (equal (org-list-insert-tests--split
                  "1. a\n   1. b\n\n   text\n2. c\n" "\n\n   " nil)
                 "1. a\n   1. b\n2. \n\n   text\n3. c\n")))

(ert-deftest org-list-insert-checkbox-above-a-sublist ()
  "Splitting an item adds one checkbox, to the new item."
  (should (equal (org-list-insert-tests--split
                  "  - long text\n      - [ ] b\n    - [X] c\n" "long" t)
                 "  - long\n  - [ ] text\n    - [ ] b\n  - [X] c\n")))

(ert-deftest org-list-insert-records-real-places ()
  "The places recorded for all items are those a fresh reading finds."
  (pcase-dolist (`(,text ,before ,checkbox)
                 '(("\t- long text\n\t    - child\n" "long" t)
                   ("- a\n  - b\n  text\n\n- c\n" "b\n  " nil)))
    (with-temp-buffer
      (insert text)
      (let ((inhibit-message t)) (org-mode))
      (setq indent-tabs-mode t)
      (goto-char (point-min))
      (search-forward before)
      (let* ((struct (save-excursion (org-beginning-of-item) (org-list-struct)))
             (recorded (org-list-insert-item (point) struct
                                             (org-list-prevs-alist struct) checkbox))
             (places (lambda (item) (cons (car item) (nth 6 item)))))
        (goto-char (caar recorded))
        (should (equal (mapcar places recorded)
                       (mapcar places (org-list-struct))))))))

(provide 'org-list-insert-tests)
;;; org-list-insert-tests.el ends here
