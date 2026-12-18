;;; project-root-tests.el --- VC root marker discovery  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'project)

(ert-deftest project-root-literal-markers-avoid-listing ()
  (let* ((root (file-name-as-directory (make-temp-file "project-root-" t)))
         (child (expand-file-name "child/" root))
         (parent-project (list 'vc 'Git (abbreviate-file-name root)))
         (child-project (list 'vc 'Git (abbreviate-file-name child)))
         (vc-handled-backends '(Git))
         (enable-dir-local-variables nil)
         (project-vc-extra-root-markers nil))
    (unwind-protect
        (progn
          (skip-when (file-name-case-insensitive-p root))
          (make-directory child)
          (make-directory (expand-file-name ".git" root))
          (require 'vc-git)
          (cl-letf (((symbol-function 'directory-files)
                     (lambda (&rest _) (ert-fail "Listed a directory for literal markers"))))
            (should (equal (project-try-vc--search child 0) parent-project))
            (make-symbolic-link "missing" (expand-file-name "build.toml" child))
            (let ((project-vc-extra-root-markers '("build.toml")))
              (should (equal (project-try-vc--search child 0) child-project))))
          (let ((project-vc-extra-root-markers '("*.toml")))
            (should (equal (project-try-vc--search child 0) child-project)))
          (let ((vc-handled-backends nil)
                (locate-dominating-stop-dir-regexp (concat "\\`" (regexp-quote (abbreviate-file-name root)) "\\'")))
            (should-not (project-try-vc--search child 0))))
      (delete-directory root t))))

(provide 'project-root-tests)
;;; project-root-tests.el ends here
