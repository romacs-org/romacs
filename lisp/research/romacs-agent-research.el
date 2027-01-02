;;; romacs-agent-research.el --- Project research off the main VM  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Human commands and harness calls send the same request.  Only the worker
;; resolves the project and opens the store.  A cancelled writer can already
;; have published a record, so a retry must be safe.

;;; Code:

(require 'isolate)
(require 'xdg)

(defun romacs-agent-research--root ()
  "Return the root directory for project research journals."
  (expand-file-name "romacs/agents/research" (xdg-state-home)))

(defun romacs-agent-research-submit (cwd session harness request callback &optional view-project)
  "Submit REQUEST for SESSION and HARNESS in CWD to a pooled worker.
VIEW-PROJECT pins an open view, or t requests its initial binding.
Call CALLBACK with (RESULT FAILURE), a result plist or a failure string.
Return a function that cancels any outstanding request and its callback."
  (let* ((root (romacs-agent-research--root))
         (isolate-boot (if (eq isolate-boot 'bare) 'source isolate-boot))
         (future (isolate-spawn 'romacs-agent-research-run root cwd session harness request view-project
                                :require '(romacs-agent-research-search))))
    (isolate-on-done
     future
     (lambda (done)
       (let (result failure)
         (condition-case err
             (setq result (thaw (isolate-await done)))
           ((error quit) (setq failure (error-message-string err))))
         (when callback (funcall callback result failure)))))
    (lambda ()
      (setq callback nil)
      (unless (isolate-future-done-p future)
        (isolate-future-cancel future)))))

(provide 'romacs-agent-research)
;;; romacs-agent-research.el ends here
