;;; romacs-agent-project-environment.el --- The environment a project gives its agents -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A harness starts in its project's own environment, the one direnv gives
;; a shell there.  The project says in its .envrc what that is (a Nix flake's
;; tools, a virtualenv, a variable), and direnv asks the user to allow each
;; file, so nothing here knows of either.

;;; Code:
(require 'ansi-color)
(require 'subr-x)

(defcustom romacs-agent-project-environment-seconds 10
  "The most seconds an agent's launch waits for its project's environment.
A project that takes longer, or fails, has its agent start without it."
  :type 'number
  :group 'romacs-agent)

(defun romacs-agent--direnv-output (program)
  "What PROGRAM, direnv, exports in `default-directory', as JSON text or
empty.  Signal what it said when it fails or takes too long."
  (with-temp-buffer
    (let* ((said (generate-new-buffer " *direnv said*" t))
           (coding-system-for-read 'utf-8-unix)
           (deadline (+ (float-time) romacs-agent-project-environment-seconds))
           (process (make-process :name "romacs-agent-direnv" :command (list program "export" "json")
                                  :buffer (current-buffer) :stderr said
                                  :connection-type 'pipe :noquery t :sentinel #'ignore)))
      ;; Its end is not among what direnv said.
      (set-process-sentinel (get-buffer-process said) #'ignore)
      (set-process-query-on-exit-flag (get-buffer-process said) nil)
      (unwind-protect
          (progn
            (while (and (process-live-p process) (< (float-time) deadline))
              (accept-process-output process 0.05))
            (when (process-live-p process)
              (error "direnv took over %s seconds" romacs-agent-project-environment-seconds))
            ;; What it wrote last may come after its end.
            (while (accept-process-output process 0))
            (unless (eql (process-exit-status process) 0)
              (when-let* ((pipe (get-buffer-process said))) (accept-process-output pipe 0.1))
              (error "%s" (with-current-buffer said (string-trim (ansi-color-filter-apply (buffer-string))))))
            (buffer-string))
        (when (process-live-p process) (delete-process process))
        (kill-buffer said)))))

(defun romacs-agent--with-exported (environment exported)
  "ENVIRONMENT with EXPORTED, direnv's JSON object of values, null to unset."
  (let ((process-environment (copy-sequence environment)))
    (unless (string-blank-p exported)
      (maphash #'setenv (json-parse-string exported :null-object nil)))
    process-environment))

(defun romacs-agent--project-environment (environment)
  "ENVIRONMENT with what the project of `default-directory' adds to it.
Without direnv or a file of its own there, or when that fails, which is
said, it is ENVIRONMENT."
  (let ((program (executable-find "direnv")))
    (if (not program) environment
      (condition-case problem
          (romacs-agent--with-exported
           environment (let ((process-environment environment)) (romacs-agent--direnv-output program)))
        (error (message "Agent starts without its project's environment: %s" (error-message-string problem))
               environment)))))

(put 'romacs-agent--project-environment 'romacs-lint-cost '(wait . "waits for direnv"))

(provide 'romacs-agent-project-environment)
;;; romacs-agent-project-environment.el ends here
