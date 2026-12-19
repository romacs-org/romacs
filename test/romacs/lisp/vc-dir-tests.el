;;; vc-dir-tests.el --- Focused tests for vc-dir  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'dired)
(require 'dired-aux)
(require 'vc-dir)
(require 'vc-git)

(defun vc-dir-tests--git (root &rest args)
  "Run git ARGS in ROOT."
  (with-temp-buffer
    (let ((default-directory root))
      (should (zerop (apply #'call-process "git" nil t nil args)))
      (buffer-string))))

(defun vc-dir-tests--write (root file text)
  "Write TEXT to FILE in ROOT."
  (write-region text nil (expand-file-name file root) nil 'silent))

(defun vc-dir-tests--wait (buffer)
  "Wait for VC-Dir BUFFER to finish its refresh."
  (with-current-buffer buffer
    (let ((deadline (+ (float-time) 15)))
      (while (and (or (vc-dir-busy) mode-line-process)
                  (< (float-time) deadline))
        (accept-process-output nil 0.05))
      (should-not (vc-dir-busy))
      (should-not mode-line-process))))

(defmacro vc-dir-tests--with-repo (&rest body)
  "Run BODY with `root', an isolated Git repository."
  (declare (indent 0))
  `(let* ((scratch (make-temp-file "vc-dir-tests-" t))
          (root (file-name-as-directory (expand-file-name "repo" scratch)))
          (process-environment
           (append (list (concat "HOME=" scratch)
                         (concat "GIT_CONFIG_GLOBAL="
                                 (expand-file-name "gitconfig" scratch))
                         "GIT_CONFIG_NOSYSTEM=1")
                   process-environment))
          (before (buffer-list)))
     (unwind-protect
         (save-window-excursion
           (make-directory (expand-file-name "sub" root) t)
           (vc-dir-tests--git root "init" "-q" "-b" "main")
           (vc-dir-tests--git root "config" "user.name" "t")
           (vc-dir-tests--git root "config" "user.email" "t@t")
           (vc-dir-tests--git root "config" "commit.gpgsign" "false")
           (vc-dir-tests--write root "a.txt" "one\n")
           (vc-dir-tests--write root "sub/b.txt" "two\n")
           (vc-dir-tests--git root "add" "a.txt" "sub/b.txt")
           (vc-dir-tests--git root "commit" "-q" "-m" "init")
           ,@body)
       (dolist (buffer (buffer-list))
         (unless (or (memq buffer before) (not (buffer-live-p buffer)))
           (with-current-buffer buffer
             (when (derived-mode-p 'vc-dir-mode)
               (vc-dir-kill-dir-status-process))
             (set-buffer-modified-p nil))
           (kill-buffer buffer)))
       (delete-directory scratch t))))

(ert-deftest vc-dir-refresh-hook-defined ()
  (should (boundp 'vc-dir-refresh-hook))
  (should (stringp (documentation-property 'vc-dir-refresh-hook
                                           'variable-documentation))))

(ert-deftest vc-dir-refresh-files-runs-hook-only-when-complete ()
  (let ((dir (make-temp-file "vc-dir-refresh-files-" t))
        (calls 0)
        (seen-busy :unset)
        (vc-dir-buffers nil))
    (unwind-protect
        (with-temp-buffer
          (setq default-directory (file-name-as-directory dir))
          (setq-local vc-dir-backend 'Fake)
          (setq-local vc-ewoc
                      (ewoc-create (lambda (info)
                                     (insert (vc-dir-fileinfo->name info)))))
          (add-hook 'vc-dir-refresh-hook
                    (lambda ()
                      (setq calls (1+ calls)
                            seen-busy mode-line-process))
                    nil t)
          (cl-letf (((symbol-function 'vc-call-backend)
                     (lambda (_backend op _dir _files callback)
                       (should (eq op 'dir-status-files))
                       (funcall callback '(("a.txt" edited)) t)
                       (should (= calls 0))
                       (funcall callback '(("b.txt" up-to-date)) nil))))
            (vc-dir-refresh-files '("a.txt" "b.txt")))
          (should (= calls 1))
          (should-not seen-busy)
          (should-not mode-line-process)
          (when (buffer-live-p vc-dir-process-buffer)
            (kill-buffer vc-dir-process-buffer)))
      (delete-directory dir t))))

(ert-deftest vc-dir-refresh-runs-hook-after-refresh-files ()
  (vc-dir-tests--with-repo
    (vc-dir-tests--write root "a.txt" "one-mod\n")
    (vc-dir-tests--write root "sub/b.txt" "two-mod\n")
    (vc-dir root 'Git)
    (let ((vc-buf (current-buffer))
          (calls 0))
      (vc-dir-tests--wait vc-buf)
      (vc-dir-tests--git root "checkout" "--" "a.txt")
      (add-hook 'vc-dir-refresh-hook
                (lambda () (setq calls (1+ calls)))
                nil t)
      (vc-dir-refresh)
      (vc-dir-tests--wait vc-buf)
      (should (= calls 1)))))

(ert-deftest vc-dir-dired-next-action-marks-dir-after-refresh-files ()
  (vc-dir-tests--with-repo
    (vc-dir-tests--write root "a.txt" "one-mod\n")
    (vc-dir-tests--write root "sub/b.txt" "two-mod\n")
    (vc-dir root 'Git)
    (let ((vc-buf (current-buffer)))
      (vc-dir-tests--wait vc-buf)
      (vc-dir-tests--git root "checkout" "--" "a.txt")
      (with-current-buffer (dired-noselect root)
        (dired-goto-file (expand-file-name "sub" root))
        (dired-vc-next-action nil))
      (vc-dir-tests--wait vc-buf)
      (with-current-buffer vc-buf
        (should (equal (vc-dir-marked-files)
                       (list (file-name-as-directory
                              (expand-file-name "sub" root)))))
        (should-not vc-dir-refresh-hook)))))
