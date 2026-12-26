;;; warm-restart-killed-tests.el --- Buffers killed while a restart looks at them  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-checkpoint-write)

(defmacro warm-restart-killed--with (&rest body)
  "BODY with `kept', holding unsaved text, and `twins', two buffers."
  (declare (indent 0))
  `(let* ((warm-restart-directory (make-temp-file "wr-killed-" t))
          (kept (generate-new-buffer "wr-kept"))
          (twins (list (generate-new-buffer "wr-twin") (generate-new-buffer "wr-twin"))))
     (unwind-protect
         (progn (with-current-buffer kept (insert "unsaved")) ,@body)
       (dolist (buffer (cons kept twins))
         (when (buffer-live-p buffer) (with-current-buffer buffer (set-buffer-modified-p nil)) (kill-buffer buffer)))
       (delete-directory warm-restart-directory t))))

(defun warm-restart-killed--arm (twins self)
  "Have the first of TWINS asked for its blocker kill the other, or itself
with SELF, as another turn may while a package waits."
  (dolist (twin twins)
    (with-current-buffer twin
      (insert "typed")
      (setq-local warm-restart-blocker-functions
                  (list (lambda ()
                          (when (cl-every #'buffer-live-p twins)
                            (let ((victim (if self twin (car (remq twin twins)))))
                              (with-current-buffer victim (set-buffer-modified-p nil))
                              (kill-buffer victim)))
                          nil))))))

(defun warm-restart-killed--check (entries kept twins)
  "Check that ENTRIES has KEPT, unsaved, and of TWINS the live alone."
  (let ((buffers (mapcar (lambda (e) (plist-get e :buffer)) entries)))
    (should (plist-get (nth (cl-position kept buffers) entries) :unsaved))
    (should (= 1 (cl-count-if #'buffer-live-p twins)))
    (should (equal (seq-filter #'buffer-live-p twins) (seq-filter (lambda (twin) (memq twin buffers)) twins)))))

(ert-deftest warm-restart-killed-while-planned ()
  (dolist (self '(nil t))
    (warm-restart-killed--with
      (warm-restart-killed--arm twins self)
      (warm-restart-killed--check (plist-get (warm-restart-plan) :buffers) kept twins))))

(ert-deftest warm-restart-killed-while-checkpointed ()
  (dolist (self '(nil t))
    (warm-restart-killed--with
      (warm-restart-killed--arm twins self)
      (warm-restart-killed--check (plist-get (romacs-checkpoint--scan) :entries) kept twins))))

(ert-deftest warm-restart-killed-while-its-views-are-looked-at ()
  (dolist (self '(nil t))
    (warm-restart-killed--with
      (warm-restart-killed--arm twins self)
      (warm-restart--unheld-views nil)
      (should (= 1 (cl-count-if #'buffer-live-p twins))))))

(ert-deftest warm-restart-killed-while-saved ()
  ;; A view killed as its package saves it: the image is made again,
  ;; without it, and holds the unsaved text.
  (warm-restart-killed--with
    (let ((view (car twins)) (desktop-buffer-mode-handlers '((special-mode . ignore))))
      (with-current-buffer view
        (special-mode)
        (setq-local desktop-save-buffer (lambda (_) (kill-buffer view) (error "No view"))))
      (let* ((image (warm-restart-write))
             (names (mapcar (lambda (r) (plist-get r :name)) (plist-get (car (warm-restart--read image)) :buffers))))
        (should-not (buffer-live-p view))
        (should (member (buffer-name kept) names))))))

(ert-deftest warm-restart-killed-before-a-reset-trims-its-plan ()
  (warm-restart-killed--with
    (with-current-buffer (car twins) (text-mode))
    (let ((plan (warm-restart-plan)) (warm-restart-fresh 'buffers))
      (kill-buffer (car twins))
      (let ((buffers (mapcar (lambda (e) (plist-get e :buffer)) (plist-get (warm-restart--fresh-plan plan) :buffers))))
        (should (memq kept buffers))
        (should-not (memq (car twins) buffers))))))

(ert-deftest warm-restart-an-error-in-a-live-buffer-is-still-said ()
  ;; Only a dead buffer is passed over: never one whose look failed.
  (warm-restart-killed--with
    (with-current-buffer kept
      (setq-local warm-restart-blocker-functions (list (lambda () (error "Broken blocker")))))
    (should (equal (should-error (warm-restart-plan)) '(error "Broken blocker")))))

;;; warm-restart-killed-tests.el ends here
