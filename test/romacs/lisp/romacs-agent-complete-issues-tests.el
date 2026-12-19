;;; romacs-agent-complete-issues-tests.el --- GitHub draft references  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-complete-issues)

(ert-deftest romacs-agent-complete-issues-explicit-local-search ()
  (with-temp-buffer
    (let ((session (romacs-agent--make :cwd "/project/"))
          (composer (current-buffer))
          requests refreshed)
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest args) (push (cons default-directory args) requests)))
                ((symbol-function 'romacs-agent-complete-refresh)
                 (lambda () (setq refreshed (current-buffer)))))
        (insert "Review #private")
        (let ((row (car (romacs-agent-complete-issues session "private"))))
          (should (equal (car row) "#fetch"))
          (should-not requests)
          (funcall (nth 2 row) session 8 (point)))
        (should (equal (mapcar #'car requests) '("/project/")))
        (let* ((args (cdar requests))
               (output (plist-get args :buffer)))
          (should-not (string-match-p "private" (prin1-to-string (plist-get args :command))))
          (should-not (romacs-agent-complete-issues session ""))
          (with-current-buffer output
            (insert "[{\"number\":23,\"title\":\"Fix\\nlayout\",\"pull_request\":true},"
                    "{\"number\":5,\"title\":\"Broken\",\"pull_request\":false}]"))
          (romacs-agent-complete-issues--finish composer "/project/" output t)
          (should-not (buffer-live-p output)))
        (should (eq refreshed composer))
        (let ((rows (romacs-agent-complete-issues session "")))
          (should (equal (car rows) '("#23" "PR · Fix layout")))
          (should (equal (cadr rows) '("#5" "Issue · Broken")))
          (should (equal (car (nth 2 rows)) "#refresh")))
        (setf (romacs-agent-cwd session) "/elsewhere/")
        (should (equal (mapcar #'car (romacs-agent-complete-issues session "")) '("#fetch")))
        (should (equal (buffer-string) "Review #private"))
        (should (= (length requests) 1))))))

(ert-deftest romacs-agent-complete-issues-failure-retains-results ()
  (with-temp-buffer
    (let ((output (generate-new-buffer " *issue-failure*"))
          (session (romacs-agent--make :cwd "/project/")))
      (setq romacs-agent-complete-issues--cache '("/project/" ("#4" "Issue · Local"))
            romacs-agent-complete-issues--pending output)
      (cl-letf (((symbol-function 'romacs-agent-complete-refresh) #'ignore))
        (romacs-agent-complete-issues--finish (current-buffer) "/project/" output nil))
      (should-not (buffer-live-p output))
      (should (equal (mapcar #'car (romacs-agent-complete-issues session "")) '("#4" "#refresh"))))))

(provide 'romacs-agent-complete-issues-tests)
;;; romacs-agent-complete-issues-tests.el ends here
