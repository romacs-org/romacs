;;; romacs-checkpoint-test-support.el --- A session that is gone, for tests  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Images of a session that has died, and buffers lost as its end loses them.

;;; Code:

(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-checkpoint)

(defconst rct--dead-pid 99999999 "A pid above any `pid_max': no process has it.")

(defvar rct-root nil "The test's private directory, bound by `rct--with'.")
(defvar rct-before nil "The buffers there were before the test's.")

(defmacro rct--with (&rest body)
  "Run BODY with a private checkpoint directory, this session owning no
checkpoint, and every buffer BODY made killed afterwards."
  (declare (indent 0))
  `(let* ((rct-root (make-temp-file "romacs-ckpt-" t))
          (romacs-checkpoint-directory (expand-file-name "checkpoints/" rct-root))
          (romacs-checkpoint--owner-pid nil) (romacs-checkpoint--token nil)
          (romacs-checkpoint--written nil) (romacs-checkpoint--writing nil)
          (romacs-checkpoint--captured (make-hash-table :test #'eq))
          (kill-emacs-hook (default-value 'kill-emacs-hook))
          (romacs-checkpoint--start-with nil) (romacs-checkpoint-last-report nil)
          (romacs-checkpoint-auto-recover t) (romacs-checkpoint-undo-limit 2000)
          (romacs-checkpoint--exit-confirmed nil)
          (warm-restart-last-report nil) (warm-restart--operation nil)
          (rct-before (buffer-list)) (rct-timers (copy-sequence timer-list)))
     (unwind-protect (progn ,@body)
       (when romacs-checkpoint-mode (romacs-checkpoint-mode -1))
       (mapc #'cancel-timer (seq-difference timer-list rct-timers #'eq))
       (dolist (buffer (buffer-list))
         (when (and (buffer-live-p buffer) (not (memq buffer rct-before)))
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (let ((kill-buffer-query-functions nil)) (kill-buffer buffer))))
       (delete-directory rct-root t))))

(defun rct--text (name text &optional mode)
  "A buffer NAME in MODE (default `text-mode') holding typed TEXT."
  (with-current-buffer (generate-new-buffer name)
    (funcall (or mode #'text-mode))
    (insert text)
    (current-buffer)))

(defun rct--file (name text)
  "Make file NAME in `rct-root' holding TEXT; its name."
  (let ((file (expand-file-name name rct-root)))
    (with-temp-file file (insert text))
    file))

(defun rct--bytes (file)
  "FILE's raw bytes."
  (with-temp-buffer (set-buffer-multibyte nil) (insert-file-contents-literally file) (buffer-string)))

(defun rct--form (file)
  "The image form of checkpoint FILE."
  (car (warm-restart--read file)))

(defun rct--records (file)
  "The records checkpoint FILE carries of the test's buffers."
  (let ((others (mapcar #'buffer-name rct-before)))
    (cl-remove-if (lambda (r) (member (plist-get r :name) others)) (plist-get (rct--form file) :buffers))))

(defun rct--names (file)
  "The names of the test's buffers checkpoint FILE carries."
  (mapcar (lambda (r) (plist-get r :name)) (rct--records file)))

(defun rct--own ()
  "This session's checkpoint on the disk, or nil."
  (plist-get romacs-checkpoint--written :file))

(defun rct--crash ()
  "Checkpoint now as a process that has since died, named and described as
it; that checkpoint, which this session no longer owns."
  (setq romacs-checkpoint--written nil)
  (cl-letf (((symbol-function 'romacs-checkpoint--meta)
             (lambda () (list :version 1 :pid rct--dead-pid :host (system-name)
                              :boot-id (romacs-checkpoint--boot-id)
                              :server (bound-and-true-p romacs-server-name)))))
    (let ((file (plist-get (romacs-checkpoint-now) :file))
          (dead (expand-file-name (format "checkpoint-%d-1.image" rct--dead-pid) romacs-checkpoint-directory)))
      (rename-file file dead)
      (setq romacs-checkpoint--written nil)
      dead)))

(defun rct--forget (buffer)
  "Kill BUFFER as a crash would lose it: its edits nowhere but the checkpoint."
  (with-current-buffer buffer (set-buffer-modified-p nil))
  (kill-buffer buffer))

(defun rct--directory-files ()
  "The files in the checkpoint directory."
  (and (file-directory-p romacs-checkpoint-directory)
       (directory-files romacs-checkpoint-directory nil "\\.image\\'")))

(defun rct--dead-image ()
  "The checkpoint's name of a session that is gone."
  (expand-file-name (format "checkpoint-%d-1.image" rct--dead-pid) (romacs-checkpoint--private-directory)))

(defun rct--hand-over (server)
  "Write a gone session's image and name it as SERVER's next; the image."
  (let ((image (warm-restart-write nil (rct--dead-image))))
    (warm-restart--publish-pending image server)
    image))

(defun rct--claims ()
  "The claims in the checkpoint directory."
  (directory-files romacs-checkpoint-directory t "\\`claiming-"))

(define-derived-mode rct-view-mode special-mode "View" "A view with a text field its package saves.")
(defvar-local rct-typed nil "What a user typed in the view's field.")

(defun rct--view (name typed)
  "A view NAME whose package saves TYPED as data of its own."
  (with-current-buffer (get-buffer-create name)
    (rct-view-mode)
    (setq rct-typed typed)
    (setq-local desktop-save-buffer (lambda (_dir) (list :page 1 :field rct-typed)))
    (setq-local warm-restart-unsaved-data-function (lambda () rct-typed))
    (current-buffer)))

(provide 'romacs-checkpoint-test-support)
;;; romacs-checkpoint-test-support.el ends here
