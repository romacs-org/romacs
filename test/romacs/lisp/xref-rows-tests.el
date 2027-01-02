;;; xref-rows-tests.el --- Rows of an xref buffer  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'xref)

(ert-deftest xref-rows-wrap-under-their-text ()
  "A wrapped row goes on past its group's line numbers, whose text is as it was."
  (let ((file (make-temp-file "xref-rows" nil ".txt" (concat "    (foo) and foo\n" (make-string 9 ?\n) "foo\n")))
        (inhibit-message t))
    (unwind-protect
        (save-window-excursion
          (xref--show-xref-buffer (lambda () (xref-matches-in-files "foo" (list file))) nil)
          (with-current-buffer xref-buffer-name
            (let ((noninteractive nil))
              (should (equal (format-mode-line mode-line-process) "3 matches")))
            (should (equal (concat file "\n 1:    (foo) and foo\n11:foo\n") (buffer-string)))
            (goto-char (point-min))
            (while (search-forward "foo" nil t)
              (should (equal ": " (get-char-property (+ (pos-bol) 2) 'display)))
              (should (equal "    " (get-char-property (match-beginning 0) 'wrap-prefix)))
              ;; Text copied from here would take a text property along.
              (should-not (get-text-property (match-beginning 0) 'wrap-prefix)))))
      (when (get-buffer xref-buffer-name) (kill-buffer xref-buffer-name))
      (delete-file file))))

(defun xref-rows-tests--replaced (text keys)
  "TEXT, a file's, once KEYS are typed in the xref buffer of its goals."
  (let ((file (make-temp-file "xref-rows" nil ".txt" text)) (inhibit-message t))
    (unwind-protect
        (save-window-excursion
          (xref--show-xref-buffer (lambda () (xref-matches-in-files "goal" (list file))) nil)
          (goto-char (point-min))
          (execute-kbd-macro (kbd keys))
          (with-current-buffer (find-buffer-visiting file) (buffer-string)))
      (when-let* ((buffer (find-buffer-visiting file)))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (when (get-buffer xref-buffer-name) (kill-buffer xref-buffer-name))
      (delete-file file))))

(ert-deftest xref-rows-replace-asks-of-every-match-on-the-last-line ()
  "Each match is asked about, so that no answer is typed into the file."
  (dolist (keys '("r aim RET y y y" "r aim RET y C-r C-M-c y y"))
    (should (equal "first aim\n(aim and aim)\n"
                   (xref-rows-tests--replaced "first goal\n(goal and goal)\n" keys)))))

(defun xref-rows-tests--edit (text edit &optional fetch)
  (let ((file (make-temp-file "xref-edit" nil ".txt" text)))
    (unwind-protect
        (save-window-excursion
          (xref--show-xref-buffer
           (lambda () (if fetch (funcall fetch file) (xref-matches-in-files "goal" (list file)))) nil)
          (with-current-buffer xref-buffer-name
            ;; Rows hidden on entry must be safe to edit after widening.
            (save-restriction
              (goto-char (point-min))
              (narrow-to-region (point-min) (pos-bol 3))
              (xref-change-to-xref-edit-mode))
            (should-not (find-buffer-visiting file))
            (goto-char (point-min))
            (search-forward "goal")
            (funcall edit file)))
      (when-let* ((buffer (find-buffer-visiting file)))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (when (get-buffer xref-buffer-name) (kill-buffer xref-buffer-name))
      (delete-file file))))

(ert-deftest xref-edit-partial-summary ()
  (xref-rows-tests--edit
   "goal suffix\n"
   (lambda (file)
     (insert "!")
     (should (equal (with-current-buffer (find-buffer-visiting file) (buffer-string))
                    "goal suffix\n")))
   (lambda (file) (list (xref-make "goal" (xref-make-file-location file 1 0))))))

(ert-deftest xref-edit-first-visit-checks-the-shown-line ()
  (xref-rows-tests--edit
   "one\ngoal old\n"
   (lambda (file)
     (write-region "above\none\ngoal old\n" nil file)
     (let (said)
       (cl-letf (((symbol-function 'message) (lambda (&rest args) (setq said (apply #'format args)))))
         (insert "!"))
       (should (equal said "Not written: the source line differs from this row")))
     (should (equal (with-current-buffer (find-buffer-visiting file) (buffer-string))
                    "above\none\ngoal old\n"))
     (should (looking-back "goal!" (pos-bol))))))

(ert-deftest xref-edit-keeps-whole-rows-on-reentry ()
  (xref-rows-tests--edit
   "goal and goal\ngoal next\n"
   (lambda (file)
     (insert "!")
     (xref-edit-save-changes)
     (xref-change-to-xref-edit-mode)
     (let ((before (buffer-string)))
       (should-error (delete-region (point) (pos-eol 2)) :type 'text-read-only)
       (should (equal before (buffer-string))))
     (end-of-line)
     (should-error (delete-char 1) :type 'text-read-only)
     (insert "?")
     (should (equal (with-current-buffer (find-buffer-visiting file) (buffer-string))
                    "goal! and goal?\ngoal next\n")))))

(ert-deftest xref-edit-failed-visit-does-not-disable-editing ()
  (xref-rows-tests--edit
   "goal a\ngoal b\n"
   (lambda (file)
     (let (said)
       (cl-letf (((symbol-function 'find-file-noselect) (lambda (&rest _) (error "Visit failed")))
                 ((symbol-function 'message) (lambda (&rest args) (setq said (apply #'format args)))))
         (insert "!"))
       (should (string-search "Visit failed" said)))
     (search-forward "goal b") (insert "!")
     (should (equal (with-current-buffer (find-buffer-visiting file) (buffer-string))
                    "goal a\ngoal b!\n")))))

(ert-deftest xref-edit-visits-crlf-and-mixed-endings ()
  (dolist (case '(("goal dos\r\nx\r\n" "goal! dos\nx\n")
                  ("goal dos\r\nx\n" "goal! dos\r\nx\n")))
    (xref-rows-tests--edit
     (car case)
     (lambda (file)
       (let ((text (lambda () (with-current-buffer (find-buffer-visiting file) (buffer-string)))))
         (insert "!")
         (should (equal (funcall text) (cadr case)))
         (end-of-line) (insert "?") (insert "\r")
         (should (equal (funcall text) (string-replace "dos" "dos?\r" (cadr case))))
         (insert "b")
         (let ((joined (string-replace "dos" "dos?b" (cadr case))))
           (should (equal (funcall text) (string-replace "?b" "?\rb" joined)))
           (with-current-buffer (find-buffer-visiting file)
             (goto-char (point-min)) (search-forward "?\r") (delete-char -1))
           (insert "c")
           (should (equal (funcall text) joined))))))))

(ert-deftest xref-edit-quit-reread-stops-replace-and-keeps-writing ()
  (xref-rows-tests--edit
   "goal a\ngoal b\ngoal c\n"
   (lambda (file)
     (beginning-of-line)
     (let ((source (find-file-noselect file)) stopped said)
       (with-current-buffer source (set-visited-file-modtime '(1 1)))
       (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) (signal 'quit nil)))
                 ((symbol-function 'message) (lambda (&rest args) (push (apply #'format args) said))))
         (condition-case nil (perform-replace "goal" "aim" nil nil nil)
           (quit (setq stopped t))))
       (should stopped)
       (with-current-buffer source (set-visited-file-modtime))
       (goto-char (point-min)) (search-forward "goal c") (insert "!")
       (should (equal (with-current-buffer source (buffer-string)) "goal a\ngoal b\ngoal c!\n"))
       (should (string-search "Not written" (string-join said)))))))

(ert-deftest xref-edit-first-edit-locates-every-row-of-its-file ()
  (let ((other (make-temp-file "xref-edit" nil ".txt" "goal a\n")))
    (unwind-protect
        (xref-rows-tests--edit
         "goal a\ngoal a\ngoal a\n"
         (lambda (file)
           (end-of-line) (insert "!")
           (should-not (find-buffer-visiting other))
           (with-current-buffer (find-buffer-visiting file)
             (goto-char (point-min)) (forward-line) (insert "NEW\n"))
           (forward-line 2) (end-of-line) (insert "?")
           (should (equal (with-current-buffer (find-buffer-visiting file) (buffer-string))
                          "goal a!\nNEW\ngoal a\ngoal a?\n")))
         (lambda (file) (mapcan (lambda (name) (xref-matches-in-files "goal" (list name))) (list file other))))
      (delete-file other))))

;; Red when the change of a property over the row's number makes the number text.
(ert-deftest xref-edit-showing-hidden-text-writes-nothing ()
  (let ((line (concat "goal " (make-string xref-truncation-width ?x) "\n")))
    (xref-rows-tests--edit
     line
     (lambda (file)
       (end-of-line) (backward-char)
       (should (invisible-p (point)))
       (xref--apply-truncation)
       (should-not (invisible-p (point)))
       (end-of-line) (insert "!")
       (should (equal (with-current-buffer (find-buffer-visiting file) (buffer-string))
                      (string-replace "\n" "!\n" line)))))))

(ert-deftest xref-edit-revisits-killed-source ()
  (xref-rows-tests--edit
   "goal a\n"
   (lambda (file)
     (insert "!")
     (with-current-buffer (find-buffer-visiting file) (save-buffer) (kill-buffer))
     (insert "?")
     (should (find-buffer-visiting file))
     (should (equal (with-current-buffer (find-buffer-visiting file) (buffer-string))
                    "goal!? a\n")))))

;;; xref-rows-tests.el ends here
