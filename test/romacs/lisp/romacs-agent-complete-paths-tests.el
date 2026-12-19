;;; romacs-agent-complete-paths-tests.el --- Composer references  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'romacs-agent-complete)
(require 'romacs-agent-complete-paths)
(require 'romacs-agent-log-source)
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
          (let ((paths (cdr (romacs-agent-complete-paths--index default-directory))))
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

(ert-deftest romacs-agent-complete-paths-continue-directory ()
  (with-temp-buffer
    (setq-local romacs-agent-log--session (romacs-agent--make :cwd "/tmp/"))
    (let ((chat (current-buffer)))
      (dolist (tail '("" " next"))
        (with-temp-buffer
          (setq-local romacs-agent-composer--chat chat
                      romacs-agent-complete-paths--scope 'project
                      romacs-agent-complete-paths--cache
                      (list "/tmp/" (float-time) "notes/" "notes/todo.org"))
          (insert "@not" tail)
          (backward-char (length tail))
          (romacs-agent-complete-accept (car (romacs-agent-complete-candidates)))
          (should (equal (caar (romacs-agent-complete-candidates)) "@notes/todo.org"))
          (insert "to")
          (should (equal (buffer-string) (concat "@notes/to" tail)))
          (romacs-agent-complete-accept (car (romacs-agent-complete-candidates)))
          (should (equal (buffer-string) (concat "@notes/todo.org " (string-trim-left tail)))))))))

(ert-deftest romacs-agent-complete-paths-expiry ()
  (with-temp-buffer
    (setq romacs-agent-complete-paths--cache '("/tmp/" 0 "seen.el"))
    (cl-letf (((symbol-function 'isolate-spawn) (lambda (&rest _) 'pending))
              ((symbol-function 'isolate-on-done) (lambda (&rest _) nil)))
      (should (equal (romacs-agent-complete-paths--files "/tmp/") '("seen.el")))
      (should-not (romacs-agent-complete-paths--files "/elsewhere/")))))

(ert-deftest romacs-agent-complete-paths-subdirectory ()
  (let* ((dir (file-name-as-directory (make-temp-file "agent-folder" t)))
         (default-directory dir))
    (unwind-protect
        (progn
          (make-directory "notes")
          (write-region "x" nil "todo.org" nil 'silent)
          (should (member "todo.org" (cdr (romacs-agent-complete-paths--index dir))))
          (write-region "x" nil "notes/todo.org" nil 'silent)
          (should (member "notes/todo.org" (cdr (romacs-agent-complete-paths--index dir "notes/")))))
      (delete-directory dir t))))

(ert-deftest romacs-agent-complete-paths-keep-exact ()
  (let ((paths (append (mapcar (lambda (n) (format "a%d/pkg/index.ts" n)) (number-sequence 1 80))
                       '("pkg/index.ts"))))
    (should (equal "pkg/index.ts" (car (romacs-agent-complete-paths--top "pkg/index.ts" paths)))))
  (with-temp-buffer
    (setq romacs-agent-complete-paths--cache (list "/tmp/" (float-time) "region"))
    (should (assoc "@./region" (romacs-agent-complete-paths (romacs-agent--make :cwd "/tmp/") "region")))))

;;; romacs-agent-complete-paths-tests.el ends here
