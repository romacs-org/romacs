;;; isearch-tests.el --- Focused tests for isearch.el  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'isearch)

(defmacro isearch-tests--with-long-line (hscroll-mode &rest body)
  "Run BODY in a truncated buffer on a long line under HSCROLL-MODE."
  (declare (indent 1))
  `(with-temp-buffer
     (set-window-buffer nil (current-buffer))
     (setq-local truncate-lines t)
     (setq-local auto-hscroll-mode ,hscroll-mode)
     (let ((pad (* 3 (max (window-body-width) 80))))
       (insert "short\n" (make-string pad ?a) "needle" (make-string pad ?b) "\n"))
     (goto-char (point-min))
     (let ((inhibit-message t)
           (isearch-lazy-count nil)
           (isearch-lazy-highlight nil))
       (unwind-protect
           (progn ,@body)
         (when isearch-mode
           (isearch-done t))))))

(ert-deftest isearch-update-keeps-current-line-auto-hscroll-unsuspended ()
  "Updating Isearch under `current-line' leaves auto-hscroll active."
  (isearch-tests--with-long-line 'current-line
    (let ((noninteractive nil)
          (hscroll-margin 5)
          (hscroll-step 0))
      (redisplay t)
      (isearch-forward nil 1)
      (isearch-process-search-string "needle" "needle")
      (redisplay t)
      (let ((at-needle (window-hscroll))
            (width (window-body-width)))
        (should (> at-needle 0))
        (isearch-process-search-string "z" "z")
        (should (= (window-hscroll) at-needle))
        (let ((hscroll-margin (+ (/ width 2) 5))
              (hscroll-step 5))
          (redisplay t)
          (should (> (window-hscroll) at-needle)))))))

(ert-deftest isearch-update-skips-set-window-hscroll-for-current-line ()
  "Under `current-line', `isearch-update' never calls `set-window-hscroll'."
  (isearch-tests--with-long-line 'current-line
    (let ((calls nil))
      (set-window-hscroll (selected-window) 20)
      (setq isearch-start-hscroll 0)
      (cl-letf* ((orig (symbol-function 'set-window-hscroll))
                 ((symbol-function 'set-window-hscroll)
                  (lambda (win ncol)
                    (push ncol calls)
                    (funcall orig win ncol))))
        (isearch-update))
      (should (null calls))
      (should (= (window-hscroll) 20)))))

(ert-deftest isearch-update-restores-start-hscroll-when-not-current-line ()
  "When `auto-hscroll-mode' is not `current-line', `isearch-update' restores hscroll."
  (dolist (mode '(t nil))
    (isearch-tests--with-long-line mode
      (set-window-hscroll (selected-window) 20)
      (setq isearch-start-hscroll 5)
      (cl-letf (((symbol-function 'pos-visible-in-window-group-p)
                 (lambda (&rest _) '(0 0))))
        (isearch-update))
      (should (= (window-hscroll) 5)))
    (isearch-tests--with-long-line mode
      (set-window-hscroll (selected-window) 20)
      (setq isearch-start-hscroll 5)
      (cl-letf (((symbol-function 'pos-visible-in-window-group-p)
                 (lambda (&rest _) nil)))
        (isearch-update))
      (should (= (window-hscroll) 20)))))

;;; isearch-tests.el ends here
