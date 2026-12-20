;;; mouse-tracking-tests.el --- Mouse tracking through the key reader  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'evil)

(ert-deftest mouse-tracking-restores-outer-mode-on-error ()
  (let ((track-mouse 'dragging))
    (should (eq (track-mouse track-mouse) t))
    (should-error (track-mouse
                    (setq track-mouse 'drag-source)
                    (error "Interrupted drag")))
    (should (eq track-mouse 'dragging))))

(ert-deftest mouse-tracking-release-outside-ends-press ()
  (let ((romacs--pointer-pressed nil)
        (romacs--pointer-last nil)
        (double-click-fuzz 10))
    (let* ((down (romacs--pointer-event '(romacs-pointer nil down-mouse-1 1 1 1)))
           (up '(romacs-pointer nil mouse-1 -1 -1 1))
           (drag (romacs--pointer-event up))
           (unread-command-events (list drag ?x)))
      (should (eq (car down) 'down-mouse-1))
      (should (eq (car drag) 'drag-mouse-1))
      (should (equal (event-start drag) (event-start down)))
      (should-not (posn-point (event-end drag)))
      (should (equal (track-mouse (read-key)) drag))
      (should (equal unread-command-events '(?x)))
      (should-not (romacs--pointer-event up)))))

(ert-deftest mouse-tracking-evil-click-and-drag ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "abcdefghijklm\n")
      (goto-char 1)
      (evil-local-mode 1)
      (evil-normal-state)
      (let* ((start (list (selected-window) 3 '(16 . 5) 100))
             (end (list (selected-window) 8 '(56 . 5) 110))
             (down (list 'down-mouse-1 start))
             (up (list 'mouse-1 start))
             (command (key-binding [down-mouse-1]))
             (unread-command-events (list up ?x)))
        (should (eq command 'evil-mouse-drag-region))
        (funcall command down)
        (should (= (point) 3))
        (should (evil-normal-state-p))
        (should (equal (read-event) up))
        (setq unread-command-events (list (list 'mouse-movement end)
                                          (list 'drag-mouse-1 start end 1) ?x))
        (funcall command down)
        (should (evil-visual-state-p))
        (should (equal (list (mark) (point)) '(3 8)))
        (should-not track-mouse)
        (should (equal unread-command-events '(?x)))))))

;;; mouse-tracking-tests.el ends here
