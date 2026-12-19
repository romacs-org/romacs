;;; romacs-checkpoint-recovery-tests.el --- Checkpoint destinations  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'cl-lib)
(require 'ert)
(require 'ert-x)
(require 'romacs-checkpoint)
(require 'warm-restart-buffer)

(ert-deftest romacs-checkpoint-recovery-requests-a-hash-only-when-needed ()
  (let ((record '(:modtime (26000 100) :disk-meta (:size 5 :inode 7) :hash "draft"))
        (same '(:exists t :modtime (26000 100) :size 5 :inode 7))
        (replaced '(:exists t :modtime (26000 100) :size 5 :inode 8)))
    (should (eq (romacs-checkpoint--file-recovery-action t replaced record) 'beside))
    (should (eq (romacs-checkpoint--file-recovery-action nil same record) 'restore-file))
    (should (eq (romacs-checkpoint--file-recovery-action nil replaced record) 'check-hash))
    (should (eq (romacs-checkpoint--file-recovery-action nil same '(:hash "draft")) 'check-hash))
    (should (eq (romacs-checkpoint--file-recovery-action nil replaced '(:name "notes"))
                'conflict-beside))
    (should (eq (romacs-checkpoint--file-recovery-action nil '(:exists t :hash nil) record)
                'conflict-beside))
    (should (eq (romacs-checkpoint--file-recovery-action nil '(:exists t :hash nil) nil)
                'conflict-beside))))

(ert-deftest romacs-checkpoint-recovery-skips-content-read-for-edited-visitor ()
  (ert-with-temp-file file :suffix ".txt" :text "original"
    (let ((visitor (find-file-noselect file))
          (record (list :strategy 'file :file file :hash "draft")))
      (unwind-protect
          (with-current-buffer visitor
            (insert "edits")
            (cl-letf (((symbol-function 'romacs-checkpoint--file-hash)
                       (lambda (&rest _) (ert-fail "Read file despite local edits"))))
              (should (eq (romacs-checkpoint--record-action record) 'beside))))
        (with-current-buffer visitor (set-buffer-modified-p nil))
        (kill-buffer visitor)))))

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

(defun romacs-checkpoint-recovery-tests--visit-link (link &optional before-capture)
  "Visit LINK, edit, call BEFORE-CAPTURE if given, then capture and close."
  (let* ((find-file-visit-truename nil)
         (visitor (find-file-noselect link)))
    (unwind-protect
        (with-current-buffer visitor
          (should (equal buffer-file-name link))
          (insert "draft")
          (when before-capture (funcall before-capture))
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

(defun romacs-checkpoint-recovery-tests--replace-target (target)
  "Replace TARGET with another eight-byte file of the same timestamp."
  (let ((replacement (make-temp-file (concat target "-") nil nil "replaced")))
    (set-file-times replacement (file-attribute-modification-time (file-attributes target)))
    (rename-file replacement target t)))

(ert-deftest romacs-checkpoint-recovery-detects-link-target-replaced-before-capture ()
  (ert-with-temp-directory dir :suffix "-checkpoint"
    (let ((target (expand-file-name "target" dir)) (link (expand-file-name "link" dir)))
      (with-temp-file target (insert "original"))
      (make-symbolic-link target link)
      (let ((record (romacs-checkpoint-recovery-tests--visit-link
                     link (lambda () (romacs-checkpoint-recovery-tests--replace-target target)))))
        (should (eq (romacs-checkpoint--record-action record) 'conflict-beside))
        (should-not (plist-get record :disk-meta))))))

(ert-deftest romacs-checkpoint-recovery-detects-changed-link-target ()
  (ert-with-temp-directory dir :suffix "-checkpoint"
    (let ((target (expand-file-name "target" dir)) (link (expand-file-name "link" dir)))
      (with-temp-file target (insert "original"))
      (make-symbolic-link target link)
      (set-file-times target (file-attribute-modification-time (file-attributes link)))
      (let ((record (romacs-checkpoint-recovery-tests--visit-link link)))
        (romacs-checkpoint-recovery-tests--replace-target target)
        (should (eq (romacs-checkpoint--record-action record) 'conflict-beside))))))

;;; romacs-checkpoint-recovery-tests.el ends here
