;;; flymake-report-tests.el --- What a Flymake backend's reports do  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'flymake)

(defvar flymake-report-tests--report nil "The report function of the last run.")

(defun flymake-report-tests--backend (report &rest _)
  "Keep REPORT for the test to call."
  (setq flymake-report-tests--report report))
(put 'flymake-report-tests--backend 'flymake-always-safe t)

(defmacro flymake-report-tests--with (text &rest body)
  "Run BODY in a buffer of TEXT that the backend was asked to check."
  (declare (indent 1))
  `(with-temp-buffer
     (insert ,text)
     (let ((flymake-start-on-flymake-mode nil))
       (setq-local flymake-diagnostic-functions '(flymake-report-tests--backend))
       (flymake-mode 1)
       (flymake-start)
       ,@body)))

(defun flymake-report-tests--say (rows &rest arguments)
  "Report ROWS, (BEG END TYPE TEXT) each, with ARGUMENTS."
  (apply flymake-report-tests--report
         (mapcar (lambda (row) (apply #'flymake-make-diagnostic (current-buffer) row)) rows)
         arguments))

(defun flymake-report-tests--texts ()
  "What is marked in this buffer, in order."
  (mapcar #'flymake-diagnostic-message (sort (flymake-diagnostics) :key #'flymake-diagnostic-beg)))

(ert-deftest flymake-report-later-ones-of-a-run-add ()
  (flymake-report-tests--with "one two three"
    (flymake-report-tests--say '((1 4 :error "a")))
    (flymake-report-tests--say '((5 8 :warning "b")))
    (should (equal '("a" "b") (flymake-report-tests--texts)))
    (flymake-start)
    (should (equal '("a" "b") (flymake-report-tests--texts)))
    (flymake-report-tests--say '((9 14 :note "c")))
    (should (equal '("c") (flymake-report-tests--texts)))))

(ert-deftest flymake-report-of-a-region-replaces-what-it-touches ()
  (flymake-report-tests--with "one two three"
    (flymake-report-tests--say '((1 4 :error "a") (5 8 :error "b")))
    (goto-char 1) (insert "> ")
    (flymake-report-tests--say nil :region '(0 . 0))
    (should (equal '("a" "b") (flymake-report-tests--texts)))
    (flymake-report-tests--say '((8 9 :error "c")) :region '(7 . 9))
    (should (equal '("a" "c") (flymake-report-tests--texts)))))

(defun flymake-report-tests--again (diags &rest arguments)
  "Report DIAGS, records the backend keeps, with ARGUMENTS."
  (apply flymake-report-tests--report diags arguments))

(ert-deftest flymake-report-the-records-a-backend-keeps ()
  "Eglot keeps what it made of a server's reply and reports it again."
  (flymake-report-tests--with "zero one two three"
    (cl-flet ((make (&rest row) (apply #'flymake-make-diagnostic (current-buffer) row)))
      (let ((pulled (list (make 6 9 :error "a") (make 10 13 :error "b"))) (pushed (list (make 14 19 :note "c"))))
        (dotimes (_ 3)
          (flymake-start)
          (flymake-report-tests--again pulled :region (cons 1 (point-max)))
          (flymake-report-tests--again pushed :region '(1 . 1))
          (should (equal '("a" "b" "c") (flymake-report-tests--texts)))
          (should (equal '(2 1) (list (length pulled) (length pushed)))))))))

(ert-deftest flymake-report-the-same-keeps-the-marks ()
  "Made anew, and with other data, as after a change elsewhere."
  (flymake-report-tests--with "one two three"
    (flymake-report-tests--say '((1 4 :error "a" 1) (5 8 :warning "b" 1)))
    (let ((marks (overlays-in 1 14)))
      (dolist (region (list nil (cons 1 (point-max))))
        (flymake-start)
        (apply #'flymake-report-tests--say '((1 4 :error "a" 2) (5 8 :warning "b" 2)) (and region (list :region region)))
        (should (equal marks (overlays-in 1 14)))
        (should (equal '(2 2) (mapcar #'flymake-diagnostic-data (flymake-diagnostics))))))))

(ert-deftest flymake-report-in-an-emptied-buffer ()
  "All of nothing is an empty region, and what was found there goes."
  (flymake-report-tests--with "one"
    (flymake-report-tests--say '((1 4 :error "a")))
    (erase-buffer)
    (flymake-start)
    (flymake-report-tests--again nil :region '(1 . 1))
    (should-not (romacs-problems-found 'flymake-report-tests--backend))))

(ert-deftest flymake-report-of-a-removed-backend-goes ()
  (flymake-report-tests--with "one two three"
    (flymake-report-tests--say '((1 4 :error "a")))
    (let ((first flymake-report-tests--report)
          (late (list (flymake-make-diagnostic (current-buffer) 5 8 :error "late"))))
      (setq-local flymake-diagnostic-functions nil)
      (flymake-start)
      (should-not (flymake-diagnostics))
      (funcall first late)
      (should (equal '(0 0 0) (romacs-problems-counts)))
      (setq-local flymake-diagnostic-functions '(flymake-report-tests--backend))
      (flymake-start)
      (funcall first late :force t)
      (should-not (flymake-diagnostics))
      (setq-local flymake-diagnostic-functions nil)
      (flymake-start)
      (funcall flymake-report-tests--report late :force t)
      (should-not (flymake-running-backends))
      (should-not (flymake-diagnostics)))))

(ert-deftest flymake-report-superseded-during-file-lookup ()
  "A file lookup can admit a new run before the old one marks anything."
  (flymake-report-tests--with "one two three"
    (let ((old flymake-report-tests--report)
          (away (flymake-make-diagnostic (expand-file-name "elsewhere.h" temporary-file-directory) '(1 . 1) nil :error "old")))
      (cl-letf (((symbol-function 'find-buffer-visiting)
                 (lambda (&rest _)
                   (flymake-start)
                   (flymake-report-tests--say '((5 8 :warning "new")))
                   nil)))
        (funcall old (list away)))
      (should (equal '("new") (flymake-report-tests--texts)))
      (should-not (memq away (romacs-problems-found 'flymake-report-tests--backend))))))

(ert-deftest flymake-report-stale-panic ()
  "An older run cannot disable the same checker's current run."
  (flymake-report-tests--with "one"
    (let ((old flymake-report-tests--report))
      (flymake-start)
      (funcall old :panic :explanation "superseded")
      (flymake-report-tests--say '((1 4 :warning "current")))
      (should (equal '("current") (flymake-report-tests--texts)))
      (should-not (flymake-disabled-backends)))))

(ert-deftest flymake-report-panic-keeps-the-marks ()
  (flymake-report-tests--with "one two three"
    (flymake-report-tests--say '((1 4 :error "a")))
    (let ((warning-minimum-log-level :emergency))
      (funcall flymake-report-tests--report :panic :explanation "gone"))
    (should (equal '(flymake-report-tests--backend) (flymake-disabled-backends)))
    (should (equal '("a") (flymake-report-tests--texts)))))

(put 'flymake-report-tests-type 'flymake-category 'flymake-warning)
(put 'flymake-report-tests-type 'flymake-overlay-control '((face . shadow) (face . bold) (mouse-face . highlight)))

(ert-deftest flymake-report-marks-look-as-their-type-says ()
  (flymake-report-tests--with "one two three"
    (flymake-report-tests--say '((1 4 flymake-report-tests-type "a") (5 8 :warning "b" nil ((face . italic)))))
    (cl-flet ((at (position property) (overlay-get (car (overlays-at position)) property)))
      (should (eq 'shadow (at 1 'face)))
      (should (eq 'highlight (at 1 'mouse-face)))
      (should (eq 'flymake-warning (at 1 'category)))
      (should (eq 'italic (at 5 'face)))
      (should (equal (at 1 'severity) (at 5 'severity)))
      (should (equal (cons nil (+ 40 (warning-numeric-level :warning))) (at 5 'priority)))
      (should (equal "!" (at 5 'before-string)))
      (should (at 5 'evaporate)))
    (should (equal '(warning warning) (mapcar #'romacs-problem-level (flymake-diagnostics))))))

(defun flymake-report-tests--annotations ()
  "What is shown after this buffer's lines, (LINE . TEXT) each."
  (sort (cl-loop for overlay in (overlays-in (point-min) (point-max))
                 when (overlay-get overlay 'flymake--eol-overlay)
                 collect (cons (line-number-at-pos (overlay-start overlay))
                               (string-trim (substring-no-properties (overlay-get overlay 'display)))))))

(ert-deftest flymake-report-says-it-after-the-line ()
  (flymake-report-tests--with "one two\nthree\nfour"
    (setq-local flymake-inline-diagnostics 'short)
    (flymake-report-tests--say '((1 4 :error "a") (5 8 :error "b") (9 14 :error "c")))
    (should (equal '(1 2) (mapcar #'car (flymake-report-tests--annotations))))
    (should (string-search "(1 more)" (cdar (flymake-report-tests--annotations))))
    (flymake-start)
    (flymake-report-tests--say '((9 14 :error "c") (15 19 :error "d")))
    (should (equal '((2 . "c") (3 . "d")) (flymake-report-tests--annotations)))
    ;; The same report after two lines became one, and one two.
    (cl-flet ((again () (flymake-start) (flymake-report-tests--say '((9 14 :error "c") (15 19 :error "d")))))
      (subst-char-in-region 14 15 ?\n ?\s)
      (again)
      (should (equal '(2) (mapcar #'car (flymake-report-tests--annotations))))
      (subst-char-in-region 14 15 ?\s ?\n)
      (again)
      (should (equal '((2 . "c") (3 . "d")) (flymake-report-tests--annotations)))
      (setq-local flymake-inline-diagnostics nil)
      (again)
      (should-not (flymake-report-tests--annotations))
      (setq-local flymake-inline-diagnostics 'fancy)
      (again)
      (should (equal '(2 3) (mapcar #'car (flymake-report-tests--annotations)))))
    (flymake-mode -1)
    (should-not (overlays-in 1 (point-max)))))

(ert-deftest flymake-report-of-another-file-beside-its-line ()
  (let* ((file (make-temp-file "flymake-report" nil ".h" "int a;\nint b;\n"))
         (other (find-file-noselect file)) (debug-on-error nil))
    (unwind-protect
        (flymake-report-tests--with "one"
          (with-current-buffer other
            (let ((flymake-start-on-flymake-mode nil)) (flymake-mode 1))
            (setq-local flymake-inline-diagnostics 'fancy))
          (funcall flymake-report-tests--report (list (flymake-make-diagnostic file '(2 . 5) nil :error "b")))
          (with-current-buffer other
            (should (string-suffix-p "b" (cdar (flymake-report-tests--annotations))))))
      (kill-buffer other)
      (delete-file file))))

;;;; When it asks

(defmacro flymake-report-tests--counting (&rest body)
  "Run BODY where `checks' counts the checks and `(asked)' those due."
  `(flymake-report-tests--with "one two three"
     (let* ((checks 0) (flymake-no-changes-timeout 60) (here (current-buffer)))
       (cl-letf (((symbol-function 'flymake-report-tests--backend)
                  (lambda (&rest _) (cl-incf checks)))
                 ((symbol-function 'get-buffer-window) (lambda (&rest _) (selected-window))))
         (cl-flet ((asked () (cl-count-if (lambda (timer) (and (eq (timer--function timer) #'flymake--check-idle)
                                                               (memq here (timer--args timer))))
                                          timer-idle-list)))
           ,@body)))))

(ert-deftest flymake-report-asks-once-editing-pauses ()
  "The first change asks and the next call nothing, until the check starts."
  (flymake-report-tests--counting
   (should (= 0 (asked)))
   (insert "a")
   (should (= 1 (asked)))
   (should-not (memq 'flymake-after-change-function after-change-functions))
   (insert "b") (delete-char -1)
   (should (= 1 (asked)))
   (should (= 0 checks))
   (timer-event-handler flymake-timer)
   (should (= 1 checks))
   (should (= 0 (asked)))
   (insert "c")
   (timer-event-handler flymake-timer)
   (should (= 2 checks))
   (insert "d")
   (flymake-mode -1)
   (should (= 0 (asked)))
   (insert "e")
   (should (= 0 (asked)))))

(ert-deftest flymake-report-asks-only-when-told-to ()
  "Without `flymake-no-changes-timeout' a pause means nothing."
  (flymake-report-tests--counting
   (let ((flymake-no-changes-timeout nil)) (insert "a"))
   (should (= 0 (asked)))
   (insert "b")
   (should (= 1 (asked)))))

(ert-deftest flymake-report-clone-asks-for-itself ()
  "A clone made between a change and its check still asks for its own."
  (flymake-report-tests--counting
   (insert "a")
   (dolist (make (list (lambda () (make-indirect-buffer (current-buffer) " *flymake clone*" t t))
                       (lambda () (clone-buffer " *flymake clone*"))))
     (let ((clone (funcall make)))
       (unwind-protect
           (with-current-buffer clone
             (setq here clone)
             (should (= 0 (asked)))
             (insert "b")
             (should (= 1 (asked))))
         (kill-buffer clone))))
   (setq here (current-buffer))
   (should (= 1 (asked)))
   (timer-event-handler flymake-timer)
   (should (= 1 checks))
   (insert "c")
   (should (= 1 (asked)))))

(ert-deftest flymake-report-clone-keeps-what-is-marked ()
  "Opening one to read shows what its base does, until it is checked."
  (flymake-report-tests--with "one two three"
    (flymake-report-tests--say '((1 4 :error "a")))
    (let ((clone (make-indirect-buffer (current-buffer) " *flymake clone*" t t)))
      (unwind-protect
          (progn (with-current-buffer clone (should (equal '("a") (flymake-report-tests--texts))))
                 (should (equal '("a") (flymake-report-tests--texts))))
        (kill-buffer clone)))
    (should (equal '("a") (flymake-report-tests--texts)))))

(ert-deftest flymake-report-asks-though-its-timer-or-hook-is-lost ()
  "A check, by hand or on saving, is enough to have changes checked again."
  (flymake-report-tests--counting
   (insert "a")
   (cancel-timer flymake-timer)
   (should (= 0 (asked)))
   (flymake-start)
   (insert "b")
   (should (= 1 (asked)))
   (timer-event-handler flymake-timer)
   (setq-local after-change-functions '(t))
   (flymake-start)
   (insert "c")
   (should (= 1 (asked)))))

(ert-deftest flymake-report-after-the-mode-is-off ()
  "A backend still running then leaves nothing behind."
  (flymake-report-tests--with "one two three"
    (setq-local flymake-inline-diagnostics 'short)
    (flymake-mode -1)
    (flymake-report-tests--say '((1 4 :error "a")))
    (should-not (overlays-in 1 (point-max)))
    (should-not (memq 'romacs-problems--keep-annotations after-change-functions))
    (should-not (memq 'romacs-problems--update-current-eol-overlay post-command-hook))))

(ert-deftest flymake-report-annotations-stay-on-their-lines ()
  "Breaking a line leaves the annotation with its text; nothing runs without one."
  (flymake-report-tests--with "one two\nthree"
    (flymake-report-tests--say '((1 4 :error "a")))
    (should-not (memq 'romacs-problems--keep-annotations after-change-functions))
    (setq-local flymake-inline-diagnostics 'short)
    (flymake-start)
    (flymake-report-tests--say '((1 4 :error "b")))
    (goto-char 5) (insert "\n")
    (should (equal '((1 . "b")) (flymake-report-tests--annotations)))
    (setq-local flymake-inline-diagnostics nil)
    (flymake-start)
    (flymake-report-tests--say '((1 4 :error "c")))
    (should-not (flymake-report-tests--annotations))
    (should-not (memq 'romacs-problems--keep-annotations after-change-functions))))

(ert-deftest flymake-report-navigation-counts-backwards-with-filter ()
  "A count on previous must skip notes and wrap by the requested number."
  (flymake-report-tests--with "one two three four"
    (flymake-report-tests--say '((1 4 :error "a") (5 8 :note "b")
                                 (9 14 :warning "c") (15 19 :error "d")))
    (let ((flymake-wrap-around t))
      (goto-char 15)
      (flymake-goto-prev-error 2 '(:error :warning))
      (should (= (point) 1))
      (flymake-goto-prev-error 2 '(:error :warning))
      (should (= (point) 9))
      (flymake-goto-next-error 2)
      (should (= (point) 1)))))

(provide 'flymake-report-tests)
;;; flymake-report-tests.el ends here
