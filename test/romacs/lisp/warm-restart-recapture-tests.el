;;; warm-restart-recapture-tests.el --- Restart before visiting a restored buffer -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'warm-restart)

(ert-deftest warm-restart-recaptures-pending-modes-with-current-text ()
  (let* ((name (generate-new-buffer-name "wr-unvisited"))
         (buffers (make-hash-table :test #'equal))
         (warm-restart-directory (make-temp-file "wr-repeat-" t))
         (desktop-locals-to-save '(fill-column))
         (record (list :strategy 'text :name name :id "hidden" :blob 0 :point 1
                       :directory default-directory :mode 'emacs-lisp-mode :library "elisp-mode"
                       :minor-modes '(auto-fill-mode) :locals '((fill-column . 51)))))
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
            (should auto-fill-function)
            (should (= fill-column 51))
            (should (equal (buffer-string) "abcd"))
            (should (= (point) 5))))
      (when-let* ((buffer (get-buffer name)))
        (warm-restart--wake buffer)
        (kill-buffer buffer))
      (delete-directory warm-restart-directory t))))

;;; warm-restart-recapture-tests.el ends here
