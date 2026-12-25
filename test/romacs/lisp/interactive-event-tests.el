;;; interactive-event-tests.el --- Interactive specs given a mouse event  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)

(defun interactive-event-tests--click (window)
  "Run a command whose spec is \"@e\" with a click in WINDOW.
Its event, window and buffer, and the window its leaving hook ran in."
  (let* ((event (list 'mouse-3 (list window 1 '(0 . 0) 0)))
         left
         (mouse-leave-buffer-hook (list (lambda () (setq left (selected-window))))))
    (append (call-interactively
             (lambda (event) (interactive "@e") (list event (selected-window) (current-buffer)))
             nil (vector event))
            (list left))))

(ert-deftest interactive-event-at-selects-the-clicked-window ()
  (save-window-excursion
    (delete-other-windows)
    (let ((here (selected-window)) (other (split-window)))
      (with-temp-buffer
        (set-window-buffer other (current-buffer))
        (should (equal (cdr (interactive-event-tests--click other))
                       (list other (current-buffer) here)))
        (should (eq (selected-window) other))))))

(ert-deftest interactive-event-at-refuses-an-idle-minibuffer ()
  (let ((here (selected-window)))
    (should (equal (should-error (interactive-event-tests--click (minibuffer-window)))
                   '(error "Attempt to select inactive minibuffer window")))
    (should (eq (selected-window) here))))

;;; interactive-event-tests.el ends here
