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

;;; xref-rows-tests.el ends here
