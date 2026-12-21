;;; romacs-agent-complete-skills-tests.el --- Composer skill discovery -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-codex)
  (require 'romacs-agent-complete-skills))

(ert-deftest romacs-agent-complete-skills-probes-once-and-keeps-models-separate ()
  (let* ((root (make-temp-file "romacs-skills-" t))
         (program (expand-file-name "fake-codex" root))
         (romacs-agent-providers `(("codex" :program ,program)))
         (romacs-agent--models-probes (make-hash-table :test #'equal))
         (session (romacs-agent--make :harness 'codex :provider "codex" :config-dir root :cwd "/project/"))
         refreshed
         (state (romacs-agent-complete-state-create (lambda () (setq refreshed t)))))
    (unwind-protect
        (with-temp-buffer
          (with-temp-file program
            (insert "#!/bin/sh\nread a; read b; read c\necho \"$c\" >> \"$CODEX_HOME/requests\"\n"
                    "echo '{\"id\":\"skills/list:2\",\"result\":{\"data\":[{\"cwd\":\"/project/\",\"skills\":["
                    "{\"name\":\"disabled\",\"enabled\":false},"
                    "{\"name\":\"review\",\"enabled\":true,\"description\":\"Long\","
                    "\"interface\":{\"shortDescription\":\"Quick review\"}},"
                    "{\"name\":\"review\",\"enabled\":true},"
                    "{\"name\":\"two words\",\"enabled\":true},"
                    "{\"name\":\"app:write\",\"enabled\":true,\"description\":\"Write   text\"}]}]}}'\n"
                    "exec sleep 30\n"))
          (set-file-modes program #o755)
          (romacs-agent-complete-discover session ?$ "" state)
          (romacs-agent-complete-discover session ?$ "re" state)
          (with-timeout (10 (error "No skill discovery response"))
            (while (not refreshed) (accept-process-output nil 0.05)))
          (should refreshed)
          (should (equal (romacs-agent-complete-discover session ?$ "rev" state)
                         '(("$review" "Quick review") ("$app:write" "Write text"))))
          (should (zerop (hash-table-count romacs-agent--models-probes)))
          (with-temp-buffer
            (insert-file-contents (expand-file-name "requests" root))
            (should (= (count-lines (point-min) (point-max)) 1))
            (let ((request (json-parse-string (buffer-string))))
              (should (equal (gethash "method" request) "skills/list"))
              (should (equal (gethash "cwds" (gethash "params" request)) ["/project/"])))))
      (delete-directory root t))))

(ert-deftest romacs-agent-complete-skills-late-project-answer-and-negative-cache ()
  (let* ((session (romacs-agent--make :harness 'codex :provider "codex" :cwd "/first/"))
         callbacks refreshed
         (state (romacs-agent-complete-state-create (lambda () (setq refreshed t)))))
    (with-temp-buffer
      (cl-letf (((symbol-function 'romacs-agent--probe-process)
                 (lambda (_instance _probe done) (push done callbacks))))
        (romacs-agent-complete-discover session ?$ "" state)
        (setf (romacs-agent-cwd session) "/second/")
        (romacs-agent-complete-discover session ?$ "" state)
        (should (romacs-agent-complete-pending-p state ?$))
        (funcall (cadr callbacks) '(:skills (("old" . "Stale"))))
        (should-not refreshed)
        (funcall (car callbacks) '(:error "Unavailable"))
        (should-not (romacs-agent-complete-discover session ?$ "old" state))
        (should (string-match-p "Unavailable" (romacs-agent-complete-error state ?$)))
        (should-not (romacs-agent-complete-pending-p state ?$))
        (should (= 2 (length callbacks)))))))

(defmacro romacs-agent-skills-tests--with-composer (&rest body)
  (declare (indent 0) (debug t))
  (let ((buffer (make-symbol "buffer")))
    `(let ((,buffer (generate-new-buffer " *skill composer*")))
       (unwind-protect (with-current-buffer ,buffer ,@body)
         (kill-buffer ,buffer)))))

(ert-deftest romacs-agent-skills-are-session-local-and-survive-composer-kill ()
  (let* ((session (romacs-agent--make :harness 'codex :provider "codex" :cwd "/first/"))
         (other (copy-romacs-agent session))
         (skills '(("one" . "First")))
         callbacks)
    (cl-letf (((symbol-function 'romacs-agent--probe-process)
               (lambda (_instance _request done) (push done callbacks) nil))
              ((symbol-function 'romacs-agent-complete-refresh) #'ignore))
      (romacs-agent-skills-tests--with-composer
        (romacs-agent-complete-skills session "")
        (funcall (car callbacks) (list :skills skills)))
      (should (equal skills (romacs-agent-session-skills session)))
      (should-not (romacs-agent-session-skills other))
      (romacs-agent-skills-tests--with-composer
        (should (equal '(("$one" "First")) (romacs-agent-complete-skills session "")))
        (should-not (romacs-agent-complete-skills other "")))
      (should (= (length callbacks) 2))
      (funcall (car callbacks) (list :skills skills))
      (should-not (romacs-agent-session-skills other))
      (setf (romacs-agent-config-dir session) "/elsewhere/")
      (should-not (romacs-agent-session-skills session))
      (setf (romacs-agent-config-dir session) nil
            (romacs-agent-provider session) "codex-alt")
      (should-not (romacs-agent-session-skills session))
      (setf (romacs-agent-provider session) "codex"
            (romacs-agent-harness session) 'claude)
      (should-not (romacs-agent-session-skills session))
      (setf (romacs-agent-harness session) 'codex)
      (romacs-agent-skills-invalidate session)
      (should-not (romacs-agent-session-skills session))
      (should (= (length callbacks) 2)))))

(defun romacs-agent-skills-tests--reply (session skills)
  "Have a worker's reply name SKILLS for SESSION.  Nothing here outlives it."
  (let ((entry (make-romacs-agent-skills--entry :key (romacs-agent-skill-context session)))
        (reply (record 'isolate-future nil 0 'done (freeze (list :skills skills)) nil nil nil)))
    (puthash session entry romacs-agent-skills--sessions)
    (cl-letf (((symbol-function 'isolate-spawn) (lambda (&rest _) reply)))
      (romacs-agent-skills--files entry '(:roots nil)
                                  (lambda (outcome) (romacs-agent-skills--finish session session entry nil outcome))))
    nil))

(ert-deftest romacs-agent-skills-release-the-reply ()
  "The kept skills are the session's own: no frozen region stays for them,
which would refuse the session's next live image."
  (let ((before (progn (garbage-collect) (mapcar #'car (romacs--frozen-regions))))
        (session (romacs-agent--make :harness 'codex :provider "codex" :cwd "/first/")))
    (romacs-agent-skills-tests--reply session '(("one" . "First")))
    (garbage-collect)
    (should (equal (romacs-agent-session-skills session) '(("one" . "First"))))
    (should (equal (mapcar #'car (romacs--frozen-regions)) before))))

(ert-deftest romacs-agent-skills-abandoned-refresh-preserves-last-selection ()
  (let ((session (romacs-agent--make :harness 'codex :provider "codex" :cwd "/first/"))
        (skills '(("one" . "First")))
        callback)
    (cl-letf (((symbol-function 'romacs-agent--probe-process)
               (lambda (_instance _request done) (setq callback done) nil))
              ((symbol-function 'romacs-agent-complete-refresh) #'ignore))
      (romacs-agent-skills-tests--with-composer
        (romacs-agent-complete-skills session "")
        (funcall callback (list :skills skills))
        (setf (romacs-agent-skills--entry-expiry (romacs-agent-skills--current session)) 0)
        (should (equal '(("$one" "First")) (romacs-agent-complete-skills session ""))))
      (funcall callback '(:skills nil))
      (should (equal skills (romacs-agent-session-skills session))))))

(ert-deftest romacs-agent-skills-cancel-process-and-ignore-late-replies ()
  (let ((session (romacs-agent--make :harness 'codex :provider "codex" :cwd "/first/"))
        processes callbacks)
    (cl-letf (((symbol-function 'romacs-agent--probe-process)
               (lambda (_instance _request done)
                 (push done callbacks)
                 (car (push (make-pipe-process :name "skill-test" :noquery t) processes))))
              ((symbol-function 'romacs-agent-complete-refresh)
               (lambda () (ert-fail "Unexpected refresh"))))
      (unwind-protect
          (progn
            (romacs-agent-skills-tests--with-composer
              (romacs-agent-complete-skills session "")
              (should (process-live-p (car processes)))
              (setf (romacs-agent-cwd session) "/second/")
              (romacs-agent-complete-skills session "")
              (should-not (process-live-p (cadr processes)))
              (romacs-agent-skills-invalidate session)
              (should-not (process-live-p (car processes)))
              (romacs-agent-complete-skills session ""))
            (should-not (process-live-p (car processes)))
            (dolist (done callbacks) (funcall done '(:skills (("old" . "Stale")))))
            (should-not (romacs-agent-session-skills session)))
        (dolist (process processes)
          (when (process-live-p process) (delete-process process)))))))

(ert-deftest romacs-agent-skills-cancel-worker ()
  (let ((session (romacs-agent--make :harness 'agy :provider "agy" :cwd "/first/"))
        (isolate-pool-size 0)
        job)
    (romacs-agent-skills-tests--with-composer
      (dotimes (i 2)
        (romacs-agent-complete-skills session "")
        (setq job (romacs-agent-skills--entry-job (romacs-agent-skills--current session)))
        (should (isolate-future-p job))
        (should-not (isolate-future-done-p job))
        (when (zerop i)
          (romacs-agent-skills-invalidate session)
          (should (isolate-future-done-p job)))))
    (should (isolate-future-done-p job))
    (should-not (romacs-agent-session-skills session))))

(ert-deftest romacs-agent-skills-file-probe-and-declines ()
  (let ((session (romacs-agent--make :harness 'codex :provider "codex" :cwd "/first/"))
        (requests '(nil "Unavailable" (:roots ("/skills/"))))
        spawned callback refreshed)
    (romacs-agent-skills-tests--with-composer
      (cl-letf (((symbol-function 'romacs-agent--harness-get)
                 (lambda (_session _key) (lambda (_instance _cwd) (pop requests))))
                ((symbol-function 'isolate-spawn)
                 (lambda (&rest args) (setq spawned args) 'future))
                ((symbol-function 'isolate-on-done)
                 (lambda (_future done) (setq callback done)))
                ((symbol-function 'isolate-await)
                 (lambda (_future) '(:skills (("one" . "First")))))
                ((symbol-function 'romacs-agent-complete-refresh)
                 (lambda () (setq refreshed t))))
        (dotimes (_ 2)
          (romacs-agent-complete-skills session "")
          (romacs-agent-complete-skills session "")
          (should-not spawned)
          (romacs-agent-skills-invalidate session))
        (romacs-agent-complete-skills session "")
        (should (equal spawned '(romacs-agent-skill-files ("/skills/")
                                 :require (romacs-agent-skill-files))))
        (funcall callback 'future)
        (should refreshed)
        (should (equal (romacs-agent-session-skills session) '(("one" . "First"))))))))

(provide 'romacs-agent-complete-skills-tests)
;;; romacs-agent-complete-skills-tests.el ends here
