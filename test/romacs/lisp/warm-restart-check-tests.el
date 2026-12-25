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
Once a restart got as far as its successor, `restarted' is the successor's
command and `launched-in' its environment.  `told' lists what the requester
was told."
  (declare (indent 1) (debug t))
  `(let* ((target (file-name-as-directory (file-truename (make-temp-file "wr-check-" t))))
          (process-environment (append '("ROMACS_WORLD" "ROMACS_RESTART_COMMAND") process-environment))
          (warm-restart-directory (expand-file-name "images" target))
          (romacs-checkpoint-directory (expand-file-name "checkpoints" target))
          (warm-restart-request-interval 0.05)
          (warm-restart-obstacle-functions nil)
          (warm-restart--request nil) (warm-restart-last-result nil)
          (romacs-restart-command nil) (romacs-server-name nil)
          (romacs--restart-flags '("--loadup" "-Q"))
          (restarted nil) (launched-in nil) (told nil))
     (ignore restarted launched-in told)
     (make-directory (expand-file-name "etc" target))
     (warm-restart-check-test--write target ,script)
     (unwind-protect
         (cl-letf (((symbol-function 'current-idle-time) (lambda () '(0 100 0 0)))
                   ((symbol-function 'warm-restart-plan)
                    (lambda () (list :processes (warm-restart--processes))))
                   ;; A session that is no server claims its image: a real file.
                   ((symbol-function 'warm-restart--write)
                    (lambda (&rest _) (list (warm-restart-check-test--image target))))
                   ((symbol-function 'romacs-restart--start)
                    (lambda (command &rest _)
                      (setq restarted command launched-in process-environment)
                      (error "The test ends here"))))
           ,@body)
       (warm-restart-cancel)
       (delete-directory target t))))

(defun warm-restart-check-test--image (target)
  "Write an empty image in TARGET, private to this user; its name."
  (let ((image (expand-file-name "image" target)))
    (with-file-modes #o600 (write-region "" nil image nil 'silent))
    image))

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

(ert-deftest warm-restart-check-what-a-look-at-a-request-leads-to ()
  ;; (SINCE OBSTACLES READY IDLE) at 100 s, for a delay of 2 and a deadline
  ;; of 200, to (STEP . SINCE).
  (pcase-dolist (`(,look . ,next)
                 '(((nil nil t 50) . (wait . 100))
                   ((99 nil t 50) . (wait . 99))
                   ((98 nil t 50) . (run . 98))
                   ;; Quiet all along: only the build's check holds it back.
                   ((90 nil nil 50) . (defer . 90))
                   ((90 ("busy") t 50) . (defer . nil))
                   ;; A command ran since the last look.
                   ((90 nil t 1) . (wait . 100))))
    (pcase-let ((`(,since ,obstacles ,ready ,idle) look))
      (should (equal (warm-restart--request-next (list :since since :delay 2 :deadline 200) obstacles ready 100 idle) next))
      (should (eq 'expire (car (warm-restart--request-next (list :since since :delay 2 :deadline 99) obstacles ready 100 idle)))))))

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
      (should (equal (list (expand-file-name "romacs-vm-gui" target) "--loadup" "-Q") restarted))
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

(defun warm-restart-check-test--client-launch (target flags)
  "The arguments this build's client starts a server with, given FLAGS.
Nothing starts: programs in TARGET stand in for those that would start it."
  (let* ((bin (expand-file-name "bin" target)) (said (expand-file-name "said" target))
         (process-environment
          (append (list (concat "PATH=" bin) (concat "HOME=" target) (concat "XDG_RUNTIME_DIR=" target)
                        "DBUS_SESSION_BUS_ADDRESS" "DISPLAY=:none" "WAYLAND_DISPLAY" "ROMACS_SERVER_START_TIMEOUT=0")
                  process-environment)))
    (make-directory bin t)
    (dolist (program `(("systemd-run" . "exit 1") ("setsid" . ,(format "printf '%%s\\n' \"$@\" >'%s'" said))))
      (with-temp-file (expand-file-name (car program) bin) (insert "#!/bin/sh\n" (cdr program) "\n"))
      (set-file-modes (expand-file-name (car program) bin) #o755))
    (apply #'call-process (expand-file-name invocation-name invocation-directory) nil nil nil
           "--server" "wr-check" flags)
    (with-temp-buffer
      (insert-file-contents said)
      ;; --fork, the program and the server's name come first.
      (nthcdr 3 (cl-remove-if (lambda (argument) (string-prefix-p "--serve" argument))
                              (split-string (buffer-string) "\n" t))))))

(ert-deftest warm-restart-check-asks-what-a-server-s-plan-launches ()
  ;; The client passes a server's flags on; a restart names `--loadup' among them.
  (skip-unless (eq system-type 'gnu/linux))
  (warm-restart-check-test--with "exit 0\n"
    (let* ((process-environment (cons (concat "XDG_STATE_HOME=" target) process-environment))
           (romacs-server-name "wr-check")
           (image (expand-file-name "session.image" target)))
      (with-temp-file image)
      (dolist (flags '(("-Q") ("--loadup" "-Q") ("-Q" "--loadup")))
        (let* ((romacs--restart-flags flags) (side (romacs-restart--side))
               (plan (with-temp-buffer
                       (insert-file-contents (romacs-restart--plan image side "wr-check"))
                       (json-parse-buffer)))
               (launched (append (gethash "flags" (gethash "target" plan)) nil)))
          (should (equal launched (if (equal flags '("-Q")) '("--loadup" "-Q") flags)))
          (should (equal launched (warm-restart-check-test--client-launch target launched)))
          (should (equal launched (butlast (cdr (warm-restart-check--command side 'checking))))))))))

(defconst warm-restart-check-test--building
  "case \" $* \" in
*' --world-build '*) sleep 60 & echo $! >\"$dir/builder.new\"; mv \"$dir/builder.new\" \"$dir/builder\"; wait ;;
*) exit 1 ;;
esac\n"
  "A build whose world takes a minute.")

(defun warm-restart-check-test--gone-p (pid)
  (member (alist-get 'state (process-attributes pid)) '(nil "Z")))

(ert-deftest warm-restart-check-leaves-no-process-when-cancelled ()
  (warm-restart-check-test--with warm-restart-check-test--building
    (let ((file (expand-file-name "builder" target)) builder waiter)
      (warm-restart-request :target target :delay 0 :force t :failed (lambda (why) (push why told)))
      (warm-restart-check-test--until (lambda () (file-exists-p file)))
      (setq builder (with-temp-buffer (insert-file-contents file) (read (current-buffer)))
            waiter (process-id (warm-restart-check-process (plist-get warm-restart--request :check))))
      ;; From a buffer whose directory is gone.
      (let ((default-directory (expand-file-name "gone/" target))) (warm-restart-cancel))
      (should-not warm-restart--request)
      (should (eq 'cancelled (warm-restart-check-test--status)))
      (warm-restart-check-test--until
       (lambda () (and (warm-restart-check-test--gone-p builder) (warm-restart-check-test--gone-p waiter))))
      (should-not told))))

(ert-deftest warm-restart-check-leaves-no-process-when-the-session-exits ()
  ;; A batch session ends without closing its processes.
  (warm-restart-check-test--with warm-restart-check-test--building
    (let ((file (expand-file-name "builder" target)))
      (should (zerop (call-process
                      (expand-file-name invocation-name invocation-directory) nil nil nil "--batch" "--eval"
                      (format "%S" `(progn (require 'warm-restart)
                                           (setq romacs--restart-flags '("--loadup"))
                                           (warm-restart-request :target ,target)
                                           (with-timeout (20 (kill-emacs 1))
                                             (while (not (file-exists-p ,file)) (accept-process-output nil 0.02)))
                                           (kill-emacs 0))))))
      (let ((builder (with-temp-buffer (insert-file-contents file) (read (current-buffer)))))
        (unwind-protect
            (warm-restart-check-test--until (lambda () (warm-restart-check-test--gone-p builder)))
          (unless (warm-restart-check-test--gone-p builder) (signal-process builder 'KILL)))))))

(ert-deftest warm-restart-check-retires-a-request-whose-check-cannot-be-ended ()
  (warm-restart-check-test--with "sleep 60\n"
    (warm-restart-request :target target :delay 0 :force t)
    (let* ((check (plist-get warm-restart--request :check)) (process (warm-restart-check-process check)))
      (cl-letf (((symbol-function 'delete-process) (lambda (_) (error "Not now")))
                ((symbol-function 'call-process) (lambda (&rest _) (error "Not now"))))
        (ignore-errors (warm-restart-cancel)))
      (should-not warm-restart--request)
      ;; It is still known, so it can be ended.
      (should (eq process (warm-restart-check-process check)))
      (warm-restart-check-cancel check)
      (warm-restart-check-test--until (lambda () (not (process-live-p process)))))))

(ert-deftest warm-restart-check-says-at-once-that-a-step-did-not-start ()
  (warm-restart-check-test--with "rmdir \"$dir/start\"; echo 'no world' >&2; exit 1\n"
    (let ((command-line-default-directory (expand-file-name "start/" target)))
      (make-directory command-line-default-directory)
      (warm-restart-request :target target :delay 0 :force t :failed (lambda (why) (push why told)))
      (warm-restart-check-test--until (lambda () told))
      (should (string-match-p "directory" (car told)))
      (let ((failure (plist-get warm-restart-last-result :failure)))
        (should (eq 'building (plist-get failure :step)))
        (should-not (plist-get failure :exit))))))

(ert-deftest warm-restart-check-is-of-the-build-that-is-launched ()
  ;; Replaced once its check was read, while the image is written.
  (warm-restart-check-test--with "exit 0\n"
    (cl-letf (((symbol-function 'warm-restart--write)
               (lambda (&rest _)
                 (delete-file (expand-file-name "romacs-vm-gui" target))
                 (warm-restart-check-test--write target warm-restart-check-test--broken)
                 (list (warm-restart-check-test--image target)))))
      (warm-restart-request :target target :delay 0 :force t :failed (lambda (why) (push why told)))
      (warm-restart-check-test--until (lambda () told)))
    (should-not restarted)
    (should (string-match-p "replaced" (car told)))))

(ert-deftest warm-restart-check-refuses-the-running-build-once-replaced ()
  ;; M-x romacs-restart into this session's own build, rebuilt while the
  ;; image is written.
  (warm-restart-check-test--with "exit 0\n"
    (let ((romacs-restart-command (list (expand-file-name "romacs-vm-gui" target) "--loadup")))
      (cl-letf (((symbol-function 'romacs-restart--own-side-p) #'always)
                ((symbol-function 'warm-restart--write)
                 (lambda (&rest _)
                   (delete-file (car romacs-restart-command))
                   (warm-restart-check-test--write target warm-restart-check-test--broken)
                   (list (warm-restart-check-test--image target)))))
        (should (string-match-p "replaced" (cadr (should-error (romacs-restart t) :type 'user-error)))))
      (should-not (or restarted warm-restart--request)))))

(ert-deftest warm-restart-check-starts-nothing-for-a-request-that-ended ()
  ;; Cancelled, or replaced by another, while the handover hooks wait.
  (dolist (end (list (lambda (_) (warm-restart-cancel)) (lambda (build) (warm-restart-request :target build :delay 60))))
    (warm-restart-check-test--with "exit 0\n"
      (let* ((ended nil) (romacs-mcp-admission-paused nil)
             (warm-restart-before-handover-functions
              (list (lambda () (funcall end target) (setq ended warm-restart-last-result)))))
        (warm-restart-request :target target :delay 0 :force t :failed (lambda (why) (push why told)))
        (warm-restart-check-test--until (lambda () (and ended (not romacs-mcp-admission-paused))))
        (should-not (or restarted told))
        ;; What became of it, or of the next one, is still said.
        (should (equal ended warm-restart-last-result))))))

(ert-deftest warm-restart-check-lets-tool-calls-run-after-a-failed-look ()
  ;; What is in the way is asked once with calls paused, and its error
  ;; ends the request.
  (dolist (looks '(("busy" error) (error)))
    (warm-restart-check-test--with "exit 0\n"
      (let* ((romacs-mcp-admission-paused nil) (paused 0) (left looks)
             (ready (lambda ()
                      (when romacs-mcp-admission-paused (setq paused (1+ paused)))
                      (pcase (and romacs-mcp-admission-paused (pop left))
                        ('error (error "Not now")) ((and why (pred stringp)) (list why))))))
        (warm-restart-request :target target :delay 0 :force t :ready ready
                              :failed (lambda (why) (push why told)))
        (warm-restart-check-test--until (lambda () (and (> paused 0) (not romacs-mcp-admission-paused))))
        (should (= 1 paused))
        (should-not restarted)
        (if (stringp (car looks)) (should (equal '("busy") (plist-get warm-restart-last-result :obstacles)))
          (should (equal '("Not now") told)))))))

(ert-deftest warm-restart-check-and-launch-share-the-request-s-environment ()
  (warm-restart-check-test--with "exit 0\n"
    (let ((process-environment (append '("ROMACS_WORLD=off" "WR_CHECK=asked") process-environment)))
      (warm-restart-request :target target :delay 0 :force t))
    (warm-restart-check-test--until (lambda () restarted))
    (should (equal "off" (getenv-internal "ROMACS_WORLD" launched-in)))
    (should (equal "asked" (getenv-internal "WR_CHECK" launched-in)))
    (should (= 1 (length (warm-restart-check-test--ran target))))))

(ert-deftest warm-restart-check-refuses-a-command-before-anything-is-written ()
  ;; M-x romacs-restart into another build.
  (warm-restart-check-test--with warm-restart-check-test--broken
    (let ((romacs-restart-command (list (expand-file-name "romacs-vm-gui" target) "--loadup"))
          (written nil))
      (cl-letf (((symbol-function 'warm-restart--write) (lambda (&rest _) (setq written t) (list "image"))))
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
        (should (equal asked (car restarted)))))))

(defun warm-restart-check-test--process (name)
  "A process called NAME that asks before it is ended."
  (make-process :name name :command '("sleep" "60")))

(ert-deftest warm-restart-check-lets-a-command-end-only-what-was-approved ()
  (warm-restart-check-test--with "exit 0\n"
    (let* ((romacs-restart-command (list (expand-file-name "romacs-vm-gui" target) "--loadup"))
           (warm-restart-request-delay 0) (asked nil)
           (approved (warm-restart-check-test--process "wr-approved")) later)
      (unwind-protect
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (prompt) (push prompt asked) t)))
            (should-error (romacs-restart) :type 'user-error)
            (should (= 1 (length asked)))
            (setq later (warm-restart-check-test--process "wr-later"))
            (warm-restart-check-test--until
             (lambda () (equal '("process wr-later would end") (plist-get warm-restart-last-result :obstacles))))
            (should-not restarted)
            (delete-process later)
            (warm-restart-check-test--until (lambda () restarted))
            (should (= 1 (length asked))))
        (delete-process approved)
        (when later (delete-process later))))))

(ert-deftest warm-restart-check-asks-nothing-from-its-timer ()
  ;; A process started while the handover hooks wait.
  (warm-restart-check-test--with "exit 0\n"
    (let* ((later nil) (warm-restart-request-delay 0)
           (warm-restart-before-handover-functions
            (cons (lambda () (unless later (setq later (warm-restart-check-test--process "wr-later"))))
                  warm-restart-before-handover-functions)))
      (unwind-protect
          (progn
            (warm-restart-request :target target :failed (lambda (why) (push why told)))
            (warm-restart-check-test--until
             (lambda () (equal '("process wr-later would end") (plist-get warm-restart-last-result :obstacles))))
            (should-not (or restarted told))
            (delete-process later)
            (warm-restart-check-test--until (lambda () restarted)))
        (when later (delete-process later))))))

(ert-deftest warm-restart-check-says-how-to-start-a-build-too-old-to-answer ()
  (warm-restart-check-test--with "echo 'romacs-vm-gui: unknown option --world-census' >&2; exit 1\n"
    (warm-restart-request :target target :delay 0 :force t :failed (lambda (why) (push why told)))
    (warm-restart-check-test--until (lambda () told))
    (should (string-match-p "older" (car told)))
    (should (string-search (concat (expand-file-name "romacs-vm-gui" target) " --loadup -Q") (car told)))
    ;; Its world is not built for nothing.
    (should (= 1 (length (warm-restart-check-test--ran target))))))

(ert-deftest warm-restart-check-refuses-a-command-that-asks-a-server ()
  ;; A client would answer for the server it finds, not for the build.
  (warm-restart-check-test--with "exit 0\n"
    (let ((romacs-restart-command (list (expand-file-name "romacs-vm-gui" target) "--loadup" "--server" "x")))
      (warm-restart-request :delay 0 :force t :failed (lambda (why) (push why told)))
      (warm-restart-check-test--until (lambda () told))
      (should (string-match-p "--server" (car told)))
      (should-not (or restarted (warm-restart-check-test--ran target))))))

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
