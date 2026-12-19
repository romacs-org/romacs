;;; romacs-agent-complete-paths-tests.el --- Composer references  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'romacs-agent-complete)
(require 'romacs-agent-complete-paths)
(require 'project)

(ert-deftest romacs-agent-complete-paths-project ()
  (let* ((dir (make-temp-file "agent-index" t))
         (default-directory (file-name-as-directory dir)))
    (unwind-protect
        (progn
          (should (zerop (call-process "git" nil nil nil "init" "-q")))
          (make-directory "src")
          (write-region "x" nil "src/needle.el" nil 'silent)
          (should (zerop (call-process "git" nil nil nil "add" "src/needle.el")))
          (let ((paths (romacs-agent-complete-paths--index default-directory)))
            (should (member "src/needle.el" paths))
            (should (member "src/" paths))))
      (delete-directory dir t))))

(ert-deftest romacs-agent-complete-paths-live ()
  (let ((source (generate-new-buffer "paths-live.el"))
        (session (romacs-agent--make :cwd "/tmp/")))
    (unwind-protect
        (with-temp-buffer
          (with-current-buffer source
            (setq buffer-file-name "/tmp/paths-live.el")
            (insert "draft"))
          (setq romacs-agent-complete-paths--cache
                (list "/tmp/" (float-time) "paths-live.el" "src/" "src/other.el"))
          (should (equal (romacs-agent-complete-paths session "sothel:2-5")
                         '(("@src/other.el:2-5" "file"))))
          (let ((rows (romacs-agent-complete-paths session "PATHS-LIVE:1")))
            (should (equal (mapcar #'car rows) '("@paths-live.el:1")))
            (insert "See @PATHS-LIVE:1")
            (funcall (nth 2 (car rows)) session 5 (point))
            (should (equal (buffer-string) "See Romacs buffer \"paths-live.el\":1 "))))
      (kill-buffer source))))

(ert-deftest romacs-agent-complete-paths-region ()
  (let ((source (generate-new-buffer "selected-file"))
        (session (romacs-agent--make :cwd "/tmp/")))
    (unwind-protect
        (with-temp-buffer
          (with-current-buffer source
            (insert "excerpt")
            (setq-local transient-mark-mode t)
            (push-mark 1 t t))
          (setq romacs-agent-complete-paths--cache (list "/tmp/" (float-time)))
          (insert "@region")
          (let ((action (nth 2 (assoc "@region" (romacs-agent-complete-paths session "region")))))
            (funcall action session 1 (point))
            (should (string-match-p "selected-file.*characters 1 to 8" (buffer-string)))
            (with-current-buffer source (insert "changed"))
            (should-error (funcall action session 1 (point)) :type 'user-error)))
      (kill-buffer source))))

;;; romacs-agent-complete-paths-tests.el ends here

(ert-deftest romacs-agent-complete-paths-expiry ()
  (with-temp-buffer
    (setq romacs-agent-complete-paths--cache '("/tmp/" 0 "seen.el"))
    (cl-letf (((symbol-function 'isolate-spawn) (lambda (&rest _) 'pending))
              ((symbol-function 'isolate-on-done) (lambda (&rest _) nil)))
      (should (equal (romacs-agent-complete-paths--files "/tmp/") '("seen.el")))
      (should-not (romacs-agent-complete-paths--files "/elsewhere/")))))
