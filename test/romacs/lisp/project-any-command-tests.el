;;; project-any-command-tests.el --- Regression tests for `project-any-command' -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'cl-lib)
(require 'ert)
(require 'project)

(defun project-any-command-tests--with-two-projects (fn)
  "Call FN with temp projects A and B, a subdir of A, and two buffers."
  (let* ((dir-a (file-name-as-directory (make-temp-file "project-any-a-" t)))
         (dir-b (file-name-as-directory (make-temp-file "project-any-b-" t)))
         (sub-a (file-name-as-directory (expand-file-name "sub" dir-a)))
         (buf-a (generate-new-buffer "project-any-a"))
         (buf-b (generate-new-buffer "project-any-b"))
         (pr-a (cons 'transient dir-a))
         (pr-b (cons 'transient dir-b))
         (project-list-file (expand-file-name "projects.eld" dir-a))
         (project--list nil)
         (project-find-functions
          (list (lambda (dir)
                  (cond ((string-prefix-p dir-a dir) pr-a)
                        ((string-prefix-p dir-b dir) pr-b))))))
    (unwind-protect
        (progn
          (make-directory sub-a t)
          (with-current-buffer buf-a (setq default-directory sub-a))
          (with-current-buffer buf-b (setq default-directory dir-b))
          (funcall fn dir-a dir-b sub-a pr-a pr-b buf-a buf-b))
      (when (buffer-live-p buf-a) (kill-buffer buf-a))
      (when (buffer-live-p buf-b) (kill-buffer buf-b))
      (delete-directory dir-a t)
      (delete-directory dir-b t))))

(defun project-any-command-tests--invoke (command &optional overriding-map)
  "Invoke `project-any-command' dispatching COMMAND with optional OVERRIDING-MAP."
  (cl-letf (((symbol-function 'read-key-sequence) (lambda (&rest _) "x"))
            ((symbol-function 'key-binding) (lambda (&rest _) command)))
    (project-any-command overriding-map)))

(ert-deftest project-any-command-sets-buffer-local-override-for-aware-commands ()
  (project-any-command-tests--with-two-projects
   (lambda (dir-a _dir-b sub-a _pr-a pr-b buf-a buf-b)
     (dolist (cmd '(project-any-command-tests--prefix-cmd
                    romacs-test-project-aware-cmd))
       (let (observed)
         (cl-letf (((symbol-function cmd)
                    (lambda ()
                      (interactive)
                      (setq observed
                            (list :override project-current-directory-override
                                  :local (local-variable-p 'project-current-directory-override)
                                  :dd default-directory
                                  :other-override
                                  (with-current-buffer buf-b
                                    project-current-directory-override)
                                  :other-project
                                  (with-current-buffer buf-b
                                    (project-current nil))
                                  :other-mode-line
                                  (with-current-buffer buf-b
                                    (let ((project-mode-line t))
                                      (project-mode-line-format))))))))
           (when (eq cmd 'romacs-test-project-aware-cmd)
             (put cmd 'project-aware t))
           (unwind-protect
               (with-current-buffer buf-a
                 (project-any-command-tests--invoke cmd)
                 (should (equal (plist-get observed :override) dir-a))
                 (should (plist-get observed :local))
                 (should (equal (plist-get observed :dd) sub-a))
                 (should (null (plist-get observed :other-override)))
                 (should (equal (plist-get observed :other-project) pr-b))
                 (should (string-search (project-name pr-b)
                                        (plist-get observed :other-mode-line)))
                 (should-not (local-variable-p 'project-current-directory-override buf-a))
                 (should (null project-current-directory-override)))
             (put cmd 'project-aware nil))))))))

(ert-deftest project-any-command-sets-override-and-default-dir-for-plain-commands ()
  (project-any-command-tests--with-two-projects
   (lambda (dir-a _dir-b sub-a _pr-a pr-b buf-a buf-b)
     (let (observed)
       (cl-letf (((symbol-function 'romacs-test-plain-project-cmd)
                  (lambda ()
                    (interactive)
                    (setq observed
                          (list :override project-current-directory-override
                                :local (local-variable-p 'project-current-directory-override)
                                :dd default-directory
                                :other-override
                                (with-current-buffer buf-b
                                  project-current-directory-override)
                                :other-project
                                (with-current-buffer buf-b
                                  (project-current nil)))))))
         (with-current-buffer buf-a
           (project-any-command-tests--invoke 'romacs-test-plain-project-cmd)
           (should (equal (plist-get observed :override) dir-a))
           (should (plist-get observed :local))
           (should (equal (plist-get observed :dd) dir-a))
           (should (null (plist-get observed :other-override)))
           (should (equal (plist-get observed :other-project) pr-b))
           (should (equal default-directory sub-a))
           (should-not (local-variable-p 'project-current-directory-override buf-a))
           (should (null project-current-directory-override))))))))

(ert-deftest project-any-command-cleans-up-across-switch-error-kill-and-nesting ()
  (project-any-command-tests--with-two-projects
   (lambda (_dir-a dir-b _sub-a _pr-a _pr-b buf-a buf-b)
     (cl-letf (((symbol-function 'romacs-test-switch-buf-cmd)
                (lambda ()
                  (interactive)
                  (set-buffer buf-b)))
               ((symbol-function 'romacs-test-error-cmd)
                (lambda ()
                  (interactive)
                  (error "boom")))
               ((symbol-function 'romacs-test-kill-buf-cmd)
                (lambda ()
                  (interactive)
                  (kill-buffer (current-buffer)))))
       (with-current-buffer buf-a
         (project-any-command-tests--invoke 'romacs-test-switch-buf-cmd)
         (should (eq (current-buffer) buf-b))
         (should-not (local-variable-p 'project-current-directory-override buf-a))
         (should-not (local-variable-p 'project-current-directory-override buf-b)))
       (with-current-buffer buf-a
         (should-error
          (project-any-command-tests--invoke 'romacs-test-error-cmd))
         (should-not (local-variable-p 'project-current-directory-override buf-a)))
       (let ((sub-b (file-name-as-directory (expand-file-name "nested" dir-b)))
             seen-override)
         (make-directory sub-b t)
         (cl-letf (((symbol-function 'romacs-test-nested-cmd)
                    (lambda ()
                      (interactive)
                      (setq seen-override project-current-directory-override))))
           (with-current-buffer buf-a
             (setq-local project-current-directory-override sub-b)
             (project-any-command-tests--invoke 'romacs-test-nested-cmd)
             (should (equal seen-override dir-b))
             (should-not (equal seen-override sub-b))
             (should (local-variable-p 'project-current-directory-override buf-a))
             (should (equal project-current-directory-override sub-b))
             (kill-local-variable 'project-current-directory-override))))
       (with-current-buffer buf-a
         (project-any-command-tests--invoke 'romacs-test-kill-buf-cmd)
         (should-not (buffer-live-p buf-a)))))))

(ert-deftest project-any-command-works-through-shipped-callers ()
  (project-any-command-tests--with-two-projects
   (lambda (dir-a dir-b sub-a _pr-a _pr-b buf-a _buf-b)
     (let (seen-map seen-override seen-dd)
       (cl-letf (((symbol-function 'read-key-sequence)
                  (lambda (&rest _)
                    (setq seen-map overriding-terminal-local-map)
                    "x"))
                 ((symbol-function 'key-binding)
                  (lambda (&rest _) 'romacs-test-caller-plain-cmd))
                 ((symbol-function 'romacs-test-caller-plain-cmd)
                  (lambda ()
                    (interactive)
                    (setq seen-override project-current-directory-override
                          seen-dd default-directory))))
         (with-current-buffer buf-a
           (project-prefix-or-any-command)
           (should (eq seen-map project-prefix-map))
           (should (equal seen-override dir-a))
           (should (equal seen-dd dir-a))
           (should (equal default-directory sub-a))
           (should-not (local-variable-p 'project-current-directory-override buf-a)))
         (with-current-buffer buf-a
           (let ((project-switch-commands 'project-any-command))
             (project-switch-project dir-b))
           (should (equal seen-override dir-b))
           (should (equal seen-dd dir-b))
           (should (equal default-directory sub-a))
           (should-not (local-variable-p 'project-current-directory-override buf-a))))))))

(provide 'project-any-command-tests)
;;; project-any-command-tests.el ends here
