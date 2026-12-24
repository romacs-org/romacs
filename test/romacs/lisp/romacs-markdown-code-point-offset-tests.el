;;; romacs-markdown-code-point-offset-tests.el --- Point back in a written block  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-markdown-mode)
(require 'romacs-markdown-code)

(defmacro romacs-markdown-code-point-offset-tests--finish (text &rest body)
  "Open the block in TEXT, point after its `|', run BODY in the edit buffer
and write it back.  Return to the source buffer, point where the write-back
put it."
  (declare (indent 1))
  `(let ((source (generate-new-buffer "romacs-markdown-code-point-offset.md")))
     (unwind-protect
         (with-current-buffer source
           (insert ,text)
           (romacs-markdown-mode)
           (goto-char (point-min))
           (search-forward "|")
           (delete-char -1)
           (let ((edit (save-window-excursion (romacs-markdown-edit-code) (current-buffer))))
             (unwind-protect
                 (with-current-buffer edit
                   (save-window-excursion ,@body (romacs-markdown-code-finish)))
               (when (buffer-live-p edit) (kill-buffer edit))))
           (list (buffer-string) (point)))
       (kill-buffer source))))

(defun romacs-markdown-code-point-offset-tests--at (result)
  "The text from RESULT's point to its end of line."
  (let ((text (car result)) (pos (1- (cadr result))))
    (substring text pos (string-search "\n" text pos))))

(ert-deftest romacs-markdown-code-point-offset-sums-the-prefixes-it-passes ()
  ;; Point's offset is BEFORE plus the prefix of each line up to its own.
  (let ((prefixes '(("> " . 0) (">" . 0) (" > " . 0) (">  " . 0) ("" . 0))))
    (should (= (romacs-markdown-code--point-offset "" prefixes "") 2))
    (should (= (romacs-markdown-code--point-offset "ab" prefixes "") (+ 2 2)))
    (should (= (romacs-markdown-code--point-offset "a\nbc\n\nd" prefixes "")
               (+ 7 2 1 3 3)))
    (should (= (romacs-markdown-code--point-offset "a\nb\nc\nd\ne" prefixes "")
               (+ 9 2 1 3 3 0)))
    ;; Past the last prefixed line: the end of the formatted text.
    (should (= (romacs-markdown-code--point-offset "a\nb\nc\nd\ne\n" prefixes "0123456")
               7))
    (should (= (romacs-markdown-code--point-offset "\n" nil "abc") 3))
    (should (equal prefixes '(("> " . 0) (">" . 0) (" > " . 0) (">  " . 0) ("" . 0))))
    (should (= (romacs-markdown-code--point-offset " " '(("\t" . 2)) "") 1))
    (should (= (romacs-markdown-code--point-offset "  foo" '(("\t" . 2)) "") 4))))

(ert-deftest romacs-markdown-code-point-offset-deep-row-irregular-prefixes ()
  ;; A line far down a block whose lines carry prefixes of mixed widths:
  ;; 2+1+1+3+2 up to point's line, unlike a constant width (10) or the
  ;; prefixes one line on (8).
  (let ((result (romacs-markdown-code-point-offset-tests--finish
                    "> ```py\n> a = 1\n>b = 2\n>c = 3\n > d = 4\n> e = |5\n>f = 6\n> ```\n"
                  (goto-char (point-min))
                  (end-of-line)
                  (insert "00")
                  (search-forward "e = "))))
    (should (equal (car result)
                   "> ```py\n> a = 100\n>b = 2\n>c = 3\n > d = 4\n> e = 5\n>f = 6\n> ```\n"))
    (should (equal (romacs-markdown-code-point-offset-tests--at result) "5"))))

(ert-deftest romacs-markdown-code-point-offset-end-of-code ()
  ;; After a trailing newline: the start of the closing fence.
  (let ((result (romacs-markdown-code-point-offset-tests--finish
                    "> ```py\n> a = |1\n>b = 2\n> ```\n"
                  (goto-char (point-max)))))
    (should (equal (car result) "> ```py\n> a = 1\n>b = 2\n> ```\n"))
    (should (equal (romacs-markdown-code-point-offset-tests--at result) "> ```")))
  ;; Without one: the end of the last line of code.
  (let ((result (romacs-markdown-code-point-offset-tests--finish
                    "> ```py\n> a = |1\n> ```\n"
                  (erase-buffer)
                  (insert "x = 1\n\ny = 2"))))
    (should (equal (car result) "> ```py\n> x = 1\n>\n> y = 2\n> ```\n"))
    ;; Right after "y = 2".
    (should (= (cadr result) (+ 1 (string-search "y = 2" (car result)) (length "y = 2")))))
  ;; Emptied: the closing fence.
  (let ((result (romacs-markdown-code-point-offset-tests--finish
                    "> ```py\n> a = |1\n> ```\n"
                  (erase-buffer))))
    (should (equal (car result) "> ```py\n> ```\n"))
    (should (equal (romacs-markdown-code-point-offset-tests--at result) "> ```"))))

(provide 'romacs-markdown-code-point-offset-tests)
;;; romacs-markdown-code-point-offset-tests.el ends here
