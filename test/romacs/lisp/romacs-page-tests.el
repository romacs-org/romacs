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
                                                    (romacs-page-section 'beds "Beds" 'rows nil))
    (should (string-search "\nDays\nDay 1 · 17\nDay 2\nTrees\n" (buffer-string)))
    ;; What has no items yet has a place for them.
    (should (string-search "\nBeds\nNone\n" (buffer-string)))
    (romacs-page-replace (romacs-page-section 'beds "Beds" 'rows (list (romacs-page-item 'herbs "Herbs"))))
    (should (string-search "\nBeds\nHerbs\n" (buffer-string)))
    (romacs-page-replace (romacs-page-section 'beds nil 'rows nil))
    (should (equal (romacs-page-items) '((find (find) "Find a day" nil) (find sum "3 days" nil) (days 1 "Day 1" "17") (days 2 "Day 2" nil)
                                         (trees "wych elm" "wych elm" "7") (beds (empty) "None" nil))))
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
      (should (member '(trees (more) "+40 more" nil) (romacs-page-items)))
      (should-error (romacs-page-open 'find 'sum) :type 'user-error))
    (should-error (romacs-page-replace (romacs-page-tests--rows '(1) '(1))))
    (should-error (romacs-page-replace (romacs-page-section 'days "Days" 'wall nil)))
    (should-error (romacs-page-replace (romacs-page-section 'other "Other" 'rows (list (romacs-page-item 1 "One")))))))

;; Defects: half a page after a quit, or after an error in what watches the
;; text; one whose places are lost then; what follows it moved.
(ert-deftest romacs-page-is-whole-after-a-write-that-stops ()
  (let ((page (romacs-page-tests--page (romacs-page-tests--rows '(1 . "17") '(2 . "3") '(3)) (romacs-page-tests--chips "ash" "elm" "oak")))
        (next (list (romacs-page-tests--rows '(3 . "8") '(4) '(1 . "19")) (romacs-page-tests--chips "fir" "oak"))))
    (dolist (stop '(quit error))
      (romacs-page-tests--with page
        (let* ((before (buffer-string)) (there (split-window)) (deleted nil)
               (stops (lambda (beg end gone) (when (and (= beg end) (> gone 0)) (setq deleted t) (signal stop nil)))))
          (romacs-page-goto 'days 3)
          (set-window-point there (romacs-page--find '(trees "elm")))
          (set-window-start there (romacs-page--find '(trees)) t)
          (dolist (write (cons (lambda () (romacs-page-show next)) (mapcar (lambda (section) (lambda () (romacs-page-replace section))) next)))
            (setq deleted nil)
            (add-hook 'after-change-functions stops nil t)
            (should (eq stop (car (condition-case err (funcall write) ((quit error) err)))))
            (remove-hook 'after-change-functions stops t)
            (should deleted)
            (should (equal-including-properties before (buffer-string)))
            (should (equal (list (romacs-page-selected-name) (romacs-page-selected-name there)) '((days 3) (trees "elm"))))
            (should (= (window-start there) (romacs-page--find '(trees)))))
          (mapc #'romacs-page-replace next)
          (should (equal (romacs-page-selected-name) '(days 3))))))))

;; Defect: what was put back put back whole, so that nothing in it is where it was.
(ert-deftest romacs-page-a-write-that-stops-leaves-the-rest-alone ()
  (romacs-page-tests--with (romacs-page-tests--page (apply #'romacs-page-tests--chips (mapcar #'number-to-string (number-sequence 1 9))))
    (let* ((at (lambda (name) (romacs-page--find (list 'trees name)))) (whole (buffer-string)) (writes 0)
           (mark (copy-marker (+ 2 (funcall at "5")))) (over (make-overlay (funcall at "8") (romacs-page--end (funcall at "8"))))
           (stops (lambda (&rest _) (when (= (cl-incf writes) 3) (signal 'quit nil))))
           (places (lambda () (list (marker-position mark) (overlay-start over) (overlay-end over) (point-min) (point-max)))))
      (narrow-to-region (funcall at "4") (romacs-page--end (funcall at "5")))
      (let ((before (funcall places)))
        (add-hook 'after-change-functions stops nil t)
        (should (eq 'quit (condition-case nil (romacs-page-replace (romacs-page-tests--chips "1" "x" "3" "y" "5" "8")) (quit 'quit))))
        (remove-hook 'after-change-functions stops t)
        (should (= writes 3))
        (should (equal (funcall places) before))
        (should (eq buffer-undo-list t))
        (widen)
        (should (equal-including-properties whole (buffer-string)))))))

;; Defects: a page left in pieces for good, and one that keeps an undo list,
;; when repeated quits stop what puts it back; what was right taken from the
;; pieces then.
(ert-deftest romacs-page-is-mended-after-a-quit-as-it-is-put-back ()
  (let* ((trees (apply #'romacs-page-tests--chips (mapcar #'number-to-string (number-sequence 1 9)))) (rows (romacs-page-tests--rows '(1 . "17") '(2)))
         (undo (symbol-function 'primitive-undo)) (writes 0) (last 0)
         (stops (lambda (&rest _) (when (= (cl-incf writes) last) (signal 'quit nil))))
         ;; A forced quit: some of it is undone, whatever `inhibit-quit' says.
         (tear (lambda (section)
                 (setq writes 0)
                 (add-hook 'after-change-functions stops nil t)
                 (cl-letf (((symbol-function 'primitive-undo) (lambda (n list) (funcall undo n (take 2 list)) (signal 'quit nil))))
                   (should (eq 'quit (condition-case nil (romacs-page-replace section) (quit 'quit)))))
                 (remove-hook 'after-change-functions stops t)
                 (should (eq buffer-undo-list t)))))
    (romacs-page-tests--with (romacs-page-tests--page rows trees)
      (let ((whole (buffer-string)))
        (romacs-page-goto 'trees "9")
        ;; The second time as it is mended.
        (dolist (at '(5 2))
          (setq last at)
          (funcall tear (romacs-page-tests--chips "1" "x" "3" "y" "5" "z" "9"))
          (should-not (equal (buffer-string) whole)))
        (romacs-page-replace (romacs-page-tests--rows '(1 . "19") '(2)))
        (should (equal (romacs-page-selected-name) '(trees "9")))
        (let ((text (buffer-string)))
          (with-temp-buffer
            (romacs-page-show (romacs-page-tests--page (romacs-page-tests--rows '(1 . "19") '(2)) trees))
            (should (equal-including-properties text (buffer-string)))))
        (romacs-page-replace rows)
        (should (equal-including-properties whole (buffer-string)))))))

;; Defects: the part in view taken for all of a section, which is then there
;; twice; an item out of view that cannot be written.
(ert-deftest romacs-page-is-written-whole-while-narrowed ()
  (let ((next (romacs-page-tests--page (romacs-page-tests--rows '(1 . "19") '(4) '(3)) (romacs-page-tests--chips "ash" "fir"))))
    (romacs-page-tests--with (romacs-page-tests--page (romacs-page-tests--rows '(1 . "17") '(2 . "3") '(3)) (romacs-page-tests--chips "ash" "elm"))
      (dolist (write (list (lambda () (mapc #'romacs-page-replace (cdr next))) (lambda () (romacs-page-show next))))
        (romacs-page-goto 'days 3)
        (narrow-to-region (romacs-page--find '(days 2)) (point-max))
        (narrow-to-region (point-min) (romacs-page--end (romacs-page--find '(days 3))))
        (funcall write)
        (should (buffer-narrowed-p))
        (should (equal (romacs-page-selected-name) '(days 3)))
        (widen)
        (let ((text (buffer-string)))
          (with-temp-buffer
            (romacs-page-show next)
            (should (equal-including-properties text (buffer-string)))))
        (romacs-page-replace (romacs-page-tests--rows '(1 . "17") '(2 . "3") '(3)))))))

;; Defect: keys right after names of different lengths.
(ert-deftest romacs-page-has-the-keys-of-rows-in-one-column ()
  (romacs-page-tests--with
      (list (romacs-page-section 'days "Days" 'rows (list (romacs-page-item 1 "May" :key "j m" :note "3") (romacs-page-item 2 "June")
                                                          (romacs-page-item 3 "September" :key "j s"))))
    (should (equal (buffer-string) "Days\nMay         j m · 3\nJune\nSeptember   j s\n"))))

;; Defects: a key that costs all of a long line, of many chips, or of long
;; ones, whose notes, signs and the spaces around them are in it too.
(ert-deftest romacs-page-ends-a-line-of-many-chips ()
  (dolist (long '(0 40 45 50 55 60))
    (romacs-page-tests--with (list (apply #'romacs-page-tests--chips (mapcar (lambda (n) (format "%05d%s" n (make-string long ?ω))) (number-sequence 1 150))))
      (goto-char (point-min))
      (forward-line 1)
      (let ((most 0))
        (while (not (eobp))
          (setq most (max most (string-bytes (buffer-substring (pos-bol) (1+ (pos-eol))))))
          (should (<= (cl-loop for at = (pos-bol) then (romacs-page--end at) while (< at (pos-eol)) count t) 64))
          (forward-line 1))
        (should (<= (if (> long 0) 3900 700) most 4096)))))
  (romacs-page-tests--with (list (romacs-page-tests--chips "ash"))
    (romacs-page-replace (romacs-page-tests--chips (make-string 3000 ?a) (make-string 3000 ?b) "c"))
    (should (= (count-lines (point-min) (point-max)) 3))))

;;;; Places and what is selected

;; Defect: the box of a frame's window left in the page as that frame goes.
(ert-deftest romacs-page-leaves-no-box-of-a-frame-that-went ()
  (romacs-page-tests--with (romacs-page-tests--page (romacs-page-tests--rows '(1) '(2)))
    (let* ((page (current-buffer)) (frame (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 40) (height . 10)))) (window (frame-root-window frame)))
      (switch-to-buffer "*scratch*")
      (set-window-buffer window page)
      (romacs--run-window-change-functions)
      (with-current-buffer page (should (equal (romacs-page-tests--boxes) `((,window (days 1) nil)))))
      (delete-frame frame t)
      (with-current-buffer page (should-not (romacs-page-tests--boxes))))))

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
        (check `(,one (days 3) t) `(,two (trees "elm") t))
        (change (romacs-page-tests--rows '(1 . "100") '(4) '(3) '(2)) (romacs-page-tests--chips "yew" "elm" "oak" "ash"))
        (check `(,one (days 3) t) `(,two (trees "elm") t))
        ;; The one of a window goes: that is on what is in its place, or the last.
        (change (romacs-page-tests--rows '(1) '(4) '(2)) (romacs-page-tests--chips "ash"))
        (check `(,one (days 2) t) `(,two (trees "ash") t))
        ;; Elsewhere has the focus, one window leaves the page, then the other goes.
        (let ((other (split-window nil 4)))
          (set-window-buffer other "*scratch*")
          (select-window other)
          (change (romacs-page-tests--rows '(5) '(1) '(2)))
          (setq top '(days 2))
          (check `(,one (days 2) nil) `(,two (trees "ash") t))
          (set-window-buffer one "*scratch*")
          (check `(,two (trees "ash") t))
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
