;;; romacs-debug-header-tests.el --- Debugger explanations  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'debug)
(require 'romacs-debug-explain)

(defun romacs-debug-header-tests--setup (reason source)
  "Enter debugger mode for REASON from SOURCE with the caller as frame zero."
  (let ((debugger-old-buffer source)
        (debugger-args (append reason '(:backtrace-base romacs-debug-header-tests--setup))))
    (debugger-mode)
    (debugger-setup-buffer debugger-args)))

(defun romacs-debug-header-tests--caller (reason source)
  (romacs-debug-header-tests--setup reason source))

(ert-deftest romacs-debug-header-original-context-and-frames ()
  (let ((source (current-buffer))
        (err '(wrong-number-of-arguments (2 . 2) 1))
        calls)
    (with-temp-buffer
      (cl-letf (((symbol-function 'romacs-debug-explain)
                 (lambda (error-data &optional callee _args)
                   (push (list (current-buffer) error-data callee) calls)
                   '(:cause "Two arguments required." :next "Supply both."
                     :guide "hidden"))))
        (romacs-debug-header-tests--caller (list 'error err) source)
        (goto-char (point-min))
        (forward-line)
        (should (looking-at "  Two arguments required\\.\n  Next: Supply both\\.\n"))
        (should-not (backtrace-get-index))
        (backtrace-forward-frame)
        (should (eq 0 (backtrace-get-index)))
        (backtrace-forward-frame)
        (should (eq 1 (backtrace-get-index)))
        (backtrace-backward-frame)
        (should (eq 0 (backtrace-get-index)))
        (backtrace-revert)
        (should (eq 0 (backtrace-get-index)))
        (should (string-search "Supply both." (buffer-string)))
        (should (equal calls (list (list source err 'romacs-debug-header-tests--caller))))))))

(ert-deftest romacs-debug-header-first-nonsignal ()
  (let ((signal-frame (backtrace-make-frame :fun 'signal))
        (named (backtrace-make-frame :fun 'example))
        (anonymous (backtrace-make-frame :fun '(lambda () nil))))
    (should (eq (romacs-debug-header--frame (list signal-frame named)) named))
    (should-not (romacs-debug-header--frame (list signal-frame anonymous named)))
    (should-not (romacs-debug-header--frame nil))))

(ert-deftest romacs-debug-header-fallback ()
  (let (calls)
    (cl-letf (((symbol-function 'romacs-debug-explain)
               (lambda (err &optional _callee _args)
                 (push err calls)
                 (when (eq (car err) 'error) (error "Unavailable")))))
      (dolist (reason '((error (void-variable x)) (error (error "oops")) (debug)))
        (with-temp-buffer
          (romacs-debug-header-tests--caller reason (current-buffer))
          (goto-char (point-min))
          (forward-line)
          (should (eq 0 (backtrace-get-index)))))
      (should (equal calls '((error "oops") (void-variable x)))))))

(provide 'romacs-debug-header-tests)
;;; romacs-debug-header-tests.el ends here
