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
         refreshed)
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
          (cl-letf (((symbol-function 'romacs-agent-complete-refresh)
                     (lambda () (setq refreshed (current-buffer)))))
            (romacs-agent-complete-skills session "")
            (romacs-agent-complete-skills session "re")
            (with-timeout (10 (error "No skill discovery response"))
              (while (not refreshed) (accept-process-output nil 0.05)))
            (should (eq refreshed (current-buffer)))
            (should (equal (romacs-agent-complete-skills session "rev")
                           '(("$review" "Quick review") ("$app:write" "Write text"))))
            (should (zerop (hash-table-count romacs-agent--models-probes)))
            (with-temp-buffer
              (insert-file-contents (expand-file-name "requests" root))
              (should (= (count-lines (point-min) (point-max)) 1))
              (let ((request (json-parse-string (buffer-string))))
                (should (equal (gethash "method" request) "skills/list"))
                (should (equal (gethash "cwds" (gethash "params" request)) ["/project/"]))))))
      (delete-directory root t))))

(ert-deftest romacs-agent-complete-skills-late-project-answer-and-negative-cache ()
  (let ((session (romacs-agent--make :harness 'codex :provider "codex" :cwd "/first/"))
        callbacks refreshed)
    (with-temp-buffer
      (cl-letf (((symbol-function 'romacs-agent--probe-process)
                 (lambda (_instance _probe done) (push done callbacks)))
                ((symbol-function 'romacs-agent-complete-refresh)
                 (lambda () (setq refreshed t))))
        (romacs-agent-complete-skills session "")
        (setf (romacs-agent-cwd session) "/second/")
        (romacs-agent-complete-skills session "")
        (funcall (cadr callbacks) '(:skills (("old" . "Stale"))))
        (should-not refreshed)
        (funcall (car callbacks) '(:error "Unavailable"))
        (should-not (romacs-agent-complete-skills session "old"))
        (should (= 2 (length callbacks)))))))

(provide 'romacs-agent-complete-skills-tests)
;;; romacs-agent-complete-skills-tests.el ends here
