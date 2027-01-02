;;; flymake-project-tests.el --- Project diagnostic aggregation  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'project)
(require 'flymake)
(require 'compile)
(require 'dired)
(require 'dired-aux)

(defun flymake-project-tests--check-marks (a b)
  "Check the marks of A and B on each visit to their file."
  (should (equal '(1 1 0) (romacs-problems-counts)))
  (should (eq 'flymake-error (overlay-get (romacs-problem-overlay a) 'face)))
  (should (eq 'flymake-warning (overlay-get (romacs-problem-overlay b) 'face))))

(ert-deftest romacs-problems-project-shared-file ()
  "Two homes report into the same file before, during and between visits."
  (let* ((root (make-temp-file "homes" t))
         (default-directory (file-name-as-directory root))
         (project (cons 'transient default-directory))
         (file (expand-file-name "shared.h"))
         (a (romacs-problems-diagnostic file '(1 . 1) nil :error "A"))
         (b (romacs-problems-diagnostic file '(2 . 1) nil :warning "B"))
         (fallback (romacs-problems-diagnostic file '(1) nil :note "fallback"))
         (romacs-problems-list-only (list (list (propertize file 'eglot--server t) fallback)))
         (flymake-start-on-flymake-mode nil) target)
    (unwind-protect
        (cl-labels ((report (name problem)
                      (setq buffer-file-name (expand-file-name name))
                      (flymake-mode 1)
                      (romacs-problems-report 'build (list problem) #'always))
                    (listed () (sort (mapcar #'romacs-problem-message (romacs-problems-project-diagnostics project))))
                    (visit ()
                      (should (equal '("A" "B") (listed)))
                      (setq target (find-file-noselect file))
                      (with-current-buffer target
                        (flymake-mode 1)
                        (should (equal '("A" "B") (listed)))
                        (flymake-project-tests--check-marks a b))))
          (with-temp-file file (insert "one\ntwo\n"))
          (with-temp-buffer
            (report "b.c" b)
            (with-temp-buffer
              (report "a.c" a)
              (visit)
              (kill-buffer target)
              (visit)
              (romacs-problems-report 'build nil #'always)
              (should (equal '("B") (listed)))
              (should (equal '(0 1 0) (with-current-buffer target (romacs-problems-counts))))
              (kill-buffer target))
            (should (equal '("B") (listed)))
            (romacs-problems-report 'build nil #'always)
            (should (equal '("fallback") (listed)))))
      (when (buffer-live-p target) (kill-buffer target))
      (delete-directory root t))))

(ert-deftest romacs-problems-project-rename-over-reported-file ()
  "Dired brings a live mark and an unvisited file's report into one list."
  (let* ((root (make-temp-file "rename-header" t))
         (default-directory (file-name-as-directory root))
         (fixed (expand-file-name "fixed.h"))
         (file (expand-file-name "s.h"))
         (foreign (romacs-problems-diagnostic file '(2 . 1) nil :error "foreign"))
         (flymake-start-on-flymake-mode nil)
         target own)
    (unwind-protect
        (with-temp-buffer
          (setq buffer-file-name (expand-file-name "a.c"))
          (with-temp-file file (insert "one\ntwo\n"))
          (with-temp-file fixed (insert "left own\ntwo\n"))
          (flymake-mode 1)
          (romacs-problems-report 'cc (list foreign) #'always)
          (setq target (find-file-noselect fixed))
          (with-current-buffer target
            (flymake-mode 1)
            (setq own (romacs-problems-diagnostic target 6 9 :warning "own"))
            (romacs-problems-report 'cc (list own) #'always))
          (dired-rename-file fixed file t)
          (should (equal file (buffer-file-name target)))
          (with-temp-buffer
            (flymake-project-diagnostics-mode)
            (setq romacs-problems--project (cons 'transient default-directory))
            (revert-buffer)
            (should (equal (list own foreign)
                           (mapcar (lambda (row) (romacs-problems--listed (car row) :diagnostic))
                                   tabulated-list-entries)))))
      (when (buffer-live-p target) (kill-buffer target))
      (delete-directory root t))))

(ert-deftest romacs-problems-project-non-file-home ()
  "A shown transcript belongs to its project by directory alone."
  (with-temp-buffer
    (setq default-directory (expand-file-name "transcript/" temporary-file-directory))
    (let ((project (cons 'transient default-directory))
          (problem (romacs-problems-diagnostic "shared.h" '(1 . 1) nil :warning "transcript"))
          reports)
      (romacs-problems-show)
      (add-hook 'romacs-problems-reported-functions (lambda (changed) (push changed reports)) nil t)
      (romacs-problems-report 'build (list problem) #'always)
      (should (equal (list problem) (romacs-problems-project-diagnostics project)))
      (should (equal '(nil) reports))
      (romacs-problems-hide)
      (should-not (romacs-problems-project-diagnostics project)))))

(ert-deftest romacs-problems-report-superseded-during-grouping ()
  "A late push must neither replace a newer report nor notify readers."
  (with-temp-buffer
    (insert "one two")
    (romacs-problems-show)
    (let* ((late (romacs-problems-diagnostic "shared.h" '(1 . 1) nil :error "late"))
           (new (romacs-problems-diagnostic (current-buffer) 1 4 :warning "new"))
           (other (romacs-problems-diagnostic (current-buffer) 5 8 :note "other"))
           (current t)
           reports)
      (romacs-problems-report 'other (list other) #'always)
      (add-hook 'romacs-problems-reported-functions (lambda (changed) (push changed reports)) nil t)
      (cl-letf (((symbol-function 'find-buffer-visiting)
                 (lambda (&rest _)
                   (setq current nil)
                   (romacs-problems-report 'build (list new) #'always)
                   nil)))
        (romacs-problems-report 'build (list late) (lambda () current)))
      (should (equal (list new) (romacs-problems-found 'build)))
      (should (equal '(0 1 1) (romacs-problems-counts)))
      (should (equal (list (list (current-buffer))) reports))
      (romacs-problems-report 'build nil #'always)
      (should (equal (list other) (romacs-problems)))
      (should (equal '(0 0 1) (romacs-problems-counts))))))

(ert-deftest romacs-problems-project-shared-header ()
  "Two translation units and the header itself report the same finding."
  (let* ((default-directory (expand-file-name "headers/" temporary-file-directory))
         (project (cons 'transient default-directory))
         (file (expand-file-name "shared.h")))
    (cl-flet ((include-header ()
                (romacs-problems-show)
                (romacs-problems-report 'cc (list (romacs-problems-diagnostic file '(1 . 1) nil :error "bad"))
                                        #'always))
              (listed () (romacs-problems-project-diagnostics project)))
      (with-temp-buffer
        (include-header)
        (with-temp-buffer
          (include-header)
          (should (= 1 (length (listed))))
          (with-temp-buffer
            (setq buffer-file-name file)
            (insert "one\n")
            (romacs-problems-show)
            (should (= 1 (length (romacs-problems))))
            (should (equal (romacs-problems) (listed)))
            (let ((own (romacs-problems-diagnostic (current-buffer) 1 4 :error "bad")))
              (romacs-problems-report 'cc (list own) #'always)
              (should (equal (list own) (listed))))
            (romacs-problems-report 'lint (list (romacs-problems-diagnostic (current-buffer) 1 4 :error "bad"))
                                    #'always)
            (should (= 2 (length (listed))))))))))

(ert-deftest romacs-problems-project-shared-edits ()
  "When the first home goes, one mark has moved and another has evaporated."
  (with-temp-buffer
    (setq default-directory (expand-file-name "shared-edits/" temporary-file-directory)
          buffer-file-name (expand-file-name "shared.h"))
    (insert "one\ntwo\nthree\n")
    (romacs-problems-show)
    (let ((project (cons 'transient default-directory))
          (file buffer-file-name)
          (target (current-buffer))
          (home (generate-new-buffer " *first build*")))
      (cl-flet ((report (face)
                  (romacs-problems-show)
                  (romacs-problems-report
                   'cc (mapcar (lambda (line)
                                 (romacs-problems-diagnostic file (cons line 1) nil :error "bad" nil
                                                             `((face . ,face))))
                               '(1 3))
                   #'always)))
        (unwind-protect
            (with-temp-buffer
              (with-current-buffer home (report 'bold))
              (report 'italic)
              (with-current-buffer target
                (delete-region 1 5)
                (goto-char 1)
                (insert "new\nnew\n"))
              (kill-buffer home)
              (let ((rows (romacs-problems-project-diagnostics project)))
                (should (= 1 (length rows)))
                (should (= 4 (car (romacs-problems--listing-place (car rows)))))
                (should (eq 'italic (overlay-get (romacs-problem-overlay (car rows)) 'face))))
              (romacs-problems-report 'cc nil #'always)
              (should-not (romacs-problems-project-diagnostics project)))
          (when (buffer-live-p home) (kill-buffer home)))))))

(ert-deftest romacs-problems-project-range-ends ()
  "Two ranges with the same start survive the first home's withdrawal."
  (with-temp-buffer
    (setq default-directory (expand-file-name "ranges/" temporary-file-directory))
    (let ((project (cons 'transient default-directory))
          (file (expand-file-name "shared.h"))
          (first (current-buffer)))
      (cl-flet ((report ()
                  (romacs-problems-show)
                  (romacs-problems-report
                   'cc (mapcar (lambda (end) (romacs-problems-diagnostic file '(1 . 1) end :error "bad"))
                               '((1 . 3) (1 . 5)))
                   #'always)))
        (report)
        (with-temp-buffer
          (report)
          (should (= 2 (length (romacs-problems-project-diagnostics project))))
          (with-temp-buffer
            (setq buffer-file-name file)
            (insert "abcdef\n")
            (romacs-problems-show)
            (should (= 2 (length (romacs-problems))))
            (with-current-buffer first (romacs-problems-report 'cc nil #'always))
            (should (equal '(3 5) (sort (mapcar #'romacs-problem-end
                                                (romacs-problems-project-diagnostics project)))))))))))

(ert-deftest romacs-problems-project-unplaceable ()
  "An empty file and a zero-width range have rows without marks."
  (with-temp-buffer
    (setq default-directory (expand-file-name "unplaced/" temporary-file-directory))
    (let* ((project (cons 'transient default-directory))
           (file (expand-file-name "empty.h"))
           (problem (romacs-problems-diagnostic file '(1 . 1) nil :error "empty")))
      (romacs-problems-show)
      (romacs-problems-report 'cc (list problem) #'always)
      (with-temp-buffer
        (setq buffer-file-name file)
        (romacs-problems-show)
        (should-not (romacs-problems))
        (should (equal (list problem) (romacs-problems-project-diagnostics project)))
        (insert "one\n")
        (romacs-problems-report 'cc (list (romacs-problems-diagnostic (current-buffer) 2 2 :error "point"))
                                #'always)
        (let ((rows (romacs-problems-project-diagnostics project)))
          (should (= 2 (length rows)))
          (should (equal '(1 . 1) (romacs-problems--listing-place (cadr rows)))))))))

(ert-deftest romacs-problems-project-transcript-rerun ()
  "A build reuses its compilation buffer and enters its mode on every run."
  (with-temp-buffer
    (setq default-directory (expand-file-name "rerun/" temporary-file-directory)
          buffer-file-name (expand-file-name "shared.h"))
    (insert "one\n")
    (let ((flymake-start-on-flymake-mode nil)) (flymake-mode 1))
    (let ((project (cons 'transient default-directory))
          (file buffer-file-name)
          (home (generate-new-buffer " *build transcript*")))
      (unwind-protect
          (with-current-buffer home
            (dolist (errorp '(t t nil))
              (compilation-mode)
              (romacs-problems-report
               'build (when errorp (list (romacs-problems-diagnostic file '(1 . 1) nil :error "bad")))
               #'always)
              (should (= (if errorp 1 0) (length (romacs-problems-project-diagnostics project))))))
        (kill-buffer home))
      (should-not (romacs-problems)))))

(ert-deftest romacs-problems-project-deleted-line ()
  "A foreign finding whose text evaporated must not reappear from its home."
  (with-temp-buffer
    (setq default-directory (expand-file-name "deleted/" temporary-file-directory))
    (let* ((project (cons 'transient default-directory))
           (file (expand-file-name "shared.h"))
           (first (romacs-problems-diagnostic file '(1 . 1) nil :error "one"))
           (last (romacs-problems-diagnostic file '(2 . 1) nil :error "two")))
      (romacs-problems-show)
      (romacs-problems-report 'cc (list first last) #'always)
      (with-temp-buffer
        (setq buffer-file-name file)
        (insert "one\ntwo\n")
        (romacs-problems-show)
        (delete-region 1 5)
        (should (equal (list last) (romacs-problems-project-diagnostics project)))
        (erase-buffer)
        (should-not (romacs-problems-project-diagnostics project))))))

(ert-deftest romacs-problems-project-file-order ()
  "Group by file and order by location, retaining findings from distinct sources."
  (with-temp-buffer
    (setq default-directory (expand-file-name "ordered/" temporary-file-directory))
    (let* ((project (cons 'transient default-directory))
           (last (romacs-problems-diagnostic "one.h" '(9 . 1) nil :error "bad"))
           (other (romacs-problems-diagnostic "two.h" '(9 . 1) nil :error "bad"))
           (first (romacs-problems-diagnostic "one.h" '(2 . 1) nil :error "bad"))
           (second (romacs-problems-diagnostic "one.h" '(2 . 4) nil :error "bad")))
      (romacs-problems-show)
      (romacs-problems-report 'cc (list last other) #'always)
      (with-temp-buffer
        (romacs-problems-show)
        (romacs-problems-report 'cc (list second first) #'always)
        (let ((rows (romacs-problems-project-diagnostics project)))
          (should (or (equal rows (list first second last other))
                      (equal rows (list other first second last)))))
        (romacs-problems-report 'lint (list (romacs-problems-diagnostic "one.h" '(9 . 1) nil :error "bad"))
                                #'always)
        (should (= 5 (length (romacs-problems-project-diagnostics project))))))))

(ert-deftest romacs-problems-killed-during-lookup ()
  "Killing a reporting home must not redirect the report to another buffer."
  (with-temp-buffer
    (let ((recipient (current-buffer))
          (home (generate-new-buffer " *reporter*"))
          (problem (romacs-problems-diagnostic "shared.h" '(1 . 1) nil :error "late")))
      (unwind-protect
          (with-current-buffer home
            (romacs-problems-show)
            (cl-letf (((symbol-function 'find-buffer-visiting)
                       (lambda (&rest _) (kill-buffer home) (set-buffer recipient) nil)))
              (romacs-problems-report 'cc (list problem) #'always)))
        (when (buffer-live-p home) (kill-buffer home)))
      (should-not (romacs-problems-found 'cc)))))

(ert-deftest romacs-problems-killed-transcript ()
  "Killing a transcript without Flymake withdraws its foreign marks and rows."
  (with-temp-buffer
    (setq default-directory (expand-file-name "kill-home/" temporary-file-directory)
          buffer-file-name (expand-file-name "shared.h"))
    (insert "one\n")
    (romacs-problems-show)
    (let ((project (cons 'transient default-directory))
          (home (generate-new-buffer " *transcript*"))
          (problem (romacs-problems-diagnostic buffer-file-name '(1 . 1) nil :error "bad")))
      (unwind-protect
          (with-current-buffer home
            (romacs-problems-show)
            (romacs-problems-report 'cc (list problem) #'always)
            (should (equal (list problem) (romacs-problems-project-diagnostics project))))
        (kill-buffer home))
      (should-not (romacs-problems))
      (should-not (romacs-problems-project-diagnostics project)))))

(ert-deftest romacs-problems-opened-during-lookup ()
  "A visit during another file's lookup joins the report being grouped."
  (with-temp-buffer
    (let ((target (current-buffer))
          (first (romacs-problems-diagnostic "shared.h" '(1 . 1) nil :error "one"))
          (other (romacs-problems-diagnostic "other.h" '(1 . 1) nil :error "two")))
      (insert "one\n")
      (with-temp-buffer
        (romacs-problems-show)
        (cl-letf (((symbol-function 'find-buffer-visiting)
                   (lambda (path)
                     (when (equal path (romacs-problem-locus other))
                       (with-current-buffer target
                         (setq buffer-file-name (romacs-problem-locus first))
                         (romacs-problems-show)))
                     nil)))
          (romacs-problems-report 'cc (list first other) #'always))
        (should (equal (list first) (with-current-buffer target (romacs-problems))))))))

(ert-deftest flymake-project-diagnostics-preserve-precedence-and-order ()
  (with-temp-buffer
    (insert "abc")
    (setq default-directory (expand-file-name "flymake-project/" temporary-file-directory)
          buffer-file-name (expand-file-name "main.c")
          flymake-mode t)
    (romacs-problems-show)
    (let* ((project (cons 'transient default-directory))
           (other (expand-file-name "other.c"))
           (extra (expand-file-name "extra.c"))
           (local (flymake-make-diagnostic (current-buffer) 1 2 :error "local"))
           (first (flymake-make-diagnostic other '(1 . 0) nil :error "first"))
           (second (flymake-make-diagnostic other '(2 . 0) nil :error "second"))
           (last (flymake-make-diagnostic extra '(1 . 0) nil :error "last"))
           (flymake-list-only-diagnostics
            (list (list (copy-sequence buffer-file-name) first)
                  (list (propertize other 'eglot--server t) last)
                  (list (expand-file-name "../outside.c") second)
                  (list extra last))))
      (romacs-problems--settle-looks (list local first second))
      (romacs-problems-publish 'backend (list local first second))
      (dotimes (_ 2)
        (should (equal (romacs-problems-project-diagnostics project)
                       (list local first second last)))))))

(ert-deftest flymake-project-diagnostics-for-eca-and-consult ()
  "ECA can collect a project problem and Consult can label and rank it."
  (let* ((root (expand-file-name "flymake-eca/" temporary-file-directory))
         (file (expand-file-name "main.c" root))
         (project (cons 'transient root))
         (problem (flymake-make-diagnostic file '(1 . 0) nil :warning "unused"))
         (flymake-list-only-diagnostics (list (list file problem)))
         (found (car (flymake--project-diagnostics project)))
         (type (flymake-diagnostic-type found)))
    (should (eq problem found))
    (should (equal (flymake--lookup-type-property type 'flymake-type-name) "warning"))
    (should (= (flymake--severity type) (warning-numeric-level :warning)))))

(ert-deftest flymake-project-next-error-reads-a-burst-of-checks ()
  "Checks across buffers leave one project rebuild for next-error."
  (save-window-excursion
    (let* ((dir (file-name-as-directory (make-temp-file "checks" t)))
           (default-directory dir)
           (sources nil) (rebuilds 0)
           (flymake-start-on-flymake-mode nil))
      (unwind-protect
          (with-temp-buffer
            (flymake-project-diagnostics-mode)
            (setq romacs-problems--project (cons 'transient default-directory))
            (dotimes (i 8)
              (push (generate-new-buffer "checked") sources)
              (with-current-buffer (car sources)
                (insert "abc")
                (setq buffer-file-name (expand-file-name (format "%d.c" i)))
                (setq-local trusted-content :all
                            flymake-diagnostic-functions
                            (list (lambda (report &rest _)
                                    (funcall report (list (flymake-make-diagnostic
                                                           (current-buffer) 2 3 :error "check"))))))
                (flymake-mode 1)))
            (revert-buffer)
            (add-hook 'tabulated-list-revert-hook (lambda () (cl-incf rebuilds)) nil t)
            (dolist (source sources)
              (with-current-buffer source (flymake-start)))
            (should (zerop rebuilds))
            (let ((next-error-last-buffer (current-buffer)))
              (next-error 1 t)
              (should (memq (window-buffer) sources))
              (should (= (window-point) 2))
              (should (= rebuilds 1))
              (should (= (length tabulated-list-entries) (length sources)))))
        (mapc #'kill-buffer sources)
        (delete-directory dir)))))

(defmacro flymake-project-tests--with-list (&rest body)
  "Run BODY with a project listing and a reporter for one unvisited file."
  `(save-window-excursion
     (let* ((root (expand-file-name "flymake-list/" temporary-file-directory))
            (file (expand-file-name "main.c" root))
            (listing (generate-new-buffer "project problems"))
            (flymake-list-only-diagnostics nil))
       (unwind-protect
           (with-current-buffer listing
             (flymake-project-diagnostics-mode)
             (setq romacs-problems--project (cons 'transient root))
             (revert-buffer)
             (switch-to-buffer listing)
             (romacs--run-window-change-functions)
             (cl-flet ((report (text)
                         (romacs-problems-set-list-only
                          file (list (flymake-make-diagnostic file '(1 . 0) nil :error text)))))
               ,@body))
         (kill-buffer listing)))))

(ert-deftest flymake-project-restored-before-redisplay ()
  "A later push wakes a list hidden and restored within one command."
  (flymake-project-tests--with-list
   (save-window-excursion
     (switch-to-buffer (other-buffer listing))
     (report "hidden"))
   (romacs--run-window-change-functions)
   (should (eq (window-buffer) listing))
   (report "visible")
   (should (memq romacs-problems--list-refresh timer-list))
   (timer-event-handler romacs-problems--list-refresh)
   (should (string-match-p "visible" (buffer-string)))))

(ert-deftest flymake-project-retries-an-interrupted-rebuild ()
  "A failed refresh keeps its hook and a report during the retry survives."
  (flymake-project-tests--with-list
   (let ((attempt 0))
     (add-hook 'tabulated-list-revert-hook
               (lambda ()
                 (pcase (cl-incf attempt)
                   (1 (error "Project unavailable"))
                   (2 (signal 'quit nil))
                   (3 (report "during retry"))))
               90 t)
     (report "initial")
     (dotimes (_ 3) (romacs--safe-run-hooks 'pre-command-hook))
     (should (string-match-p "initial" (buffer-string)))
     (should (memq romacs-problems--list-refresh timer-list))
     (timer-event-handler romacs-problems--list-refresh)
     (should (string-match-p "during retry" (buffer-string)))
     (romacs--safe-run-hooks 'pre-command-hook)
     (should (= attempt 4)))))

(provide 'flymake-project-tests)
;;; flymake-project-tests.el ends here
