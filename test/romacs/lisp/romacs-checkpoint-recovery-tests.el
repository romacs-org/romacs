;;; romacs-checkpoint-recovery-tests.el --- Checkpoint destinations  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'ert-x)
(require 'romacs-checkpoint)
(require 'warm-restart-buffer)

(ert-deftest romacs-checkpoint-recovery-keeps-a-clean-file-visitor ()
  (ert-with-temp-file file :suffix ".txt" :text "original"
    (let* ((visitor (find-file-noselect file))
           (record (list :name (buffer-name visitor) :id 1 :strategy 'text
                         :directory (file-name-directory file) :mode 'fundamental-mode
                         :point 1 :blob 0 :modified t))
           (buffers (make-hash-table)))
      (unwind-protect
          (let* ((result (romacs-checkpoint--recover-record record ["draft"] buffers))
                 (draft (gethash 1 buffers)))
            (with-current-buffer visitor
              (should (equal buffer-file-name file))
              (should (equal (buffer-string) "original"))
              (should-not (buffer-modified-p))
              (save-buffer))
            (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string)) "original"))
            (should (eq (plist-get result :action) 'beside))
            (should-not (eq draft visitor))
            (with-current-buffer draft
              (should-not buffer-file-name)
              (should (buffer-modified-p))
              (should buffer-offer-save)
              (should (equal (buffer-string) "draft"))))
        (dolist (buffer (list visitor (gethash 1 buffers)))
          (when (buffer-live-p buffer)
            (with-current-buffer buffer (set-buffer-modified-p nil))
            (kill-buffer buffer)))))))

(ert-deftest romacs-checkpoint-recovery-checks-the-owner-of-shared-text ()
  (ert-with-temp-file file :suffix ".txt" :text "original"
    (let* ((visitor (find-file-noselect file))
           (name (generate-new-buffer-name "notes"))
           (record (list :name name :strategy 'text))
           (view (make-indirect-buffer visitor name)))
      (unwind-protect
          (should (eq (romacs-checkpoint--record-action record) 'beside))
        (kill-buffer view)
        (kill-buffer visitor))
      (with-temp-buffer
        (rename-buffer name)
        (should (eq (romacs-checkpoint--record-action record) 'restore-text))))))

(defun romacs-checkpoint-recovery-tests--visit-link (link)
  "Capture a file record through LINK, then close the visitor."
  (let* ((find-file-visit-truename nil)
         (visitor (find-file-noselect link)))
    (unwind-protect
        (with-current-buffer visitor
          (should (equal buffer-file-name link))
          (insert "draft")
          (romacs-checkpoint--disk-meta
           (list :strategy 'file :file buffer-file-name :modtime (visited-file-modtime)
                 :hash (buffer-hash))))
      (with-current-buffer visitor (set-buffer-modified-p nil))
      (kill-buffer visitor))))

(ert-deftest romacs-checkpoint-recovery-restores-unchanged-link-target ()
  (ert-with-temp-directory dir :suffix "-checkpoint"
    (let ((target (expand-file-name "target" dir)) (link (expand-file-name "link" dir)))
      (with-temp-file target (insert "original"))
      (make-symbolic-link target link)
      (set-file-times target '(26000 100))
      (let ((record (romacs-checkpoint-recovery-tests--visit-link link)))
        (should (eq (romacs-checkpoint--record-action record) 'restore-file))))))

(ert-deftest romacs-checkpoint-recovery-detects-changed-link-target ()
  (ert-with-temp-directory dir :suffix "-checkpoint"
    (let ((target (expand-file-name "target" dir)) (link (expand-file-name "link" dir)))
      (with-temp-file target (insert "original"))
      (make-symbolic-link target link)
      (set-file-times target (file-attribute-modification-time (file-attributes link)))
      (let ((record (romacs-checkpoint-recovery-tests--visit-link link))
            (replacement (expand-file-name "replacement" dir)))
        (with-temp-file replacement (insert "replaced"))
        (set-file-times replacement (plist-get record :modtime))
        (rename-file replacement target t)
        (should (eq (romacs-checkpoint--record-action record) 'conflict-beside))))))

;;; romacs-checkpoint-recovery-tests.el ends here
