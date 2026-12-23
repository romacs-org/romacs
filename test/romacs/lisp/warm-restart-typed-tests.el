;;; warm-restart-typed-tests.el --- Text typed, then made read-only -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Unsaved text stays the user's when its buffer is made read-only; a
;; view its package fills never was.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-agent-log)

(defmacro warm-restart-typed-tests--with (&rest body)
  "Run BODY with directories and checkpoints of its own, then kill what it made."
  (declare (indent 0))
  `(let* ((dir (file-name-as-directory (make-temp-file "romacs-wr-typed-" t)))
          (warm-restart-directory (expand-file-name "images/" dir))
          (romacs-checkpoint-directory (expand-file-name "checkpoints/" dir))
          (romacs-checkpoint--owner-pid nil) (romacs-checkpoint--file nil)
          (romacs-checkpoint--last-signature nil) (romacs-checkpoint--last-ids nil)
          (kill-emacs-hook kill-emacs-hook) (after-save-hook after-save-hook)
          (romacs-progress-state nil) (before (buffer-list)))
     (unwind-protect (progn ,@body)
       (dolist (buffer (seq-difference (buffer-list) before #'eq))
         (when (buffer-live-p buffer)
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer)))
       (delete-directory dir t))))

(defun warm-restart-typed-tests--typed (mode)
  "A buffer in MODE with text typed in it, then made read-only."
  (with-current-buffer (generate-new-buffer "wrt-notes")
    (funcall mode)
    (insert "typed notes")
    (read-only-mode 1)
    (current-buffer)))

(defun warm-restart-typed-tests--forget (buffer)
  (with-current-buffer buffer (set-buffer-modified-p nil))
  (kill-buffer buffer))

(defun warm-restart-typed-tests--carried (file)
  "The record of the notes in image FILE."
  (cl-find "wrt-notes" (plist-get (car (warm-restart--read file)) :buffers)
           :key (lambda (r) (plist-get r :name)) :test #'equal))

(defun warm-restart-typed-tests--check-back ()
  (with-current-buffer "wrt-notes"
    (should (equal (buffer-string) "typed notes"))
    (should buffer-read-only)
    (should (buffer-modified-p))
    (should (warm-restart-unsaved-p))))

(ert-deftest warm-restart-typed-text-made-read-only-is-recovered ()
  ;; From a checkpoint, and from a restart's image whose session ended
  ;; before the text was back.
  (dolist (mode '(text-mode fundamental-mode lisp-interaction-mode))
    (dolist (image '(nil t))
      (warm-restart-typed-tests--with
        (let ((notes (warm-restart-typed-tests--typed mode))
              (stale (expand-file-name "claiming-99999999-1-old.image" (romacs-checkpoint--private-directory))))
          (rename-file (if image (warm-restart-write) (plist-get (romacs-checkpoint-now) :file)) stale)
          (setq romacs-checkpoint--file nil romacs-checkpoint--last-signature nil)
          (warm-restart-typed-tests--forget notes)
          (romacs-checkpoint-recover)
          (warm-restart-typed-tests--check-back)
          ;; Gone once this session's checkpoint has it.
          (should-not (file-exists-p stale))
          (should (warm-restart-typed-tests--carried romacs-checkpoint--file)))))))

(ert-deftest warm-restart-typed-text-made-read-only-outlives-a-reset-and-a-restart ()
  (dolist (warm-restart-fresh '(nil unsaved))
    (dolist (unseen '(nil t))
      (warm-restart-typed-tests--with
        (let ((notes (warm-restart-typed-tests--typed #'text-mode)) (image (warm-restart-write)))
          (warm-restart-typed-tests--forget notes)
          (let ((report (let ((warm-restart--defer unseen)) (warm-restart-restore-image image))))
            (should-not (file-exists-p (plist-get report :file))))
          (warm-restart--wake (get-buffer "wrt-notes"))
          (warm-restart-typed-tests--check-back)
          (should (warm-restart-typed-tests--carried romacs-checkpoint--file)))))))

(ert-deftest warm-restart-typed-an-older-image-says-less ()
  (let ((record '(:strategy text :name "n" :modified t)))
    (should (romacs-checkpoint--unsaved-record-p (append record '(:read-only nil))))
    (should-not (romacs-checkpoint--unsaved-record-p (append record '(:read-only t))))
    (should (romacs-checkpoint--unsaved-record-p (append record '(:read-only t :typed t))))
    (should-not (romacs-checkpoint--unsaved-record-p (append record '(:read-only nil :typed nil))))))

(ert-deftest warm-restart-typed-a-package-s-view-is-none ()
  (dolist (mode '(special-mode help-mode compilation-mode diff-mode org-agenda-mode romacs-list-mode
                               romacs-mail-search-mode romacs-mail-show-mode romacs-agent-board-mode))
    (ert-info ((format "%s" mode))
      (warm-restart-typed-tests--with
        (dolist (library '(help-mode compile diff-mode org-agenda romacs-mail-search romacs-mail-show romacs-agent-board-mode))
          (require library))
        (with-current-buffer (generate-new-buffer "wrt-view")
          (delay-mode-hooks (funcall mode))
          (setq buffer-read-only t)
          (let ((inhibit-read-only t)) (insert "a view"))
          (should (buffer-modified-p))
          (should-not (warm-restart-unsaved-p)))
        (should-not (plist-get (romacs-checkpoint-now) :file))))))

(ert-deftest warm-restart-typed-a-view-in-a-plain-mode-says-so ()
  (warm-restart-typed-tests--with
    (cl-letf (((symbol-function 'romacs-agent-display) #'ignore)
              ((symbol-function 'romacs-agent-rows-details) #'ignore))
      (with-temp-buffer
        (insert (propertize "Read a file" 'romacs-agent-log-full '(nil . "its output") 'romacs-agent-log-tool "Read"))
        (goto-char (point-min))
        (romacs-agent-log-open)))
    (with-current-buffer "*agent output*"
      (should (and buffer-read-only (buffer-modified-p) (eq major-mode 'fundamental-mode)))
      (should-not (warm-restart-unsaved-p)))))

(provide 'warm-restart-typed-tests)
;;; warm-restart-typed-tests.el ends here
