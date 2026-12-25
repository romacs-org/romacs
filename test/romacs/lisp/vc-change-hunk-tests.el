;;; vc-change-hunk-tests.el --- Hunk selection and patch values  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'vc-change-hunk)

(ert-deftest vc-change-hunk-source-coordinates ()
  (let ((data (vc-change--hunk-data "@@ -7,2 +12 @@ fn")))
    (should (equal data '(:hunk t :old 7 :new 12)))
    (should (equal (vc-change--hunk-origin data ?-) '(base 7 (?+ ?\\))))
    (dolist (prefix '(?@ ?\s ?+ ?\\))
      (should (equal (vc-change--hunk-origin data prefix) '(target 12 (?- ?\\))))))
  (should (equal (vc-change--hunk-data "@@ unknown") '(:hunk t :old 1 :new 1))))

(ert-deftest vc-change-hunk-context-after-coordinates ()
  (save-match-data
    (string-match "x" "xyz")
    (dolist (header '("@@ -7,2 +12 @@ fn" "@@ -7,2 +12 @@fn"))
      (should (= (vc-change--hunk-context-start header) (string-search "fn" header))))
    (dolist (header '("@@ -7,2 +12 @@" "@@ -7,2 +12 @@ " "@@ unknown"))
      (should-not (vc-change--hunk-context-start header)))
    (should (equal (match-end 0) 1))))

(ert-deftest vc-change-hunk-region-intersects-body ()
  (should (equal (vc-change--hunk-bounds 10 20 1 30) '(10 . 19)))
  (should (equal (vc-change--hunk-bounds 10 20 11 12) '(11 . 11)))
  (should-not (vc-change--hunk-bounds 10 20 1 10))
  (should-not (vc-change--hunk-bounds 10 20 20 22))
  (should-not (vc-change--hunk-bounds 10 20 14 14)))

(ert-deftest vc-change-hunk-patch-whole-or-selected ()
  (let* ((entry '(:file "a b" :status added))
         (hunk '(:header "@@ -0,0 +1,2 @@ fn" :body "+a\r\n+b\r\n"))
         (second (append '(:lines (1 . 1)) hunk)))
    (should (equal (vc-change--hunk-patch entry hunk)
                   "--- /dev/null\n+++ b/a b\t\n@@ -0,0 +1,2 @@ fn\n+a\r\n+b\r\n"))
    (should (equal (vc-change--hunk-patch entry second)
                   "--- a/a b\t\n+++ b/a b\t\n@@ -0,0 +1,1 @@ fn\n+b\r\n"))
    (should (equal (vc-change--hunk-patch entry second t)
                   "--- a/a b\t\n+++ b/a b\t\n@@ -1,1 +1,2 @@ fn\n a\r\n+b\r\n"))))

(ert-deftest vc-change-hunk-patch-refuses-empty-or-incomplete-cuts ()
  (let ((entry '(:file "x" :status modified)))
    (should (equal (should-error (vc-change--hunk-patch entry '(:header "@@ -1 +1,2 @@" :body " a\n+b\n" :lines (0 . 0)))
                                 :type 'user-error)
                   '(user-error "No change in the region")))
    (should (equal (should-error (vc-change--hunk-patch
                                  entry '(:header "@@ -1 +1 @@" :body "-a\n\\ No newline at end of file\n+b\n" :lines (2 . 2)))
                                 :type 'user-error)
                   (list 'user-error
                         (format-message "Select through the end of the file: its last line's newline changes"))))))

(provide 'vc-change-hunk-tests)
;;; vc-change-hunk-tests.el ends here
