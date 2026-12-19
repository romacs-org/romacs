;;; romacs-agent-complete-issues-tests.el --- GitHub draft references  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-complete-discovery)

(defun romacs-agent-complete-issues-tests--exit (args status)
  (cl-letf (((symbol-function 'process-live-p) (lambda (_) nil))
            ((symbol-function 'process-exit-status) (lambda (_) status)))
    (funcall (plist-get args :sentinel) 'gh "finished")))

(ert-deftest romacs-agent-complete-issues-explicit-local-search ()
  (with-temp-buffer
    (let* ((session (romacs-agent--make :cwd "/project/"))
           requests refreshed
           (state (romacs-agent-complete-state-create (lambda () (setq refreshed t)))))
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest args) (push (cons default-directory args) requests))))
        (let ((row (car (romacs-agent-complete-discover session ?# "fetch" state))))
          (should (equal (car row) "#fetch"))
          (should-not requests)
          (should (eq (nth 2 row) 'fetch))
          (romacs-agent-complete-fetch session state)
          (should (romacs-agent-complete-pending-p state ?#))
          (romacs-agent-complete-fetch session state))
        (should (equal (mapcar #'car requests) '("/project/")))
        (let* ((args (cdar requests))
               (output (plist-get args :buffer)))
          (should-not (string-match-p "#fetch" (prin1-to-string (plist-get args :command))))
          (should-not (romacs-agent-complete-discover session ?# "" state))
          (with-current-buffer output
            (insert "[{\"number\":23,\"title\":\"Fix\\nlayout\",\"pull_request\":true},"
                    "{\"number\":5,\"title\":\"Broken\",\"pull_request\":false}]"))
          (romacs-agent-complete-issues-tests--exit args 0)
          (should-not (buffer-live-p output)))
        (should refreshed)
        (let ((rows (romacs-agent-complete-discover session ?# "" state)))
          (should (equal (car rows) '("#23" "PR · Fix layout")))
          (should (equal (cadr rows) '("#5" "Issue · Broken")))
          (should (equal (car (nth 2 rows)) "#refresh")))
        (setf (romacs-agent-cwd session) "/elsewhere/")
        (should (equal (mapcar #'car (romacs-agent-complete-discover session ?# "" state)) '("#fetch")))
        (should (= (length requests) 1))))))

(ert-deftest romacs-agent-complete-issues-failure-retains-results ()
  (let ((session (romacs-agent--make :cwd "/project/"))
        (state (romacs-agent-complete-state-create))
        args output)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest params) (setq args params output (plist-get args :buffer)))))
      (romacs-agent-complete-fetch session state)
      (with-current-buffer output (insert "[{\"number\":4,\"title\":\"Local\"}]"))
      (romacs-agent-complete-issues-tests--exit args 0)
      (romacs-agent-complete-fetch session state)
      (romacs-agent-complete-issues-tests--exit args 1)
      (should-not (buffer-live-p output))
      (should (romacs-agent-complete-error state ?#))
      (should (equal (mapcar #'car (romacs-agent-complete-discover session ?# "" state))
                     '("#4" "#refresh"))))))

(ert-deftest romacs-agent-complete-issues-dispose ()
  (let* ((session (romacs-agent--make :cwd temporary-file-directory))
         refreshed
         (state (romacs-agent-complete-state-create (lambda () (setq refreshed t))))
         (spawn (symbol-function 'make-process))
         output process)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args)
                 (setq output (plist-get args :buffer))
                 (setf (plist-get args :command) '("sleep" "10"))
                 (setq process (apply spawn args)))))
      (unwind-protect
          (progn
            (romacs-agent-complete-fetch session state)
            (should (process-live-p process))
            (should (buffer-live-p output)))
        (romacs-agent-complete-dispose state))
      (should-not (process-live-p process))
      (should-not (buffer-live-p output))
      (should-not refreshed))))

(provide 'romacs-agent-complete-issues-tests)
;;; romacs-agent-complete-issues-tests.el ends here
