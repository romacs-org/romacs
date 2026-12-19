;;; tab-bar-tests.el --- Tests for tab-bar-new-tab-choice -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Focused tests for `tab-bar-new-tab-to' when `tab-bar-new-tab-choice'
;; specifies a buffer, file, or function returning a buffer
;; (LISP-TAB-BAR-NEW-TAB-CHOICE, addressing GNU Emacs bug#82301).

;;; Code:

(require 'ert)
(require 'tab-bar)

(defun tab-bar-tests--prev-buffer-names ()
  "Return names of buffers recorded in `window-prev-buffers'."
  (mapcar (lambda (entry) (buffer-name (car entry)))
          (window-prev-buffers)))

(defun tab-bar-tests--with-clean-tabs (fn)
  "Run FN with isolated frame tab state and restore original windows."
  (let ((saved-config (current-window-configuration))
        (saved-tabs (copy-tree (frame-parameter nil 'tabs)))
        (saved-mode tab-bar-mode)
        (tab-bar-show nil))
    (unwind-protect
        (progn
          (delete-other-windows)
          (tab-bar-tabs-set nil)
          (funcall fn))
      (tab-bar-tabs-set saved-tabs)
      (set-window-configuration saved-config)
      (unless (eq tab-bar-mode saved-mode)
        (tab-bar-mode (if saved-mode 1 -1))))))

(ert-deftest tab-bar-new-tab-choice-buffer-string-preserves-original-tab ()
  (tab-bar-tests--with-clean-tabs
   (lambda ()
     (let ((buf-a (generate-new-buffer "*tab-bar-test-a*"))
           (buf-b (generate-new-buffer "*tab-bar-test-b*"))
           (buf-c (generate-new-buffer "*tab-bar-test-c*"))
           (buf-next (generate-new-buffer "*tab-bar-test-next*")))
       (unwind-protect
           (progn
             (switch-to-buffer buf-c)
             (switch-to-buffer buf-a)
             (let ((orig-win (selected-window)))
               (set-window-next-buffers orig-win (list buf-next))
               (set-window-parameter orig-win 'quit-restore
                                     (list 'window 'window orig-win buf-a))
               (set-window-parameter orig-win 'quit-restore-prev
                                     (list 'other (list buf-c) orig-win buf-a))
               (let ((tab1-prev (tab-bar-tests--prev-buffer-names))
                     (tab1-next (copy-sequence (window-next-buffers orig-win)))
                     (tab1-qr (copy-tree (window-parameter orig-win 'quit-restore)))
                     (tab1-qr-prev (copy-tree (window-parameter orig-win 'quit-restore-prev)))
                     (tab-bar-new-tab-choice (buffer-name buf-b)))
                 (should (member (buffer-name buf-c) tab1-prev))
                 (tab-bar-new-tab)
                 (should (eq (window-buffer) buf-b))
                 (should (null (window-prev-buffers)))
                 (should (null (window-next-buffers)))
                 (should (null (window-parameter nil 'quit-restore)))
                 (should (null (window-parameter nil 'quit-restore-prev)))
                 (tab-bar-select-tab 1)
                 (should (eq (window-buffer) buf-a))
                 (should (equal (tab-bar-tests--prev-buffer-names) tab1-prev))
                 (should (equal (window-next-buffers) tab1-next))
                 (should (equal (window-parameter nil 'quit-restore) tab1-qr))
                 (should (equal (window-parameter nil 'quit-restore-prev) tab1-qr-prev)))))
         (dolist (buf (list buf-a buf-b buf-c buf-next))
           (when (buffer-live-p buf)
             (kill-buffer buf))))))))

(ert-deftest tab-bar-new-tab-choice-function-drops-only-inherited-history ()
  (tab-bar-tests--with-clean-tabs
   (lambda ()
     (let ((buf-a (generate-new-buffer "*tab-bar-test-fn-a*"))
           (buf-mid (generate-new-buffer "*tab-bar-test-fn-mid*"))
           (buf-b (generate-new-buffer "*tab-bar-test-fn-b*")))
       (unwind-protect
           (progn
             (switch-to-buffer buf-a)
             (let ((tab-bar-new-tab-choice
                    (lambda ()
                      (switch-to-buffer buf-mid)
                      buf-b)))
               (tab-bar-new-tab)
               (should (eq (window-buffer) buf-b))
               (should (equal (tab-bar-tests--prev-buffer-names)
                              (list (buffer-name buf-mid))))
               (should-not (assq buf-a (window-prev-buffers)))
               (should (eq (car-safe (nth 1 (window-parameter nil 'quit-restore)))
                           buf-mid))
               (should (null (window-parameter nil 'quit-restore-prev)))))
         (dolist (buf (list buf-a buf-mid buf-b))
           (when (buffer-live-p buf)
             (kill-buffer buf))))))))

(ert-deftest tab-bar-new-tab-choice-file-clears-window-history ()
  (tab-bar-tests--with-clean-tabs
   (lambda ()
     (let ((buf-a (generate-new-buffer "*tab-bar-test-file-a*"))
           (file (make-temp-file "tab-bar-choice-" nil ".txt" "hello\n"))
           (file-buf nil))
       (unwind-protect
           (progn
             (switch-to-buffer buf-a)
             (let ((tab-bar-new-tab-choice file))
               (tab-bar-new-tab)
               (setq file-buf (window-buffer))
               (should (equal (file-truename (buffer-file-name file-buf))
                              (file-truename file)))
               (should (null (window-prev-buffers)))
               (should (null (window-next-buffers)))
               (should (null (window-parameter nil 'quit-restore)))))
         (when (buffer-live-p file-buf)
           (kill-buffer file-buf))
         (when (buffer-live-p buf-a)
           (kill-buffer buf-a))
         (when (file-exists-p file)
           (delete-file file)))))))

(ert-deftest tab-bar-new-tab-choice-from-dedicated-window-no-pop-up ()
  (tab-bar-tests--with-clean-tabs
   (lambda ()
     (let ((buf-a (generate-new-buffer "*tab-bar-test-ded-a*"))
           (buf-b (generate-new-buffer "*tab-bar-test-ded-b*"))
           (orig-frame (selected-frame)))
       (unwind-protect
           (progn
             (switch-to-buffer buf-a)
             (set-window-dedicated-p nil t)
             (let ((pop-up-windows nil)
                   (tab-bar-new-tab-choice (buffer-name buf-b)))
               (tab-bar-new-tab)
               (should (eq (selected-frame) orig-frame))
               (should (= (length (window-list)) 1))
               (should (eq (window-buffer) buf-b))
               (should-not (window-dedicated-p))
               (should (null (window-prev-buffers)))
               (should (null (window-parameter nil 'quit-restore)))
               (tab-bar-select-tab 1)
               (should (eq (window-buffer) buf-a))
               (should (window-dedicated-p))))
         (set-window-dedicated-p nil nil)
         (dolist (buf (list buf-a buf-b))
           (when (buffer-live-p buf)
             (kill-buffer buf))))))))

(ert-deftest tab-bar-new-tab-choice-clone-preserves-layout ()
  (tab-bar-tests--with-clean-tabs
   (lambda ()
     (let ((buf-a (generate-new-buffer "*tab-bar-test-clone-a*"))
           (buf-b (generate-new-buffer "*tab-bar-test-clone-b*")))
       (unwind-protect
           (progn
             (switch-to-buffer buf-a)
             (let ((other (split-window-right)))
               (set-window-buffer other buf-b))
             (let ((tab-bar-new-tab-choice 'clone))
               (tab-bar-new-tab)
               (should (= (length (window-list)) 2))
               (should (eq (window-buffer) buf-a))))
         (dolist (buf (list buf-a buf-b))
           (when (buffer-live-p buf)
             (kill-buffer buf))))))))

;;; tab-bar-tests.el ends here
