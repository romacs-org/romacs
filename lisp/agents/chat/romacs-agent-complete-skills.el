;;; romacs-agent-complete-skills.el --- Complete enabled harness skills -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Probe the local session's harness asynchronously for enabled skills,
;; cache results per composer buffer, and refresh completion when they arrive.

;;; Code:

(require 'romacs-agent-providers)

(defun romacs-agent-complete-skills-start (session finish)
  "Probe SESSION's enabled skills and call FINISH with rows and any failure."
  (condition-case err
      (if-let* ((cwd (romacs-agent-cwd session))
                ((not (file-remote-p cwd)))
                (probe (romacs-agent--harness-get session :skills-probe))
                (instance (copy-sequence (romacs-agent--instance (romacs-agent-provider session)
                                                                  (romacs-agent-harness session)))))
          (progn
            (romacs-agent--check-session-config session)
            (setf (plist-get instance :config-dir) (romacs-agent-config-dir session))
            (romacs-agent--probe-process
             instance (funcall probe instance cwd)
             (lambda (outcome)
               (pcase outcome
                 (`(:skills ,skills)
                  (funcall finish (mapcar (lambda (skill) (list (concat "$" (car skill)) (cdr skill)))
                                          skills) nil))
                 (`(:error ,why)
                  (funcall finish nil (format "Agent skill discovery failed: %s" why)))))))
        (funcall finish nil nil))
    (error (funcall finish nil (error-message-string err)))))

(provide 'romacs-agent-complete-skills)
;;; romacs-agent-complete-skills.el ends here
