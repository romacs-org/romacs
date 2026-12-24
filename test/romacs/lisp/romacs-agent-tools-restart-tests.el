;;; romacs-agent-tools-restart-tests.el --- An agent's restart that is none -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The agent that asked for a restart is told its verdict.  When no
;; restart came of its request, a later one is somebody else's.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-agent-tools)

(defvar romacs-mcp-admission-paused)
(defvar romacs-server-name)

(defun romacs-agent-tools-restart-tests--run (handover obstacles)
  "Ask for a restart as an agent, and run it with HANDOVER in its way.
OBSTACLES is what is in the way when it is looked at again.  What is left
of the request: (REQUESTER WAKE-FILE MARK SAID STATUS)."
  (let* ((dir (file-name-as-directory (make-temp-file "romacs-agent-restart-" t)))
         (warm-restart-directory (expand-file-name "images/" dir))
         (process-environment (cons (concat "XDG_STATE_HOME=" dir) process-environment))
         (session (romacs-agent--make :id "asker" :harness 'claude :state 'idle :title "Asker"))
         (romacs-server-name "wrt") (romacs-mcp-admission-paused nil) (romacs-restart-requester nil)
         (warm-restart--request nil) (warm-restart-last-result nil)
         (looks 0) (mark nil) (begun nil) (said nil) (launched nil)
         (warm-restart-before-handover-functions
          (list (lambda () (setq begun romacs-restart-requester) (funcall handover)))))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent-tools--caller) (lambda () "asker"))
                  ((symbol-function 'romacs-mcp-check-instance) #'ignore)
                  ((symbol-function 'romacs-agent-get) (lambda (_) session))
                  ((symbol-function 'romacs-agent-dir) (lambda (_) dir))
                  ((symbol-function 'romacs-agent-mark) (lambda (_id _key value) (setq mark value)))
                  ((symbol-function 'romacs-agent-tools--deliver) (lambda (_ text &rest _) (push text said)))
                  ((symbol-function 'romacs-restart--supervise) (lambda (&rest _) (setq launched t) (error "Launched")))
                  ((symbol-function 'warm-restart--obstacles)
                   (lambda (_) (and (> (cl-incf looks) 1) obstacles))))
          (romacs-agent-tools--restart (make-hash-table :test #'equal))
          (warm-restart--request-run warm-restart--request)
          (should (equal begun "asker"))
          (should-not launched)
          (prog1 (list romacs-restart-requester (file-exists-p (romacs-agent-tools--restart-wake-file session))
                       mark said (plist-get warm-restart-last-result :status))
            (warm-restart-cancel)))
      (delete-directory dir t))))

(ert-deftest romacs-agent-tools-restart-cancelled-leaves-nothing ()
  (should (equal (romacs-agent-tools-restart-tests--run #'warm-restart-cancel nil)
                 '(nil nil nil nil cancelled))))

(ert-deftest romacs-agent-tools-restart-replaced-leaves-nothing ()
  ;; The request in its place, a user's here, is told to nobody.
  (should (equal (romacs-agent-tools-restart-tests--run #'warm-restart-request nil)
                 '(nil nil nil nil scheduled))))

(ert-deftest romacs-agent-tools-restart-put-off-leaves-nothing ()
  ;; A user's own restart meanwhile is not this agent's; it sets all of
  ;; it again when its turn comes.
  (should (equal (romacs-agent-tools-restart-tests--run
                  (lambda () (signal 'inhibited-interaction nil)) '("a process would end"))
                 '(nil nil nil nil deferred))))

(ert-deftest romacs-agent-tools-restart-failed-is-told-once ()
  (pcase-let ((`(,requester ,wake ,mark ,said ,status)
               (romacs-agent-tools-restart-tests--run (lambda () (error "No room")) nil)))
    (should-not (or requester wake mark))
    (should (equal said '("Romacs restart did not start, this session goes on: No room")))
    (should (eq status 'failed))))

(ert-deftest romacs-agent-restart-request-waits-for-the-originating-turn ()
  (dolist (harness '(claude codex agy))
    (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
           (id "caller")
           (session (romacs-agent--make :id id :harness harness :state 'running :input-seq 3))
           (args (romacs-mcp--object "force" :false))
           (request (plist-get (cdr (assoc "romacs_restart_request" romacs-mcp-tools)) :handler))
           scheduled)
      (puthash id session romacs-agent--sessions)
      (cl-letf (((symbol-function 'romacs-agent-tools--caller) (lambda () id))
                ((symbol-function 'warm-restart-request) (lambda (&rest opts) (setq scheduled opts)))
                ((symbol-function 'warm-restart-request-state) (lambda () '(:status scheduled :check ready))))
        (funcall request args)
        (let ((ready (plist-get scheduled :ready)))
          (should (functionp ready))
          (should (consp (funcall ready)))
          (setf (romacs-agent-state session) 'waiting-approval)
          (should (consp (funcall ready)))
          (setf (romacs-agent-state session) 'detached)
          (should (consp (funcall ready)))
          (should (consp (funcall (romacs-agent-tools--turn-obstacle session))))
          (remhash id romacs-agent--sessions)
          (should (consp (funcall ready)))
          (puthash id (copy-sequence session) romacs-agent--sessions)
          (should-not (funcall ready))
          (puthash id session romacs-agent--sessions)
          (cl-letf (((symbol-function 'romacs-agent-stopped) (lambda (_) t)))
            (should-not (funcall ready)))
          (setf (romacs-agent-state session) 'ended)
          (should-not (funcall ready))
          (setf (romacs-agent-state session) 'idle (romacs-agent-done-seq session) 4)
          (should-not (funcall ready))
          (setf (romacs-agent-state session) 'running (romacs-agent-input-seq session) 5)
          (should-not (funcall ready)))
        (romacs-agent-tools--restart (romacs-mcp--object))
        (should-not (plist-get scheduled :ready))
        (setq id nil)
        (funcall request args)
        (should-not (plist-get scheduled :ready))))))

(provide 'romacs-agent-tools-restart-tests)
;;; romacs-agent-tools-restart-tests.el ends here
