;;; romacs-agent-test-before-launch.el --- Isolated launch fixtures -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keep sessions in a private store and count launches at the supervisor boundary.

;;; Code:

(require 'romacs-agent-test-state)
(require 'cl-lib)
(require 'romacs-agent)

(defmacro romacs-agent-before-launch-tests--with (&rest body)
  "Run BODY in a fresh store, collecting supervisor launches in STARTED."
  (declare (indent 0))
  `(let ((root (make-temp-file "agent-login-" t)))
     (let ((romacs-agent--sessions (make-hash-table :test #'equal))
           (romacs-agent--children (make-hash-table :test #'equal))
           (romacs-agent-providers '(("claude") ("codex") ("agy")))
           (romacs-agent-before-launch-functions nil)
           (process-environment (cons (concat "XDG_STATE_HOME=" root) process-environment))
           (romacs-agent-store--db nil)
           started login)
       ;; SMELL(test-stub): The launch probe needs no installed supervisor or relay.
       (cl-letf (((symbol-function 'romacs-agent--check-companions) #'ignore)
                 ;; SMELL(test-stub): The synthetic harness has no executable.
                 ((symbol-function 'romacs-agent--argv) (lambda (&rest _) '("harness")))
                 ;; SMELL(test-stub): Count launches without starting a real agent.
                 ((symbol-function 'romacs-agent--launch) (lambda (s &rest _) (push s started)))
                 ;; SMELL(test-stub): No supervisor socket exists in the fixture.
                 ((symbol-function 'romacs-agent--attach) #'ignore)
                 ;; SMELL(test-stub): A failed launch must not start a notes host in this fixture.
                 ((symbol-function 'romacs-agent--no-supervisor) #'ignore))
         (unwind-protect (progn ,@body)
           (when (process-live-p login) (delete-process login))
           (maphash (lambda (_ session) (romacs-agent--attempt-over session)) romacs-agent--sessions)
           (delete-directory root t))))))

(romacs-agent-define-harness 'checkturn :lifetime 'per-turn :config-variable "CHECKTURN_HOME"
                             :config-default "~/.checkturn")

(defun romacs-agent-before-launch-tests--turn (root)
  "Make a per-turn session with no run yet in ROOT."
  (let ((session (romacs-agent--create :id (romacs-agent--uuid) :harness 'checkturn
                                       :provider "checkturn" :cwd root :title "Turn")))
    (romacs-agent--set-run-state session 'idle)
    (romacs-agent--manifest session nil)
    session))

(provide 'romacs-agent-test-before-launch)
;;; romacs-agent-test-before-launch.el ends here
