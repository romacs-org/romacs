;;; gnosis-test-cloze-render.el --- Cloze presentation contracts -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

(require 'ert)
(require 'gnosis-review)

(ert-deftest gnosis-test-cloze-render-literal-spaces ()
  "Mask the literal space match after a tab near-match, preserving Org output."
  (let* ((gnosis-latex-preview nil)
         (text (propertize "*α* a\tb a b" 'help-echo "source"))
         (clozes (list (propertize "a b" 'help-echo "needle")))
         (mask (propertize "?" 'help-echo "mask" 'face 'warning))
         (snapshots (mapcar #'copy-sequence (list text (car clozes) mask)))
         (expected (let ((search-spaces-regexp nil))
                     (gnosis-cloze-create text clozes mask))))
    (should (equal "*α* a\tb ?" expected))
    (should (memq 'bold (ensure-list (get-text-property 1 'face expected))))
    (should (eq 'gnosis-face-cloze (get-text-property 8 'face expected)))
    (with-temp-buffer
      (insert "caller")
      (goto-char 3)
      (setq-local case-fold-search nil)
      (dolist (spaces '(nil "[ \t]+"))
        (let* ((search-spaces-regexp spaces)
               (result (gnosis-cloze-create text clozes mask)))
          (should (equal-including-properties expected result))
          (should (equal spaces search-spaces-regexp))
          (should-not case-fold-search)
          (should (= 3 (point)))
          (should (equal "caller" (buffer-string)))
          (cl-mapc (lambda (original snapshot)
                     (should (equal-including-properties original snapshot)))
                   (list text (car clozes) mask) snapshots))))))

(ert-deftest gnosis-test-cloze-render-invalid-clozes-do-not-render ()
  "Reject invalid clozes before invoking Org or LaTeX rendering."
  ;; Compiled assertions in Emacs 29 can enter the debugger before a handler.
  (let ((debug-on-error nil) rendered)
    (cl-letf (((symbol-function 'gnosis-org-format-string)
               (lambda (str) (setq rendered t) str)))
      (should-error (gnosis-cloze-create "text" "not a list") :type 'error)
      (should-not rendered))))

(provide 'gnosis-test-cloze-render)
;;; gnosis-test-cloze-render.el ends here
