;;; romacs-hover-tests.el --- Help for what the pointer is over  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-hover)
(require 'tooltip)
(require 'ansi-osc)

(defmacro romacs-hover-tests--with (text &rest body)
  "BODY in a window on a buffer of TEXT, with no command run yet.
\(look POS) has the pointer come to POS; `shown' is what was shown since,
newest first, nil for a help hidden."
  (declare (indent 1))
  `(let ((shown nil) (romacs-hover--found nil) (tooltip-previous-message nil) (tooltip-help-message nil))
     (with-temp-buffer
       (save-window-excursion
         (set-window-buffer nil (current-buffer))
         (insert ,text)
         (let ((show-help-function (lambda (help) (push help shown))))
           (cl-letf (((symbol-function 'posn-at-x-y)
                      (lambda (x _y &rest _) (list (selected-window) x '(0 . 0) 0 nil x))))
             (cl-flet ((look (pos) (setq shown nil) (romacs--pointer-look `(,(selected-frame) ,pos . 0))))
               (unwind-protect (progn ,@body)
                 (romacs-hover-forget)))))))))

(defun romacs-hover-tests--logged (text)
  "Whether *Messages* says TEXT."
  (with-current-buffer "*Messages*" (save-excursion (goto-char (point-min)) (search-forward text nil t))))

(ert-deftest romacs-hover-a-help-function-may-not-read-keys ()
  (romacs-hover-tests--with (propertize "ask" 'help-echo (lambda (&rest _) (format "%s" (read-event))))
    (let ((unread-command-events (list ?a)))
      ;; The key is there once the function runs, not before.
      (cl-letf (((symbol-function 'input-pending-p) #'ignore))
        (look 1))
      (should (equal unread-command-events (list ?a)))
      (should-not (car shown)))))

(ert-deftest romacs-hover-a-look-overtaken-in-its-function-shows-nothing ()
  (dolist (overtake (list (lambda () (run-hooks 'pre-command-hook))
                          (lambda () (set-window-buffer nil (get-buffer-create " *romacs-hover-other*")))
                          (lambda () (with-current-buffer (window-buffer) (let ((inhibit-read-only t)) (erase-buffer) (insert "other"))))))
    (romacs-hover-tests--with (propertize "text" 'help-echo (lambda (&rest _) (funcall overtake) "Old"))
      (look 2)
      (should-not (member "Old" shown))
      (should-not romacs-hover--found)))
  (kill-buffer " *romacs-hover-other*"))

(ert-deftest romacs-hover-the-mode-line-default-takes-its-window ()
  (romacs-hover-tests--with "text"
    (let ((mode-line-default-help-echo (lambda (window) (format "Mode line of %s" (eq window (selected-window))))))
      (cl-letf (((symbol-function 'posn-at-x-y) (lambda (&rest _) (list (selected-window) 'mode-line '(0 . 0) 0)))
                ((symbol-function 'romacs--band-string-at) (lambda (_) (cons "name" 1))))
        (look 1)
        (should (equal (car shown) "Mode line of t"))
        ;; The next character's is the same help.
        (should-not (look 2))))))

(ert-deftest romacs-hover-another-windows-overlay-parts-no-text ()
  (romacs-hover-tests--with (propertize "one help" 'help-echo "Help")
    (let ((other (split-window)))
      (overlay-put (make-overlay 3 5) 'window other)
      (overlay-put (car (overlays-at 3)) 'help-echo "Other")
      (look 1)
      (should (equal (car shown) "Help"))
      (dolist (pos '(3 4 7)) (should-not (look pos))))))

(ert-deftest romacs-hover-adjacent-links-show-their-own ()
  (romacs-hover-tests--with "\e]8;;https://one.example\e\\one\e]8;;\e\\\e]8;;https://two.example\e\\two\e]8;;\e\\"
    (ansi-osc-apply-on-region (point-min) (point-max))
    (should (equal (buffer-string) "onetwo"))
    (look 2)
    (should (string-search "one.example" (car shown)))
    (look 5)
    (should (string-search "two.example" (car shown)))))

(ert-deftest romacs-hover-help-comes-back-with-the-next-motion ()
  (romacs-hover-tests--with (propertize "text" 'help-echo "Help")
    (dolist (gone (list (lambda () (run-hooks 'pre-command-hook))
                        (lambda () (run-hook-with-args 'window-scroll-functions (selected-window) 1))
                        (lambda () (run-hook-with-args 'window-state-change-hook))))
      (look 1)
      (should (equal (car shown) "Help"))
      (should-not (look 2))
      (setq shown nil)
      (funcall gone)
      (should (equal shown '(nil)))
      (should-not (memq 'romacs-hover-forget pre-command-hook))
      (should (look 2))
      (should (equal (car shown) "Help"))
      (romacs-hover-forget))))

(ert-deftest romacs-hover-an-error-is-told-and-forgotten ()
  (romacs-hover-tests--with (propertize "text" 'help-echo "Help")
    (let ((show-help-function (lambda (help) (when help (error "Broken handler")))))
      (should (look 1)))
    (should (romacs-hover-tests--logged "Broken handler"))
    (look 2)
    (should (equal (car shown) "Help"))
    (romacs-hover-forget)
    (cl-letf (((symbol-function 'posn-at-x-y) (lambda (&rest _) (error "Broken look"))))
      (should (look 1)))
    (should (romacs-hover-tests--logged "Broken look"))))

(ert-deftest romacs-hover-a-tip-that-fails-leaves-nothing-behind ()
  (romacs-hover-tests--with (propertize "text" 'help-echo "Help")
    (let ((tooltip-functions (list (lambda (_) (error "Broken tip")))) (show-help-function #'tooltip-show-help))
      (look 1)
      (should tooltip-timeout-id)
      (should-error (tooltip-timeout nil))
      (should-not tooltip-timeout-id)
      (look 2)
      (should tooltip-timeout-id)
      ;; Nor does a tip that shows leave its timer's id.
      (let ((tooltip-functions nil)) (tooltip-timeout nil))
      (should-not tooltip-timeout-id))))

(ert-deftest romacs-hover-leaving-keeps-a-newer-message ()
  (romacs-hover-tests--with (propertize "text" 'help-echo "Help")
    (let ((show-help-function #'tooltip-show-help-non-mode) (now "Old"))
      (cl-letf (((symbol-function 'current-message) (lambda () now))
                ((symbol-function 'message) (lambda (format &rest args) (setq now (and format (apply #'format format args))))))
        (look 1)
        (should (equal now "Help"))
        (look nil)
        (should (equal now "Old"))
        (look 1)
        (message "%s" "New error")
        (look nil)
        (should (equal now "New error"))
        ;; Nor does the next help bring the old one back.
        (look 1)
        (look nil)
        (should (equal now "New error"))))))

(provide 'romacs-hover-tests)
;;; romacs-hover-tests.el ends here
