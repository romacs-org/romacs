;;; romacs-live-source-tests.el --- Survey and plan Live Update files  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'romacs-live-source)

(ert-deftest romacs-live-source-orders-cyclic-and-shared-requirements-once ()
  (let* ((dir (make-temp-file "live-source-" t))
         (a (expand-file-name "a.el" dir))
         (b (expand-file-name "b.el" dir))
         (c (expand-file-name "c.el" dir))
         (d (expand-file-name "d.el" dir))
         (source (list :kind 'files :files (list d b a c b))))
    (unwind-protect
        (progn
          (with-temp-file a (insert "(require 'c) (require 'b) (provide 'a)"))
          (with-temp-file b (insert "(require 'd) (provide 'b)"))
          (with-temp-file c (insert "(require 'a) (require 'd) (provide 'c)"))
          (with-temp-file d (insert "(provide 'd)"))
          (let* ((survey (romacs-live-survey (list :source source)))
                 (plan (romacs-live-plan survey (make-hash-table :test #'equal)))
                 (path (lambda (item) (plist-get item :path))))
            (should-not (plist-get plan :refusals))
            (should (equal (mapcar path (plist-get survey :files)) (list a b c d)))
            (should (equal (mapcar path (plist-get plan :records)) (list d c b a)))))
      (delete-directory dir t))))

(ert-deftest romacs-live-source-files-keep-the-first-of-each-path ()
  (let* ((tree (file-name-as-directory (make-temp-file "live-tree-" t)))
         (outside (make-temp-file "live-outside-" nil ".el" "(provide 'outside)"))
         (a (expand-file-name "lisp/a.el" tree))
         (b (expand-file-name "lisp/b.el" tree))
         (default-directory (expand-file-name "lisp/" tree)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "etc/romacs-runtime-epoch.d" tree) t)
          (make-directory (expand-file-name "lisp" tree))
          (with-temp-file a (insert "(provide 'a)"))
          (with-temp-file b (insert "(provide 'b)"))
          (pcase-let ((`(,label ,names ,epochs ,read)
                       (romacs-live--files-candidates (list b "a.el" outside a "./b.el" outside))))
            (should (equal label "3 files"))
            (should (equal names (list "lisp/b.el" "lisp/a.el" outside)))
            (should (= (length epochs) 4))
            (should (equal (cdr (funcall read "lisp/a.el")) "(provide 'a)"))
            (should (equal (cdr (funcall read outside)) "(provide 'outside)"))
            (should-error (funcall read "lisp/missing.el"))))
      (delete-file outside)
      (delete-directory tree t))))

(ert-deftest romacs-live-source-paths-merge-session-entries-once ()
  (let* ((kept (copy-sequence "lisp/b.el"))
         (request (list :build nil
                        :ledger (list (list "lisp/b.el" "blob" "file" nil)
                                      (list "/elsewhere/c.el" "blob" "file" nil)
                                      (list "lisp/d.el" "blob" "file" nil))
                        :retired (list (cons "lisp/d.el" "old") (cons "lisp/a.el" "old")
                                       (cons "lisp/e.el" "old"))))
         (paths (car (romacs-live--survey-paths (list "lisp/c.el" kept "README.md") nil request nil))))
    (should (equal paths (list "lisp/a.el" "lisp/b.el" "lisp/c.el" "lisp/d.el" "lisp/e.el")))
    (should (memq kept paths))
    (should (equal (car (romacs-live--survey-paths (list kept) nil request t)) (list kept)))))

(ert-deftest romacs-live-source-session-records-find-first-entries ()
  (let* ((ledger (list (list "lisp/a.el") (list "lisp/a.el" "blob" "fa" nil) 'stray
                       (list "lisp/b.el" "blob" "fb" t) (list "lisp/b.el" "other" nil nil)))
         (retired (list (cons "lisp/a.el" nil) (cons "lisp/a.el" "old") nil
                        (cons "lisp/b.el" "ob") (cons "lisp/c.el" "oc")))
         (request (list :ledger ledger :retired retired :loaded (list "lisp/b.el" "lisp/c.el" "lisp/b.el")))
         (snapshot (copy-tree request))
         (paths (list "lisp/a.el" "lisp/b.el" "lisp/c.el" "lisp/d.el")))
    (dolist (limit (list romacs-live--index-paths 0))
      (let* ((romacs-live--index-paths limit)
             (records (romacs-live--session-records paths request)))
        (should (equal records (list (list (nth 0 ledger) (nth 0 retired) nil)
                                     (list (nth 3 ledger) nil t)
                                     (list nil (nth 4 retired) t)
                                     (list nil nil nil))))
        (should (eq (car (nth 0 records)) (nth 0 ledger)))
        (should (eq (cadr (nth 0 records)) (nth 0 retired)))
        (should (equal request snapshot))))))

(ert-deftest romacs-live-source-survey-is-the-same-for-many-paths ()
  (let* ((tree (file-name-as-directory (make-temp-file "live-tree-" t)))
         (a (expand-file-name "lisp/a.el" tree))
         (b (expand-file-name "lisp/b.el" tree)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "etc/romacs-runtime-epoch.d" tree) t)
          (make-directory (expand-file-name "lisp" tree))
          (with-temp-file a (insert "(provide 'a)"))
          (with-temp-file b (insert "(provide 'b)"))
          (let* ((blob-a (car (romacs-live--read-file a)))
                 (blob-b (car (romacs-live--read-file b)))
                 (request (list :source (list :kind 'files :files (list b a))
                                :ledger (list (list "lisp/a.el" blob-a a t) (list "lisp/b.el" blob-b b nil))
                                :loaded (list "lisp/a.el")))
                 (surveys (mapcar (lambda (limit)
                                    (let ((romacs-live--index-paths limit)) (romacs-live-survey request)))
                                  (list romacs-live--index-paths 0))))
            (should (equal (car surveys) (cadr surveys)))
            (should (equal (mapcar (lambda (file) (list (plist-get file :path) (plist-get file :base)
                                                        (plist-get file :loaded)))
                                   (plist-get (car surveys) :files))
                           (list (list "lisp/a.el" blob-a t))))))
      (delete-directory tree t))))

(provide 'romacs-live-source-tests)
;;; romacs-live-source-tests.el ends here
