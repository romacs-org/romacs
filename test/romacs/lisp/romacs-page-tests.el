;;; romacs-page-tests.el --- A screen written as a list of what is on it  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A page of invented items: that its text is the same in any window, what a
;; change writes, where windows are after it, and what is selected.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-page)

(defun romacs-page-tests--rows (&rest items)
  "The section `days' of ITEMS, each (ID . NOTE)."
  (romacs-page-section 'days "Days" 'rows
                       (mapcar (pcase-lambda (`(,id . ,note)) (romacs-page-item id (format "Day %s" id) :note note)) items)))

(defun romacs-page-tests--chips (&rest names)
  "The section `trees' of NAMES, which it says when there are none."
  (romacs-page-section 'trees "Trees" 'chips (mapcar (lambda (name) (romacs-page-item name name :note "7")) names) :empty "No trees"))

(defun romacs-page-tests--page (&rest sections)
  "A field and a line under it, then SECTIONS."
  (cons (romacs-page-section 'find nil 'field (list (romacs-page-item '(find) "Find a day") (romacs-page-item 'sum "3 days" :action nil)))
        sections))

(defmacro romacs-page-tests--with (sections &rest body)
  "Run BODY in a buffer that shows the page of SECTIONS in the one window."
  (declare (indent 1))
  `(save-window-excursion
     (delete-other-windows)
     (with-temp-buffer
       (special-mode)
       (romacs-page-mode)
       (switch-to-buffer (current-buffer))
       (romacs-page-show ,sections)
       ,@body)))

(defun romacs-page-tests--boxes ()
  "The selected items as they show: ((WINDOW NAME FOCUSED) ...)."
  (cl-loop for overlay in (sort (overlays-in (point-min) (point-max)) :key #'overlay-start)
           for box = (cdr (overlay-get overlay 'romacs-block))
           when (eq (plist-get box :motion) 'selection)
           collect (list (overlay-get overlay 'window) (plist-get box :id) (plist-get box :edge))))

;;;; What is written

;; Defect: a layout for one window, the narrowest or the first found.
(ert-deftest romacs-page-is-the-same-text-in-any-window ()
  (let ((page (lambda () (romacs-page-tests--page (romacs-page-tests--rows '(1 . "a long note, of more words than there is room for") '(2))
                                                  (apply #'romacs-page-tests--chips (mapcar (lambda (n) (format "tree %d" n)) (number-sequence 1 30)))))))
    (romacs-page-tests--with (funcall page)
      (let ((whole (buffer-string)))
        (split-window-right 20)
        (let ((inhibit-read-only t)) (erase-buffer))
        (romacs-page-show (funcall page))
        (should (equal-including-properties whole (buffer-string)))))))

;; Defect: a page drawn anew for one number.
(ert-deftest romacs-page-writes-only-what-differs ()
  (romacs-page-tests--with (romacs-page-tests--page (romacs-page-tests--rows '(1 . "17") '(2 . "3")) (romacs-page-tests--chips "ash" "elm"))
    (let ((changes nil))
      (add-hook 'after-change-functions (lambda (beg end gone) (push (list (buffer-substring-no-properties beg end) gone) changes)) nil t)
      (romacs-page-replace (romacs-page-tests--rows '(1 . "17") '(2 . "3")))
      (should-not changes)
      (romacs-page-replace (romacs-page-tests--rows '(1 . "19") '(2 . "3")))
      (should (equal (sort changes :key #'cadr) '(("9" 0) ("" 1))))
      ;; Items come, go and move in their places, and it is the text of a page drawn so.
      (dolist (names '(("ash" "oak" "elm") ("elm" "ash") nil ("fir") ("oak" "fir" "ash")))
        (romacs-page-replace (apply #'romacs-page-tests--chips names))
        (let ((text (buffer-string)))
          (with-temp-buffer
            (romacs-page-show (romacs-page-tests--page (romacs-page-tests--rows '(1 . "19") '(2 . "3")) (apply #'romacs-page-tests--chips names)))
            (should (equal-including-properties text (buffer-string)))))))))

(ert-deftest romacs-page-reads-as-words-and-refuses-what-it-cannot-name ()
  (romacs-page-tests--with (romacs-page-tests--page (romacs-page-tests--rows '(1 . "17") '(2)) (romacs-page-tests--chips "wych elm")
                                                    (romacs-page-section 'none "None" 'rows nil))
    (should (string-search "\nDays\nDay 1 · 17\nDay 2\nTrees\n" (buffer-string)))
    (should-not (string-search "None" (buffer-string)))
    (should (equal (romacs-page-items) '((find (find) "Find a day" nil) (find sum "3 days" nil) (days 1 "Day 1" "17") (days 2 "Day 2" nil)
                                         (trees "wych elm" "wych elm" "7"))))
    (romacs-page-replace (romacs-page-tests--chips))
    (should (string-search "\nTrees\nNo trees\n" (buffer-string)))
    (romacs-page-replace (romacs-page-section 'trees "Trees" 'chips (list (romacs-page-item "ash" "ash")) :count 41 :more '(all)))
    (let ((opened nil))
      (setq-local romacs-page-open-function (lambda (action) (push action opened)))
      (romacs-page-last)
      (romacs-page-open)
      (romacs-page-open 'days 2)
      (romacs-page-open 'find '(find))
      (should (equal opened '((find) 2 (all))))
      (should (equal (last (romacs-page-items)) '((trees (more) "+40 more" nil))))
      (should-error (romacs-page-open 'find 'sum) :type 'user-error))
    (should-error (romacs-page-replace (romacs-page-tests--rows '(1) '(1))))
    (should-error (romacs-page-replace (romacs-page-section 'days "Days" 'wall nil)))
    (should-error (romacs-page-replace (romacs-page-section 'other "Other" 'rows (list (romacs-page-item 1 "One")))))))

;; Defect: keys right after names of different lengths.
(ert-deftest romacs-page-has-the-keys-of-rows-in-one-column ()
  (romacs-page-tests--with
      (list (romacs-page-section 'days "Days" 'rows (list (romacs-page-item 1 "May" :key "j m" :note "3") (romacs-page-item 2 "June")
                                                          (romacs-page-item 3 "September" :key "j s"))))
    (should (equal (buffer-string) "Days\nMay        j m · 3\nJune\nSeptember  j s\n"))))

;; Defect: a key that costs all of a long line.
(ert-deftest romacs-page-ends-a-line-of-many-chips ()
  (romacs-page-tests--with (list (apply #'romacs-page-tests--chips (mapcar (lambda (n) (format "%05d" n)) (number-sequence 1 200))))
    (goto-char (point-min))
    (forward-line 1)
    (while (not (eobp))
      (should (<= (- (pos-eol) (pos-bol)) 4096))
      (should (<= (cl-loop for at = (pos-bol) then (romacs-page--end at) while (< at (pos-eol)) count t) 64))
      (forward-line 1))
    (romacs-page-replace (romacs-page-tests--chips (make-string 3000 ?a) (make-string 3000 ?b) "c"))
    (should (= (count-lines (point-min) (point-max)) 3))))

;;;; Places and what is selected

;; Defects: a window that leaves keeps its box; one is moved by what another's
;; page or an item elsewhere does.
(ert-deftest romacs-page-windows-keep-their-items ()
  (romacs-page-tests--with (romacs-page-tests--page (romacs-page-tests--rows '(1 . "1") '(2) '(3) '(4)) (romacs-page-tests--chips "ash" "elm" "oak"))
    (let ((page (current-buffer)) (one (selected-window)) (two (split-window)) (top '(days 4)))
      (romacs-page-goto 'days 3)
      (set-window-point two (romacs-page--find '(trees "elm")))
      (set-window-start two (romacs-page--find top) t)
      (romacs--run-window-change-functions)
      (cl-flet ((check (&rest boxes)
                  (romacs--run-window-change-functions)
                  (with-current-buffer page (should (equal (romacs-page-tests--boxes) boxes)))
                  (when (memq two (get-buffer-window-list page))
                    (should (equal (get-text-property (window-start two) 'romacs-page-item page) top))))
                (change (&rest sections)
                  (with-current-buffer page (mapc #'romacs-page-replace sections))))
        (check `(,one (days 3) t) `(,two (trees "elm") nil))
        (change (romacs-page-tests--rows '(1 . "100") '(4) '(3) '(2)) (romacs-page-tests--chips "yew" "elm" "oak" "ash"))
        (check `(,one (days 3) t) `(,two (trees "elm") nil))
        ;; The one of a window goes: that is on what is in its place, or the last.
        (change (romacs-page-tests--rows '(1) '(4) '(2)) (romacs-page-tests--chips "ash"))
        (check `(,one (days 2) t) `(,two (trees "ash") nil))
        ;; Elsewhere has the focus, one window leaves the page, then the other goes.
        (let ((other (split-window nil 4)))
          (set-window-buffer other "*scratch*")
          (select-window other)
          (change (romacs-page-tests--rows '(5) '(1) '(2)))
          (setq top '(days 2))
          (check `(,one (days 2) nil) `(,two (trees "ash") nil))
          (set-window-buffer one "*scratch*")
          (check `(,two (trees "ash") nil))
          (delete-window two)
          (check)
          (change (romacs-page-tests--rows '(1) '(2)))
          (check)
          (set-window-buffer other page)
          (check `(,other (days 2) t)))))))

(ert-deftest romacs-page-moves-over-its-items ()
  "By rows as the window has them, and by the text; what is only to read is no stop."
  (romacs-page-tests--with (romacs-page-tests--page (romacs-page-tests--rows '(1) '(2)) (romacs-page-tests--chips "ash" "elm")
                                                    (romacs-page-section 'read "Read" 'rows (list (romacs-page-item 'x "Only this" :action nil))))
    (cl-flet ((go (command &rest arguments) (apply command arguments) (romacs-page-selected-name)))
      (should (equal (romacs-page-selected-name) '(days 1)))
      (should (equal (go #'romacs-page-up 1) '(days 1)))
      (should (equal (go #'romacs-page-down 2) '(trees "ash")))
      (should (equal (go #'romacs-page-down 1) '(trees "ash")))
      (should (equal (go #'romacs-page-right 9) '(trees "elm")))
      (should (equal (go #'romacs-page-up 1) '(days 2)))
      (should (equal (go #'romacs-page-previous) '(days 1)))
      (should (equal (go #'romacs-page-previous) '(trees "elm")))
      (should (equal (go #'romacs-page-next) '(days 1)))
      (should (equal (go #'romacs-page-last) '(trees "elm")))
      (should (equal (go #'romacs-page-left 1) '(trees "ash")))
      ;; Wherever else point is put, the next is selected, else the last.
      (should (equal (go #'goto-char (point-min)) '(days 1)))
      (should (equal (go #'goto-char (point-max)) '(trees "elm"))))
    (let ((start (romacs-page--find '(trees "elm"))))
      (should (equal (take 2 (romacs-page--selection t)) (list start (+ start (length " elm 7 "))))))))

(ert-deftest romacs-page-mode-leaves-as-it-came ()
  (romacs-page-tests--with (romacs-page-tests--page (romacs-page-tests--rows '(1)))
    (should (romacs-page-tests--boxes))
    (romacs-page-mode -1)
    (run-hooks 'post-command-hook)
    (should-not (romacs-page-tests--boxes))
    (should-not (local-variable-p 'line-spacing))))

(provide 'romacs-page-tests)
;;; romacs-page-tests.el ends here
