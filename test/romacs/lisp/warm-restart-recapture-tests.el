;;; warm-restart-recapture-tests.el --- Restart before visiting a restored buffer -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'warm-restart)

(defvar warm-restart-recapture-tests--note nil)
(define-minor-mode warm-restart-recapture-tests-mode "A package's mode, with a desktop handler.")

(ert-deftest warm-restart-recaptures-pending-modes-with-current-text ()
  (let* ((name (generate-new-buffer-name "wr-unvisited"))
         (buffers (make-hash-table :test #'equal))
         (warm-restart-directory (make-temp-file "wr-repeat-" t))
         (desktop-minor-mode-handlers
          (cons (cons 'warm-restart-recapture-tests-mode (lambda (_) (warm-restart-recapture-tests-mode 1)))
                desktop-minor-mode-handlers))
         (record (list :strategy 'text :name name :id "hidden" :blob 0 :point 1
                       :directory default-directory :mode 'emacs-lisp-mode
                       :minor-modes '(warm-restart-recapture-tests-mode)
                       :locals '((desktop-locals-to-save warm-restart-recapture-tests--note)
                                 (warm-restart-recapture-tests--note . "its package's")))))
    (unwind-protect
        (progn
          (let ((warm-restart--defer t))
            (should-not (warm-restart--restore-one record ["abc"] buffers)))
          (with-current-buffer (gethash "hidden" buffers)
            (should warm-restart--deferred)
            (goto-char (point-max))
            (insert "d")
            (let ((image (warm-restart-write)))
              (should warm-restart--deferred)
              (kill-buffer (current-buffer))
              (warm-restart-restore-image image)))
          (with-current-buffer name
            (should (eq major-mode 'emacs-lisp-mode))
            (should warm-restart-recapture-tests-mode)
            (should (equal warm-restart-recapture-tests--note "its package's"))
            (should (equal (buffer-string) "abcd"))
            (should (= (point) 5))))
      (when-let* ((buffer (get-buffer name)))
        (warm-restart--wake buffer)
        (kill-buffer buffer))
      (delete-directory warm-restart-directory t))))

;;; warm-restart-recapture-tests.el ends here
