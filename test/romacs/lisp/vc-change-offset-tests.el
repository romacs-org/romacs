;;; vc-change-offset-tests.el --- Selected patches in repetitive files  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'vc-status-tests))

(defun vc-change-offset-tests--cases (changes)
  "Cases with identical context around the lines in CHANGES."
  (mapconcat (lambda (n)
               (concat (format "case %d
" n) "a
b
c
" (alist-get n changes) "d
e
f
end
"))
             (number-sequence 1 12) ""))

(defun vc-change-offset-tests--check (command selection)
  "Apply SELECTION with COMMAND, skipping a whole block worth of changes."
  (vc-status-tests--with-repo
    (let* ((stage (eq command 'vc-status-stage))
           (undo (eq command 'vc-status-unstage))
           (first (if (eq selection 'lines) "keep
pick
" "pick
"))
           (changes (list (cons 5 first)))
           (top (make-string 9 ?
))
           (plain (vc-change-offset-tests--cases nil))
           (changed (vc-change-offset-tests--cases changes)))
      (vc-status-tests--write root "b.txt" (if stage plain changed))
      (vc-status-tests--git root "commit" "-qam" "cases")
      (vc-status-tests--write root "b.txt" (concat top (if stage changed plain)))
      (when undo (vc-status-tests--git root "add" "b.txt"))
      (vc-status-tests--open root)
      (let ((file (vc-status-tests--expand (if undo 'staged 'unstaged) "b.txt")))
        (vc-status-tests--goto-line file (if stage "+pick" "-pick"))
        (when selection
          (push-mark (point) t t)
          (search-forward "pick"))
        (should-not (vc-status-tests--do command)))
      (should (equal (if (or undo stage) (vc-status-tests--git root "show" ":b.txt")
                       (vc-status-tests--read root "b.txt"))
                     (concat (unless stage top)
                             (if (eq selection 'lines) (vc-change-offset-tests--cases '((5 . "pick
")))
                               changed)))))))

(ert-deftest vc-change-offset-stage ()
  (dolist (selection '(nil lines))
    (vc-change-offset-tests--check 'vc-status-stage selection)))

(ert-deftest vc-change-offset-unstage ()
  (dolist (selection '(nil lines))
    (vc-change-offset-tests--check 'vc-status-unstage selection)))

(ert-deftest vc-change-offset-discard ()
  (dolist (selection '(nil lines))
    (vc-change-offset-tests--check 'vc-status-discard selection)))

(ert-deftest vc-change-offset-of-a-file-stays-in-it ()
  (let ((patch "diff --git a/a b/a
@@ -1 +1,9 @@
 x
diff --git a/b b/b
@@ -22,6 +22,7 @@
 y
"))
    (should (equal (vc-git--selected-patch patch nil) patch))
    (should (equal (vc-git--selected-patch patch t) patch))))

(provide 'vc-change-offset-tests)
;;; vc-change-offset-tests.el ends here
