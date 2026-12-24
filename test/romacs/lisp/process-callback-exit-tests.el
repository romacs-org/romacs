;;; process-callback-exit-tests.el --- State a callback's early exit leaves  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)

(defun process-callback-exit-tests--outcome (start leave)
  "How the wait for what START starts to call LEAVE ends, then `deactivate-mark'."
  (with-temp-buffer
    (setq deactivate-mark nil)
    (let ((started (funcall start leave)))
      (unwind-protect
          (list (catch 'process-callback-exit
                  (with-timeout (10 'waited)
                    (while t (accept-process-output nil 0.05))))
                deactivate-mark)
        (if (processp started) (delete-process started) (cancel-timer started))))))

(ert-deftest process-callback-exit-keeps-the-mark-active ()
  "A filter, sentinel or timer that throws past the wait restores
`deactivate-mark' where the wait was, and nowhere else."
  (let ((starts (list (lambda (leave) (make-process :name "exit" :command '("echo" "x") :noquery t
                                                    :filter leave :sentinel #'ignore))
                      (lambda (leave) (make-process :name "exit" :command '("true") :noquery t
                                                    :filter #'ignore :sentinel leave))
                      (lambda (leave) (run-at-time 0 nil leave))))
        (edit (lambda (&rest _) (insert "x") (setq deactivate-mark t) (throw 'process-callback-exit 'left)))
        (other (generate-new-buffer " *other*")))
    (unwind-protect
        (dolist (start starts)
          (should (equal (process-callback-exit-tests--outcome start edit) '(left nil)))
          (with-current-buffer other (setq deactivate-mark nil))
          (process-callback-exit-tests--outcome
           start (lambda (&rest _) (kill-buffer) (set-buffer other) (funcall edit)))
          (should (buffer-local-value 'deactivate-mark other)))
      (kill-buffer other))))

(ert-deftest process-callback-exit-leaves-output-read-only ()
  "The default sentinel notes the exit in a read-only buffer, which stays
read-only when a change hook signals."
  (dolist (hook (list #'ignore (lambda (&rest _) (error "Hook"))))
    (with-temp-buffer
      (setq buffer-read-only t)
      (add-hook 'before-change-functions hook nil t)
      (let ((process (make-process :name "exit" :buffer (current-buffer) :command '("true") :noquery t))
            ;; Batch would exit for the error reported.
            (command-error-function #'ignore) (process-error-pause-time 0))
        (while (process-live-p process) (accept-process-output process 0.05))
        (accept-process-output nil 0.05))
      (should buffer-read-only)
      (should (eq (eq hook #'ignore) (and (string-search "finished" (buffer-string)) t))))))

(ert-deftest process-callback-exit-note-writes-no-other-read-only-buffer ()
  "A change hook the default sentinel's note runs is held to other buffers' protection."
  (with-temp-buffer
    (let ((other (current-buffer)) (command-error-function #'ignore) (process-error-pause-time 0))
      (setq buffer-read-only t)
      (with-temp-buffer
        (add-hook 'after-change-functions
                  (lambda (&rest _) (with-current-buffer other (insert "copied"))) nil t)
        (let ((process (make-process :name "exit" :buffer (current-buffer) :command '("true") :noquery t)))
          (while (process-live-p process) (accept-process-output process 0.05))
          (accept-process-output nil 0.05))
        (should (> (buffer-size) 0)))
      (should (= (buffer-size) 0)))))

(provide 'process-callback-exit-tests)
;;; process-callback-exit-tests.el ends here
