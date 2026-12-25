;;; romacs-list-rows-pending-tests.el --- A list whose rows are still to come  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a list of a source's rows shows, and what is at point in it, before
;; the rows asked for are there, and past the rows it holds as text.

;;; Code:

(require 'ert)
(require 'romacs-list-selection)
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

(defmacro romacs-list-rows-pending-tests--with (rows limit ids &rest body)
  "BODY in a list of ROWS, LIMIT of them as text, full, a window on each of IDS.
The first is selected, `two' is the second.  The key d puts the row it acts on
in `done'."
  (declare (indent 3) (debug t))
  `(romacs-list-rows-tests--with (romacs-rows-sequence [])
     (setq-local romacs-list-rows-limit ,limit)
     (let* ((done nil) (two (split-window-below)) (keys (make-sparse-keymap)))
       (set-keymap-parent keys (current-local-map))
       (keymap-set keys "d" (lambda () (interactive) (setq done (plist-get (romacs-list-row) :id))))
       (use-local-map keys)
       (unwind-protect
           (progn
             (romacs-list-rows-show
              (romacs-rows-sequence (romacs-list-rows-tests--rows ,rows)) nil
              (cons :windows (cl-mapcar (lambda (window id) (list window id id 0 0)) (list (selected-window) two) ,ids)))
             (romacs-list-rows-pending-tests--full)
             ,@body)
         (delete-window two)))))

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

(ert-deftest romacs-list-rows-a-jump-past-the-limit-leaves-one-mark ()
  "To which the usual key goes back, whether the list was full before or not."
  (dolist (full '(t nil))
    (romacs-list-rows-tests--with (romacs-rows-sequence (romacs-list-rows-tests--rows 900))
      (setq-local romacs-list-rows-limit 100)
      (when full (romacs-list-rows-pending-tests--full))
      (push-mark (romacs-list--find 1) t)
      (execute-kbd-macro (kbd "n n n M->"))
      (should (= (romacs-list-rows-pending-tests--id) 899))
      (should (length= mark-ring 1))
      (let ((current-prefix-arg nil)) (execute-kbd-macro (kbd "C-u C-SPC")))
      (should (= (romacs-list-rows-pending-tests--id) 3)))))

(ert-deftest romacs-list-rows-a-jump-moves-one-window ()
  "The other goes back to its row where the new stretch has it."
  (romacs-list-rows-pending-tests--with 900 200 '(41 101)
    (execute-kbd-macro (kbd "M-<"))
    (romacs-list-rows-pending-tests--full)
    (should (= (romacs-list-rows-pending-tests--id) 0))
    (should (= (romacs-list-rows-pending-tests--id two) 101))
    ;; Past it, its row is waited for, also by the next jump.
    (execute-kbd-macro (kbd "M->"))
    (romacs-list-rows-pending-tests--full)
    (should (= (romacs-list-rows-pending-tests--id) 899))
    (execute-kbd-macro (kbd "C-x o d"))
    (should-not done)
    (let ((current-prefix-arg nil)) (execute-kbd-macro (kbd "C-x o C-u C-SPC")))
    (romacs-list-rows-pending-tests--full)
    (should (= (romacs-list-rows-pending-tests--id) 0))
    (should (= (romacs-list-rows-pending-tests--id two) 101))))

(ert-deftest romacs-list-rows-a-window-waiting-for-its-row-has-none ()
  "Until that comes, or the user moves there."
  (romacs-list-rows-pending-tests--with 900 100 '(38 798)
    (should (romacs-list-rows-held))
    (execute-kbd-macro (kbd "C-x o d"))
    (should-not done)
    (should-not (romacs-list-row-bounds))
    (let ((line (line-number-at-pos)))
      (execute-kbd-macro (kbd "n"))
      (should (= (line-number-at-pos) (1+ line)))
      (execute-kbd-macro (kbd "p"))
      (should (= (line-number-at-pos) line)))
    (execute-kbd-macro (kbd "d"))
    (should (= done (romacs-list-rows-pending-tests--id)))
    ;; It stays there.
    (romacs-list-rows-redraw)
    (romacs-list-rows-pending-tests--full)
    (should (= (romacs-list-rows-pending-tests--id) done)))
  ;; A row the list grows to is gone to, whatever ran meanwhile but motion.
  (romacs-list-rows-pending-tests--with 900 1000 '(38 798)
    (romacs-list-rows-redraw)
    (execute-kbd-macro (kbd "C-x o d"))
    (should-not done)
    (romacs-list-rows-pending-tests--full)
    (execute-kbd-macro (kbd "d"))
    (should (= done 798))))

(ert-deftest romacs-list-rows-a-filter-has-a-row-where-it-is-typed ()
  "Its first, in a list with a window before that one too, and its own row
no match while more may come."
  (romacs-list-rows-pending-tests--with 5000 100 '(38 60)
    (execute-kbd-macro (kbd "C-x o"))
    (romacs-list-rows-tests--type '("title 1") nil)
    (should (plist-get romacs-list-rows--ends :more))
    (execute-kbd-macro (kbd "d"))
    (should (= done 1))))

(ert-deftest romacs-list-rows-a-window-that-goes-waits-no-more ()
  (romacs-list-rows-pending-tests--with 900 100 '(38 798)
    (execute-kbd-macro (kbd "C-x 1 n d"))
    (should (= done 39))
    (should-not romacs-list-rows--spots)
    (should (memq #'romacs-list-rows--stay post-command-hook))
    (setq two (split-window-below))))

(ert-deftest romacs-list-rows-one-window-waiting-leaves-the-head-to-another ()
  "Which shows it over the first row, and moves off it."
  (romacs-list-rows-pending-tests--with 900 100 '(38 798)
    (romacs-list-rows-frame 'head "The head\n")
    (execute-kbd-macro (kbd "M-<"))
    (should (assq two romacs-list-pending))
    (goto-char (point-min))
    (execute-kbd-macro (kbd "C-a"))
    (should (= (plist-get (romacs-list-row) :id) 0))))

(ert-deftest romacs-list-rows-motion-in-a-waiting-window-is-no-answer-to-a-filter ()
  "Its rows are no rows until one that matches is found."
  (let ((romacs-rows--budget 0))
    (romacs-list-rows-pending-tests--with 5000 100 '(38 798)
      (execute-kbd-macro (kbd "C-x o"))
      (romacs-list-rows--filter "title 4999" (romacs-list-rows--window-spots t))
      (execute-kbd-macro (kbd "C-f d"))
      (should-not done)
      (should (eq romacs-list-pending t)))))

(provide 'romacs-list-rows-pending-tests)
;;; romacs-list-rows-pending-tests.el ends here
