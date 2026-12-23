;;; vc-change-patch-tests.el --- Tests for vc-change-patch  -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'vc-change-patch)

;; The status helpers, without selecting the other file's tests.
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (cl-letf (((symbol-function 'ert-set-test) #'ignore))
    (require 'vc-status-tests)))

(ert-deftest vc-change-patch-quotes-paths ()
  ;; A control character C-quotes the path, its quote and backslash escaped too.
  (should (equal (vc-change--patch-header '(:file "t\tq\"\\\n\e" :status modified))
                 "--- \"a/t\\tq\\\"\\\\\\n\\033\"\n+++ \"b/t\\tq\\\"\\\\\\n\\033\"\n"))
  ;; Else a path is as it is, a space ending it at a tab.
  (should (equal (vc-change--patch-header '(:file "q\"\\ü" :status modified)) "--- a/q\"\\ü\n+++ b/q\"\\ü\n"))
  (should (equal (vc-change--patch-header '(:file "ü x" :status modified)) "--- a/ü x\t\n+++ b/ü x\t\n")))

(ert-deftest vc-change-patch-is-of-the-objects-listed ()
  (pcase-dolist (`(,expected ,status ,old ,new . ,headers)
                 '((t modified "aa11" "bb22" "index aa..bb 100644")
                   (t modified "aa11" nil "index aa..cc 100644")
                   (nil modified "aa11" "bb22" "index aa..cc 100644")
                   (t added nil "bb22" "index 00..bb")
                   (t deleted "aa11" nil "index aa..00")
                   (nil deleted "aa11" nil "index aa..bb 100644")
                   ;; A type change: a deletion, then an addition.
                   (t typechange "aa11" "bb22" "index aa..00" "index 00..bb")
                   (nil typechange "aa11" "bb22" "index aa..00" "index 00..cc")
                   (nil typechange "aa11" "bb22" "index aa..bb 100644")
                   (nil deleted "aa11" nil "index aa..00" "index 00..bb")
                   (nil modified "aa11" "bb22" "index aa..00" "index 00..bb")
                   ;; A mode or a name alone.
                   (t modified "aa11" "aa11" "old mode 100644" "new mode 100755")
                   (t renamed "aa11" "aa11" "similarity index 100%")
                   (nil modified "aa11" "bb22" "old mode 100644" "new mode 100755")
                   (nil deleted "aa11" nil "old mode 100644" "new mode 100755")))
    (with-temp-buffer
      (dolist (header headers) (insert header "\n+index 12..34\n"))
      (should (eq (and (vc-change-patch-lists-p (list :status status :old-oid old :new-oid new)) t) expected)))))

(ert-deftest vc-status-discard-refused-when-the-type-changed ()
  (vc-status-tests--with-repo
    (cl-flet ((link () (delete-file (concat root "l")) (make-symbolic-link "a.txt" (concat root "l")))
              (stage () (vc-status-tests--git root "add" "l"))
              (discard ()
                (goto-char (romacs-section-start (vc-status-tests--file 'staged "l")))
                (vc-status-tests--do #'vc-status-discard)))
      (link) (stage)
      (vc-status-tests--git root "commit" "-q" "-m" "link")
      (vc-status-tests--git root "rm" "-q" "l")
      (vc-status-tests--open root)
      ;; Listed deleted, then staged as a file.
      (vc-status-tests--write root "l" "precious\n")
      (stage)
      (should (string-match-p "changed since" (discard)))
      (should-not (file-symlink-p (concat root "l")))
      (should (equal (vc-status-tests--git root "show" ":l") "precious\n"))
      (should (equal (vc-status-tests--read root "l") "precious\n"))
      ;; Listed so: the link is back.
      (vc-status-refresh)
      (vc-status-tests--settle)
      (should-not (discard))
      (should (equal (file-symlink-p (concat root "l")) "a.txt")))))

;; A hunk's patch names its path whole: a tab or newline in it would cut
;; it short, to "x" for "x<TAB>y.txt", a file of the same lines here.
(ert-deftest vc-status-stages-hunks-of-awkward-paths ()
  (vc-status-tests--with-repo
    (let ((files '("x\ty.txt" "n\nl.txt" "ü x.txt" "q\"\\.txt")))
      (dolist (file (cons "x" files)) (vc-status-tests--write root file "1\n2\n"))
      (vc-status-tests--git root "add" "-A")
      (vc-status-tests--git root "commit" "-q" "-m" "paths")
      (dolist (file files) (vc-status-tests--write root file "1\nTWO\n"))
      (vc-status-tests--open root)
      (dolist (file files)
        (vc-status-tests--goto-line (vc-status-tests--expand 'unstaged file) "+TWO")
        (should-not (vc-status-tests--do #'vc-status-stage))
        (should (equal (vc-status-tests--git root "show" (concat ":" file)) "1\nTWO\n")))
      (should (equal (vc-status-tests--git root "show" ":x") "1\n2\n"))
      (dolist (file files)
        (vc-status-tests--goto-line (vc-status-tests--expand 'staged file) "+TWO")
        (should-not (vc-status-tests--do #'vc-status-unstage))
        (should (equal (vc-status-tests--git root "show" (concat ":" file)) "1\n2\n"))
        (should (equal (vc-status-tests--read root file) "1\nTWO\n")))
      (should (equal (vc-status-tests--git root "diff" "--cached") ""))
      (should (equal (vc-status-tests--read root "x") "1\n2\n")))))

(provide 'vc-change-patch-tests)
;;; vc-change-patch-tests.el ends here
