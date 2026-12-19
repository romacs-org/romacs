;;; romacs-agent-complete-skills.el --- Complete enabled harness skills -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Probe the local session's harness asynchronously for enabled skills,
;; cache results per composer buffer, and refresh completion when they arrive.

;;; Code:

(require 'romacs-agent-providers)
(require 'romacs-agent-drivers)

(declare-function romacs-agent-complete-refresh "romacs-agent-complete" ())

(defvar-local romacs-agent-complete-skills--cache nil
  "Current composer's (KEY EXPIRY ROWS).  Nil expiry means pending.")

(defun romacs-agent-complete-skills--finish (buffer cache outcome)
  "Keep OUTCOME only while BUFFER still wants the probe for CACHE."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (eq cache romacs-agent-complete-skills--cache)
        (pcase outcome
          (`(:skills ,skills)
           (setf (nth 1 cache) (+ (float-time) 300)
                 (nth 2 cache) (mapcar (lambda (skill) (list (concat "$" (car skill)) (cdr skill)))
                                       skills))
           (romacs-agent-complete-refresh))
          (`(:error ,why)
           (setf (nth 1 cache) (+ (float-time) 30))
           (message "Agent skill discovery failed: %s" why)))))))

(defun romacs-agent-complete-skills--start (session probe cache)
  "Ask SESSION's harness for skills using PROBE, to fill CACHE."
  (let* ((buffer (current-buffer))
         (finish (lambda (outcome) (romacs-agent-complete-skills--finish buffer cache outcome))))
    (condition-case err
        (let ((instance (copy-sequence (romacs-agent--instance (romacs-agent-provider session)
                                                               (romacs-agent-harness session)))))
          (romacs-agent--check-session-config session)
          (setf (plist-get instance :config-dir) (romacs-agent-config-dir session))
          (romacs-agent--probe-process instance (funcall probe instance (romacs-agent-cwd session)) finish))
      (error (funcall finish (list :error (error-message-string err)))))))

(defun romacs-agent-complete-skills (session _query)
  "Return enabled skills for SESSION.  The composer filters by QUERY."
  (when-let* ((cwd (romacs-agent-cwd session))
              ((not (file-remote-p cwd)))
              (probe (romacs-agent--harness-get session :skills-probe)))
    (let ((key (list (romacs-agent-harness session) (romacs-agent-provider session)
                     (romacs-agent-config-dir session) cwd))
          (cache romacs-agent-complete-skills--cache))
      (unless (equal key (car cache)) (setq cache nil))
      (when (or (null cache) (and (cadr cache) (>= (float-time) (cadr cache))))
        (setq romacs-agent-complete-skills--cache (list key nil (nth 2 cache)))
        (romacs-agent-complete-skills--start session probe romacs-agent-complete-skills--cache))
      (nth 2 romacs-agent-complete-skills--cache))))

(provide 'romacs-agent-complete-skills)
;;; romacs-agent-complete-skills.el ends here
