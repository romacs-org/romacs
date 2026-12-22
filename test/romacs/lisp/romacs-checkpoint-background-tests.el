;;; romacs-checkpoint-background-tests.el --- A checkpoint on its way to the disk -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The idle session does not wait for the disk.  Until its checkpoint is
;; there, nothing may count it as written.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-checkpoint)

(defvar rcb-draft nil "The test's buffer holding unsaved text.")

(defmacro rcb--with (&rest body)
  "Run BODY as an idle interactive session holding the unsaved `rcb-draft',
its checkpoint directory its own."
  (declare (indent 0))
  `(let* ((root (make-temp-file "romacs-ckpt-" t))
          (romacs-checkpoint-directory (expand-file-name "checkpoints/" root))
          (romacs-checkpoint--owner-pid nil) (romacs-checkpoint--token nil)
          (romacs-checkpoint--file nil) (romacs-checkpoint--last-signature nil)
          (romacs-checkpoint--last-ids nil) (romacs-checkpoint--writing nil)
          (romacs-checkpoint--exit-confirmed nil) (noninteractive nil)
          (rcb-draft (generate-new-buffer "rcb-draft")))
     (unwind-protect
         (progn (rcb--type "first") ,@body)
       (romacs-checkpoint--clear)
       (cancel-function-timers #'romacs-checkpoint--follow)
       (with-current-buffer rcb-draft (set-buffer-modified-p nil))
       (kill-buffer rcb-draft)
       (set-file-modes root #o700)
       (delete-directory root t))))

(defun rcb--type (text)
  "Replace the draft with TEXT."
  (with-current-buffer rcb-draft (erase-buffer) (insert text)))

(defun rcb--files ()
  "Every file in the checkpoint directory, temporary ones too."
  (and (file-directory-p romacs-checkpoint-directory)
       (directory-files romacs-checkpoint-directory nil directory-files-no-dot-files-regexp)))

(defun rcb--saved ()
  "The draft's text in the one image on the disk."
  (pcase-let* ((`(,file) (directory-files romacs-checkpoint-directory t "\\.image\\'"))
               (`(,form . ,blobs) (warm-restart--read file)))
    (aref blobs (plist-get (car (plist-get form :buffers)) :blob))))

(defmacro rcb--on-a-slow-disk (&rest body)
  "Run BODY while a write that is only looked for is never found done."
  (declare (indent 0))
  `(let ((settle (symbol-function 'romacs--session-image-settle)))
     (cl-letf (((symbol-function 'romacs--session-image-settle)
                (lambda (ticket &optional how) (and how (funcall settle ticket how)))))
       ,@body)))

(ert-deftest romacs-checkpoint-background-counts-only-what-is-on-the-disk ()
  (rcb--with
    (rcb--on-a-slow-disk
      (romacs-checkpoint--on-idle)
      (should romacs-checkpoint--writing)
      (should-not romacs-checkpoint--file)
      (should-not (romacs-checkpoint--covers-p (list rcb-draft)))
      ;; Whoever relies on it waits for it.
      (should (romacs-checkpoint--hold (list rcb-draft))))
    (should-not romacs-checkpoint--writing)
    (should (equal (rcb--saved) "first"))
    (should (equal (rcb--files) (list (file-name-nondirectory romacs-checkpoint--file))))))

(ert-deftest romacs-checkpoint-background-an-exit-waits-and-writes-the-newest-text ()
  (rcb--with
    (rcb--on-a-slow-disk
      (rcb--type (make-string 4000000 ?x))
      (romacs-checkpoint--on-idle)
      (rcb--type "last")
      (romacs-checkpoint--at-exit))
    (should (equal (rcb--saved) "last"))
    (should (= (length (rcb--files)) 1))))

(ert-deftest romacs-checkpoint-background-no-quit-cuts-the-exit-short ()
  (rcb--with
    (let ((write (symbol-function 'romacs--session-image-write)))
      (cl-letf (((symbol-function 'romacs--session-image-write)
                 (lambda (&rest args) (setq quit-flag t) (apply write args))))
        ;; The key counts again once the image is written.
        (condition-case nil (romacs-checkpoint--at-exit) (quit nil))
        (setq quit-flag nil)))
    (should (equal (rcb--saved) "first"))))

(ert-deftest romacs-checkpoint-background-a-cleared-one-never-lands ()
  (dolist (clear (list #'romacs-checkpoint--clear
                       (lambda () (with-current-buffer rcb-draft (set-buffer-modified-p nil))
                         (romacs-checkpoint--after-save))
                       (lambda () (let ((romacs-checkpoint--exit-confirmed t)) (romacs-checkpoint--at-exit)))))
    (rcb--with
      (rcb--type (make-string 4000000 ?x))
      (romacs-checkpoint--on-idle)
      (should romacs-checkpoint--writing)
      (funcall clear)
      (should-not romacs-checkpoint--writing)
      ;; Nothing now, as if the process ended here, and nothing later.
      (should-not (rcb--files))
      (sleep-for 0.2)
      (should-not (rcb--files)))))

(ert-deftest romacs-checkpoint-background-a-failure-is-said-once-and-tried-again ()
  (skip-unless (/= (user-uid) 0))
  (rcb--with
    (romacs-checkpoint-now)
    (let ((said nil) (debug-on-error nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args) (when format (push (apply #'format format args) said)))))
        (rcb--type "second")
        (set-file-modes romacs-checkpoint-directory #o500)
        (romacs-checkpoint--on-idle)
        (while romacs-checkpoint--writing (romacs-checkpoint--follow) (sleep-for 0.01))
        (should (= (length said) 1))
        (should (string-match-p "\\`Checkpoint not written: .*checkpoint-" (car said)))
        ;; The last good one is still there, and still this session's.
        (should (equal (rcb--saved) "first"))
        (should-not (romacs-checkpoint--covers-p (list rcb-draft)))
        (set-file-modes romacs-checkpoint-directory #o700)
        (romacs-checkpoint--on-idle)
        (while romacs-checkpoint--writing (romacs-checkpoint--follow) (sleep-for 0.01))
        (should (= (length said) 1))
        (should (equal (rcb--saved) "second"))
        (should (romacs-checkpoint--covers-p (list rcb-draft)))))))

(ert-deftest romacs-checkpoint-background-text-typed-meanwhile-follows ()
  (rcb--with
    (rcb--on-a-slow-disk
      (romacs-checkpoint--on-idle)
      (let ((first romacs-checkpoint--writing))
        (rcb--type "second")
        ;; A second idle time queues nothing behind the first.
        (romacs-checkpoint--on-idle)
        (should (equal romacs-checkpoint--writing first))))
    (should (romacs-checkpoint--collect t))
    (should (equal (rcb--saved) "first"))
    ;; Nothing is captured while the user types; idle again, it is.
    (cl-letf (((symbol-function 'current-idle-time) (lambda () '(0 1 0 0)))) (romacs-checkpoint--follow))
    (should-not romacs-checkpoint--writing)
    (cl-letf (((symbol-function 'current-idle-time) (lambda () '(0 60 0 0)))) (romacs-checkpoint--follow))
    (should romacs-checkpoint--writing)
    (should (romacs-checkpoint--hold (list rcb-draft)))
    (should (equal (rcb--saved) "second"))))

(provide 'romacs-checkpoint-background-tests)
;;; romacs-checkpoint-background-tests.el ends here
