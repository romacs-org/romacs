;;; romacs-frame-tests.el --- Frame geometry and monitors  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-frame)
(require 'which-key)

(ert-deftest romacs-frame-scroll-bar-dimensions ()
  (let ((child (romacs--create-frame `((parent-frame . ,(selected-frame))))))
    (unwind-protect
        (progn
          (should (= (frame-scroll-bar-width) (window-scroll-bar-width) 0))
          (should (= (frame-scroll-bar-height) (window-scroll-bar-height) 0))
          (dolist (query '(frame-scroll-bar-width frame-scroll-bar-height))
            (should (zerop (funcall query nil)))
            (should (zerop (funcall query child)))
            (should (equal (should-error (funcall query 1))
                           '(wrong-type-argument framep 1)))))
      (delete-frame child t))
    (should (zerop (frame-scroll-bar-width child)))
    (should (zerop (frame-scroll-bar-height child)))))

(ert-deftest romacs-frame-which-key-prefix-side-window ()
  (let ((which-key-popup-type 'side-window)
        (which-key-side-window-location 'bottom)
        (which-key-allow-imprecise-window-fit t)
        (which-key-this-command-keys-function (lambda () (kbd "C-x")))
        (this-command nil))
    (unwind-protect
        (progn
          (which-key--update)
          (let ((window (get-buffer-window which-key--buffer)))
            (should (window-live-p window))
            (should (eq (window-parameter window 'window-side) 'bottom))
            (should (> (buffer-size which-key--buffer) 0))))
      (which-key--hide-popup))))

(ert-deftest romacs-frame-monitor-membership-before-and-after-surface-enter ()
  "A root and its child stay together, even before the first surface enter."
  (let* ((root (selected-frame))
         (child (romacs--create-frame `((parent-frame . ,root) (width . 20) (height . 3))))
         (first '("one" (0 0 1280 720) nil))
         (second '("two" (1280 0 1280 720) nil))
         (report (list first second)))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs--native-monitors) (lambda () report)))
          (dolist (name '("one" "two"))
            (let* ((outputs (display-monitor-attributes-list))
                   (frames (mapcan (lambda (m) (copy-sequence (alist-get 'frames m))) outputs)))
              (dolist (frame (list root child))
                (should (= (cl-count frame frames) 1))
                (should (equal (alist-get 'name (frame-monitor-attributes frame)) name))))
            (setq report (list first (list "two" (cadr second) (list (frame-id root)))))))
      (delete-frame child t))))

;;; romacs-frame-tests.el ends here
