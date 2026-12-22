;;; romacs-checkpoint-proof-tests.el --- An image goes only on proof  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A session lets go of an image only when each unsaved text in it is
;; proved to be in a buffer of its own that its own image holds.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-checkpoint-test-support)
(require 'warm-restart-capture)

(defun rcp--restore-view (_file name data)
  "The view NAME back, its field from DATA."
  (rct--view name (plist-get data :field)))

(defmacro rcp--with (restore &rest body)
  "Run BODY with a private directory, views coming back by RESTORE."
  (declare (indent 1))
  `(rct--with
     (let* ((warm-restart-directory rct-root) (inhibit-message t) (warning-minimum-log-level :emergency)
            (desktop-buffer-mode-handlers (cons (cons 'rct-view-mode ,restore) desktop-buffer-mode-handlers)))
       ,@body)))

(defun rcp--buffers () (seq-remove (lambda (b) (memq b rct-before)) (buffer-list)))

(defun rcp--copies (text)
  "How many of the test's buffers hold TEXT, in their text or as a view's data."
  (cl-count-if (lambda (buffer)
                 (with-current-buffer buffer
                   (or (string-search text (buffer-string)) (and rct-typed (string-search text rct-typed)))))
               (rcp--buffers)))

(defun rcp--left (text)
  "The images on the disk holding TEXT."
  (cl-count-if (lambda (file) (string-search text (rct--bytes file)))
               (append (directory-files-recursively rct-root "\\.image\\'"))))

(defun rcp--image (name pid age)
  "This session's buffers as the image of PID, gone AGE seconds ago; NAME
`claiming' when PID had restored it."
  (let* ((dead (rct--crash)) (file (expand-file-name (format "%s-%d-1.image" name pid) romacs-checkpoint-directory)))
    (rename-file dead file)
    (set-file-times file (time-subtract nil age))
    file))

(defun rcp--lose () (mapc #'rct--forget (cl-remove-if-not #'buffer-live-p (rcp--buffers))))

;;;; Proof

(ert-deftest romacs-checkpoint-proof-two-texts-of-one-buffer-both-come-back ()
  (rcp--with #'rcp--restore-view
    (let ((buffer (rct--text "rcp-one" "DRAFT1")))
      (rcp--image "checkpoint" 99999998 60)
      (with-current-buffer buffer (erase-buffer) (insert "DRAFT2"))
      (rcp--image "checkpoint" 99999997 10)
      (rcp--lose)
      (romacs-checkpoint-recover)
      (dolist (text '("DRAFT1" "DRAFT2"))
        (should (= 1 (rcp--copies text)))
        (should (= 1 (rcp--left text))))
      (should-not (romacs-checkpoint-stale)))))

(ert-deftest romacs-checkpoint-proof-one-text-in-two-images-comes-back-once ()
  (rcp--with #'rcp--restore-view
    (rct--text "rcp-one" "DRAFT")
    (let ((older (rcp--image "claiming" 99999998 60)))
      (copy-file older (expand-file-name "checkpoint-99999997-1.image" romacs-checkpoint-directory)))
    (rcp--lose)
    (romacs-checkpoint-recover)
    (should (= 1 (rcp--copies "DRAFT")))
    (should-not (romacs-checkpoint-stale))))

(ert-deftest romacs-checkpoint-proof-a-view-that-comes-back-otherwise-is-no-holder ()
  ;; Its package lost the field, put another text there, or shortened it.
  (dolist (back '(nil "other" "DRA" "DRAFT and more"))
    (rcp--with (lambda (_file name _data) (rct--view name back))
      (rct--view "rcp-one" "DRAFT")
      (let ((image (warm-restart-write)))
        (rcp--lose)
        (warm-restart-restore-image image)
        ;; Beside it then, held like any other unsaved text.
        (should (cl-some (lambda (buffer) (with-current-buffer buffer (equal (buffer-string) "DRAFT"))) (rcp--buffers)))
        (should (= 1 (rcp--left "DRAFT")))
        (should (string-search "DRAFT" (rct--bytes romacs-checkpoint--file)))))))

(ert-deftest romacs-checkpoint-proof-an-edited-buffer-holds-and-a-killed-one-does-not ()
  (dolist (how '(edited killed))
    (rcp--with #'rcp--restore-view
      (rct--text "rcp-one" "DRAFT")
      (let ((image (warm-restart-write)) (finish (symbol-function 'warm-restart--finish)))
        (rcp--lose)
        (cl-letf (((symbol-function 'warm-restart--finish)
                   (lambda (state)
                     (prog1 (funcall finish state)
                       (with-current-buffer "rcp-one"
                         (if (eq how 'killed) (rct--forget (current-buffer)) (erase-buffer) (insert "gone on")))))))
          (warm-restart-restore-image image))
        ;; Its undo, in this session's own image, still has the text.
        (should (eq (and (rct--claims) t) (eq how 'killed)))))))

(defun rcp--older (record)
  "RECORD as an older build wrote it: it does not say what is unsaved."
  (cl-loop for (key value) on record by #'cddr unless (eq key :unsaved) append (list key value)))

(ert-deftest romacs-checkpoint-proof-an-image-nobody-can-prove-is-named-once ()
  (rcp--with (lambda (_file name _data) (rct--view name nil))
    (rct--view "rcp-one" "DRAFT")
    (let ((image (cl-letf* ((record (symbol-function 'warm-restart--record))
                            ((symbol-function 'warm-restart--record) (lambda (&rest args) (rcp--older (apply record args)))))
                   (warm-restart-write)))
          (said nil) file)
      (cl-letf (((symbol-function 'display-warning) (lambda (_type text &rest _) (push text said))))
        (rcp--lose)
        (warm-restart-restore-image image)
        (setq file (plist-get warm-restart-last-report :file))
        (should (= 1 (rcp--left "DRAFT")))
        (should (file-exists-p file))
        (should (= 1 (length said)))
        (should (string-search file (car said)))
        ;; No later session takes it or speaks of it.
        (cl-letf (((symbol-function 'romacs-checkpoint--proc-info) #'ignore))
          (dotimes (_ 3)
            (rcp--lose)
            (setq romacs-checkpoint--owner-pid nil romacs-checkpoint--file nil warm-restart-last-report nil)
            (romacs-checkpoint--startup-check)
            (should (= 0 (rcp--copies "DRAFT"))))))
      (should (= 1 (length said)))
      (should (equal (rct--directory-files) (list (file-name-nondirectory file))))
      ;; Its status names it, and it ends when its user says so.
      (should (equal (plist-get (romacs-checkpoint-status) :kept) (list file)))
      (should (= 1 (romacs-checkpoint-discard)))
      (should-not (rct--directory-files)))))

(ert-deftest romacs-checkpoint-proof-an-image-set-apart-can-be-recovered ()
  (rcp--with (lambda (_file name _data) (rct--view name nil))
    (rct--view "rcp-one" "DRAFT")
    (let ((image (cl-letf* ((record (symbol-function 'warm-restart--record))
                            ((symbol-function 'warm-restart--record) (lambda (&rest args) (rcp--older (apply record args)))))
                   (warm-restart-write))))
      (rcp--lose)
      (warm-restart-restore-image image)
      (should (= 0 (rcp--copies "DRAFT")))
      (romacs-checkpoint-recover)
      (should (= 1 (rcp--copies "DRAFT")))
      (should-not (plist-get (romacs-checkpoint-status) :kept))
      (should (string-search "DRAFT" (rct--bytes romacs-checkpoint--file))))))

(provide 'romacs-checkpoint-proof-tests)
;;; romacs-checkpoint-proof-tests.el ends here
