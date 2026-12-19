;;; romacs-agent-complete-issues.el --- GitHub references in agent drafts  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Only accepting the fetch or refresh action contacts GitHub.  The
;; query stays in the composer, even for an empty result or failed fetch.

;;; Code:

(require 'romacs-agent-core)

(declare-function romacs-agent-complete-refresh "romacs-agent-complete" ())

(defvar-local romacs-agent-complete-issues--cache nil
  "Pair of session directory and open issue rows in this composer.")

(defvar-local romacs-agent-complete-issues--pending nil
  "Buffer collecting GitHub results for this composer.")

(defun romacs-agent-complete-issues--rows (output)
  "Read completion rows from the GitHub CLI buffer OUTPUT."
  (with-current-buffer output
    (goto-char (point-min))
    (mapcar (lambda (item)
              (list (format "#%d" (gethash "number" item))
                    (concat (if (gethash "pull_request" item) "PR · " "Issue · ")
                            (replace-regexp-in-string "[[:cntrl:]]+" " " (gethash "title" item)))))
            (json-parse-buffer :null-object nil :false-object nil))))

(defun romacs-agent-complete-issues--finish (composer directory output success)
  "Publish OUTPUT for DIRECTORY in COMPOSER on SUCCESS, then release it."
  (unwind-protect
      (when (buffer-live-p composer)
        (with-current-buffer composer
          (when (eq output romacs-agent-complete-issues--pending)
            (setq romacs-agent-complete-issues--pending nil)
            (if (not success)
                (message "GitHub fetch failed. Check gh authentication and repository remotes.")
              (condition-case err
                  (let ((rows (romacs-agent-complete-issues--rows output)))
                    (setq romacs-agent-complete-issues--cache (cons directory rows))
                    (unless rows (message "No open GitHub issues or pull requests")))
                (error (message "Invalid GitHub response: %s" (error-message-string err)))))
            (romacs-agent-complete-refresh))))
    (when (buffer-live-p output) (kill-buffer output))))

(defun romacs-agent-complete-issues--fetch (session beg end)
  "Request the latest 100 open issues and pull requests in SESSION for BEG to END."
  (when romacs-agent-complete-issues--pending
    (user-error "Already fetching GitHub issues"))
  (let* ((directory (romacs-agent-cwd session))
         (default-directory (file-name-as-directory directory))
         (composer (current-buffer))
         (output (generate-new-buffer " *agent-github*")))
    (setq romacs-agent-complete-issues--pending output)
    (condition-case err
        (make-process
         :name "agent-github" :buffer output :connection-type 'pipe :noquery t
         :command '("gh" "api" "repos/{owner}/{repo}/issues?state=open&per_page=100"
                    "--jq" "map({number,title,pull_request:(.pull_request != null)})")
         :sentinel
         (lambda (process _event)
           (unless (process-live-p process)
             (romacs-agent-complete-issues--finish
              composer directory output (zerop (process-exit-status process))))))
      (error
       (setq romacs-agent-complete-issues--pending nil)
       (kill-buffer output)
       (user-error "Cannot start gh: %s" (error-message-string err))))
    (delete-region (1+ beg) end)
    (message "Fetching GitHub issues and pull requests...")))

(defun romacs-agent-complete-issues (session _query)
  "Offer GitHub references and an explicit fetch action in SESSION.
The composer filters cached rows locally by number or title."
  (when-let* ((directory (romacs-agent-cwd session))
              ((not (file-remote-p directory))))
    (let ((cache (and (equal directory (car romacs-agent-complete-issues--cache))
                      romacs-agent-complete-issues--cache)))
      (append (cdr cache)
              (unless romacs-agent-complete-issues--pending
                (list (list (if cache "#refresh" "#fetch")
                            "Load open GitHub issues and PRs with gh"
                            #'romacs-agent-complete-issues--fetch)))))))

(provide 'romacs-agent-complete-issues)
;;; romacs-agent-complete-issues.el ends here
