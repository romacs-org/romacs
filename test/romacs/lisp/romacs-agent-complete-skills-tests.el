;;; romacs-agent-complete-skills-tests.el --- Composer skill discovery -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-codex)
  (require 'romacs-agent-complete-discovery))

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

(provide 'romacs-agent-complete-skills-tests)
;;; romacs-agent-complete-skills-tests.el ends here
