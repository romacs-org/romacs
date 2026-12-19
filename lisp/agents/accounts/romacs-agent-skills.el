;;; romacs-agent-skills.el --- Discover harness skills per session -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keep discovery off the input path and ignore replies for obsolete contexts.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-providers)
(require 'romacs-agent-drivers)

(cl-defstruct romacs-agent-skills--entry key skills expiry job)

(defvar romacs-agent-skills--sessions (make-hash-table :test #'eq :weakness 'key))

(defvar-local romacs-agent-skills--pending nil
  "Pair of session and pending entry requested by this composer.")

(defun romacs-agent-skills--current (session)
  (when-let* ((entry (gethash session romacs-agent-skills--sessions))
              ((equal (romacs-agent-skills--entry-key entry)
                      (romacs-agent-skill-context session))))
    entry))

(defun romacs-agent-session-skills (session)
  "Return discovered (NAME . DESCRIPTION) pairs for SESSION's current context.
Never start discovery.  Treat the returned list as read-only."
  (when-let* ((entry (romacs-agent-skills--current session)))
    (romacs-agent-skills--entry-skills entry)))

(defun romacs-agent-skills--cancel-job (job)
  (cond ((processp job) (when (process-live-p job) (delete-process job)))
        ((and job (fboundp 'isolate-future-p) (isolate-future-p job))
         (isolate-future-cancel job))))

(defun romacs-agent-skills--stop (entry)
  (let ((job (romacs-agent-skills--entry-job entry)))
    (setf (romacs-agent-skills--entry-job entry) nil
          (romacs-agent-skills--entry-expiry entry) 0)
    (romacs-agent-skills--cancel-job job)))

(defun romacs-agent-skills-invalidate (session)
  "Forget SESSION's skills and cancel its job before the next discovery."
  (when-let* ((entry (gethash session romacs-agent-skills--sessions)))
    (remhash session romacs-agent-skills--sessions)
    (romacs-agent-skills--stop entry)))

(defun romacs-agent-skills--cancel ()
  (when-let* ((pending romacs-agent-skills--pending)
              (session (car pending))
              (entry (cdr pending))
              ((eq entry (gethash session romacs-agent-skills--sessions)))
              ((null (romacs-agent-skills--entry-expiry entry))))
    (romacs-agent-skills--stop entry))
  (setq romacs-agent-skills--pending nil))

(defun romacs-agent-skills--finish (session entry buffer refresh outcome)
  (when (and (eq entry (gethash session romacs-agent-skills--sessions))
             (null (romacs-agent-skills--entry-expiry entry)))
    (setf (romacs-agent-skills--entry-job entry) nil)
    (if (not (eq entry (romacs-agent-skills--current session)))
        (romacs-agent-skills-invalidate session)
      (let ((success (eq (car-safe outcome) :skills)))
        (setf (romacs-agent-skills--entry-expiry entry)
              (+ (float-time) (if success 300 30)))
        (when success
          (setf (romacs-agent-skills--entry-skills entry) (cadr outcome)))
        (when (eq (car-safe outcome) :error)
          (message "Agent skill discovery failed: %s" (cadr outcome)))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (when (eq entry (cdr romacs-agent-skills--pending))
              (setq romacs-agent-skills--pending nil)
              (when success (funcall refresh)))))))))

(defun romacs-agent-skills--files (entry request finish)
  (isolate-on-done
   (if-let* ((reader (plist-get request :reader)))
       (isolate-spawn reader request :require (list reader))
     (isolate-spawn 'romacs-agent-skill-files (plist-get request :roots)
                    :require '(romacs-agent-skill-files)))
   (lambda (future)
     (unless (romacs-agent-skills--entry-expiry entry)
       (funcall finish
                (condition-case err (isolate-await future)
                  (error (list :error (error-message-string err)))))))))

(defun romacs-agent-skills--run (entry instance request finish)
  (let ((job (cond
              ((or (null request) (stringp request)) (funcall finish request) nil)
              ((plist-member request :roots)
               (if (fboundp 'isolate-spawn)
                   (romacs-agent-skills--files entry request finish)
                 (funcall finish '(:error "Skill discovery requires workers")) nil))
              ((plist-get request :argv)
               (romacs-agent--probe-process instance request finish))
              (t (funcall finish '(:error "Invalid skill probe")) nil))))
    (if (romacs-agent-skills--entry-expiry entry)
        (romacs-agent-skills--cancel-job job)
      (setf (romacs-agent-skills--entry-job entry) job))))

(defun romacs-agent-skills--start (session probe entry refresh)
  (let* ((buffer (current-buffer))
         (finish (lambda (result)
                   (romacs-agent-skills--finish session entry buffer refresh result))))
    (setq romacs-agent-skills--pending (cons session entry))
    (add-hook 'kill-buffer-hook #'romacs-agent-skills--cancel nil t)
    (condition-case err
        (let ((instance (copy-sequence (romacs-agent--instance (romacs-agent-provider session)
                                                              (romacs-agent-harness session)))))
          (romacs-agent--check-session-config session)
          (setf (plist-get instance :config-dir) (romacs-agent-config-dir session))
          (let ((request (funcall probe instance (romacs-agent-cwd session))))
            (when (null (romacs-agent-skills--entry-expiry entry))
              (romacs-agent-skills--run entry instance request finish))))
      (error (funcall finish (list :error (error-message-string err)))))))

(defun romacs-agent-skills-discover (session refresh)
  "Return SESSION's known skills, requesting discovery when due.
Call REFRESH in this buffer when a new result arrives."
  (when (and romacs-agent-skills--pending
             (not (eq session (car romacs-agent-skills--pending))))
    (romacs-agent-skills--cancel))
  (let ((entry (romacs-agent-skills--current session)))
    (unless entry (romacs-agent-skills-invalidate session))
    (when-let* ((cwd (romacs-agent-cwd session))
                ((not (file-remote-p cwd)))
                ((or (null entry)
                     (and (romacs-agent-skills--entry-expiry entry)
                          (>= (float-time) (romacs-agent-skills--entry-expiry entry)))))
                (probe (romacs-agent--harness-get session :skills-probe))
                (next (make-romacs-agent-skills--entry
                       :key (romacs-agent-skill-context session)
                       :skills (romacs-agent-session-skills session))))
      (puthash session next romacs-agent-skills--sessions)
      (romacs-agent-skills--start session probe next refresh))
    (romacs-agent-session-skills session)))

(provide 'romacs-agent-skills)
;;; romacs-agent-skills.el ends here
