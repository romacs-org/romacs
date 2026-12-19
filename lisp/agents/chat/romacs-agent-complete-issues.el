;;; romacs-agent-complete-issues.el --- GitHub references in agent drafts  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Only accepting the fetch or refresh action contacts GitHub.  The
;; query stays in the composer, even for an empty result or failed fetch.

;;; Code:

(require 'json)

(defun romacs-agent-complete-issues--rows (output)
  "Read completion rows from the GitHub CLI buffer OUTPUT."
  (with-current-buffer output
    (goto-char (point-min))
    (mapcar (lambda (item)
              (list (format "#%d" (gethash "number" item))
                    (concat (if (gethash "pull_request" item) "PR · " "Issue · ")
                            (replace-regexp-in-string "[[:cntrl:]]+" " " (gethash "title" item)))))
            (json-parse-buffer :null-object nil :false-object nil))))

(defun romacs-agent-complete-issues--finish (finish output success)
  (unwind-protect
      (if (not success)
          (funcall finish nil "GitHub fetch failed. Check gh authentication and repository remotes.")
        (condition-case err
            (funcall finish (romacs-agent-complete-issues--rows output) nil)
          (error (funcall finish nil (format "Invalid GitHub response: %s" (error-message-string err))))))
    (when (buffer-live-p output) (kill-buffer output))))

(defun romacs-agent-complete-issues-start (directory finish)
  "Fetch open GitHub items in DIRECTORY and call FINISH with rows and any failure."
  (let ((default-directory (file-name-as-directory directory))
        (output (generate-new-buffer " *agent-github*")))
    (condition-case err
        (make-process
         :name "agent-github" :buffer output :connection-type 'pipe :noquery t
         :command '("gh" "api" "repos/{owner}/{repo}/issues?state=open&per_page=100"
                    "--jq" "map({number,title,pull_request:(.pull_request != null)})")
         :sentinel
         (lambda (process _event)
           (unless (process-live-p process)
             (romacs-agent-complete-issues--finish finish output (zerop (process-exit-status process))))))
      (error
       (kill-buffer output)
       (funcall finish nil (format "Cannot start gh: %s" (error-message-string err)))))))

(provide 'romacs-agent-complete-issues)
;;; romacs-agent-complete-issues.el ends here
