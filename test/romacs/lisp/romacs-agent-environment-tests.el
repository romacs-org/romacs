;;; romacs-agent-environment-tests.el --- A harness's environment -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

;; Loading romacs-agent installs romacs-agent-tools: the endpoint's
;; registrations are left as they were.
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent))

(defconst romacs-agent-environment-tests--launch
  '("ROMACS_RUNTIME_ROOT" "ROMACS_LISP_DIR" "ROMACS_USAGE_LOG" "ROMACS_SOURCE_DIRECTORY" "ROMACS_NOT_YET_INVENTED")
  "The editor's variables, the ones a hand list once named, one it missed,
and one no list has heard of.")

(ert-deftest romacs-agent-harness-environment-drops-launch-variables-and-shares-nothing ()
  (dolist (placement '(absent first last))
    (let* ((launch (mapcar (lambda (name) (concat name "=editor")) romacs-agent-environment-tests--launch))
           (rest (list "KEEP_ME=editor" "OTHER=1"))
           (process-environment (pcase placement
                                  ('absent (copy-sequence rest))
                                  ('first (append launch (copy-sequence rest)))
                                  ('last (append (copy-sequence rest) launch))))
           (environment (romacs-agent--harness-environment)))
      (dolist (name romacs-agent-environment-tests--launch)
        (should-not (let ((process-environment environment)) (getenv name)))
        ;; Unset by name in a unit too, when the editor holds it.
        (should (eq (and (memq placement '(first last)) t)
                    (and (member name (romacs-agent--dropped-variables)) t))))
      ;; A look-alike that is not the editor's stays.
      (let ((process-environment (cons "XROMACS_KEEP=1" process-environment)))
        (should (equal (let ((process-environment (romacs-agent--harness-environment))) (getenv "XROMACS_KEEP")) "1")))
      (should (equal (let ((process-environment environment)) (getenv "KEEP_ME")) "editor"))
      ;; A setenv under it leaves the editor's variable as it was.
      (let ((process-environment environment)) (setenv "KEEP_ME" "eval"))
      (should (equal (getenv "KEEP_ME") "editor")))))

(ert-deftest romacs-agent-eval-runs-without-launch-variables ()
  (require 'romacs-agent-tools)
  (let ((process-environment (append (list "ROMACS_USAGE_LOG=/stale" "KEEP_ME=editor") process-environment)))
    (cl-letf (((symbol-function 'romacs-mcp-check-instance) #'ignore)
              ((symbol-function 'romacs--call-deadline) #'ignore))
      (let ((arguments (romacs-mcp--object "code" "(list (getenv \"ROMACS_USAGE_LOG\") (getenv \"KEEP_ME\") (setenv \"KEEP_ME\" \"eval\"))"
                                           "budgetMs" 0)))
        (should (equal (romacs-agent-tools--eval arguments) "(nil \"editor\" \"eval\")"))
        (should (equal (getenv "KEEP_ME") "editor"))
        (should (equal (getenv "ROMACS_USAGE_LOG") "/stale"))))))

(ert-deftest romacs-agent-eval-keeps-its-budget-when-the-endpoint-reloads ()
  ;; Loading romacs-mcp.el again (a live load) keeps the agent layer's
  ;; romacs_eval, budgetMs and all; with none registered it gives its own.
  (let ((romacs-mcp-tools (copy-alist romacs-mcp-tools)))
    (cl-letf (((symbol-function 'run-at-time) #'ignore))
      (romacs-mcp-register-tool "romacs_eval" "Budgeted."
                                (romacs-mcp--schema '(("code" . "string") ("budgetMs" . "integer")) '("code"))
                                #'ignore)
      (load "romacs-mcp" nil t)
      (should (equal (plist-get (cdr (assoc "romacs_eval" romacs-mcp-tools)) :description) "Budgeted."))
      ;; Accepted: an unknown argument would signal.
      (romacs-mcp--arguments (plist-get (cdr (assoc "romacs_eval" romacs-mcp-tools)) :schema)
                             (romacs-mcp--object "code" "1" "budgetMs" 10))
      (setq romacs-mcp-tools (assoc-delete-all "romacs_eval" romacs-mcp-tools))
      (load "romacs-mcp" nil t)
      (should (eq (plist-get (cdr (assoc "romacs_eval" romacs-mcp-tools)) :handler) #'romacs-mcp--eval)))))

;; Defects: a project's tools never reach its agent; one variable it clears
;; stays; a refused or slow file fails the launch or holds it up.
(ert-deftest romacs-agent-project-environment-is-what-direnv-exports ()
  (let* ((dir (file-name-as-directory (make-temp-file "agent-direnv" t)))
         (program (expand-file-name "direnv" dir))
         (exec-path (cons dir exec-path))
         (default-directory dir)
         (romacs-agent-project-environment-seconds 5)
         (environment (append '("OLD=1" "KEEP=1") process-environment)))
    (cl-flet ((from (script)
                (write-region (concat "#!/bin/sh\n" script "\n") nil program nil 'silent)
                (set-file-modes program #o755)
                (romacs-agent--project-environment environment))
              (value (environment name) (let ((process-environment environment)) (getenv name))))
      (unwind-protect
          (progn
            (let ((got (from "echo '{\"PATH\":\"/tools:'$KEEP'\",\"OLD\":null,\"WORD\":\"κόσμος\"}'")))
              (should (equal (value got "PATH") "/tools:1"))
              (should-not (value got "OLD"))
              (should (equal (value got "WORD") "κόσμος"))
              (should (equal (value got "KEEP") "1")))
            (should (equal (value environment "OLD") "1"))
            (should (equal (from "true") environment))
            (let (said)
              (cl-letf (((symbol-function 'message) (lambda (format &rest args) (setq said (apply #'format format args)))))
                (should (eq (from "echo '.envrc is blocked' >&2; exit 1") environment)))
              (should (string-suffix-p ": .envrc is blocked" said)))
            (let ((romacs-agent-project-environment-seconds 0.2) (start (float-time)))
              (should (eq (from "exec sleep 30") environment))
              (should (< (- (float-time) start) 5))))
        (delete-directory dir t)))))

;; Defects: the user manager clears what the project sets again, or gives
;; back what the project unsets.
(ert-deftest romacs-agent-launch-unit-gives-a-projects-variables ()
  (let* ((rest process-environment) argv
         (process-environment (append '("ROMACS_TEST_TOOL=editor" "ROMACS_USAGE_LOG=/stale" "UNSET_ME=1") rest)))
    (cl-letf (((symbol-function 'call-process) (lambda (&rest args) (setq argv args) 0)))
      (romacs-agent--launch-unit "u" '("true") (cons "ROMACS_TEST_TOOL=project" (let ((process-environment rest)) (romacs-agent--harness-environment)))))
    (let ((unset (seq-find (lambda (arg) (and (stringp arg) (string-prefix-p "--property=UnsetEnvironment=" arg))) argv)))
      (should (member "--setenv=ROMACS_TEST_TOOL" argv))
      (should-not (string-search "ROMACS_TEST_TOOL" unset))
      (should (string-search "ROMACS_USAGE_LOG" unset))
      (should (string-search "UNSET_ME" unset))
      (should-not (string-match-p "[= ]PATH\\( \\|\\'\\)" unset)))))

;; Defect: a session stopped while its project's environment is read starts.
(ert-deftest romacs-agent-launch-environment-heeds-a-stop-meanwhile ()
  (dolist (harness '(claude codex agy))
    (let* ((session (romacs-agent--make :id "s" :title "s" :harness harness)) (stop #'ignore))
      (cl-letf (((symbol-function 'romacs-agent--project-environment)
                 (lambda (environment) (funcall stop) environment)))
        (should (romacs-agent--launch-environment session))
        (setq stop (lambda () (setf (romacs-agent-cancelled session) t)))
        (should-error (romacs-agent--launch-environment session))
        ;; Cancelled before, it is launched on purpose.
        (should (romacs-agent--launch-environment session))
        (setq stop (lambda () (setf (romacs-agent-stopped session) t)))
        (should-error (romacs-agent--launch-environment session))))))

(provide 'romacs-agent-environment-tests)
;;; romacs-agent-environment-tests.el ends here
