;;; warm-restart-check-tests.el --- A restart's build is checked first  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The builds here are shell scripts that answer as a build does:
;; `--world-census' and `--world-build' by their exit status.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-agent)
(require 'romacs-agent-tools)

(defvar romacs-server-name)

(defconst warm-restart-check-test--broken "echo 'this build cannot start' >&2; exit 1\n")

(defconst warm-restart-check-test--worldless
  "case \" $* \" in
*' --world-build '*) sleep 0.2; touch \"$dir/world\" ;;
*' --world-census '*) test -e \"$dir/world\" || { echo 'no world' >&2; exit 1; } ;;
esac\n"
  "A build whose world is missing until it is built.")

(defmacro warm-restart-check-test--with (script &rest body)
  "Run BODY with `target' a build directory whose program is SCRIPT.
SCRIPT sees its directory as $dir; each run is a line of its `ran' file.
`restarted' is non-nil once a restart got as far as its successor, and
`told' lists what the requester was told."
  (declare (indent 1) (debug t))
  `(let* ((target (file-name-as-directory (file-truename (make-temp-file "wr-check-" t))))
          (process-environment (append '("ROMACS_WORLD" "ROMACS_RESTART_COMMAND") process-environment))
          (warm-restart-directory (expand-file-name "images" target))
          (warm-restart-request-interval 0.05)
          (warm-restart-obstacle-functions nil)
          (warm-restart--request nil) (warm-restart-last-result nil)
          (romacs-restart-command nil) (romacs-server-name nil)
          (romacs--restart-flags '("--loadup" "-Q"))
          (restarted nil) (told nil))
     (ignore restarted told)
     (make-directory (expand-file-name "etc" target))
     (warm-restart-check-test--write target ,script)
     (unwind-protect
         (cl-letf (((symbol-function 'current-idle-time) (lambda () '(0 100 0 0)))
                   ((symbol-function 'warm-restart-plan) (lambda () nil))
                   ((symbol-function 'warm-restart-write) (lambda (&rest _) "image"))
                   ((symbol-function 'romacs-restart--spawn)
                    (lambda (_) (setq restarted (romacs-restart--command)) (error "The test ends here"))))
           ,@body)
       (warm-restart-cancel)
       (delete-directory target t))))

(defun warm-restart-check-test--write (target script)
  (let ((program (expand-file-name "romacs-vm-gui" target)))
    (with-temp-file program
      (insert "#!/bin/sh\ndir=" (shell-quote-argument (directory-file-name target)) "\n"
              "echo \"$* root=$ROMACS_RUNTIME_ROOT lisp=${ROMACS_LISP_DIR-none}\" >>\"$dir/ran\"\n" script))
    (set-file-modes program #o755)))

(defun warm-restart-check-test--ran (target)
  "The runs of TARGET's program, in order."
  (let ((file (expand-file-name "ran" target)))
    (and (file-exists-p file)
         (with-temp-buffer (insert-file-contents file) (split-string (buffer-string) "\n" t)))))

(defun warm-restart-check-test--until (done)
  "Let timers and processes run until DONE returns non-nil, 20 s at most."
  (let ((deadline (+ (float-time) 20)))
    (while (and (not (funcall done)) (< (float-time) deadline)) (accept-process-output nil 0.02))
    (should (funcall done))))

(defun warm-restart-check-test--status () (plist-get warm-restart-last-result :status))

(ert-deftest warm-restart-check-refuses-a-build-that-cannot-start ()
  (warm-restart-check-test--with warm-restart-check-test--broken
    (warm-restart-request :target target :delay 0 :force t :failed (lambda (why) (push why told)))
    (should (eq 'scheduled (warm-restart-check-test--status)))
    (warm-restart-check-test--until (lambda () told))
    (should-not restarted)
    (should-not warm-restart--request)
    (should (eq 'failed (warm-restart-check-test--status)))
    (should (= 1 (length told)))
    (should (string-match-p "this build cannot start" (car told)))
    (should (string-search (expand-file-name "romacs-vm-gui" target) (car told)))
    (let ((failure (plist-get warm-restart-last-result :failure)))
      (should (eq 'building (plist-get failure :step)))
      (should (equal 1 (plist-get failure :exit)))
      (should (string-match-p "this build cannot start" (plist-get failure :output))))))

(ert-deftest warm-restart-check-builds-a-missing-world-first ()
  (warm-restart-check-test--with warm-restart-check-test--worldless
    (let ((process-environment (cons "ROMACS_LISP_DIR=/elsewhere" process-environment)) (states nil))
      (warm-restart-request :target target :delay 0 :force t :failed (lambda (why) (push why told)))
      (warm-restart-check-test--until
       (lambda () (cl-pushnew (plist-get (warm-restart-request-state) :check) states) told))
      (should (memq 'building states))
      (should (equal (list (expand-file-name "romacs-vm-gui" target) "--loadup" "-Q") (car restarted)))
      ;; What it was started with is what the successor is.
      (should (equal (warm-restart-check-test--ran target)
                     (mapcar (lambda (operation)
                               (format "--loadup -Q %s root=%s lisp=none" operation (directory-file-name target)))
                             '("--world-census" "--world-build" "--world-census")))))))

(ert-deftest warm-restart-check-never-holds-a-ready-build-back ()
  ;; One run, made while the request waits its delay anyway.
  (warm-restart-check-test--with "exit 0\n"
    (warm-restart-request :target target :delay 0.3 :force t :failed (lambda (why) (push why told)))
    (should-not restarted)
    (warm-restart-check-test--until (lambda () restarted))
    (should (= 1 (length (warm-restart-check-test--ran target))))))

(ert-deftest warm-restart-check-follows-a-build-replaced-while-it-waits ()
  (warm-restart-check-test--with "exit 0\n"
    (let ((busy t))
      (warm-restart-request :target target :delay 0 :force t :ready (lambda () (and busy (list "busy")))
                            :failed (lambda (why) (push why told)))
      (warm-restart-check-test--until (lambda () (eq 'ready (plist-get (warm-restart-request-state) :check))))
      (delete-file (expand-file-name "romacs-vm-gui" target))
      (warm-restart-check-test--write target warm-restart-check-test--broken)
      (setq busy nil)
      (warm-restart-check-test--until (lambda () told))
      (should-not restarted)
      (should (string-match-p "cannot start" (car told))))))

(ert-deftest warm-restart-check-is-not-made-of-the-running-build ()
  (warm-restart-check-test--with "exit 0\n"
    (cl-letf (((symbol-function 'make-process) (lambda (&rest _) (error "No process is needed"))))
      (warm-restart-request :target (expand-file-name invocation-name invocation-directory) :delay 0 :force t)
      (should (eq 'ready (plist-get (warm-restart-request-state) :check)))
      (warm-restart-cancel)
      (should-error (romacs-restart t) :type 'user-error)
      (should restarted))))

(ert-deftest warm-restart-check-asks-no-world-of-a-launch-without-one ()
  (warm-restart-check-test--with "exit 0\n"
    (let ((process-environment (cons "ROMACS_WORLD=off" process-environment)))
      (warm-restart-request :target target :delay 0 :force t)
      (warm-restart-check-test--until (lambda () restarted)))
    (should (string-match-p " --version " (car (warm-restart-check-test--ran target))))))

(ert-deftest warm-restart-check-gives-a-server-its-loadup ()
  ;; The client that starts a server adds --loadup to a launch without it.
  (warm-restart-check-test--with "exit 0\n"
    (let ((romacs--restart-flags '("-Q")) (romacs-server-name "wr-check"))
      (should (equal (cdr (warm-restart-check--command (romacs-restart--side) 'checking))
                     '("--loadup" "-Q" "--world-census")))
      (setq romacs--restart-flags '("-Q" "--loadup"))
      (should (equal (cdr (warm-restart-check--command (romacs-restart--side) 'building))
                     '("-Q" "--loadup" "--world-build"))))))

(ert-deftest warm-restart-check-leaves-no-process-when-cancelled ()
  ;; The world's builder is a process group of its own.
  (warm-restart-check-test--with
      "case \" $* \" in
*' --world-build '*) set -m; sleep 60 & echo $! >\"$dir/builder\"; wait ;;
*) exit 1 ;;
esac\n"
    (let ((file (expand-file-name "builder" target)) builder waiter)
      (warm-restart-request :target target :delay 0 :force t :failed (lambda (why) (push why told)))
      (warm-restart-check-test--until (lambda () (and (file-exists-p file) (> (file-attribute-size (file-attributes file)) 0))))
      (setq builder (with-temp-buffer (insert-file-contents file) (read (current-buffer)))
            waiter (process-id (warm-restart-check-process (plist-get warm-restart--request :check))))
      (should (memq #'warm-restart-cancel kill-emacs-hook))
      (warm-restart-cancel)
      (should (eq 'cancelled (warm-restart-check-test--status)))
      (warm-restart-check-test--until
       (lambda () (cl-notany (lambda (pid) (member (alist-get 'state (process-attributes pid)) '("S" "R" "T" "D")))
                             (list builder waiter))))
      (should-not told))))

(ert-deftest warm-restart-check-refuses-a-command-before-anything-is-written ()
  ;; M-x romacs-restart into another build.
  (warm-restart-check-test--with warm-restart-check-test--broken
    (let ((romacs-restart-command (list (expand-file-name "romacs-vm-gui" target) "--loadup"))
          (written nil))
      (cl-letf (((symbol-function 'warm-restart-write) (lambda (&rest _) (setq written t) "image")))
        (should-error (romacs-restart t) :type 'user-error)
        (warm-restart-check-test--until (lambda () (eq 'failed (warm-restart-check-test--status)))))
      (should (string-match-p "this build cannot start" (plist-get warm-restart-last-result :error)))
      (should-not (or written restarted warm-restart--request)))))

(ert-deftest warm-restart-check-lets-a-command-restart-once-its-build-is-ready ()
  (warm-restart-check-test--with warm-restart-check-test--worldless
    (let* ((romacs-restart-command (list (expand-file-name "romacs-vm-gui" target) "--loadup"))
           (warm-restart-request-delay 0)
           (err (should-error (romacs-restart t) :type 'user-error)))
      (should (string-match-p "background" (cadr err)))
      (should warm-restart--request)
      (should-not restarted)
      ;; The build asked for, though the command changes meanwhile.
      (let ((asked (car romacs-restart-command)))
        (setq romacs-restart-command nil)
        (warm-restart-check-test--until (lambda () restarted))
        (should (equal asked (caar restarted)))))))

(ert-deftest warm-restart-check-can-be-turned-off ()
  (warm-restart-check-test--with warm-restart-check-test--broken
    (let ((warm-restart-check-target nil))
      (warm-restart-request :target target :delay 0 :force t)
      (warm-restart-check-test--until (lambda () restarted))
      (should-not (warm-restart-check-test--ran target)))))

(ert-deftest warm-restart-check-is-what-the-status-tool-says ()
  (warm-restart-check-test--with warm-restart-check-test--broken
    (cl-letf (((symbol-function 'romacs-restart-record) #'ignore)
              ((symbol-function 'romacs-mcp-check-instance) #'ignore)
              ((symbol-function 'romacs-agent-tools--caller) #'ignore))
      (let ((request (lambda () (gethash "request" (romacs-agent-tools--restart-status (romacs-mcp--object)))))
            (asked (romacs-agent-tools--restart (romacs-mcp--object "target" target "delay" 0))))
        (should (equal "scheduled" (gethash "status" asked)))
        (should (equal "checking" (gethash "check" asked)))
        (should (equal "checking" (gethash "check" (funcall request))))
        (warm-restart-check-test--until (lambda () (eq 'failed (warm-restart-check-test--status))))
        (let ((said (funcall request)))
          (should (equal "failed" (gethash "status" said)))
          (should (equal target (gethash "target" said)))
          (should (string-match-p "cannot start" (gethash "error" said)))
          (should (equal "failed" (gethash "check" said)))
          (should (equal "building" (gethash "step" (gethash "failure" said))))
          (should (stringp (json-serialize said))))))))

(provide 'warm-restart-check-tests)
;;; warm-restart-check-tests.el ends here
